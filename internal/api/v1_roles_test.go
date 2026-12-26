package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"strings"
	"sync"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/itsivali/nixos-infrastructure/internal/events"
	"github.com/itsivali/nixos-infrastructure/internal/operations"
)

// API MR 4 (issue #123): every caller is a named operator with a role, and
// the server enforces it. viewer reads state, jobs and events; operator
// also restarts services and reads the audit log; admin also deploys and
// rolls back. The operator's name is the actor of jobs, audit entries and
// deployment records.

const (
	viewerToken    = "viewer-token-0123456789abcdef0123456789"
	operatorToken  = "operator-token-0123456789abcdef012345678"
	ottoSigningKey = "otto-signing-key-0123456789abcdef01234567"
)

func newRolesServer(t *testing.T) (*Server, *recordingAudit) {
	t.Helper()
	s := newV1JobsServer(t)
	s.operators = append(s.operators,
		Operator{Name: "vera", Role: RoleViewer, Token: viewerToken},
		Operator{Name: "otto", Role: RoleOperator, Token: operatorToken, SigningKey: ottoSigningKey},
	)
	a := &recordingAudit{}
	s.audit = a
	return s, a
}

type recordingAudit struct {
	mu      sync.Mutex
	entries []operations.AuditEntry
}

func (a *recordingAudit) Log(_ context.Context, e operations.AuditEntry) error {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.entries = append(a.entries, e)
	return nil
}

func (a *recordingAudit) Query(context.Context, int, string) ([]operations.AuditEntry, error) {
	return nil, nil
}

func (a *recordingAudit) all() []operations.AuditEntry {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]operations.AuditEntry(nil), a.entries...)
}

// rolesDo sends a request as the holder of token; POSTs are signed with
// that operator's own key (issue #134; viewers have none).
func rolesDo(t *testing.T, s *Server, method, path, token string) *httptest.ResponseRecorder {
	t.Helper()
	var body *strings.Reader
	if method == http.MethodPost {
		body = strings.NewReader(`{}`)
	} else {
		body = strings.NewReader("")
	}
	req := httptest.NewRequest(method, path, body)
	req.RemoteAddr = "127.0.0.1:40000"
	req.Header.Set("Authorization", "Bearer "+token)
	if method == http.MethodPost {
		req.Header.Set("Content-Type", "application/json")
		if key := map[string]string{v1TestToken: v1TestHMAC, operatorToken: ottoSigningKey}[token]; key != "" {
			signRequest(t, req, key)
		}
	}
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, req)
	return w
}

// The policy, route by route. Changing who may do what is a reviewed change
// to this table, the route table and openapi.yaml together.
var wantRouteRoles = map[string]Role{
	"GET /api/v1/health":                   RoleNone,
	"GET /api/v1/me":                       RoleViewer,
	"GET /api/v1/status":                   RoleViewer,
	"GET /api/v1/drift":                    RoleViewer,
	"GET /api/v1/deployments":              RoleViewer,
	"GET /api/v1/generations":              RoleViewer,
	"GET /api/v1/services":                 RoleViewer,
	"GET /api/v1/jobs":                     RoleViewer,
	"GET /api/v1/jobs/{id}":                RoleViewer,
	"GET /api/v1/events":                   RoleViewer,
	"GET /api/v1/audit":                    RoleOperator,
	"POST /api/v1/services/{unit}/restart": RoleOperator,
	"POST /api/v1/deployments":             RoleAdmin,
	"POST /api/v1/rollbacks":               RoleAdmin,
}

func TestRoles_RouteTableIsThePolicy(t *testing.T) {
	seen := map[string]bool{}
	for _, rt := range v1Routes {
		key := rt.Method + " " + rt.Path
		seen[key] = true
		want, ok := wantRouteRoles[key]
		if !ok {
			t.Errorf("%s has no expected role in this test", key)
			continue
		}
		if rt.Role != want {
			t.Errorf("%s requires %s, want %s", key, rt.Role, want)
		}
	}
	for key := range wantRouteRoles {
		if !seen[key] {
			t.Errorf("%s is expected but not routed", key)
		}
	}
}

