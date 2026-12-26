package api

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strconv"
	"sync/atomic"
	"testing"
	"time"

	"github.com/itsivali/nixos-infrastructure/internal/jobs"
	"github.com/itsivali/nixos-infrastructure/internal/operations"
)

// Mock implementations for testing

type mockDeploymentService struct {
	deployFunc   func(ctx context.Context, opts operations.DeployOpts) (*operations.DeploymentRecord, error)
	rollbackFunc func(ctx context.Context, opts operations.RollbackOpts) (*operations.RollbackResult, error)
	statusFunc   func(ctx context.Context) (*operations.DeploymentRecord, error)
	historyFunc  func(ctx context.Context, limit int) ([]operations.DeploymentRecord, error)
}

func (m *mockDeploymentService) Deploy(ctx context.Context, opts operations.DeployOpts) (*operations.DeploymentRecord, error) {
	if m.deployFunc != nil {
		return m.deployFunc(ctx, opts)
	}
	return &operations.DeploymentRecord{
		ID:         "test-deploy-1",
		CommitSHA:  "abc123",
		Actor:      "api",
		Source:     "web-ui",
		Timestamp:  time.Now(),
		State:      operations.StateComplete,
		Status:     "deployed",
		Generation: 42,
	}, nil
}

func (m *mockDeploymentService) Rollback(ctx context.Context, opts operations.RollbackOpts) (*operations.RollbackResult, error) {
	if m.rollbackFunc != nil {
		return m.rollbackFunc(ctx, opts)
	}
	return &operations.RollbackResult{
		Success:      true,
		FromGen:      42,
		ToGen:        41,
		HealthPassed: true,
	}, nil
}

func (m *mockDeploymentService) Status(ctx context.Context) (*operations.DeploymentRecord, error) {
	if m.statusFunc != nil {
		return m.statusFunc(ctx)
	}
	return &operations.DeploymentRecord{
		Generation: 42,
		CommitSHA:  "abc123",
		State:      operations.StateComplete,
		Status:     "no deployment record",
		Timestamp:  time.Now(),
	}, nil
}

func (m *mockDeploymentService) History(ctx context.Context, limit int) ([]operations.DeploymentRecord, error) {
	if m.historyFunc != nil {
		return m.historyFunc(ctx, limit)
	}
	return []operations.DeploymentRecord{
		{ID: "deploy-1", CommitSHA: "abc123", State: operations.StateComplete},
		{ID: "deploy-2", CommitSHA: "def456", State: operations.StateComplete},
	}, nil
}

func (m *mockDeploymentService) AcquireLock(ctx context.Context) (func(), error) {
	return func() {}, nil
}

type mockHealthService struct {
	checkFunc func(ctx context.Context) (*operations.OverallHealth, error)
}

func (m *mockHealthService) Check(ctx context.Context) (*operations.OverallHealth, error) {
	if m.checkFunc != nil {
		return m.checkFunc(ctx)
	}
	return &operations.OverallHealth{
		Timestamp: time.Now(),
		Healthy:   true,
		Status:    "healthy",
		Components: map[string]operations.ComponentHealth{
			"systemd": {Name: "systemd", Healthy: true, Status: "running"},
		},
		NixOSGen:  42,
		GitCommit: "abc123",
	}, nil
}

func (m *mockHealthService) CheckComponent(ctx context.Context, name string) (*operations.ComponentHealth, error) {
	return &operations.ComponentHealth{Name: name, Healthy: true, Status: "ok"}, nil
}

type mockDriftService struct {
	detectFunc func(ctx context.Context) (*operations.DriftReport, error)
}

func (m *mockDriftService) Detect(ctx context.Context) (*operations.DriftReport, error) {
	if m.detectFunc != nil {
		return m.detectFunc(ctx)
	}
	return &operations.DriftReport{
		Timestamp:         time.Now(),
		GitDesiredCommit:  "abc123",
		GitDeployedCommit: "abc123",
		GitDrift:          false,
		GenExpected:       42,
		GenActive:         42,
		GenDrift:          false,
		ServicesDrift:     false,
		OverallDrift:      false,
	}, nil
}

