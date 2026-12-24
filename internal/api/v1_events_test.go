package api

import (
	"bufio"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/itsivali/nixos-infrastructure/internal/events"
	"github.com/itsivali/nixos-infrastructure/internal/operations"
)

// GET /api/v1/events (issue #122): Server-Sent Events for job progress and
// deploy logs. Resumable with Last-Event-ID (a `reset` event when the gap
// fell out of history), filterable by job, with heartbeats, surviving the
// server's WriteTimeout, and cleaned up when the client goes.

type sseEvent struct {
	id, event string
	data      map[string]any
	comment   string
}

// sseClient connects and returns a channel of parsed events and comments.
func sseClient(t *testing.T, url string, header map[string]string) (<-chan sseEvent, func(), int) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	req, _ := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	req.Header.Set("Authorization", "Bearer "+v1TestToken)
	for k, v := range header {
		if v == "" {
			req.Header.Del(k)
		} else {
			req.Header.Set(k, v)
		}
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		cancel()
		t.Fatalf("connect: %v", err)
	}
	out := make(chan sseEvent, 256)
	if resp.StatusCode != http.StatusOK {
		resp.Body.Close()
		cancel()
		close(out)
		return out, func() {}, resp.StatusCode
	}
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "text/event-stream") {
		t.Errorf("Content-Type = %q, want text/event-stream", ct)
	}
	go func() {
		defer close(out)
		defer resp.Body.Close()
		sc := bufio.NewScanner(resp.Body)
		var cur sseEvent
		for sc.Scan() {
			line := sc.Text()
			switch {
			case line == "":
				if cur.event != "" || cur.comment != "" {
					out <- cur
				}
				cur = sseEvent{}
			case strings.HasPrefix(line, ":"):
				out <- sseEvent{comment: strings.TrimSpace(line[1:])}
			case strings.HasPrefix(line, "id: "):
				cur.id = line[4:]
			case strings.HasPrefix(line, "event: "):
				cur.event = line[7:]
			case strings.HasPrefix(line, "data: "):
				_ = json.Unmarshal([]byte(line[6:]), &cur.data)
			}
		}
	}()
	return out, cancel, resp.StatusCode
}

// next returns the next event (not comment) matching want, or fails.
func next(t *testing.T, ch <-chan sseEvent, want string) sseEvent {
	t.Helper()
	timeout := time.After(5 * time.Second)
	for {
		select {
		case e, ok := <-ch:
			if !ok {
				t.Fatalf("stream closed waiting for %q", want)
			}
			if e.event == want {
				return e
			}
		case <-timeout:
			t.Fatalf("no %q event within 5s", want)
		}
	}
}

func meta(e sseEvent, key string) string {
	m, _ := e.data["metadata"].(map[string]any)
	v, _ := m[key].(string)
	return v
}

func newEventsServer(t *testing.T) (*Server, *httptest.Server) {
	t.Helper()
	s := newV1JobsServer(t)
	s.heartbeat = time.Hour
	ts := httptest.NewServer(s.Handler())
	t.Cleanup(ts.Close)
	return s, ts
}

func TestEvents_JobProgressIsStreamed(t *testing.T) {
	s, ts := newEventsServer(t)
	ch, stop, code := sseClient(t, ts.URL+"/api/v1/events", nil)
	defer stop()
	if code != http.StatusOK {
		t.Fatalf("status = %d", code)
	}
	time.Sleep(50 * time.Millisecond)
	job := jobFrom(t, v1Post(t, s, "/api/v1/deployments", `{}`, true))

	var states []string
	var lastID string
	for len(states) < 3 {
		e := next(t, ch, string(events.EventJobUpdated))
		if meta(e, "job") != job.ID {
			continue
		}
		if e.id <= lastID && lastID != "" && len(e.id) <= len(lastID) {
			t.Errorf("event ids not increasing: %s after %s", e.id, lastID)
		}
		lastID = e.id
		states = append(states, meta(e, "state"))
	}
	if strings.Join(states, ",") != "queued,running,succeeded" {
		t.Errorf("states = %v, want queued,running,succeeded", states)
	}
}

func TestEvents_ResumeWithLastEventID(t *testing.T) {
	s, ts := newEventsServer(t)
	for i := 0; i < 5; i++ {
		s.bus.Emit(events.EventJobUpdated, "test", "x", events.SeverityInfo, map[string]string{"n": string(rune('a' + i))})
	}
	ch, stop, _ := sseClient(t, ts.URL+"/api/v1/events", map[string]string{"Last-Event-ID": "3"})
	defer stop()
	first := next(t, ch, string(events.EventJobUpdated))
	second := next(t, ch, string(events.EventJobUpdated))
	if first.id != "4" || second.id != "5" {
		t.Errorf("resumed with ids %s,%s, want 4,5", first.id, second.id)
	}
}

