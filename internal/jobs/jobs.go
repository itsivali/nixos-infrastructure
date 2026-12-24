// Package jobs runs the API's mutating operations (deploy, rollback,
// service restart) in the background and keeps a durable record of each
// (issue #121).
//
// A job moves queued → running → succeeded | failed. Records are JSON files
// (one per job, written atomically, mode 0600) so they survive restarts.
// When a manager starts, any job still queued or running belongs to a
// process that is gone: it becomes interrupted — its outcome is unknown, so
// it is never reported as succeeded. One job runs at a time; Submit returns
// ErrBusy while another is active.
package jobs

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"sync"
	"time"
)

// State is a job's lifecycle state.
type State string

const (
	Queued      State = "queued"
	Running     State = "running"
	Succeeded   State = "succeeded"
	Failed      State = "failed"
	Interrupted State = "interrupted"
)

// maxErrorLen bounds the error text kept in a record.
const maxErrorLen = 2048

var (
	// ErrBusy means another job is queued or running.
	ErrBusy = errors.New("another operation is in progress")
	// ErrNotFound means no job has that ID.
	ErrNotFound = errors.New("job not found")

	validID = regexp.MustCompile(`^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$`)
)

// Job is the durable record of one operation.
type Job struct {
	ID        string            `json:"id"`
	Kind      string            `json:"kind"`
	State     State             `json:"state"`
	Actor     string            `json:"actor"`
	RequestID string            `json:"request_id,omitempty"`
	Params    map[string]string `json:"params,omitempty"`
	Created   time.Time         `json:"created"`
	Started   *time.Time        `json:"started,omitempty"`
	Finished  *time.Time        `json:"finished,omitempty"`
	Error     string            `json:"error,omitempty"`
	Result    json.RawMessage   `json:"result,omitempty"`
}

// Func is the work of a job. It must honour ctx (timeout, shutdown).
type Func func(ctx context.Context) (any, error)

// Manager runs jobs and stores their records in a directory.
type Manager struct {
	dir string

	// OnChange, when set, is called with a copy of the job after each
	// persisted transition (queued, running, final), outside any lock.
	OnChange func(Job)

	mu     sync.Mutex
	active string // ID of the queued/running job, "" when idle
	wg     sync.WaitGroup
}

// New opens (creating if needed) the job directory and marks jobs left
// queued or running by a previous process as interrupted.
func New(dir string) (*Manager, error) {
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return nil, fmt.Errorf("create job dir: %w", err)
	}
	if err := os.Chmod(dir, 0o700); err != nil {
		return nil, fmt.Errorf("chmod job dir: %w", err)
	}
	m := &Manager{dir: dir}
	jobs, err := m.readAll()
	if err != nil {
		return nil, err
	}
	for i := range jobs {
		j := &jobs[i]
		if j.State != Queued && j.State != Running {
			continue
		}
		now := time.Now().UTC()
		j.State = Interrupted
		j.Finished = &now
		j.Error = "the API stopped while this job was " + map[bool]string{true: "running", false: "queued"}[j.Started != nil] +
			"; its outcome is unknown — check the deployment state and the journal"
		if err := m.write(j); err != nil {
			return nil, err
		}
	}
	return m, nil
}

func newID(now time.Time) string {
	b := make([]byte, 4)
	_, _ = rand.Read(b)
	return now.UTC().Format("20060102T150405Z") + "-" + hex.EncodeToString(b)
}

// Submit records a job and runs fn in the background under timeout.
func (m *Manager) Submit(kind, actor, requestID string, params map[string]string, timeout time.Duration, fn Func) (*Job, error) {
	m.mu.Lock()
	if m.active != "" {
		m.mu.Unlock()
		return nil, ErrBusy
	}
	now := time.Now().UTC()
	job := &Job{
		ID: newID(now), Kind: kind, State: Queued, Actor: actor,
		RequestID: requestID, Params: params, Created: now,
	}
	if err := m.write(job); err != nil {
		m.mu.Unlock()
		return nil, err
	}
	m.active = job.ID
	m.mu.Unlock()
	m.changed(job)

	snapshot := *job
	m.wg.Add(1)
	go m.run(job, timeout, fn)
	return &snapshot, nil
}

