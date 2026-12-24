package api

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"log"
	"net/http"
	"regexp"
	"strconv"
	"strings"

	"github.com/itsivali/nixos-infrastructure/internal/operations"
)

// API v1 (issue #113). Contract, documented in docs/api/openapi.yaml:
//
//   - Routes live under /api/v1 and are listed in v1Routes, the single table
//     the mux, the 404/405 handling and the OpenAPI test all use.
//   - Success:  {"data": <payload>, "meta": {"request_id": "<id>"}}
//   - Error:    {"error": {"code": "<code>", "message": "<text>", "request_id": "<id>"}}
//     Codes: bad_request, unauthorized, forbidden, not_found,
//     method_not_allowed, rate_limited, internal.
//   - Every response (v1 and legacy) carries X-Request-ID. A client value is
//     echoed when it matches requestIDPattern; otherwise one is generated.
//   - Internal errors are logged with the request ID; the client gets only
//     "internal error" and the ID, never the underlying error text.
//
// The legacy unversioned /api/* routes were removed once v1 had its
// mutating endpoints (issue #121); they now answer the JSON 404.

const v1Prefix = "/api/v1"

// v1Route is one /api/v1 endpoint.
type v1Route struct {
	Method string
	Path   string
	// Role is the minimum caller role (issue #123); RoleNone is public.
	Role   Role
	Handle func(s *Server, w http.ResponseWriter, r *http.Request)
}

var v1Routes = []v1Route{
	{http.MethodGet, v1Prefix + "/health", RoleNone, (*Server).v1Health},
	{http.MethodGet, v1Prefix + "/me", RoleViewer, (*Server).v1Me},
	{http.MethodGet, v1Prefix + "/status", RoleViewer, (*Server).v1Status},
	{http.MethodGet, v1Prefix + "/drift", RoleViewer, (*Server).v1Drift},
	{http.MethodGet, v1Prefix + "/deployments", RoleViewer, (*Server).v1Deployments},
	{http.MethodGet, v1Prefix + "/generations", RoleViewer, (*Server).v1Generations},
	{http.MethodGet, v1Prefix + "/services", RoleViewer, (*Server).v1Services},
	{http.MethodGet, v1Prefix + "/audit", RoleOperator, (*Server).v1Audit},

	// Mutations: background jobs (v1_jobs.go); signature v2 required.
	{http.MethodPost, v1Prefix + "/deployments", RoleAdmin, (*Server).v1DeployCreate},
	{http.MethodPost, v1Prefix + "/rollbacks", RoleAdmin, (*Server).v1RollbackCreate},
	{http.MethodPost, v1Prefix + "/services/{unit}/restart", RoleOperator, (*Server).v1ServiceRestart},
	{http.MethodGet, v1Prefix + "/jobs", RoleViewer, (*Server).v1JobsList},
	{http.MethodGet, v1Prefix + "/jobs/{id}", RoleViewer, (*Server).v1JobGet},

	// Live job progress and deploy logs (Server-Sent Events, v1_events.go).
	{http.MethodGet, v1Prefix + "/events", RoleViewer, (*Server).v1Events},
}

// routeMatches reports whether path fits a route pattern, where a {name}
// segment matches any one non-empty segment.
func routeMatches(pattern, path string) bool {
	ps, xs := strings.Split(pattern, "/"), strings.Split(path, "/")
	if len(ps) != len(xs) {
		return false
	}
	for i := range ps {
		if strings.HasPrefix(ps[i], "{") && strings.HasSuffix(ps[i], "}") {
			if xs[i] == "" {
				return false
			}
			continue
		}
		if ps[i] != xs[i] {
			return false
		}
	}
	return true
}

// registerV1 adds the v1 routes and the v1 catch-all (JSON 404/405).
func (s *Server) registerV1(mux *http.ServeMux) {
	for _, rt := range v1Routes {
		h := func(w http.ResponseWriter, r *http.Request) { rt.Handle(s, w, r) }
		if rt.Role > RoleNone {
			h = s.requireAuth(s.requireRole(rt.Role, h))
		}
		mux.HandleFunc(rt.Method+" "+rt.Path, h)
	}
	// Everything else, including the removed unversioned /api/* routes:
	// JSON 404, or 405 with Allow when the path exists under another method.
	mux.HandleFunc("/", s.v1NoRoute)
}

// v1NoRoute answers requests no v1 route matched: 405 with Allow when the
// path exists under another method, else 404.
func (s *Server) v1NoRoute(w http.ResponseWriter, r *http.Request) {
	var allow []string
	for _, rt := range v1Routes {
		if routeMatches(rt.Path, r.URL.Path) {
			allow = append(allow, rt.Method)
		}
	}
	if len(allow) > 0 {
		w.Header().Set("Allow", strings.Join(allow, ", "))
		s.v1Error(w, r, http.StatusMethodNotAllowed, "method_not_allowed", "method not allowed")
		return
	}
	s.v1Error(w, r, http.StatusNotFound, "not_found", "no such endpoint")
}

