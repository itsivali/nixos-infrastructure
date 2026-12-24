package api

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/itsivali/nixos-infrastructure/internal/events"
	"github.com/itsivali/nixos-infrastructure/internal/jobs"
	"github.com/itsivali/nixos-infrastructure/internal/operations"
)

// Server is the internal operations API server.
type Server struct {
	addr        string
	repoDir     string
	deployment  operations.DeploymentService
	health      operations.HealthService
	drift       operations.DriftService
	generations operations.GenerationService
	services    operations.ServiceManager
	audit       operations.AuditLogger
	jobs        *jobs.Manager // background operations (deploy, rollback, restart)
	jobsDir     string        // opened by Start when jobs is nil
	restartable map[string]bool

	// Live events (GET /api/v1/events, issue #122).
	bus        *events.Bus
	heartbeat  time.Duration
	followUnit func(ctx context.Context, unit string, since time.Time, line func(string))

	// Security
	operators      []Operator // issue #123; validated by Start
	hmacSecret     string
	allowedOrigins []string
	rateLimiter    *rateLimiter
	insecure       bool

	// Nonces of accepted signed requests, kept for the timestamp skew
	// window so an identical request cannot be replayed.
	nonceMu sync.Mutex
	nonces  map[string]int64
}

// Config holds the API server configuration.
type Config struct {
	Addr    string
	RepoDir string
	// Operators are the callers: name, role and bearer token each
	// (issue #123). Start refuses an invalid set (validateOperators).
	Operators []Operator
	// HMACSecret verifies the HMAC-SHA256 signature (contract v2) that every
	// mutating request must carry: over
	// "<METHOD>\n<path>\n<unix-ts>\n<nonce>\n<hex sha256(body)>", in
	// X-Request-Timestamp, X-Request-Nonce and X-Request-Signature; see
	// verifyRequestSignature.
	HMACSecret     string
	AllowedOrigins []string
	// Insecure allows the server to start without operators; every caller
	// is then "insecure" with the admin role. When false and Operators is
	// empty, Start() returns an error.
	// This prevents accidental anonymous access to privileged endpoints.
	Insecure bool
	// RollbackScript is the rollback.sh POST /api/v1/rollbacks runs; from
	// Nix, the packaged copy (issue #125). Empty: the repository's.
	RollbackScript string
	// JobsDir holds the durable job records (default /var/lib/ivali-api/jobs).
	JobsDir string
	// RestartableUnits is the set POST /api/v1/services/{unit}/restart may
	// restart; from Nix, the same list the polkit rule allows. Empty: the
	// built-in ServiceRestartAllowlist.
	RestartableUnits []string
}

// rateLimiter provides token-bucket rate limiting per IP
type rateLimiter struct {
	mu       sync.Mutex
	clients  map[string]*bucket
	rate     int
	capacity int
}

type bucket struct {
	tokens   int
	lastTime time.Time
}

func newRateLimiter(rate, capacity int) *rateLimiter {
	return &rateLimiter{
		clients:  make(map[string]*bucket),
		rate:     rate,
		capacity: capacity,
	}
}

func (rl *rateLimiter) allow(key string) bool {
	rl.mu.Lock()
	defer rl.mu.Unlock()

	now := time.Now()
	b, exists := rl.clients[key]
	if !exists {
		rl.clients[key] = &bucket{tokens: rl.capacity - 1, lastTime: now}
		return true
	}

	// Refill tokens based on elapsed time
	elapsed := now.Sub(b.lastTime).Seconds()
	b.tokens += int(elapsed * float64(rl.rate))
	if b.tokens > rl.capacity {
		b.tokens = rl.capacity
	}
	b.lastTime = now

	if b.tokens <= 0 {
		return false
	}
	b.tokens--
	return true
}

// ServiceRestartAllowlist is the list of services that can be restarted via API
var ServiceRestartAllowlist = map[string]bool{
	"operations-web-ui.service": true,
	"nginx.service":             true,
	"prometheus.service":        true,
	"grafana-server.service":    true,
	"loki.service":              true,
	"alertmanager.service":      true,
	"deployment-health.timer":   true,
	"gitops-reconciler.timer":   true,
	"restic-backup.timer":       true,
	"sshd.service":              true,
	"tailscaled.service":        true,
	"NetworkManager.service":    true,
}

