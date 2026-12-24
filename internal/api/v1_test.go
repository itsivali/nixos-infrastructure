package api

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"regexp"
	"sort"
	"strings"
	"testing"

	"gopkg.in/yaml.v3"

	"github.com/itsivali/nixos-infrastructure/internal/operations"
)

// API v1 contract (issue #113): versioned read routes, one JSON envelope,
// a request ID on every response, and internal errors that do not leak.

const v1TestToken = "v1-test-token"

func newV1TestServer() *Server {
	return &Server{
		deployment:     &mockDeploymentService{},
		health:         &mockHealthService{},
		drift:          &mockDriftService{},
		generations:    &mockGenerationService{},
		services:       &mockServiceManager{},
		audit:          &mockAuditLogger{},
		operators:      []Operator{{Name: "v1-admin", Role: RoleAdmin, Token: v1TestToken}},
		allowedOrigins: []string{"http://127.0.0.1:8080"},
		rateLimiter:    newRateLimiter(10, 100),
	}
}

func v1Do(t *testing.T, s *Server, method, path string, header map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, path, nil)
	req.RemoteAddr = "127.0.0.1:40000"
	req.Header.Set("Authorization", "Bearer "+v1TestToken)
	for k, v := range header {
		if v == "" {
			req.Header.Del(k)
		} else {
			req.Header.Set(k, v)
		}
	}
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, req)
	return w
}

type v1Body struct {
	Data json.RawMessage `json:"data"`
	Meta *struct {
		RequestID string `json:"request_id"`
	} `json:"meta"`
	Error *struct {
		Code      string `json:"code"`
		Message   string `json:"message"`
		RequestID string `json:"request_id"`
	} `json:"error"`
}

func decodeV1(t *testing.T, w *httptest.ResponseRecorder) v1Body {
	t.Helper()
	if ct := w.Header().Get("Content-Type"); !strings.HasPrefix(ct, "application/json") {
		t.Fatalf("Content-Type = %q, want application/json (body %q)", ct, w.Body.String())
	}
	var b v1Body
	if err := json.Unmarshal(w.Body.Bytes(), &b); err != nil {
		t.Fatalf("body is not JSON: %v (%q)", err, w.Body.String())
	}
	return b
}

var generatedRequestID = regexp.MustCompile(`^[0-9a-f]{32}$`)

func TestV1_ReadRoutesReturnEnvelope(t *testing.T) {
	s := newV1TestServer()
	for _, path := range []string{
		"/api/v1/health", "/api/v1/status", "/api/v1/drift", "/api/v1/deployments",
		"/api/v1/generations", "/api/v1/services", "/api/v1/audit",
	} {
		t.Run(path, func(t *testing.T) {
			w := v1Do(t, s, http.MethodGet, path, nil)
			if w.Code != http.StatusOK {
				t.Fatalf("status = %d, want 200 (body %q)", w.Code, w.Body.String())
			}
			b := decodeV1(t, w)
			if len(b.Data) == 0 || string(b.Data) == "null" {
				t.Errorf("data is empty")
			}
			if b.Meta == nil || b.Meta.RequestID != w.Header().Get("X-Request-ID") || b.Meta.RequestID == "" {
				t.Errorf("meta.request_id must equal the X-Request-ID header")
			}
		})
	}
}

func TestV1_HealthNeedsNoToken(t *testing.T) {
	w := v1Do(t, newV1TestServer(), http.MethodGet, "/api/v1/health", map[string]string{"Authorization": ""})
	if w.Code != http.StatusOK {
		t.Fatalf("status = %d, want 200", w.Code)
	}
}

func TestV1_MissingTokenIsUnauthorizedEnvelope(t *testing.T) {
	w := v1Do(t, newV1TestServer(), http.MethodGet, "/api/v1/status", map[string]string{"Authorization": ""})
	if w.Code != http.StatusUnauthorized {
		t.Fatalf("status = %d, want 401", w.Code)
	}
	b := decodeV1(t, w)
	if b.Error == nil || b.Error.Code != "unauthorized" || b.Error.RequestID == "" {
		t.Errorf("want error.code unauthorized with a request_id, got %q", w.Body.String())
	}
}

func TestV1_WrongMethodIs405WithAllow(t *testing.T) {
	w := v1Do(t, newV1TestServer(), http.MethodPost, "/api/v1/status", nil)
	if w.Code != http.StatusMethodNotAllowed {
		t.Fatalf("status = %d, want 405", w.Code)
	}
	if allow := w.Header().Get("Allow"); !strings.Contains(allow, http.MethodGet) {
		t.Errorf("Allow = %q, want it to contain GET", allow)
	}
	if b := decodeV1(t, w); b.Error == nil || b.Error.Code != "method_not_allowed" {
		t.Errorf("want error.code method_not_allowed, got %q", w.Body.String())
	}
}

func TestV1_UnknownRouteIsJSON404(t *testing.T) {
	w := v1Do(t, newV1TestServer(), http.MethodGet, "/api/v1/does-not-exist", nil)
	if w.Code != http.StatusNotFound {
		t.Fatalf("status = %d, want 404", w.Code)
	}
	if b := decodeV1(t, w); b.Error == nil || b.Error.Code != "not_found" {
		t.Errorf("want error.code not_found, got %q", w.Body.String())
	}
}

