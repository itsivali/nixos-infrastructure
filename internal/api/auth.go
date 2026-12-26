package api

import (
	"context"
	"crypto/subtle"
	"fmt"
	"net/http"
	"regexp"
)

// Operator identity and roles (issue #123). Every caller is a named
// operator holding a bearer token; the operator's role decides which routes
// it may call (the Role column of v1Routes), and its name is the actor of
// the jobs, audit entries and deployment records it causes.

// Role is an operator's authority. Roles are ordered: each includes the
// ones below it.
type Role int

const (
	// RoleNone marks a public route (no token); no operator has it.
	RoleNone Role = iota
	// RoleViewer reads state, jobs and events.
	RoleViewer
	// RoleOperator also restarts allowlisted services and reads the audit log.
	RoleOperator
	// RoleAdmin also deploys and rolls back.
	RoleAdmin
)

var roleNames = map[Role]string{RoleNone: "none", RoleViewer: "viewer", RoleOperator: "operator", RoleAdmin: "admin"}

func (r Role) String() string {
	if n, ok := roleNames[r]; ok {
		return n
	}
	return fmt.Sprintf("role(%d)", int(r))
}

// MarshalText makes a role its name in JSON.
func (r Role) MarshalText() ([]byte, error) { return []byte(r.String()), nil }

// ParseRole parses an operator role: viewer, operator or admin.
func ParseRole(s string) (Role, error) {
	for r, n := range roleNames {
		if n == s && r != RoleNone {
			return r, nil
		}
	}
	return RoleNone, fmt.Errorf("unknown role %q (want viewer, operator or admin)", s)
}

// Operator is one credential: a name, a role, a bearer token and, for
// roles that mutate, a signing key (issue #134). The token travels with
// every request; the signing key never does: it only computes the request
// signature, so a leaked token alone cannot deploy, roll back or restart.
// One operator may hold two tokens while rotating (two entries, same name,
// role and signing key).
type Operator struct {
	Name       string
	Role       Role
	Token      string
	SigningKey string
}

// minTokenLen is the shortest bearer token accepted (e.g. 32 random hex
// characters is 128 bits).
const minTokenLen = 32

var operatorName = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,31}$`)

// validateOperators checks a credential set: at least one; names
// ^[a-z][a-z0-9_-]{0,31}$; a real role; tokens of at least minTokenLen
// characters, never shared between entries; one role per name; a signing
// key of at least minTokenLen characters for every operator and admin,
// equal to no token and shared with no other operator. Errors never quote
// a secret.
func validateOperators(ops []Operator) error {
	if len(ops) == 0 {
		return fmt.Errorf("no operators configured")
	}
	roles := map[string]Role{}
	for i, op := range ops {
		if !operatorName.MatchString(op.Name) {
			return fmt.Errorf("operator %d: invalid name %q (want ^[a-z][a-z0-9_-]{0,31}$)", i+1, op.Name)
		}
		if op.Role <= RoleNone || op.Role > RoleAdmin {
			return fmt.Errorf("operator %s: no valid role", op.Name)
		}
		if r, seen := roles[op.Name]; seen && r != op.Role {
			return fmt.Errorf("operator %s: listed with roles %s and %s", op.Name, r, op.Role)
		}
		roles[op.Name] = op.Role
		if len(op.Token) < minTokenLen {
			return fmt.Errorf("operator %s: token shorter than %d characters", op.Name, minTokenLen)
		}
		for _, other := range ops[:i] {
			if subtle.ConstantTimeCompare([]byte(op.Token), []byte(other.Token)) == 1 {
				return fmt.Errorf("operators %s and %s share a token", other.Name, op.Name)
			}
		}
		if op.Role >= RoleOperator && op.SigningKey == "" {
			return fmt.Errorf("operator %s (%s) has no signing key", op.Name, op.Role)
		}
		if op.SigningKey == "" {
			continue
		}
		if len(op.SigningKey) < minTokenLen {
			return fmt.Errorf("operator %s: signing key shorter than %d characters", op.Name, minTokenLen)
		}
		for j, other := range ops {
			if subtle.ConstantTimeCompare([]byte(op.SigningKey), []byte(other.Token)) == 1 {
				return fmt.Errorf("operator %s: signing key equals the token of %s", op.Name, other.Name)
			}
			if j != i && other.Name != op.Name && subtle.ConstantTimeCompare([]byte(op.SigningKey), []byte(other.SigningKey)) == 1 {
				return fmt.Errorf("operators %s and %s share a signing key", op.Name, other.Name)
			}
		}
	}
	return nil
}

// identity is the authenticated caller of a request. signingKey verifies
// its mutations and is never serialised.
type identity struct {
	Name       string `json:"name"`
	Role       Role   `json:"role"`
	signingKey string
}

type identityKey struct{}

// insecureIdentity is the caller when the server runs without operators
// (--insecure, development only).
var insecureIdentity = identity{Name: "insecure", Role: RoleAdmin}

// callerOf returns the request's authenticated caller. A request that
// never went through requireAuth has the lowest standing: no role.
func callerOf(r *http.Request) identity {
	id, ok := r.Context().Value(identityKey{}).(identity)
	if !ok {
		return identity{Name: "anonymous", Role: RoleNone}
	}
	return id
}

func withCaller(r *http.Request, id identity) *http.Request {
	return r.WithContext(context.WithValue(r.Context(), identityKey{}, id))
}

// matchOperator returns the operator holding token. Every entry is
// compared in constant time, so the time taken does not reveal which.
func (s *Server) matchOperator(token string) (Operator, bool) {
	var found Operator
	ok := false
	for _, op := range s.operators {
		if subtle.ConstantTimeCompare([]byte(token), []byte(op.Token)) == 1 && !ok {
			found, ok = op, true
		}
	}
	return found, ok
}

// requireRole lets the request through only when its caller (set by
// requireAuth) has at least min; otherwise 403 forbidden, audited.
func (s *Server) requireRole(min Role, next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		c := callerOf(r)
		if c.Role < min {
			s.auditAuthFailure(r, fmt.Sprintf("forbidden: %s (%s) needs %s", c.Name, c.Role, min))
			s.fail(w, r, http.StatusForbidden, "forbidden", "this operation needs the "+min.String()+" role")
			return
		}
		next(w, r)
	}
}

// requireSignature verifies a mutating request's signature (contract v2)
// with the caller's own signing key (issue #134); refused → 401, audited
// with the operator's name. Without operators (--insecure) there is
// nothing to verify against.
func (s *Server) requireSignature(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if len(s.operators) > 0 {
			c := callerOf(r)
			if err := s.verifyRequestSignature(r, c.signingKey); err != nil {
				s.auditAuthFailure(r, fmt.Sprintf("invalid request signature from %s: %v", c.Name, err))
				s.fail(w, r, http.StatusUnauthorized, "unauthorized", "invalid request signature")
				return
			}
		}
		next(w, r)
	}
}

// guard is a route's full chain: authenticate the token (requireAuth),
// check the role (requireRole), then, for a mutation, verify the caller's
// own signature (requireSignature). RoleNone is public.
func (s *Server) guard(min Role, method string, h http.HandlerFunc) http.HandlerFunc {
	if min == RoleNone {
		return h
	}
	if method != http.MethodGet {
		h = s.requireSignature(h)
	}
	return s.requireAuth(s.requireRole(min, h))
}

// GET /api/v1/me — the caller's name and role, so a client can show only
// what it may do. The server still enforces every route.
func (s *Server) v1Me(w http.ResponseWriter, r *http.Request) {
	s.v1Write(w, r, http.StatusOK, callerOf(r))
}