// Valid service name pattern (alphanumeric, hyphens, underscores, dots, @ for template units)
var validServiceName = regexp.MustCompile(`^[a-zA-Z0-9_\-\.@]+\.service$|^[a-zA-Z0-9_\-\.@]+\.timer$`)

// NewServer creates a new API server.
func NewServer(cfg Config) *Server {
	audit := operations.NewAuditLogger()
	deploy := operations.NewDeploymentService(cfg.RepoDir, audit)
	deploy.SetRollbackScript(cfg.RollbackScript)

	allowedOrigins := cfg.AllowedOrigins
	if len(allowedOrigins) == 0 {
		allowedOrigins = []string{"http://127.0.0.1:8080"}
	}

	jobsDir := cfg.JobsDir
	if jobsDir == "" {
		jobsDir = "/var/lib/ivali-api/jobs"
	}
	var restartable map[string]bool
	if len(cfg.RestartableUnits) > 0 {
		restartable = make(map[string]bool, len(cfg.RestartableUnits))
		for _, u := range cfg.RestartableUnits {
			restartable[strings.TrimSpace(u)] = true
		}
	}

	return &Server{
		bus:            events.NewWithHistory(1000),
		heartbeat:      defaultHeartbeat,
		followUnit:     followJournal,
		jobsDir:        jobsDir,
		restartable:    restartable,
		addr:           cfg.Addr,
		repoDir:        cfg.RepoDir,
		deployment:     deploy,
		health:         operations.NewHealthService(cfg.RepoDir),
		drift:          operations.NewDriftService(cfg.RepoDir),
		generations:    operations.NewGenerationService(),
		services:       operations.NewServiceManager(),
		audit:          audit,
		operators:      cfg.Operators,
		hmacSecret:     cfg.HMACSecret,
		allowedOrigins: allowedOrigins,
		rateLimiter:    newRateLimiter(10, 100), // 10 req/s, burst of 100
		insecure:       cfg.Insecure,
	}
}

// Start starts the API server.
func (s *Server) Start() error {
	// Refuse to start without authentication in secure mode.
	// This prevents accidental anonymous access to privileged endpoints
	// (deploy, rollback, service restart) when exposed via Tailscale Serve.
	if len(s.operators) == 0 && !s.insecure {
		return fmt.Errorf("no API operators configured; set IVALI_API_OPERATORS_FILE or use --insecure for development")
	}
	if len(s.operators) > 0 {
		if err := validateOperators(s.operators); err != nil {
			return fmt.Errorf("invalid API operators: %w", err)
		}
	} else {
		log.Printf("WARNING: Starting API server without authentication (insecure mode)")
	}

	// Open the job store; jobs a previous process left running are marked
	// interrupted here, before any request is served.
	if s.jobs == nil {
		m, err := jobs.New(s.jobsDir)
		if err != nil {
			return fmt.Errorf("job store: %w", err)
		}
		s.attachJobs(m)
	}

	handler := s.Handler()

	srv := &http.Server{
		Addr:         s.addr,
		Handler:      handler,
		ReadTimeout:  30 * time.Second,
		WriteTimeout: 60 * time.Second,
		IdleTimeout:  120 * time.Second,
	}

	log.Printf("Operations API listening on %s", s.addr)
	return srv.ListenAndServe()
}

// Handler returns the API's HTTP handler: routes and middleware. Start
// serves it; tests drive it directly.
func (s *Server) Handler() http.Handler {
	mux := http.NewServeMux()

	// Versioned API (v1.go).
	s.registerV1(mux)

	// Middleware chain: request ID -> rate limit -> CORS -> logging
	return s.requestIDMiddleware(s.rateLimitMiddleware(s.corsMiddleware(s.loggingMiddleware(mux))))
}