func TestV1_InternalErrorsDoNotLeak(t *testing.T) {
	s := newV1TestServer()
	s.drift = &mockDriftService{detectFunc: func(context.Context) (*operations.DriftReport, error) {
		return nil, errors.New("git rev-parse failed in /var/lib/gitops: exit status 128")
	}}
	w := v1Do(t, s, http.MethodGet, "/api/v1/drift", nil)
	if w.Code != http.StatusInternalServerError {
		t.Fatalf("status = %d, want 500", w.Code)
	}
	if strings.Contains(w.Body.String(), "/var/lib/gitops") || strings.Contains(w.Body.String(), "exit status") {
		t.Errorf("internal error detail leaked to the client: %q", w.Body.String())
	}
	b := decodeV1(t, w)
	if b.Error == nil || b.Error.Code != "internal" || b.Error.RequestID == "" {
		t.Errorf("want error.code internal with a request_id, got %q", w.Body.String())
	}
}

func TestV1_RequestIDGeneratedEchoedOrReplaced(t *testing.T) {
	s := newV1TestServer()

	if id := v1Do(t, s, http.MethodGet, "/api/v1/health", nil).Header().Get("X-Request-ID"); !generatedRequestID.MatchString(id) {
		t.Errorf("generated X-Request-ID = %q, want 32 hex chars", id)
	}

	const client = "client-req-0123456789"
	if id := v1Do(t, s, http.MethodGet, "/api/v1/health", map[string]string{"X-Request-ID": client}).Header().Get("X-Request-ID"); id != client {
		t.Errorf("a valid client X-Request-ID must be echoed, got %q", id)
	}

	for _, bad := range []string{"has space", "x", strings.Repeat("a", 65), "inject\r\nX-Evil: 1"} {
		id := v1Do(t, s, http.MethodGet, "/api/v1/health", map[string]string{"X-Request-ID": bad}).Header().Get("X-Request-ID")
		if !generatedRequestID.MatchString(id) {
			t.Errorf("invalid client X-Request-ID %q must be replaced, got %q", bad, id)
		}
	}
}

func TestV1_LegacyRoutesCarryRequestIDToo(t *testing.T) {
	w := v1Do(t, newV1TestServer(), http.MethodGet, "/api/health", nil)
	if !generatedRequestID.MatchString(w.Header().Get("X-Request-ID")) {
		t.Errorf("legacy route missing X-Request-ID")
	}
}

func TestV1_AuditLimitValidated(t *testing.T) {
	s := newV1TestServer()
	var gotLimit int
	s.audit = &mockAuditLogger{queryFunc: func(_ context.Context, limit int, _ string) ([]operations.AuditEntry, error) {
		gotLimit = limit
		return []operations.AuditEntry{}, nil
	}}
	if w := v1Do(t, s, http.MethodGet, "/api/v1/audit?limit=200", nil); w.Code != 200 || gotLimit != 200 {
		t.Errorf("limit=200: status %d, limit passed %d", w.Code, gotLimit)
	}
	if w := v1Do(t, s, http.MethodGet, "/api/v1/audit", nil); w.Code != 200 || gotLimit != 50 {
		t.Errorf("default limit: status %d, limit passed %d, want 50", w.Code, gotLimit)
	}
	for _, q := range []string{"limit=0", "limit=501", "limit=abc", "action=rm%20-rf"} {
		w := v1Do(t, s, http.MethodGet, "/api/v1/audit?"+q, nil)
		if w.Code != http.StatusBadRequest {
			t.Errorf("%s: status = %d, want 400", q, w.Code)
			continue
		}
		if b := decodeV1(t, w); b.Error == nil || b.Error.Code != "bad_request" {
			t.Errorf("%s: want error.code bad_request, got %q", q, w.Body.String())
		}
	}
}

func TestV1_RateLimitedEnvelope(t *testing.T) {
	s := newV1TestServer()
	s.rateLimiter = newRateLimiter(0, 1) // one request, no refill
	_ = v1Do(t, s, http.MethodGet, "/api/v1/status", nil)
	w := v1Do(t, s, http.MethodGet, "/api/v1/status", nil)
	if w.Code != http.StatusTooManyRequests {
		t.Fatalf("status = %d, want 429", w.Code)
	}
	if b := decodeV1(t, w); b.Error == nil || b.Error.Code != "rate_limited" {
		t.Errorf("want error.code rate_limited, got %q", w.Body.String())
	}
}

// The OpenAPI document and the route table must describe the same API.
func TestV1_OpenAPIMatchesRoutes(t *testing.T) {
	raw, err := os.ReadFile("../../docs/api/openapi.yaml")
	if err != nil {
		t.Fatalf("read docs/api/openapi.yaml: %v", err)
	}
	var doc struct {
		OpenAPI string                            `yaml:"openapi"`
		Paths   map[string]map[string]interface{} `yaml:"paths"`
	}
	if err := yaml.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("parse openapi.yaml: %v", err)
	}
	if !strings.HasPrefix(doc.OpenAPI, "3.") {
		t.Errorf("openapi = %q, want 3.x", doc.OpenAPI)
	}
	var documented []string
	for path, ops := range doc.Paths {
		for method := range ops {
			documented = append(documented, strings.ToUpper(method)+" "+path)
		}
	}
	var routed []string
	for _, r := range v1Routes {
		routed = append(routed, r.Method+" "+r.Path)
	}
	sort.Strings(documented)
	sort.Strings(routed)
	if strings.Join(documented, "\n") != strings.Join(routed, "\n") {
		t.Errorf("openapi.yaml and v1Routes differ\ndocumented:\n%s\nrouted:\n%s",
			strings.Join(documented, "\n"), strings.Join(routed, "\n"))
	}
}