// Each role against each protected route: below the minimum is 403
// forbidden; at or above it passes authorization.
func TestRoles_EnforcedOnEveryRoute(t *testing.T) {
	tokens := map[Role]string{RoleViewer: viewerToken, RoleOperator: operatorToken, RoleAdmin: v1TestToken}
	for _, rt := range v1Routes {
		if rt.Role == RoleNone || rt.Path == v1Prefix+"/events" {
			continue // health is public; the stream is covered below
		}
		path := strings.NewReplacer("{unit}", "nginx.service", "{id}", "20990101T000000Z-deadbeef").Replace(rt.Path)
		for role, token := range tokens {
			s, _ := newRolesServer(t)
			w := rolesDo(t, s, rt.Method, path, token)
			s.jobs.Wait()
			if role < rt.Role {
				if w.Code != http.StatusForbidden {
					t.Errorf("%s %s as %s: status = %d, want 403", rt.Method, path, role, w.Code)
					continue
				}
				if b := decodeV1(t, w); b.Error == nil || b.Error.Code != "forbidden" {
					t.Errorf("%s %s as %s: want error.code forbidden, got %s", rt.Method, path, role, w.Body.String())
				}
			} else if w.Code == http.StatusForbidden || w.Code == http.StatusUnauthorized {
				t.Errorf("%s %s as %s: status = %d, want it authorized", rt.Method, path, role, w.Code)
			}
		}
	}
}

func TestRoles_EventStreamNeedsViewer(t *testing.T) {
	s, _ := newRolesServer(t)
	req := httptest.NewRequest(http.MethodGet, v1Prefix+"/events", nil)
	req.Header.Set("Authorization", "Bearer not-an-operator-token-0123456789abcdef")
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, req)
	if w.Code != http.StatusUnauthorized {
		t.Errorf("unknown token on the stream: status = %d, want 401", w.Code)
	}
}

func TestRoles_ForbiddenIsAuditedAndStartsNothing(t *testing.T) {
	s, a := newRolesServer(t)
	called := false
	s.deployment = &mockDeploymentService{deployFunc: func(context.Context, operations.DeployOpts) (*operations.DeploymentRecord, error) {
		called = true
		return &operations.DeploymentRecord{}, nil
	}}
	w := rolesDo(t, s, http.MethodPost, v1Prefix+"/deployments", operatorToken)
	s.jobs.Wait()
	if w.Code != http.StatusForbidden {
		t.Fatalf("operator deploying: status = %d, want 403", w.Code)
	}
	if list, _ := s.jobs.List(0); len(list) != 0 || called {
		t.Errorf("a forbidden request created %d jobs (deploy called: %v)", len(list), called)
	}
	var found bool
	for _, e := range a.all() {
		if e.Action == "auth_failure" && strings.Contains(e.Error, "otto") &&
			strings.Contains(e.Error, "operator") && strings.Contains(e.Error, "admin") {
			found = true
		}
	}
	if !found {
		t.Errorf("no audit entry naming otto, his role and the role needed: %+v", a.all())
	}
}

func TestRoles_ActorIsTheOperator(t *testing.T) {
	s, a := newRolesServer(t)
	var deployActor, restartSeen string
	s.deployment = &mockDeploymentService{deployFunc: func(_ context.Context, o operations.DeployOpts) (*operations.DeploymentRecord, error) {
		deployActor = o.Actor
		return &operations.DeploymentRecord{}, nil
	}}
	s.services = &mockServiceManager{restartFunc: func(_ context.Context, name string) error {
		restartSeen = name
		return nil
	}}
	sub := s.bus.LastSeq()

	w := rolesDo(t, s, http.MethodPost, v1Prefix+"/deployments", v1TestToken)
	if w.Code != http.StatusAccepted {
		t.Fatalf("admin deploy: %d %s", w.Code, w.Body.String())
	}
	deploy := jobFrom(t, w)
	s.jobs.Wait()

	w = rolesDo(t, s, http.MethodPost, v1Prefix+"/services/nginx.service/restart", operatorToken)
	if w.Code != http.StatusAccepted {
		t.Fatalf("operator restart: %d %s", w.Code, w.Body.String())
	}
	restart := jobFrom(t, w)
	s.jobs.Wait()

	if deploy.Actor != "v1-admin" || deployActor != "v1-admin" {
		t.Errorf("deploy job actor %q, deployment actor %q, want v1-admin", deploy.Actor, deployActor)
	}
	if restart.Actor != "otto" || restartSeen != "nginx.service" {
		t.Errorf("restart job actor %q (restarted %q), want otto", restart.Actor, restartSeen)
	}
	actors := map[string]string{}
	for _, e := range a.all() {
		if e.Result == "submitted" {
			actors[e.Action] = e.Actor
		}
	}
	if actors["deploy"] != "v1-admin" || actors["restart"] != "otto" {
		t.Errorf("audit actors = %v, want deploy by v1-admin and restart by otto", actors)
	}
	evs, _ := s.bus.Since(sub)
	var tagged int
	for _, e := range evs {
		if e.Type == events.EventJobUpdated && e.Metadata["job"] == restart.ID {
			if e.Metadata["actor"] != "otto" {
				t.Errorf("job.updated actor = %q, want otto", e.Metadata["actor"])
			}
			tagged++
		}
	}
	if tagged == 0 {
		t.Error("no job.updated events for the restart")
	}
}