// requireAuth wraps a handler with authentication: the bearer token must
// be an operator's, and the request then carries that operator as its
// caller (callerOf). Mutating (non-GET) requests must additionally carry an
// HMAC-SHA256 request signature. Authorization is requireRole's.
func (s *Server) requireAuth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		// No operators: development mode (Start refuses it unless --insecure).
		if len(s.operators) == 0 {
			next(w, withCaller(r, insecureIdentity))
			return
		}

		auth := r.Header.Get("Authorization")
		if auth == "" {
			s.auditAuthFailure(r, "missing authorization header")
			s.fail(w, r, http.StatusUnauthorized, "unauthorized", "authorization required")
			return
		}

		if !strings.HasPrefix(auth, "Bearer ") {
			s.auditAuthFailure(r, "invalid authorization format")
			s.fail(w, r, http.StatusUnauthorized, "unauthorized", "invalid authorization format")
			return
		}

		token := strings.TrimPrefix(auth, "Bearer ")

		op, ok := s.matchOperator(token)
		if !ok {
			s.auditAuthFailure(r, "invalid token")
			s.fail(w, r, http.StatusUnauthorized, "unauthorized", "invalid token")
			return
		}

		// Mutating requests (deploy, rollback, service restart) must be
		// HMAC-signed to bind possession of the bearer token to a specific
		// request (method+path+timestamp), defeating token replay across
		// endpoints. GET endpoints remain bearer-token only.
		if r.Method != http.MethodGet {
			if err := s.verifyRequestSignature(r); err != nil {
				s.auditAuthFailure(r, fmt.Sprintf("invalid request signature: %v", err))
				s.fail(w, r, http.StatusUnauthorized, "unauthorized", "invalid request signature")
				return
			}
		}

		next(w, withCaller(r, identity{Name: op.Name, Role: op.Role}))
	}
}

// maxRequestTimestampSkew is the maximum acceptable age (seconds) of the
// X-Request-Timestamp header. Protects against signature replay.
const maxRequestTimestampSkew = 300

// verifyRequestSignature validates the HMAC-SHA256 request signature on
// mutating requests (contract v2). The client signs the canonical string
//
//	<METHOD>\n<path>\n<unix-timestamp>\n<nonce>\n<hex(sha256(body))>
//
// with the shared HMAC secret and sends:
//
//	X-Request-Timestamp: <unix-timestamp>
//	X-Request-Nonce:     <unique per request>
//	X-Request-Signature: <hex(hmac-sha256)>
//
// The body hash binds the signature to the payload (a captured request
// cannot be re-sent with a different body); the nonce, remembered for the
// skew window, rejects identical replays.
//
// The Bearer token authorizes the caller's identity; the signature binds
// that identity to this specific request, preventing cross-endpoint replay.
func (s *Server) verifyRequestSignature(r *http.Request) error {
	if s.hmacSecret == "" {
		return fmt.Errorf("server has no HMAC secret configured")
	}

	ts := r.Header.Get("X-Request-Timestamp")
	sig := r.Header.Get("X-Request-Signature")
	nonce := r.Header.Get("X-Request-Nonce")
	if ts == "" || sig == "" || nonce == "" {
		return fmt.Errorf("missing X-Request-Timestamp, X-Request-Nonce or X-Request-Signature")
	}

	tsInt, err := strconv.ParseInt(ts, 10, 64)
	if err != nil {
		return fmt.Errorf("invalid timestamp")
	}

	now := time.Now().Unix()
	if skew := now - tsInt; skew < -maxRequestTimestampSkew || skew > maxRequestTimestampSkew {
		return fmt.Errorf("timestamp outside acceptable skew window")
	}

	var body []byte
	if r.Body != nil {
		body, err = io.ReadAll(io.LimitReader(r.Body, maxSignedBodyBytes+1))
		if err != nil {
			return fmt.Errorf("reading body: %w", err)
		}
		if len(body) > maxSignedBodyBytes {
			return fmt.Errorf("body too large")
		}
		r.Body = io.NopCloser(bytes.NewReader(body))
	}
	bodyHash := sha256.Sum256(body)

	canonical := fmt.Sprintf("%s\n%s\n%s\n%s\n%s", r.Method, r.URL.Path, ts, nonce, hex.EncodeToString(bodyHash[:]))
	mac := hmac.New(sha256.New, []byte(s.hmacSecret))
	_, _ = mac.Write([]byte(canonical))
	expected := hex.EncodeToString(mac.Sum(nil))

	if subtle.ConstantTimeCompare([]byte(sig), []byte(expected)) != 1 {
		return fmt.Errorf("signature mismatch")
	}
	if !s.rememberNonce(nonce, now) {
		return fmt.Errorf("replayed request (nonce already used)")
	}
	return nil
}

