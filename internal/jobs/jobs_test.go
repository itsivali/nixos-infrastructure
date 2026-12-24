package jobs

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// Durable operation records for the API (issue #121): deploy, rollback and
// service restarts run in the background and survive API restarts without
// ever being reported as succeeded when their outcome is unknown.

func newManager(t *testing.T, dir string) *Manager {
	t.Helper()
	m, err := New(dir)
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	return m
}

func TestSubmit_RunsAndRecordsSuccess(t *testing.T) {
	dir := t.TempDir()
	m := newManager(t, dir)
	job, err := m.Submit("deploy", "api", "req-123456789", map[string]string{"source": "test"}, time.Minute,
		func(context.Context) (any, error) { return map[string]string{"commit": "abc"}, nil })
	if err != nil {
		t.Fatalf("Submit: %v", err)
	}
	if job.State != Queued && job.State != Running {
		t.Errorf("returned state = %s, want queued or running", job.State)
	}
	m.Wait()

	got, err := newManager(t, dir).Get(job.ID) // a fresh manager reads it from disk
	if err != nil {
		t.Fatalf("Get after restart: %v", err)
	}
	if got.State != Succeeded || got.Finished == nil || got.Started == nil {
		t.Errorf("state=%s started=%v finished=%v, want succeeded with both times", got.State, got.Started, got.Finished)
	}
	if !strings.Contains(string(got.Result), `"commit":"abc"`) {
		t.Errorf("result = %s, want the function's result", got.Result)
	}
	if got.Actor != "api" || got.RequestID != "req-123456789" || got.Params["source"] != "test" {
		t.Errorf("metadata not kept: %+v", got)
	}
}

func TestSubmit_FailureRecorded(t *testing.T) {
	m := newManager(t, t.TempDir())
	job, _ := m.Submit("rollback", "api", "", nil, time.Minute,
		func(context.Context) (any, error) { return nil, errors.New("rollback.sh exited 1") })
	m.Wait()
	got, _ := m.Get(job.ID)
	if got.State != Failed || !strings.Contains(got.Error, "exited 1") {
		t.Errorf("state=%s error=%q, want failed with the error", got.State, got.Error)
	}
}