func TestMe_ReturnsTheCaller(t *testing.T) {
	s, _ := newRolesServer(t)
	for token, want := range map[string]string{viewerToken: `{"name":"vera","role":"viewer"}`,
		operatorToken: `{"name":"otto","role":"operator"}`, v1TestToken: `{"name":"v1-admin","role":"admin"}`} {
		w := rolesDo(t, s, http.MethodGet, v1Prefix+"/me", token)
		if w.Code != http.StatusOK {
			t.Fatalf("GET /me: %d %s", w.Code, w.Body.String())
		}
		if got := string(decodeV1(t, w).Data); got != want {
			t.Errorf("GET /me = %s, want %s", got, want)
		}
	}
}

func TestValidateOperators(t *testing.T) {
	long := func(c string) string { return strings.Repeat(c, 32) }
	ok := []Operator{
		// Admins sign their mutations (issue #134); rotation entries share the key.
		{Name: "ivali", Role: RoleAdmin, Token: long("a"), SigningKey: long("k")},
		{Name: "ivali", Role: RoleAdmin, Token: long("b"), SigningKey: long("k")}, // rotation: two tokens, one operator
		{Name: "ci-bot", Role: RoleViewer, Token: long("c")},
	}
	if err := validateOperators(ok); err != nil {
		t.Errorf("valid set rejected: %v", err)
	}
	bad := map[string][]Operator{
		"empty":            nil,
		"short token":      {{Name: "ivali", Role: RoleAdmin, Token: "tiny-q7x"}},
		"shared token":     {{Name: "a", Role: RoleAdmin, Token: long("a"), SigningKey: long("k")}, {Name: "b", Role: RoleViewer, Token: long("a")}},
		"bad name":         {{Name: "Ivali Admin", Role: RoleAdmin, Token: long("a")}},
		"empty name":       {{Name: "", Role: RoleAdmin, Token: long("a")}},
		"no role":          {{Name: "ivali", Role: RoleNone, Token: long("a")}},
		"conflicting role": {{Name: "ivali", Role: RoleAdmin, Token: long("a"), SigningKey: long("k")}, {Name: "ivali", Role: RoleViewer, Token: long("b")}},
	}
	for name, ops := range bad {
		err := validateOperators(ops)
		if err == nil {
			t.Errorf("%s: accepted", name)
			continue
		}
		for _, op := range ops {
			if op.Token != "" && strings.Contains(err.Error(), op.Token) {
				t.Errorf("%s: the error quotes a token: %v", name, err)
			}
		}
	}
}

func TestStart_RefusesInvalidOperators(t *testing.T) {
	s := &Server{operators: []Operator{{Name: "ivali", Role: RoleAdmin, Token: "short"}}, jobsDir: t.TempDir()}
	if err := s.Start(); err == nil || !strings.Contains(err.Error(), "operator") {
		t.Errorf("Start with a short token: err = %v, want an operator error", err)
	}
}

func TestParseRole(t *testing.T) {
	for in, want := range map[string]Role{"viewer": RoleViewer, "operator": RoleOperator, "admin": RoleAdmin} {
		if got, err := ParseRole(in); err != nil || got != want {
			t.Errorf("ParseRole(%q) = %v, %v", in, got, err)
		}
		if b, _ := json.Marshal(want); string(b) != `"`+in+`"` {
			t.Errorf("JSON of %s = %s", in, b)
		}
	}
	for _, in := range []string{"", "root", "Admin", "none"} {
		if _, err := ParseRole(in); err == nil {
			t.Errorf("ParseRole(%q) accepted", in)
		}
	}
}

// openapi.yaml states each operation's minimum role (x-ivali-role) and a 403
// response for protected routes; both must match the route table.
func TestRoles_OpenAPIDocumentsThePolicy(t *testing.T) {
	raw, err := os.ReadFile("../../docs/api/openapi.yaml")
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		Paths map[string]map[string]struct {
			Role      string                 `yaml:"x-ivali-role"`
			Responses map[string]interface{} `yaml:"responses"`
		} `yaml:"paths"`
	}
	if err := yaml.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}
	for _, rt := range v1Routes {
		op, ok := doc.Paths[rt.Path][strings.ToLower(rt.Method)]
		if !ok {
			continue // TestV1_OpenAPIMatchesRoutes reports it
		}
		if op.Role != rt.Role.String() {
			t.Errorf("%s %s: x-ivali-role = %q, routed as %q", rt.Method, rt.Path, op.Role, rt.Role)
		}
		_, has403 := op.Responses["403"]
		if want := rt.Role > RoleViewer; has403 != want {
			t.Errorf("%s %s: documents 403 = %v, want %v", rt.Method, rt.Path, has403, want)
		}
	}
}