type mockGenerationService struct {
	listFunc func(ctx context.Context) ([]operations.Generation, error)
}

func (m *mockGenerationService) List(ctx context.Context) ([]operations.Generation, error) {
	if m.listFunc != nil {
		return m.listFunc(ctx)
	}
	return []operations.Generation{
		{Number: 42, Date: time.Now(), Active: true},
		{Number: 41, Date: time.Now().AddDate(0, 0, -1), Active: false},
	}, nil
}

func (m *mockGenerationService) Current(ctx context.Context) (*operations.Generation, error) {
	return &operations.Generation{Number: 42, Date: time.Now(), Active: true}, nil
}

type mockServiceManager struct {
	restartFunc func(ctx context.Context, name string) error
}

func (m *mockServiceManager) List(ctx context.Context) ([]operations.ServiceStatus, error) {
	return []operations.ServiceStatus{
		{Name: "sshd.service", Active: "active", Running: true, Enabled: true},
		{Name: "tailscaled.service", Active: "active", Running: true, Enabled: true},
	}, nil
}

func (m *mockServiceManager) Status(ctx context.Context, name string) (*operations.ServiceStatus, error) {
	return &operations.ServiceStatus{Name: name, Active: "active", Running: true, Enabled: true}, nil
}

func (m *mockServiceManager) Restart(ctx context.Context, name string) error {
	if m.restartFunc != nil {
		return m.restartFunc(ctx, name)
	}
	return nil
}

type mockAuditLogger struct {
	logFunc   func(ctx context.Context, entry operations.AuditEntry) error
	queryFunc func(ctx context.Context, limit int, action string) ([]operations.AuditEntry, error)
}

func (m *mockAuditLogger) Log(ctx context.Context, entry operations.AuditEntry) error {
	if m.logFunc != nil {
		return m.logFunc(ctx, entry)
	}
	return nil
}

func (m *mockAuditLogger) Query(ctx context.Context, limit int, action string) ([]operations.AuditEntry, error) {
	if m.queryFunc != nil {
		return m.queryFunc(ctx, limit, action)
	}
	return []operations.AuditEntry{
		{Timestamp: time.Now(), Actor: "api", Action: "deploy", Result: "success"},
	}, nil
}

func TestAPIServerWriteJSON(t *testing.T) {
	server := &Server{}

	w := httptest.NewRecorder()
	server.writeJSON(w, http.StatusOK, map[string]string{"status": "ok"})

	if w.Code != http.StatusOK {
		t.Errorf("status code = %d, want %d", w.Code, http.StatusOK)
	}

	if w.Header().Get("Content-Type") != "application/json" {
		t.Errorf("Content-Type = %q, want %q", w.Header().Get("Content-Type"), "application/json")
	}
}

func TestAPIServerLoggingMiddleware(t *testing.T) {
	server := &Server{}

	called := false
	inner := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		called = true
		w.WriteHeader(http.StatusOK)
	})

	handler := server.loggingMiddleware(inner)

	req := httptest.NewRequest(http.MethodGet, "/test", nil)
	w := httptest.NewRecorder()

	handler.ServeHTTP(w, req)

	if !called {
		t.Error("expected inner handler to be called")
	}
	if w.Code != http.StatusOK {
		t.Errorf("status code = %d, want %d", w.Code, http.StatusOK)
	}
}

// ─── Middleware Tests ───────────────────────────────────────────────────────

