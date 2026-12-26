package api

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/itsivali/nixos-infrastructure/internal/events"
	"github.com/itsivali/nixos-infrastructure/internal/jobs"
	"github.com/itsivali/nixos-infrastructure/internal/operations"
)

// API MR 2 (issue #121): deploy, rollback and service restart run as
// durable background jobs. A POST returns 202 with the job and a Location;
// GET /api/v1/jobs[/{id}] reads them. Mutations need signature v2. One
// operation at a time (409). The legacy unversioned /api/* is gone.

const v1TestHMAC = "v1-test-hmac-secret"

func newV1JobsServer(t *testing.T) *Server {
	t.Helper()
	s := newV1TestServer()
	s.operators[0].SigningKey = v1TestHMAC // v1-admin signs its own mutations (#134)
	m, err := jobs.New(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	s.bus = events.NewWithHistory(500)
	s.attachJobs(m)
	t.Cleanup(m.Wait)
	return s
}

func v1Post(t *testing.T, s *Server, path, body string, sign bool) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body))
	req.RemoteAddr = "127.0.0.1:40000"
	req.Header.Set("Authorization", "Bearer "+v1TestToken)
	req.Header.Set("Content-Type", "application/json")
	if sign {
		signRequest(t, req, v1TestHMAC)
	}
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, req)
	return w
}

func jobFrom(t *testing.T, w *httptest.ResponseRecorder) jobs.Job {
	t.Helper()
	b := decodeV1(t, w)
	var j jobs.Job
	if err := json.Unmarshal(b.Data, &j); err != nil {
		t.Fatalf("data is not a job: %v (%s)", err, w.Body.String())
	}
	return j
}

func waitJob(t *testing.T, s *Server, id string) jobs.Job {
	t.Helper()
	s.jobs.Wait()
	w := v1Do(t, s, http.MethodGet, "/api/v1/jobs/"+id, nil)
	if w.Code != http.StatusOK {
		t.Fatalf("GET job: %d %s", w.Code, w.Body.String())
	}
	return jobFrom(t, w)
}

func TestV1Deploy_AcceptedAsJob(t *testing.T) {
	s := newV1JobsServer(t)
	var calls atomic.Int32
	s.deployment = &mockDeploymentService{deployFunc: func(_ context.Context, opts operations.DeployOpts) (*operations.DeploymentRecord, error) {
		calls.Add(1)
		if opts.Actor != "v1-admin" {
			t.Errorf("actor %q, want v1-admin (the calling operator, issue #123)", opts.Actor)
		}
		return &operations.DeploymentRecord{State: operations.StateComplete, Generation: 22}, nil
	}}
	w := v1Post(t, s, "/api/v1/deployments", `{}`, true)
	if w.Code != http.StatusAccepted {
		t.Fatalf("status = %d, want 202 (%s)", w.Code, w.Body.String())
	}
	job := jobFrom(t, w)
	if loc := w.Header().Get("Location"); loc != "/api/v1/jobs/"+job.ID {
		t.Errorf("Location = %q, want /api/v1/jobs/%s", loc, job.ID)
	}
	if job.Kind != "deploy" || job.RequestID != w.Header().Get("X-Request-ID") {
		t.Errorf("job kind=%q request_id=%q, want deploy and the request's ID", job.Kind, job.RequestID)
	}
	done := waitJob(t, s, job.ID)
	if done.State != jobs.Succeeded || calls.Load() != 1 {
		t.Errorf("state=%s calls=%d, want succeeded after one deploy", done.State, calls.Load())
	}
	if !strings.Contains(string(done.Result), `"generation":22`) {
		t.Errorf("result %s, want the deployment record", done.Result)
	}
}

func TestV1Deploy_FailureIsAFailedJob(t *testing.T) {
	s := newV1JobsServer(t)
	s.deployment = &mockDeploymentService{deployFunc: func(context.Context, operations.DeployOpts) (*operations.DeploymentRecord, error) {
		return &operations.DeploymentRecord{State: operations.StateFailed}, errors.New("gitops-reconciler run failed")
	}}
	job := jobFrom(t, v1Post(t, s, "/api/v1/deployments", `{}`, true))
	if done := waitJob(t, s, job.ID); done.State != jobs.Failed || !strings.Contains(done.Error, "reconciler run failed") {
		t.Errorf("state=%s error=%q, want failed with the reason", done.State, done.Error)
	}
}

func TestV1Deploy_RejectsUnknownFieldsAndCommits(t *testing.T) {
	s := newV1JobsServer(t)
	for _, body := range []string{`{"commit":"abc"}`, `{"force":true}`, `not json`} {
		w := v1Post(t, s, "/api/v1/deployments", body, true)
		if w.Code != http.StatusBadRequest {
			t.Errorf("body %s: status = %d, want 400", body, w.Code)
		}
	}
}

func TestV1Mutations_RequireSignature(t *testing.T) {
	s := newV1JobsServer(t)
	for _, path := range []string{"/api/v1/deployments", "/api/v1/rollbacks", "/api/v1/services/nginx.service/restart"} {
		w := v1Post(t, s, path, `{}`, false)
		if w.Code != http.StatusUnauthorized {
			t.Errorf("%s unsigned: status = %d, want 401", path, w.Code)
		}
	}
	if list, _ := s.jobs.List(0); len(list) != 0 {
		t.Errorf("unsigned requests created %d jobs", len(list))
	}
}