func TestSubmit_OneActiveJobAtATime(t *testing.T) {
	m := newManager(t, t.TempDir())
	release := make(chan struct{})
	if _, err := m.Submit("deploy", "api", "", nil, time.Minute, func(context.Context) (any, error) {
		<-release
		return nil, nil
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := m.Submit("rollback", "api", "", nil, time.Minute,
		func(context.Context) (any, error) { return nil, nil }); !errors.Is(err, ErrBusy) {
		t.Errorf("second job while one runs: err = %v, want ErrBusy", err)
	}
	close(release)
	m.Wait()
	if _, err := m.Submit("rollback", "api", "", nil, time.Minute,
		func(context.Context) (any, error) { return nil, nil }); err != nil {
		t.Errorf("after the first finished: %v", err)
	}
	m.Wait()
}

func TestNew_MarksUnfinishedJobsInterrupted(t *testing.T) {
	dir := t.TempDir()
	m := newManager(t, dir)
	release := make(chan struct{})
	running, _ := m.Submit("deploy", "api", "", nil, time.Minute, func(ctx context.Context) (any, error) {
		<-release
		return nil, nil
	})
	time.Sleep(50 * time.Millisecond) // let it reach running

	// The API restarts while the job runs: a new manager over the same dir.
	after := newManager(t, dir)
	got, err := after.Get(running.ID)
	if err != nil {
		t.Fatal(err)
	}
	if got.State != Interrupted {
		t.Errorf("state after restart = %s, want interrupted (never succeeded)", got.State)
	}
	if !strings.Contains(got.Error, "outcome is unknown") {
		t.Errorf("error = %q, want an explanation", got.Error)
	}
	close(release)
	m.Wait()
}

func TestSubmit_Timeout(t *testing.T) {
	m := newManager(t, t.TempDir())
	job, _ := m.Submit("deploy", "api", "", nil, 50*time.Millisecond, func(ctx context.Context) (any, error) {
		<-ctx.Done()
		return nil, ctx.Err()
	})
	m.Wait()
	got, _ := m.Get(job.ID)
	if got.State != Failed || !strings.Contains(got.Error, "timed out") {
		t.Errorf("state=%s error=%q, want failed and timed out", got.State, got.Error)
	}
}

func TestSubmit_PanicIsAFailureNotACrash(t *testing.T) {
	m := newManager(t, t.TempDir())
	job, _ := m.Submit("deploy", "api", "", nil, time.Minute, func(context.Context) (any, error) { panic("boom") })
	m.Wait()
	got, _ := m.Get(job.ID)
	if got.State != Failed || !strings.Contains(got.Error, "boom") {
		t.Errorf("state=%s error=%q, want failed with the panic", got.State, got.Error)
	}
}

func TestGet_RejectsPathTraversal(t *testing.T) {
	dir := t.TempDir()
	m := newManager(t, dir)
	if err := os.WriteFile(filepath.Join(filepath.Dir(dir), "secret.json"), []byte(`{"id":"x"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, id := range []string{"../secret", "a/b", "", strings.Repeat("a", 200)} {
		if _, err := m.Get(id); !errors.Is(err, ErrNotFound) {
			t.Errorf("Get(%q): err = %v, want ErrNotFound", id, err)
		}
	}
}

func TestList_NewestFirstWithLimit(t *testing.T) {
	m := newManager(t, t.TempDir())
	var ids []string
	for i := 0; i < 3; i++ {
		job, err := m.Submit("restart", "api", "", nil, time.Minute, func(context.Context) (any, error) { return nil, nil })
		if err != nil {
			t.Fatal(err)
		}
		m.Wait()
		ids = append(ids, job.ID)
		time.Sleep(5 * time.Millisecond)
	}
	list, err := m.List(2)
	if err != nil {
		t.Fatal(err)
	}
	if len(list) != 2 || list[0].ID != ids[2] || list[1].ID != ids[1] {
		got := []string{}
		for _, j := range list {
			got = append(got, j.ID)
		}
		t.Errorf("List(2) = %v, want [%s %s]", got, ids[2], ids[1])
	}
}

func TestFilesArePrivate(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "jobs")
	m := newManager(t, dir)
	job, _ := m.Submit("deploy", "api", "", nil, time.Minute, func(context.Context) (any, error) { return nil, nil })
	m.Wait()
	if fi, _ := os.Stat(dir); fi.Mode().Perm() != 0o700 {
		t.Errorf("dir mode = %o, want 700", fi.Mode().Perm())
	}
	if fi, _ := os.Stat(filepath.Join(dir, job.ID+".json")); fi.Mode().Perm() != 0o600 {
		t.Errorf("file mode = %o, want 600", fi.Mode().Perm())
	}
}

// OnChange is called after every persisted transition, so the API can
// publish job progress as events (issue #122).
func TestOnChangeSeesEveryTransition(t *testing.T) {
	m := newManager(t, t.TempDir())
	var mu sync.Mutex
	var states []State
	m.OnChange = func(j Job) {
		mu.Lock()
		states = append(states, j.State)
		mu.Unlock()
	}
	if _, err := m.Submit("deploy", "api", "", nil, time.Minute, func(context.Context) (any, error) { return nil, nil }); err != nil {
		t.Fatal(err)
	}
	m.Wait()
	mu.Lock()
	defer mu.Unlock()
	want := []State{Queued, Running, Succeeded}
	if len(states) != len(want) {
		t.Fatalf("states = %v, want %v", states, want)
	}
	for i := range want {
		if states[i] != want[i] {
			t.Errorf("states = %v, want %v", states, want)
		}
	}
}

// The job's own ID is in its context, so a job can tag what it publishes
// (deploy log lines, issue #122).
func TestIDFromContext(t *testing.T) {
	m := newManager(t, t.TempDir())
	seen := make(chan string, 1)
	job, _ := m.Submit("deploy", "api", "", nil, time.Minute, func(ctx context.Context) (any, error) {
		seen <- IDFromContext(ctx)
		return nil, nil
	})
	m.Wait()
	if got := <-seen; got != job.ID {
		t.Errorf("IDFromContext = %q, want %q", got, job.ID)
	}
	if IDFromContext(context.Background()) != "" {
		t.Error("IDFromContext outside a job should be empty")
	}
}