func TestRequireAuth_MissingToken(t *testing.T) {
	server := &Server{
		operators: []Operator{{Name: "test", Role: RoleAdmin, Token: "test-secret-token"}},
		audit:     &mockAuditLogger{},
		health:    &mockHealthService{},
	}

	req := httptest.NewRequest(http.MethodGet, "/api/v1/status", nil)
	w := httptest.NewRecorder()

	server.requireAuth(server.v1Status)(w, req)

	if w.Code != http.StatusUnauthorized {
		t.Errorf("status code = %d, want %d", w.Code, http.StatusUnauthorized)
	}

	// Errors use the v1 envelope (the only format since #121).
	var errResp struct {
		Error struct{ Code, Message string } `json:"error"`
	}
	if err := json.NewDecoder(w.Body).Decode(&errResp); err != nil {
		t.Fatalf("decode error: %v", err)
	}
	if errResp.Error.Code != "unauthorized" || errResp.Error.Message != "authorization required" {
		t.Errorf("error = %+v, want unauthorized / %q", errResp.Error, "authorization required")
	}
}

func TestRequireAuth_InvalidFormat(t *testing.T) {
	server := &Server{
		operators: []Operator{{Name: "test", Role: RoleAdmin, Token: "test-secret-token"}},
		audit:     &mockAuditLogger{},
		health:    &mockHealthService{},
	}

	req := httptest.NewRequest(http.MethodGet, "/api/v1/status", nil)
	req.Header.Set("Authorization", "Basic abc123")
	w := httptest.NewRecorder()

	server.requireAuth(server.v1Status)(w, req)

	if w.Code != http.StatusUnauthorized {
		t.Errorf("status code = %d, want %d", w.Code, http.StatusUnauthorized)
	}
}

func TestRequireAuth_WrongToken(t *testing.T) {
	server := &Server{
		operators: []Operator{{Name: "test", Role: RoleAdmin, Token: "test-secret-token"}},
		audit:     &mockAuditLogger{},
		health:    &mockHealthService{},
	}

	req := httptest.NewRequest(http.MethodGet, "/api/v1/status", nil)
	req.Header.Set("Authorization", "Bearer wrong-token")
	w := httptest.NewRecorder()

	server.requireAuth(server.v1Status)(w, req)

	if w.Code != http.StatusUnauthorized {
		t.Errorf("status code = %d, want %d", w.Code, http.StatusUnauthorized)
	}
}

func TestRequireAuth_ValidToken(t *testing.T) {
	server := &Server{
		operators:  []Operator{{Name: "test", Role: RoleAdmin, Token: "test-secret-token"}},
		audit:      &mockAuditLogger{},
		deployment: &mockDeploymentService{},
	}

	req := httptest.NewRequest(http.MethodGet, "/api/v1/status", nil)
	req.Header.Set("Authorization", "Bearer test-secret-token")
	w := httptest.NewRecorder()

	server.requireAuth(server.v1Status)(w, req)

	if w.Code != http.StatusOK {
		t.Errorf("status code = %d, want %d", w.Code, http.StatusOK)
	}
}

func TestRequireAuth_SecondaryToken(t *testing.T) {
	server := &Server{
		// Rotation grace period: one operator, two tokens.
		operators: []Operator{
			{Name: "ivali", Role: RoleAdmin, Token: "primary-token"},
			{Name: "ivali", Role: RoleAdmin, Token: "secondary-token"},
		},
		audit:      &mockAuditLogger{},
		deployment: &mockDeploymentService{},
	}

	req := httptest.NewRequest(http.MethodGet, "/api/v1/status", nil)
	req.Header.Set("Authorization", "Bearer secondary-token")
	w := httptest.NewRecorder()

	server.requireAuth(server.v1Status)(w, req)

	if w.Code != http.StatusOK {
		t.Errorf("status code = %d, want %d", w.Code, http.StatusOK)
	}
}

func TestRequireAuth_EmptyTokenInsecure(t *testing.T) {
	server := &Server{
		insecure:   true,
		audit:      &mockAuditLogger{},
		deployment: &mockDeploymentService{},
	}

	req := httptest.NewRequest(http.MethodGet, "/api/v1/status", nil)
	w := httptest.NewRecorder()

	server.requireAuth(server.v1Status)(w, req)

	if w.Code != http.StatusOK {
		t.Errorf("status code = %d, want %d", w.Code, http.StatusOK)
	}
}

