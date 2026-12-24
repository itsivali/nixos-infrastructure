package api

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"time"

	"github.com/itsivali/nixos-infrastructure/internal/events"
	"github.com/itsivali/nixos-infrastructure/internal/jobs"
	"github.com/itsivali/nixos-infrastructure/internal/operations"
)

// Mutating operations as background jobs (issue #121). Each POST validates
// its input, records a job and answers 202 with it and a Location; the work
// runs outside the request (a deploy follows the whole reconcile run). One
// operation at a time: 409 while another is queued or running. Jobs left
// running by a stopped API are reported as interrupted, never succeeded.

const (
	deployTimeout   = 4 * time.Hour // the reconciler's own TimeoutStartSec
	rollbackTimeout = 45 * time.Minute
	restartTimeout  = 2 * time.Minute
	maxJobBody      = 4 << 10
)

// decodeStrict reads a small JSON body into dst, rejecting unknown fields
// and trailing data. An empty body counts as {}.
func (s *Server) decodeStrict(w http.ResponseWriter, r *http.Request, dst any) bool {
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, maxJobBody))
	if err != nil {
		s.v1Error(w, r, http.StatusBadRequest, "bad_request", "request body too large or unreadable")
		return false
	}
	if len(bytes.TrimSpace(body)) == 0 {
		body = []byte("{}")
	}
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		s.v1Error(w, r, http.StatusBadRequest, "bad_request", "invalid request body: "+err.Error())
		return false
	}
	if dec.More() {
		s.v1Error(w, r, http.StatusBadRequest, "bad_request", "invalid request body: trailing data")
		return false
	}
	return true
}

// submit records and starts a job, then answers 202 with it. The job's
// actor is the calling operator (issue #123).
func (s *Server) submit(w http.ResponseWriter, r *http.Request, kind string, params map[string]string, timeout time.Duration, fn jobs.Func) {
	if s.jobs == nil {
		s.v1Error(w, r, http.StatusServiceUnavailable, "unavailable", "background operations are unavailable")
		return
	}
	actor := callerOf(r).Name
	job, err := s.jobs.Submit(kind, actor, requestID(r), params, timeout, fn)
	if errors.Is(err, jobs.ErrBusy) {
		s.v1Error(w, r, http.StatusConflict, "conflict", "another operation is in progress; see GET /api/v1/jobs")
		return
	}
	if err != nil {
		s.v1Internal(w, r, "submit "+kind+" job", err)
		return
	}
	if s.audit != nil {
		_ = s.audit.Log(r.Context(), operations.AuditEntry{
			Timestamp: time.Now(),
			Actor:     actor,
			Action:    kind,
			Target:    fmt.Sprintf("job %s (request %s)", job.ID, requestID(r)),
			Source:    "api",
			Result:    "submitted",
		})
	}
	w.Header().Set("Location", v1Prefix+"/jobs/"+job.ID)
	s.v1Write(w, r, http.StatusAccepted, job)
}

// POST /api/v1/deployments — a GitOps reconcile of the branch head. A
// commit cannot be chosen: under GitOps a commit is deployed by merging it.
func (s *Server) v1DeployCreate(w http.ResponseWriter, r *http.Request) {
	var body struct{}
	if !s.decodeStrict(w, r, &body) {
		return
	}
	actor := callerOf(r).Name
	s.submit(w, r, "deploy", nil, deployTimeout, func(ctx context.Context) (any, error) {
		// Stream the reconcile run's journal as job.log events while it runs.
		if s.followUnit != nil && s.bus != nil {
			id := jobs.IDFromContext(ctx)
			fctx, cancel := context.WithCancel(ctx)
			done := make(chan struct{})
			go func() {
				defer close(done)
				s.followUnit(fctx, "gitops-reconciler.service", time.Now(), func(line string) {
					s.bus.Emit(events.EventJobLog, "api", truncate(line, maxLogLine), events.SeverityInfo,
						map[string]string{"job": id})
				})
			}()
			defer func() { cancel(); <-done }()
		}
		return s.deployment.Deploy(ctx, operations.DeployOpts{Actor: actor, Source: "api"})
	})
}

// POST /api/v1/rollbacks — {"generation": N} for that generation's exact
// system; omitted for the newest generation older than the running one.
func (s *Server) v1RollbackCreate(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Generation *int `json:"generation"`
	}
	if !s.decodeStrict(w, r, &body) {
		return
	}
	gen := 0
	var params map[string]string
	if body.Generation != nil {
		if *body.Generation < 1 {
			s.v1Error(w, r, http.StatusBadRequest, "bad_request", "generation must be a positive integer")
			return
		}
		gen = *body.Generation
		params = map[string]string{"generation": strconv.Itoa(gen)}
	}
	actor := callerOf(r).Name
	s.submit(w, r, "rollback", params, rollbackTimeout, func(ctx context.Context) (any, error) {
		result, err := s.deployment.Rollback(ctx, operations.RollbackOpts{Actor: actor, Generation: gen})
		if err == nil && result != nil && !result.Success {
			err = errors.New(result.Error)
		}
		return result, err
	})
}

// POST /api/v1/services/{unit}/restart — allowlisted units only.
func (s *Server) v1ServiceRestart(w http.ResponseWriter, r *http.Request) {
	unit := r.PathValue("unit")
	if err := s.validateUnit(unit); err != nil {
		s.v1Error(w, r, http.StatusBadRequest, "bad_request", err.Error())
		return
	}
	s.submit(w, r, "restart", map[string]string{"unit": unit}, restartTimeout, func(ctx context.Context) (any, error) {
		return map[string]string{"unit": unit}, s.services.Restart(ctx, unit)
	})
}

// GET /api/v1/jobs?limit=N — newest first.
func (s *Server) v1JobsList(w http.ResponseWriter, r *http.Request) {
	if s.jobs == nil {
		s.v1Error(w, r, http.StatusServiceUnavailable, "unavailable", "background operations are unavailable")
		return
	}
	limit := 50
	if v := r.URL.Query().Get("limit"); v != "" {
		n, err := strconv.Atoi(v)
		if err != nil || n < 1 || n > 200 {
			s.v1Error(w, r, http.StatusBadRequest, "bad_request", "limit must be an integer from 1 to 200")
			return
		}
		limit = n
	}
	list, err := s.jobs.List(limit)
	if err != nil {
		s.v1Internal(w, r, "list jobs", err)
		return
	}
	s.v1Write(w, r, http.StatusOK, list)
}

// GET /api/v1/jobs/{id}
func (s *Server) v1JobGet(w http.ResponseWriter, r *http.Request) {
	if s.jobs == nil {
		s.v1Error(w, r, http.StatusServiceUnavailable, "unavailable", "background operations are unavailable")
		return
	}
	job, err := s.jobs.Get(r.PathValue("id"))
	if errors.Is(err, jobs.ErrNotFound) {
		s.v1Error(w, r, http.StatusNotFound, "not_found", "no such job")
		return
	}
	if err != nil {
		s.v1Internal(w, r, "get job", err)
		return
	}
	s.v1Write(w, r, http.StatusOK, job)
}

// validateUnit checks a unit name against the format and the restartable
// set: the one from the deployment (Config.RestartableUnits, from Nix) when
// given, else the built-in allowlist.
func (s *Server) validateUnit(name string) error {
	if s.restartable == nil {
		return validateServiceName(name)
	}
	return validateUnitName(name, s.restartable)
}