// maxSignedBodyBytes bounds the body read for signature verification.
const maxSignedBodyBytes = 1 << 20

// rememberNonce records a nonce for the skew window. It returns false when
// the nonce was already used inside the window.
func (s *Server) rememberNonce(nonce string, now int64) bool {
	s.nonceMu.Lock()
	defer s.nonceMu.Unlock()
	if s.nonces == nil {
		s.nonces = map[string]int64{}
	}
	for n, seen := range s.nonces {
		if now-seen > 2*maxRequestTimestampSkew {
			delete(s.nonces, n)
		}
	}
	if _, used := s.nonces[nonce]; used {
		return false
	}
	s.nonces[nonce] = now
	return true
}

// auditAuthFailure logs authentication failures
func (s *Server) auditAuthFailure(r *http.Request, reason string) {
	if s.audit != nil {
		_ = s.audit.Log(r.Context(), operations.AuditEntry{
			Timestamp: time.Now(),
			Actor:     "api-auth",
			Action:    "auth_failure",
			Target:    r.URL.Path,
			Source:    "api",
			Result:    "failed",
			Error:     fmt.Sprintf("%s from %s (request %s)", reason, r.RemoteAddr, requestID(r)),
		})
	}
}

// validateServiceName checks if a service name is valid and in the allowlist
func validateServiceName(name string) error {
	return validateUnitName(name, ServiceRestartAllowlist)
}

// validateUnitName checks format, path traversal and the given allowlist.
func validateUnitName(name string, allow map[string]bool) error {
	// Clean the name
	name = strings.TrimSpace(name)
	if name == "" {
		return fmt.Errorf("empty service name")
	}

	// Check for path traversal
	if strings.Contains(name, "..") || strings.Contains(name, "/") {
		return fmt.Errorf("invalid service name: path traversal detected")
	}

	// Check format
	if !validServiceName.MatchString(name) {
		return fmt.Errorf("invalid service name format: %s", name)
	}

	// Check allowlist
	if !allow[name] {
		return fmt.Errorf("service %s is not in the restart allowlist", name)
	}

	return nil
}

func (s *Server) loggingMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		next.ServeHTTP(w, r)
		duration := time.Since(start)
		log.Printf("%s %s %s request=%s", r.Method, r.URL.Path, duration, requestID(r))
	})
}

// corsMiddleware handles CORS with origin validation
func (s *Server) corsMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		origin := r.Header.Get("Origin")

		// Check if origin is allowed
		allowed := false
		for _, o := range s.allowedOrigins {
			if origin == o {
				allowed = true
				break
			}
		}

		if allowed {
			w.Header().Set("Access-Control-Allow-Origin", origin)
			w.Header().Set("Access-Control-Allow-Methods", "GET, POST, OPTIONS")
			w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type, X-Request-ID, X-Request-Timestamp, X-Request-Nonce, X-Request-Signature")
			w.Header().Set("Access-Control-Max-Age", "86400")
		}

		// Handle preflight
		if r.Method == http.MethodOptions {
			if !allowed {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			w.WriteHeader(http.StatusNoContent)
			return
		}

		if !allowed && origin != "" {
			s.fail(w, r, http.StatusForbidden, "forbidden", "origin not allowed")
			return
		}

		next.ServeHTTP(w, r)
	})
}

// rateLimitMiddleware applies rate limiting per client IP
func (s *Server) rateLimitMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// Skip rate limiting for health endpoint
		if r.URL.Path == v1Prefix+"/health" {
			next.ServeHTTP(w, r)
			return
		}

		// Key on the TCP peer only: X-Forwarded-For is client-controlled.
		clientIP := r.RemoteAddr
		if host, _, err := net.SplitHostPort(r.RemoteAddr); err == nil {
			clientIP = host
		}

		if !s.rateLimiter.allow(clientIP) {
			w.Header().Set("Retry-After", "1")
			s.fail(w, r, http.StatusTooManyRequests, "rate_limited", "rate limit exceeded")
			return
		}

		next.ServeHTTP(w, r)
	})
}

func (s *Server) writeJSON(w http.ResponseWriter, status int, data interface{}) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(data)
}