func TestRequireAuth_HealthEndpointSkipsAuth(t *testing.T) {
	server := &Server{
		operators: []Operator{{Name: "test", Role: RoleAdmin, Token: "test-secret-token"}},
		audit:     &mockAuditLogger{},
		health:    &mockHealthService{},
	}

	// Health endpoint is not wrapped with requireAuth
	req := httptest.NewRequest(http.MethodGet, "/api/v1/health", nil)
	w := httptest.NewRecorder()

	server.v1Health(w, req)

	if w.Code != http.StatusOK {
		t.Errorf("status code = %d, want %d", w.Code, http.StatusOK)
	}
}

func TestServer_StartRequiresToken(t *testing.T) {
	server := &Server{
		insecure: false,
		repoDir:  "/tmp",
	}

	err := server.Start()
	if err == nil {
		t.Error("expected error when starting without token in secure mode")
	}
}

// ─── CORS Middleware Tests ──────────────────────────────────────────────────

func TestCORS_ValidOrigin(t *testing.T) {
	server := &Server{
		allowedOrigins: []string{"http://127.0.0.1:8080"},
	}

	inner := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	})

	handler := server.corsMiddleware(inner)

	req := httptest.NewRequest(http.MethodGet, "/api/v1/health", nil)
	req.Header.Set("Origin", "http://127.0.0.1:8080")
	w := httptest.NewRecorder()

	handler.ServeHTTP(w, req)

	if w.Header().Get("Access-Control-Allow-Origin") != "http://127.0.0.1:8080" {
		t.Errorf("CORS header = %q, want %q", w.Header().Get("Access-Control-Allow-Origin"), "http://127.0.0.1:8080")
	}
}

func TestCORS_InvalidOrigin(t *testing.T) {
	server := &Server{
		allowedOrigins: []string{"http://127.0.0.1:8080"},
	}

	inner := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	})

	handler := server.corsMiddleware(inner)

	req := httptest.NewRequest(http.MethodGet, "/api/v1/health", nil)
	req.Header.Set("Origin", "http://evil.example.com")
	w := httptest.NewRecorder()

	handler.ServeHTTP(w, req)

	if w.Code != http.StatusForbidden {
		t.Errorf("status code = %d, want %d", w.Code, http.StatusForbidden)
	}
}

func TestCORS_Preflight(t *testing.T) {
	server := &Server{
		allowedOrigins: []string{"http://127.0.0.1:8080"},
	}

	inner := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	})

	handler := server.corsMiddleware(inner)

	req := httptest.NewRequest(http.MethodOptions, "/api/v1/deployments", nil)
	req.Header.Set("Origin", "http://127.0.0.1:8080")
	w := httptest.NewRecorder()

	handler.ServeHTTP(w, req)

	if w.Code != http.StatusNoContent {
		t.Errorf("status code = %d, want %d", w.Code, http.StatusNoContent)
	}
}

func TestCORS_NoOriginHeader(t *testing.T) {
	server := &Server{
		allowedOrigins: []string{"http://127.0.0.1:8080"},
	}

	inner := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	})

	handler := server.corsMiddleware(inner)

	req := httptest.NewRequest(http.MethodGet, "/api/v1/health", nil)
	w := httptest.NewRecorder()

	handler.ServeHTTP(w, req)

	if w.Code != http.StatusOK {
		t.Errorf("status code = %d, want %d (no origin = pass through)", w.Code, http.StatusOK)
	}
}

// ─── Rate Limiter Tests ────────────────────────────────────────────────────

func TestRateLimit_AllowWithinLimit(t *testing.T) {
	server := &Server{
		rateLimiter: newRateLimiter(10, 100),
	}

	req := httptest.NewRequest(http.MethodGet, "/api/v1/status", nil)
	req.RemoteAddr = "192.168.1.1:12345"
	w := httptest.NewRecorder()

	server.rateLimitMiddleware(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	})).ServeHTTP(w, req)

	if w.Code != http.StatusOK {
		t.Errorf("status code = %d, want %d", w.Code, http.StatusOK)
	}
}

