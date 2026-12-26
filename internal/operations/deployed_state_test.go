package operations

import (
	"context"
	"os"
	"path/filepath"
	"testing"
)

// Finding 13 (issue #135): the API derived the desired and deployed commits
// from REPO_DIR, the operator's working copy (and ran `git fetch` there).
// Both now come from what the deployment domain publishes in
// /var/lib/deployment: desired.json (the GitOps branch head the reconciler
// last fetched) and the deploy records (last-deploy.json, history/). Only a
// complete or staged deploy counts as deployed. No git runs.

func writeState(t *testing.T, dir, name, body string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(filepath.Join(dir, name)), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o644); err != nil {
		t.Fatal(err)
	}
}

// A drift service over an empty state directory: everything it reports
// must come from what is written there.
func stateDrift(t *testing.T) (*driftService, string) {
	t.Helper()
	d := NewDriftService()
	d.stateDir = t.TempDir()
	return d, d.stateDir
}

func TestDrift_CommitsFromPublishedState(t *testing.T) {
	d, dir := stateDrift(t)
	writeState(t, dir, "desired.json", `{"branch":"main","commit_sha":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}`)
	writeState(t, dir, "last-deploy.json", `{"state":"complete","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","generation":31}`)
	r, err := d.Detect(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if r.GitDesiredCommit != "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" || r.GitDeployedCommit != "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" || !r.GitDrift {
		t.Errorf("desired=%q deployed=%q drift=%v, want bbbb… / aaaa… / true", r.GitDesiredCommit, r.GitDeployedCommit, r.GitDrift)
	}
}

func TestDrift_FailedDeployIsNotDeployed(t *testing.T) {
	d, dir := stateDrift(t)
	writeState(t, dir, "desired.json", `{"branch":"main","commit_sha":"cccccccccccccccccccccccccccccccccccccccc"}`)
	// The reconciler tried c… and failed; the last good deploy was a….
	writeState(t, dir, "last-deploy.json", `{"state":"failed","commit_sha":"cccccccccccccccccccccccccccccccccccccccc"}`)
	writeState(t, dir, "history/20261224-100000-prague.json", `{"state":"complete","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","timestamp":"2026-12-24T10:00:00+03:00"}`)
	writeState(t, dir, "history/20261224-120000-prague.json", `{"state":"failed","commit_sha":"cccccccccccccccccccccccccccccccccccccccc","timestamp":"2026-12-24T12:00:00+03:00"}`)
	r, _ := d.Detect(context.Background())
	if r.GitDeployedCommit != "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" || !r.GitDrift {
		t.Errorf("deployed=%q drift=%v, want the last complete deploy (aaaa…) and drift", r.GitDeployedCommit, r.GitDrift)
	}
}

func TestDrift_StagedCountsAsDeployed(t *testing.T) {
	d, dir := stateDrift(t)
	writeState(t, dir, "desired.json", `{"branch":"main","commit_sha":"dddddddddddddddddddddddddddddddddddddddd"}`)
	writeState(t, dir, "last-deploy.json", `{"state":"staged","commit_sha":"dddddddddddddddddddddddddddddddddddddddd"}`)
	r, _ := d.Detect(context.Background())
	if r.GitDeployedCommit != "dddddddddddddddddddddddddddddddddddddddd" || r.GitDrift {
		t.Errorf("deployed=%q drift=%v, want the staged commit and no drift", r.GitDeployedCommit, r.GitDrift)
	}
}

func TestDrift_NothingPublishedIsNotDrift(t *testing.T) {
	d, _ := stateDrift(t)
	r, _ := d.Detect(context.Background())
	if r.GitDesiredCommit != "" || r.GitDeployedCommit != "" || r.GitDrift {
		t.Errorf("desired=%q deployed=%q drift=%v, want unknown (empty) and no drift", r.GitDesiredCommit, r.GitDeployedCommit, r.GitDrift)
	}
}

func TestHealth_CommitIsTheDeployedOne(t *testing.T) {
	h := NewHealthService()
	h.stateDir = t.TempDir()
	writeState(t, h.stateDir, "last-deploy.json", `{"state":"complete","commit_sha":"0123456789abcdef0123456789abcdef01234567"}`)
	if got := h.getCurrentCommit(context.Background()); got != "0123456789ab" {
		t.Errorf("health commit = %q, want the deployed commit, short (0123456789ab)", got)
	}
}

func TestStatus_NoRecordDoesNotReportTheWorkingCopy(t *testing.T) {
	repo := t.TempDir()
	d := NewDeploymentService(repo, nil)
	d.stateDir = t.TempDir()
	// No last-deploy.json; history holds the last good deploy.
	writeState(t, d.stateDir, "history/20261224-100000-prague.json", `{"state":"complete","commit_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}`)
	rec, err := d.Status(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	if rec.CommitSHA != "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" {
		t.Errorf("status commit = %q, want the last recorded deploy, not a repository HEAD", rec.CommitSHA)
	}
}
