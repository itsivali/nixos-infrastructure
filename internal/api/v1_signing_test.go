package api

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/itsivali/nixos-infrastructure/internal/operations"
)

// API MR 6 (issue #134): each operator signs its own mutations. A POST is
// verified with the authenticated operator's signing key, which is never
// sent; a signature made with anyone else's key, the shared secret of old,
// or the bearer token itself is refused (401) and audited. Viewers need no
// key. The role check still comes first: below the role is 403.

func newSigningServer(t *testing.T) (*Server, *recordingAudit) {
	t.Helper()
	return newRolesServer(t)
}

func signedPost(t *testing.T, s *Server, path, token, key string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(`{}`))
	req.RemoteAddr = "127.0.0.1:40000"
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("Content-Type", "application/json")
	if key != "" {
		signRequest(t, req, key)
	}
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, req)
	return w
}

func TestSigning_OwnKeyAccepted(t *testing.T) {
	s, _ := newSigningServer(t)
	s.deployment = &mockDeploymentService{deployFunc: func(context.Context, operations.DeployOpts) (*operations.DeploymentRecord, error) {
		return &operations.DeploymentRecord{}, nil
	}}
	if w := signedPost(t, s, v1Prefix+"/deployments", v1TestToken, v1TestHMAC); w.Code != http.StatusAccepted {
		t.Errorf("admin signing with its own key: status = %d, want 202 (%s)", w.Code, w.Body.String())
	}
	s.jobs.Wait()
	if w := signedPost(t, s, v1Prefix+"/services/nginx.service/restart", operatorToken, ottoSigningKey); w.Code != http.StatusAccepted {
		t.Errorf("operator signing with its own key: status = %d, want 202 (%s)", w.Code, w.Body.String())
	}
	s.jobs.Wait()
}

func TestSigning_AnotherOperatorsKeyRefused(t *testing.T) {
	s, a := newSigningServer(t)
	called := false
	s.deployment = &mockDeploymentService{deployFunc: func(context.Context, operations.DeployOpts) (*operations.DeploymentRecord, error) {
		called = true
		return &operations.DeploymentRecord{}, nil
	}}
	// The admin's token, signed with otto's key.
	w := signedPost(t, s, v1Prefix+"/deployments", v1TestToken, ottoSigningKey)
	s.jobs.Wait()
	if w.Code != http.StatusUnauthorized {
		t.Fatalf("admin token signed with otto's key: status = %d, want 401", w.Code)
	}
	if list, _ := s.jobs.List(0); len(list) != 0 || called {
		t.Errorf("a refused signature created %d jobs (deploy called: %v)", len(list), called)
	}
	var audited bool
	for _, e := range a.all() {
		if e.Action == "auth_failure" && strings.Contains(e.Error, "signature") && strings.Contains(e.Error, "v1-admin") {
			audited = true
		}
	}
	if !audited {
		t.Errorf("no audit entry naming the operator whose signature failed: %+v", a.all())
	}
}

func TestSigning_TokenIsNotASigningKey(t *testing.T) {
	s, _ := newSigningServer(t)
	if w := signedPost(t, s, v1Prefix+"/deployments", v1TestToken, v1TestToken); w.Code != http.StatusUnauthorized {
		t.Errorf("signed with the bearer token: status = %d, want 401", w.Code)
	}
	if w := signedPost(t, s, v1Prefix+"/deployments", v1TestToken, ""); w.Code != http.StatusUnauthorized {
		t.Errorf("unsigned: status = %d, want 401", w.Code)
	}
}

func TestSigning_RoleComesFirst(t *testing.T) {
	s, _ := newSigningServer(t)
	// otto signs correctly but may not deploy; vera has no key at all.
	if w := signedPost(t, s, v1Prefix+"/deployments", operatorToken, ottoSigningKey); w.Code != http.StatusForbidden {
		t.Errorf("operator deploying, validly signed: status = %d, want 403", w.Code)
	}
	if w := signedPost(t, s, v1Prefix+"/rollbacks", viewerToken, ""); w.Code != http.StatusForbidden {
		t.Errorf("viewer rolling back: status = %d, want 403", w.Code)
	}
}

func TestValidateOperators_SigningKeys(t *testing.T) {
	long := func(c string) string { return strings.Repeat(c, 32) }
	ok := []Operator{
		{Name: "ivali", Role: RoleAdmin, Token: long("a"), SigningKey: long("k")},
		{Name: "otto", Role: RoleOperator, Token: long("b"), SigningKey: long("l")},
		{Name: "vera", Role: RoleViewer, Token: long("c")}, // viewers never sign
	}
	if err := validateOperators(ok); err != nil {
		t.Errorf("valid set rejected: %v", err)
	}
	bad := map[string][]Operator{
		"admin without a key":    {{Name: "ivali", Role: RoleAdmin, Token: long("a")}},
		"operator without a key": {{Name: "otto", Role: RoleOperator, Token: long("a")}},
		"short key":              {{Name: "ivali", Role: RoleAdmin, Token: long("a"), SigningKey: "tiny-q7x"}},
		"key equals a token":     {{Name: "ivali", Role: RoleAdmin, Token: long("a"), SigningKey: long("a")}},
		"key equals another's token": {
			{Name: "ivali", Role: RoleAdmin, Token: long("a"), SigningKey: long("b")},
			{Name: "vera", Role: RoleViewer, Token: long("b")},
		},
		"shared key": {
			{Name: "ivali", Role: RoleAdmin, Token: long("a"), SigningKey: long("k")},
			{Name: "otto", Role: RoleOperator, Token: long("b"), SigningKey: long("k")},
		},
	}
	for name, ops := range bad {
		err := validateOperators(ops)
		if err == nil {
			t.Errorf("%s: accepted", name)
			continue
		}
		for _, op := range ops {
			for _, secret := range []string{op.Token, op.SigningKey} {
				if secret != "" && strings.Contains(err.Error(), secret) {
					t.Errorf("%s: the error quotes a secret: %v", name, err)
				}
			}
		}
	}
}