func TestRateLimit_HealthEndpointExempt(t *testing.T) {
	server := &Server{
		rateLimiter: newRateLimiter(1, 1),
	}

	for i := 0; i < 5; i++ {
		req := httptest.NewRequest(http.MethodGet, "/api/v1/health", nil)
		req.RemoteAddr = "192.168.1.1:12345"
		w := httptest.NewRecorder()

		server.rateLimitMiddleware(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			w.WriteHeader(http.StatusOK)
		})).ServeHTTP(w, req)

		if w.Code != http.StatusOK {
			t.Errorf("request %d: status code = %d, want %d (health exempt)", i, w.Code, http.StatusOK)
		}
	}
}

// ─── Service Name Validation Tests ─────────────────────────────────────────

func TestValidateServiceName_Valid(t *testing.T) {
	tests := []struct {
		name string
	}{
		{"nginx.service"},
		{"sshd.service"},
		{"operations-web-ui.service"},
		{"grafana-server.service"},
		{"restic-backup.timer"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if err := validateServiceName(tt.name); err != nil {
				t.Errorf("validateServiceName(%q) error = %v, want nil", tt.name, err)
			}
		})
	}
}

func TestValidateServiceName_Empty(t *testing.T) {
	if err := validateServiceName(""); err == nil {
		t.Error("expected error for empty service name")
	}
}

func TestValidateServiceName_PathTraversal(t *testing.T) {
	tests := []struct {
		name string
	}{
		{"../../../etc/passwd.service"},
		{"foo/bar.service"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if err := validateServiceName(tt.name); err == nil {
				t.Errorf("validateServiceName(%q) expected error for path traversal", tt.name)
			}
		})
	}
}

func TestValidateServiceName_NotInAllowlist(t *testing.T) {
	if err := validateServiceName("unknown.service"); err == nil {
		t.Error("expected error for service not in allowlist")
	}
}

func TestValidateServiceName_InvalidFormat(t *testing.T) {
	tests := []struct {
		name string
	}{
		{"service without extension"},
		{"service; rm -rf /"},
		{"service && evil"},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if err := validateServiceName(tt.name); err == nil {
				t.Errorf("validateServiceName(%q) expected error for invalid format", tt.name)
			}
		})
	}
}

// ─── Extract Service Name Tests ────────────────────────────────────────────

// ─── HMAC Request Signature Tests ──────────────────────────────────────────

const testHMACSecret = "test-hmac-secret-value"

// signRequest signs req the way a client must (signature contract v2):
// HMAC-SHA256 over METHOD, path, timestamp, nonce and the hex SHA-256 of the
// body, sent as X-Request-Timestamp / X-Request-Nonce / X-Request-Signature.
func signRequest(t *testing.T, req *http.Request, secret string) {
	t.Helper()
	ts := req.Header.Get("X-Request-Timestamp")
	if ts == "" {
		ts = strconv.FormatInt(time.Now().Unix(), 10)
		req.Header.Set("X-Request-Timestamp", ts)
	}
	nonce := req.Header.Get("X-Request-Nonce")
	if nonce == "" {
		nonce = fmt.Sprintf("nonce-%d-%d", time.Now().UnixNano(), testNonceSeq.Add(1))
		req.Header.Set("X-Request-Nonce", nonce)
	}
	var body []byte
	if req.Body != nil {
		body, _ = io.ReadAll(req.Body)
		req.Body = io.NopCloser(bytes.NewReader(body))
	}
	bodyHash := sha256.Sum256(body)
	canonical := fmt.Sprintf("%s\n%s\n%s\n%s\n%s", req.Method, req.URL.Path, ts, nonce, hex.EncodeToString(bodyHash[:]))
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write([]byte(canonical))
	req.Header.Set("X-Request-Signature", hex.EncodeToString(mac.Sum(nil)))
}

var testNonceSeq atomic.Int64