// ── Request IDs ────────────────────────────────────────────────────────

type requestIDKey struct{}

var requestIDPattern = regexp.MustCompile(`^[A-Za-z0-9._-]{8,64}$`)

func newRequestID() string {
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		return "0000000000000000ffffffffffffffff"
	}
	return hex.EncodeToString(b)
}

// requestIDMiddleware gives every request an ID (X-Request-ID), stored in
// the context for logs, audit entries and error bodies.
func (s *Server) requestIDMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		id := r.Header.Get("X-Request-ID")
		if !requestIDPattern.MatchString(id) {
			id = newRequestID()
		}
		w.Header().Set("X-Request-ID", id)
		next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), requestIDKey{}, id)))
	})
}

func requestID(r *http.Request) string {
	id, _ := r.Context().Value(requestIDKey{}).(string)
	return id
}

// ── Responses ──────────────────────────────────────────────────────────

type v1Meta struct {
	RequestID string `json:"request_id"`
}

type v1Envelope struct {
	Data interface{} `json:"data"`
	Meta v1Meta      `json:"meta"`
}

type v1ErrorBody struct {
	Code      string `json:"code"`
	Message   string `json:"message"`
	RequestID string `json:"request_id"`
}

func (s *Server) v1Write(w http.ResponseWriter, r *http.Request, status int, data interface{}) {
	s.writeJSON(w, status, v1Envelope{Data: data, Meta: v1Meta{RequestID: requestID(r)}})
}

func (s *Server) v1Error(w http.ResponseWriter, r *http.Request, status int, code, message string) {
	s.writeJSON(w, status, map[string]v1ErrorBody{
		"error": {Code: code, Message: message, RequestID: requestID(r)},
	})
}

// v1Internal logs err with the request ID and answers 500 without it.
func (s *Server) v1Internal(w http.ResponseWriter, r *http.Request, op string, err error) {
	log.Printf("request %s: %s: %v", requestID(r), op, err)
	s.v1Error(w, r, http.StatusInternalServerError, "internal", "internal error")
}

// fail writes a middleware error (auth, CORS, rate limit) in the v1
// envelope; there is no other route family since the legacy API was
// removed (issue #121).
func (s *Server) fail(w http.ResponseWriter, r *http.Request, status int, code, message string) {
	s.v1Error(w, r, status, code, message)
}

// ── Handlers ───────────────────────────────────────────────────────────

func (s *Server) v1Health(w http.ResponseWriter, r *http.Request) {
	health, err := s.health.Check(r.Context())
	if err != nil {
		s.v1Internal(w, r, "health check", err)
		return
	}
	s.v1Write(w, r, http.StatusOK, health)
}

func (s *Server) v1Status(w http.ResponseWriter, r *http.Request) {
	status, err := s.deployment.Status(r.Context())
	if err != nil {
		s.v1Internal(w, r, "deployment status", err)
		return
	}
	s.v1Write(w, r, http.StatusOK, status)
}

func (s *Server) v1Drift(w http.ResponseWriter, r *http.Request) {
	report, err := s.drift.Detect(r.Context())
	if err != nil {
		s.v1Internal(w, r, "drift detection", err)
		return
	}
	s.v1Write(w, r, http.StatusOK, report)
}

func (s *Server) v1Deployments(w http.ResponseWriter, r *http.Request) {
	history, err := s.deployment.History(r.Context(), 20)
	if err != nil {
		s.v1Internal(w, r, "deployment history", err)
		return
	}
	s.v1Write(w, r, http.StatusOK, history)
}

func (s *Server) v1Generations(w http.ResponseWriter, r *http.Request) {
	generations, err := s.generations.List(r.Context())
	if err != nil {
		s.v1Internal(w, r, "list generations", err)
		return
	}
	s.v1Write(w, r, http.StatusOK, generations)
}

func (s *Server) v1Services(w http.ResponseWriter, r *http.Request) {
	services, err := s.services.List(r.Context())
	if err != nil {
		s.v1Internal(w, r, "list services", err)
		return
	}
	s.v1Write(w, r, http.StatusOK, services)
}

var auditActionPattern = regexp.MustCompile(`^[a-z0-9_.-]{1,64}$`)

func (s *Server) v1Audit(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	limit := 50
	if v := q.Get("limit"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > 500 {
			s.v1Error(w, r, http.StatusBadRequest, "bad_request", "limit must be an integer from 1 to 500")
			return
		}
		limit = n
	}
	action := q.Get("action")
	if action != "" && !auditActionPattern.MatchString(action) {
		s.v1Error(w, r, http.StatusBadRequest, "bad_request", "action must match [a-z0-9_.-]{1,64}")
		return
	}
	entries, err := s.audit.Query(r.Context(), limit, action)
	if err != nil {
		s.v1Internal(w, r, "query audit", err)
		return
	}
	if entries == nil {
		entries = []operations.AuditEntry{}
	}
	s.v1Write(w, r, http.StatusOK, entries)
}
