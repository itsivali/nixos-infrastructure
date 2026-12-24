package api

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os/exec"
	"strconv"
	"sync/atomic"
	"time"

	"github.com/itsivali/nixos-infrastructure/internal/events"
	"github.com/itsivali/nixos-infrastructure/internal/jobs"
)

// GET /api/v1/events — Server-Sent Events (issue #122).
//
//   - Each event: `id: <seq>`, `event: <type>` (job.updated, job.log,
//     reset), `data: <json>`. Clients resume with Last-Event-ID (header, or
//     ?last_event_id=); without it the stream starts at "now".
//   - If the events after Last-Event-ID already fell out of history, a
//     `reset` event says so: re-read GET /api/v1/jobs, then keep streaming.
//   - ?job=<id> limits the stream to one job.
//   - A `: ping` comment every heartbeat keeps proxies from closing it.
//   - Order and completeness come from the bus history (events.Bus.Since);
//     the subscription only signals "something new", so a slow client
//     never blocks emitters and catches up from history.
//   - http.Server.WriteTimeout is lifted for this response only.

const (
	defaultHeartbeat = 15 * time.Second
	maxLogLine       = 2000
)

var sseClients atomic.Uint64

// attachJobs sets the job store and publishes its transitions as events.
func (s *Server) attachJobs(m *jobs.Manager) {
	if s.bus == nil {
		s.bus = events.NewWithHistory(1000)
	}
	m.OnChange = s.publishJob
	s.jobs = m
}

func (s *Server) publishJob(j jobs.Job) {
	sev := events.SeverityInfo
	switch j.State {
	case jobs.Failed:
		sev = events.SeverityError
	case jobs.Interrupted:
		sev = events.SeverityWarn
	}
	meta := map[string]string{"job": j.ID, "kind": j.Kind, "state": string(j.State), "actor": j.Actor}
	if j.Error != "" {
		meta["error"] = truncate(j.Error, 300)
	}
	s.bus.Emit(events.EventJobUpdated, "api", fmt.Sprintf("%s job %s", j.Kind, j.State), sev, meta)
}

func truncate(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n] + "…"
}

// followJournal streams a unit's journal lines from since until ctx ends.
func followJournal(ctx context.Context, unit string, since time.Time, line func(string)) {
	// #nosec G204 -- fixed binary; unit is a constant chosen by the caller.
	cmd := exec.CommandContext(ctx, "/run/current-system/sw/bin/journalctl",
		"--follow", "--no-pager", "--output=cat", "--unit="+unit,
		"--since=@"+strconv.FormatInt(since.Unix(), 10))
	out, err := cmd.StdoutPipe()
	if err != nil || cmd.Start() != nil {
		return
	}
	sc := bufio.NewScanner(out)
	for sc.Scan() {
		line(sc.Text())
	}
	_ = cmd.Wait()
}

type sseData struct {
	ID        string            `json:"id"`
	Type      events.Type       `json:"type"`
	Source    string            `json:"source"`
	Timestamp time.Time         `json:"timestamp"`
	Severity  events.Severity   `json:"severity"`
	Message   string            `json:"message"`
	Metadata  map[string]string `json:"metadata,omitempty"`
}

func (s *Server) v1Events(w http.ResponseWriter, r *http.Request) {
	if s.bus == nil {
		s.v1Error(w, r, http.StatusServiceUnavailable, "unavailable", "the event stream is unavailable")
		return
	}
	job := r.URL.Query().Get("job")
	if job != "" && !jobs.ValidID(job) {
		s.v1Error(w, r, http.StatusBadRequest, "bad_request", "job must be a job id")
		return
	}
	last := s.bus.LastSeq()
	resume := r.Header.Get("Last-Event-ID")
	if resume == "" {
		resume = r.URL.Query().Get("last_event_id")
	}
	if resume != "" {
		n, err := strconv.ParseUint(resume, 10, 64)
		if err != nil {
			s.v1Error(w, r, http.StatusBadRequest, "bad_request", "Last-Event-ID must be an event id")
			return
		}
		last = n
	}

	rc := http.NewResponseController(w)
	_ = rc.SetWriteDeadline(time.Time{}) // a stream outlives the server's WriteTimeout
	h := w.Header()
	h.Set("Content-Type", "text/event-stream")
	h.Set("Cache-Control", "no-cache")
	h.Set("X-Accel-Buffering", "no")
	w.WriteHeader(http.StatusOK)
	if _, err := fmt.Fprint(w, "retry: 3000\n\n"); err != nil || rc.Flush() != nil {
		return
	}

	signal := make(chan struct{}, 1)
	name := fmt.Sprintf("sse-%d", sseClients.Add(1))
	s.bus.SubscribeFunc(name, func(events.Event) {
		select {
		case signal <- struct{}{}:
		default:
		}
	})
	defer s.bus.Unsubscribe(name)

	send := func() bool {
		evs, complete := s.bus.Since(last)
		if !complete && len(evs) > 0 {
			reset := evs[0].Seq - 1
			if _, err := fmt.Fprintf(w, "id: %d\nevent: reset\ndata: {\"message\":\"events after %d are no longer available; re-read GET /api/v1/jobs\"}\n\n", reset, last); err != nil {
				return false
			}
			last = reset
		}
		for _, e := range evs {
			last = e.Seq
			if job != "" && e.Metadata["job"] != job {
				continue
			}
			data, _ := json.Marshal(sseData{e.ID, e.Type, e.Source, e.Timestamp, e.Severity, e.Message, e.Metadata})
			if _, err := fmt.Fprintf(w, "id: %d\nevent: %s\ndata: %s\n\n", e.Seq, e.Type, data); err != nil {
				return false
			}
		}
		return rc.Flush() == nil
	}

	beat := s.heartbeat
	if beat <= 0 {
		beat = defaultHeartbeat
	}
	ticker := time.NewTicker(beat)
	defer ticker.Stop()
	if !send() {
		return
	}
	for {
		select {
		case <-r.Context().Done():
			return
		case <-signal:
			if !send() {
				return
			}
		case <-ticker.C:
			if _, err := fmt.Fprint(w, ": ping\n\n"); err != nil || rc.Flush() != nil {
				return
			}
		}
	}
}