func TestVerifyRequestSignature_TamperedBody(t *testing.T) {
	s := &Server{}
	req := httptest.NewRequest(http.MethodPost, "/api/v1/rollbacks", bytes.NewReader([]byte(`{"generation":5}`)))
	signRequest(t, req, testHMACSecret)
	// Same signed headers, different body.
	req.Body = io.NopCloser(bytes.NewReader([]byte(`{"generation":1}`)))
	if err := s.verifyRequestSignature(req, testHMACSecret); err == nil {
		t.Fatal("a request whose body changed after signing was accepted")
	}
}

func TestVerifyRequestSignature_ReplayRejected(t *testing.T) {
	s := &Server{}
	first := httptest.NewRequest(http.MethodPost, "/api/v1/deployments", bytes.NewReader([]byte("{}")))
	signRequest(t, first, testHMACSecret)
	replay := httptest.NewRequest(http.MethodPost, "/api/v1/deployments", bytes.NewReader([]byte("{}")))
	for _, h := range []string{"X-Request-Timestamp", "X-Request-Nonce", "X-Request-Signature"} {
		replay.Header.Set(h, first.Header.Get(h))
	}
	if err := s.verifyRequestSignature(first, testHMACSecret); err != nil {
		t.Fatalf("first request rejected: %v", err)
	}
	if err := s.verifyRequestSignature(replay, testHMACSecret); err == nil {
		t.Fatal("an identical replay of a signed request was accepted")
	}
}

func TestVerifyRequestSignature_MissingNonce(t *testing.T) {
	s := &Server{}
	req := httptest.NewRequest(http.MethodPost, "/api/v1/deployments", nil)
	signRequest(t, req, testHMACSecret)
	req.Header.Del("X-Request-Nonce")
	if err := s.verifyRequestSignature(req, testHMACSecret); err == nil {
		t.Fatal("a request without a nonce was accepted")
	}
}

func TestVerifyRequestSignature_BodyStillReadable(t *testing.T) {
	s := &Server{}
	req := httptest.NewRequest(http.MethodPost, "/api/v1/deployments", bytes.NewReader([]byte(`{"actor":"x"}`)))
	signRequest(t, req, testHMACSecret)
	if err := s.verifyRequestSignature(req, testHMACSecret); err != nil {
		t.Fatal(err)
	}
	b, _ := io.ReadAll(req.Body)
	if string(b) != `{"actor":"x"}` {
		t.Errorf("handler sees body %q after verification", b)
	}
}

// The rate limiter keys on the TCP peer. X-Forwarded-For is client-controlled:
// trusting it lets any caller pick a fresh bucket per request.
func TestRateLimit_IgnoresForwardedFor(t *testing.T) {
	s := &Server{rateLimiter: newRateLimiter(1, 1)}
	handler := s.rateLimitMiddleware(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {}))
	codes := []int{}
	for i := 0; i < 2; i++ {
		req := httptest.NewRequest(http.MethodGet, "/api/v1/status", nil)
		req.RemoteAddr = "100.64.0.9:5000"
		req.Header.Set("X-Forwarded-For", fmt.Sprintf("198.51.100.%d", i))
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, req)
		codes = append(codes, w.Code)
	}
	if codes[1] != http.StatusTooManyRequests {
		t.Errorf("second request from the same peer with a new X-Forwarded-For got %d, want 429", codes[1])
	}
}

func TestVerifyRequestSignature_Valid(t *testing.T) {
	s := &Server{}
	req := httptest.NewRequest(http.MethodPost, "/api/v1/deployments", nil)
	signRequest(t, req, testHMACSecret)

	if err := s.verifyRequestSignature(req, testHMACSecret); err != nil {
		t.Fatalf("expected valid signature to pass, got: %v", err)
	}
}

func TestVerifyRequestSignature_MissingHeaders(t *testing.T) {
	s := &Server{}
	req := httptest.NewRequest(http.MethodPost, "/api/v1/deployments", nil)
	if err := s.verifyRequestSignature(req, testHMACSecret); err == nil {
		t.Fatal("expected error for missing signature headers")
	}
}