func (m *Manager) run(job *Job, timeout time.Duration, fn Func) {
	defer m.wg.Done()
	defer func() {
		m.mu.Lock()
		m.active = ""
		m.mu.Unlock()
	}()

	started := time.Now().UTC()
	job.State = Running
	job.Started = &started
	if m.write(job) == nil {
		m.changed(job)
	}

	ctx, cancel := context.WithTimeout(context.WithValue(context.Background(), idKey{}, job.ID), timeout)
	defer cancel()

	result, err := func() (res any, err error) {
		defer func() {
			if r := recover(); r != nil {
				err = fmt.Errorf("panic: %v", r)
			}
		}()
		return fn(ctx)
	}()

	finished := time.Now().UTC()
	job.Finished = &finished
	switch {
	case errors.Is(ctx.Err(), context.DeadlineExceeded):
		job.State = Failed
		job.Error = fmt.Sprintf("timed out after %s", timeout)
		if err != nil && !errors.Is(err, context.DeadlineExceeded) {
			job.Error += ": " + err.Error()
		}
	case err != nil:
		job.State = Failed
		job.Error = err.Error()
	default:
		job.State = Succeeded
	}
	if len(job.Error) > maxErrorLen {
		job.Error = job.Error[:maxErrorLen] + "…"
	}
	if result != nil {
		if raw, mErr := json.Marshal(result); mErr == nil {
			job.Result = raw
		}
	}
	if m.write(job) == nil {
		m.changed(job)
	}
}

func (m *Manager) changed(j *Job) {
	if m.OnChange != nil {
		m.OnChange(*j)
	}
}

// Wait blocks until every submitted job has finished (tests, shutdown).
func (m *Manager) Wait() { m.wg.Wait() }

// Get returns one job by ID.
func (m *Manager) Get(id string) (*Job, error) {
	if !validID.MatchString(id) {
		return nil, ErrNotFound
	}
	data, err := os.ReadFile(filepath.Join(m.dir, id+".json")) // #nosec G304 -- id is validated above
	if errors.Is(err, os.ErrNotExist) {
		return nil, ErrNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("read job: %w", err)
	}
	var j Job
	if err := json.Unmarshal(data, &j); err != nil {
		return nil, fmt.Errorf("parse job: %w", err)
	}
	return &j, nil
}

// List returns up to limit jobs, newest first.
func (m *Manager) List(limit int) ([]Job, error) {
	jobs, err := m.readAll()
	if err != nil {
		return nil, err
	}
	sort.Slice(jobs, func(a, b int) bool { return jobs[a].Created.After(jobs[b].Created) })
	if limit > 0 && len(jobs) > limit {
		jobs = jobs[:limit]
	}
	return jobs, nil
}

func (m *Manager) readAll() ([]Job, error) {
	entries, err := os.ReadDir(m.dir)
	if err != nil {
		return nil, fmt.Errorf("read job dir: %w", err)
	}
	jobs := []Job{}
	for _, e := range entries {
		id := strings.TrimSuffix(e.Name(), ".json")
		if e.IsDir() || id == e.Name() || !validID.MatchString(id) {
			continue
		}
		j, err := m.Get(id)
		if err != nil {
			continue
		}
		jobs = append(jobs, *j)
	}
	return jobs, nil
}

// write stores a job atomically (temp file + rename), mode 0600.
func (m *Manager) write(j *Job) error {
	data, err := json.Marshal(j)
	if err != nil {
		return fmt.Errorf("encode job: %w", err)
	}
	tmp, err := os.CreateTemp(m.dir, ".job-*")
	if err != nil {
		return fmt.Errorf("write job: %w", err)
	}
	defer os.Remove(tmp.Name())
	if _, err := tmp.Write(append(data, '\n')); err != nil {
		tmp.Close()
		return fmt.Errorf("write job: %w", err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("write job: %w", err)
	}
	if err := os.Rename(tmp.Name(), filepath.Join(m.dir, j.ID+".json")); err != nil {
		return fmt.Errorf("write job: %w", err)
	}
	return nil
}

type idKey struct{}

// IDFromContext returns the ID of the job whose context this is, or "".
func IDFromContext(ctx context.Context) string {
	id, _ := ctx.Value(idKey{}).(string)
	return id
}

// ValidID reports whether id has the form of a job ID.
func ValidID(id string) bool { return validID.MatchString(id) }