func TestV1Rollback_ToAGeneration(t *testing.T) {
	s := newV1JobsServer(t)
	var gotGen atomic.Int32
	s.deployment = &mockDeploymentService{rollbackFunc: func(_ context.Context, opts operations.RollbackOpts) (*operations.RollbackResult, error) {
		gotGen.Store(int32(opts.Generation))
		return &operations.RollbackResult{Success: true, ToGen: opts.Generation}, nil
	}}
	w := v1Post(t, s, "/api/v1/rollbacks", `{"generation":20}`, true)
	if w.Code != http.StatusAccepted {
		t.Fatalf("status = %d, want 202 (%s)", w.Code, w.Body.String())
	}
	job := jobFrom(t, w)
	if done := waitJob(t, s, job.ID); done.State != jobs.Succeeded || gotGen.Load() != 20 || job.Params["generation"] != "20" {
		t.Errorf("state=%s generation=%d params=%v, want succeeded with 20", done.State, gotGen.Load(), job.Params)
	}
	for _, body := range []string{`{"generation":-1}`, `{"generation":"x"}`, `{"target":"/nix/store/x"}`} {
		if w := v1Post(t, s, "/api/v1/rollbacks", body, true); w.Code != http.StatusBadRequest {
			t.Errorf("body %s: status = %d, want 400", body, w.Code)
		}
	}
}

func TestV1Restart_OnlyAllowlistedUnits(t *testing.T) {
	s := newV1JobsServer(t)
	var restarted atomic.Value
	s.services = &mockServiceManager{restartFunc: func(_ context.Context, name string) error {
		restarted.Store(name)
		return nil
	}}
	w := v1Post(t, s, "/api/v1/services/nginx.service/restart", ``, true)
	if w.Code != http.StatusAccepted {
		t.Fatalf("status = %d, want 202 (%s)", w.Code, w.Body.String())
	}
	if done := waitJob(t, s, jobFrom(t, w).ID); done.State != jobs.Succeeded || restarted.Load() != "nginx.service" {
		t.Errorf("state=%s restarted=%v", done.State, restarted.Load())
	}
	for _, unit := range []string{"sshd-but-not-allowed.service", "..%2Fetc.service", "evil;rm.service"} {
		if w := v1Post(t, s, "/api/v1/services/"+unit+"/restart", ``, true); w.Code != http.StatusBadRequest && w.Code != http.StatusNotFound {
			t.Errorf("%s: status = %d, want 400/404", unit, w.Code)
		}
	}
}

func TestV1Jobs_OneAtATime(t *testing.T) {
	s := newV1JobsServer(t)
	release := make(chan struct{})
	s.deployment = &mockDeploymentService{deployFunc: func(context.Context, operations.DeployOpts) (*operations.DeploymentRecord, error) {
		<-release
		return &operations.DeploymentRecord{}, nil
	}}
	if w := v1Post(t, s, "/api/v1/deployments", `{}`, true); w.Code != http.StatusAccepted {
		t.Fatalf("first: %d", w.Code)
	}
	w := v1Post(t, s, "/api/v1/rollbacks", `{}`, true)
	close(release)
	if w.Code != http.StatusConflict {
		t.Fatalf("second while busy: status = %d, want 409", w.Code)
	}
	if b := decodeV1(t, w); b.Error == nil || b.Error.Code != "conflict" {
		t.Errorf("want error.code conflict, got %s", w.Body.String())
	}
}

func TestV1Jobs_ListAndNotFound(t *testing.T) {
	s := newV1JobsServer(t)
	for i := 0; i < 2; i++ {
		v1Post(t, s, "/api/v1/deployments", `{}`, true)
		s.jobs.Wait()
		time.Sleep(5 * time.Millisecond)
	}
	w := v1Do(t, s, http.MethodGet, "/api/v1/jobs?limit=1", nil)
	var list []jobs.Job
	if err := json.Unmarshal(decodeV1(t, w).Data, &list); err != nil || len(list) != 1 {
		t.Errorf("GET /jobs?limit=1: %v, %d jobs (%s)", err, len(list), w.Body.String())
	}
	if w := v1Do(t, s, http.MethodGet, "/api/v1/jobs/20990101T000000Z-deadbeef", nil); w.Code != http.StatusNotFound {
		t.Errorf("unknown job: status = %d, want 404", w.Code)
	}
	if w := v1Do(t, s, http.MethodGet, "/api/v1/jobs?limit=0", nil); w.Code != http.StatusBadRequest {
		t.Errorf("limit=0: status = %d, want 400", w.Code)
	}
}

func TestV1_WildcardRouteWrongMethodIs405(t *testing.T) {
	w := v1Do(t, newV1JobsServer(t), http.MethodDelete, "/api/v1/jobs/20990101T000000Z-deadbeef", nil)
	if w.Code != http.StatusMethodNotAllowed || !strings.Contains(w.Header().Get("Allow"), "GET") {
		t.Errorf("status = %d Allow = %q, want 405 with GET", w.Code, w.Header().Get("Allow"))
	}
}

func TestLegacyRoutesAreGone(t *testing.T) {
	s := newV1JobsServer(t)
	for _, path := range []string{"/api/health", "/api/status", "/api/deploy", "/api/rollback", "/api/services"} {
		w := v1Do(t, s, http.MethodGet, path, nil)
		if w.Code != http.StatusNotFound {
			t.Errorf("%s: status = %d, want 404", path, w.Code)
		}
		if b := decodeV1(t, w); b.Error == nil || b.Error.Code != "not_found" {
			t.Errorf("%s: want a JSON not_found envelope, got %q", path, w.Body.String())
		}
	}
}