func TestVerifyRequestSignature_TamperedBodyPath(t *testing.T) {
	s := &Server{}
	// Signature computed for a different path than the one requested.
	req := httptest.NewRequest(http.MethodPost, "/api/v1/deployments", nil)
	ts := strconv.FormatInt(time.Now().Unix(), 10)
	req.Header.Set("X-Request-Timestamp", ts)
	canonical := "POST\n/api/rollback\n" + ts
	mac := hmac.New(sha256.New, []byte(testHMACSecret))
	_, _ = mac.Write([]byte(canonical))
	req.Header.Set("X-Request-Signature", hex.EncodeToString(mac.Sum(nil)))

	if err := s.verifyRequestSignature(req, testHMACSecret); err == nil {
		t.Fatal("expected error for signature bound to different path")
	}
}

func TestVerifyRequestSignature_StaleTimestamp(t *testing.T) {
	s := &Server{}
	req := httptest.NewRequest(http.MethodPost, "/api/v1/deployments", nil)
	stale := strconv.FormatInt(time.Now().Unix()-10000, 10)
	req.Header.Set("X-Request-Timestamp", stale)
	canonical := "POST\n/api/deploy\n" + stale
	mac := hmac.New(sha256.New, []byte(testHMACSecret))
	_, _ = mac.Write([]byte(canonical))
	req.Header.Set("X-Request-Signature", hex.EncodeToString(mac.Sum(nil)))

	if err := s.verifyRequestSignature(req, testHMACSecret); err == nil {
		t.Fatal("expected error for stale timestamp outside skew window")
	}
}

func TestVerifyRequestSignature_NoHMACConfigured(t *testing.T) {
	s := &Server{}
	req := httptest.NewRequest(http.MethodPost, "/api/v1/deployments", nil)
	signRequest(t, req, testHMACSecret)
	if err := s.verifyRequestSignature(req, ""); err == nil {
		t.Fatal("expected error when server has no HMAC secret configured")
	}
}

func TestRequireAuth_RequiresSignatureOnMutatingEndpoint(t *testing.T) {
	s := &Server{
		operators:  []Operator{{Name: "test", Role: RoleAdmin, Token: "test-token", SigningKey: testHMACSecret}},
		deployment: &mockDeploymentService{},
	}
	jm, err := jobs.New(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	s.jobs = jm
	t.Cleanup(jm.Wait)

	// The route's full chain: authenticate, authorize, verify the caller's
	// own signature (issue #134).
	handler := s.guard(RoleAdmin, http.MethodPost, s.v1DeployCreate)

	// Missing signature on POST → 401
	req := httptest.NewRequest(http.MethodPost, "/api/v1/deployments", bytes.NewReader([]byte("{}")))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer test-token")
	w := httptest.NewRecorder()
	handler(w, req)
	if w.Code != http.StatusUnauthorized {
		t.Errorf("missing signature: status = %d, want %d", w.Code, http.StatusUnauthorized)
	}

	// Valid bearer + valid signature → accepted (202: the deploy runs as a job)
	req2 := httptest.NewRequest(http.MethodPost, "/api/v1/deployments", bytes.NewReader([]byte("{}")))
	req2.Header.Set("Content-Type", "application/json")
	req2.Header.Set("Authorization", "Bearer test-token")
	signRequest(t, req2, testHMACSecret)
	w2 := httptest.NewRecorder()
	handler(w2, req2)
	if w2.Code != http.StatusAccepted {
		t.Errorf("valid signature: status = %d, want %d", w2.Code, http.StatusAccepted)
	}
}

func TestRequireAuth_GETDoesNotNeedSignature(t *testing.T) {
	s := &Server{
		operators:  []Operator{{Name: "test", Role: RoleAdmin, Token: "test-token", SigningKey: testHMACSecret}},
		deployment: &mockDeploymentService{},
	}

	handler := s.requireAuth(s.v1Status)
	req := httptest.NewRequest(http.MethodGet, "/api/v1/status", nil)
	req.Header.Set("Authorization", "Bearer test-token")
	w := httptest.NewRecorder()
	handler(w, req)
	if w.Code != http.StatusOK {
		t.Errorf("GET without signature: status = %d, want %d", w.Code, http.StatusOK)
	}
}