func TestEvents_ResetWhenTheGapIsTooOld(t *testing.T) {
	s, ts := newEventsServer(t)
	s.bus = events.NewWithHistory(2)
	for i := 0; i < 10; i++ {
		s.bus.Emit(events.EventJobUpdated, "test", "x", events.SeverityInfo, nil)
	}
	ch, stop, _ := sseClient(t, ts.URL+"/api/v1/events", map[string]string{"Last-Event-ID": "1"})
	defer stop()
	if e := next(t, ch, "reset"); e.id == "" {
		t.Error("reset event without an id to resume from")
	}
}

func TestEvents_FilterByJob(t *testing.T) {
	s, ts := newEventsServer(t)
	s.bus.Emit(events.EventJobUpdated, "test", "other", events.SeverityInfo, map[string]string{"job": "20990101T000000Z-aaaaaaaa"})
	s.bus.Emit(events.EventJobUpdated, "test", "mine", events.SeverityInfo, map[string]string{"job": "20990101T000000Z-bbbbbbbb"})
	ch, stop, _ := sseClient(t, ts.URL+"/api/v1/events?job=20990101T000000Z-bbbbbbbb", map[string]string{"Last-Event-ID": "0"})
	defer stop()
	if e := next(t, ch, string(events.EventJobUpdated)); meta(e, "job") != "20990101T000000Z-bbbbbbbb" {
		t.Errorf("filtered stream delivered job %q", meta(e, "job"))
	}
	if _, _, code := sseClient(t, ts.URL+"/api/v1/events?job=../x", nil); code != http.StatusBadRequest {
		t.Errorf("invalid job filter: status = %d, want 400", code)
	}
}

func TestEvents_Heartbeat(t *testing.T) {
	s, ts := newEventsServer(t)
	s.heartbeat = 30 * time.Millisecond
	ch, stop, _ := sseClient(t, ts.URL+"/api/v1/events", nil)
	defer stop()
	timeout := time.After(2 * time.Second)
	for {
		select {
		case e := <-ch:
			if e.comment == "ping" {
				return
			}
		case <-timeout:
			t.Fatal("no heartbeat within 2s")
		}
	}
}

func TestEvents_RequiresAuth(t *testing.T) {
	_, ts := newEventsServer(t)
	if _, _, code := sseClient(t, ts.URL+"/api/v1/events", map[string]string{"Authorization": ""}); code != http.StatusUnauthorized {
		t.Errorf("status = %d, want 401", code)
	}
}

// http.Server.WriteTimeout (60 s in Start) would cut every stream; the
// handler lifts the write deadline for itself only.
func TestEvents_StreamOutlivesWriteTimeout(t *testing.T) {
	s := newV1JobsServer(t)
	s.heartbeat = 50 * time.Millisecond
	ts := httptest.NewUnstartedServer(s.Handler())
	ts.Config.WriteTimeout = 200 * time.Millisecond
	ts.Start()
	defer ts.Close()
	ch, stop, _ := sseClient(t, ts.URL+"/api/v1/events", nil)
	defer stop()
	time.Sleep(600 * time.Millisecond)
	s.bus.Emit(events.EventJobUpdated, "test", "late", events.SeverityInfo, nil)
	if e := next(t, ch, string(events.EventJobUpdated)); e.data["message"] != "late" {
		t.Errorf("late event = %v", e.data)
	}
}

func TestEvents_DisconnectUnsubscribes(t *testing.T) {
	s, ts := newEventsServer(t)
	base := s.bus.SubscriberCount()
	_, stop, _ := sseClient(t, ts.URL+"/api/v1/events", nil)
	deadline := time.Now().Add(2 * time.Second)
	for s.bus.SubscriberCount() != base+1 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	stop()
	for s.bus.SubscriberCount() != base && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if got := s.bus.SubscriberCount(); got != base {
		t.Errorf("subscribers after disconnect = %d, want %d", got, base)
	}
}

func TestEvents_DeployLogLines(t *testing.T) {
	s, ts := newEventsServer(t)
	s.followUnit = func(ctx context.Context, unit string, since time.Time, line func(string)) {
		if unit != "gitops-reconciler.service" {
			t.Errorf("followed %q", unit)
		}
		line("▶ Fetch origin")
		line("✓ Health check (5s)")
		<-ctx.Done()
	}
	release := make(chan struct{})
	defer close(release) // before cleanup's jobs.Wait, even when an assertion fails
	s.deployment = &mockDeploymentService{deployFunc: func(context.Context, operations.DeployOpts) (*operations.DeploymentRecord, error) {
		<-release
		return &operations.DeploymentRecord{}, nil
	}}
	ch, stop, _ := sseClient(t, ts.URL+"/api/v1/events", nil)
	defer stop()
	time.Sleep(50 * time.Millisecond)
	job := jobFrom(t, v1Post(t, s, "/api/v1/deployments", `{}`, true))
	e := next(t, ch, string(events.EventJobLog))
	if meta(e, "job") != job.ID || e.data["message"] != "▶ Fetch origin" {
		t.Errorf("log event job=%q message=%v", meta(e, "job"), e.data["message"])
	}
}
