package operations

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/itsivali/nixos-infrastructure/internal/nixutil"
)

// fileLock provides a simple file-based lock for deployment serialization.
type fileLock struct {
	path string
	fd   *os.File
	mu   sync.Mutex
}

// deploymentService implements DeploymentService.
//
// It is not a second deployment engine. Prague has one deployment
// authority, the GitOps reconciler: it builds the GitOps branch head
// unprivileged and activates through the root gitops-activate service,
// under the reconciler's lock. Deploy only requests a reconcile, and
// Rollback runs scripts/rollback.sh, the single rollback authority, which
// returns to an exact system and never steps "one generation back".
type deploymentService struct {
	repoDir        string
	stateDir       string
	profilesDir    string // /nix/var/nix/profiles
	rollbackScript string // scripts/rollback.sh
	lock           *fileLock
	audit          AuditLogger
	run            commandRunner
}

// commandRunner runs a command with extra environment and returns its
// combined output. Replaceable in tests.
type commandRunner func(ctx context.Context, env []string, name string, args ...string) ([]byte, error)

func execRunner(ctx context.Context, env []string, name string, args ...string) ([]byte, error) {
	cmd := exec.CommandContext(ctx, name, args...)
	cmd.Env = append(os.Environ(), env...)
	return cmd.CombinedOutput()
}

// NewDeploymentService creates a deployment service rooted at the given directory.
func NewDeploymentService(repoDir string, audit AuditLogger) *deploymentService {
	stateDir := "/var/lib/deployment"
	return &deploymentService{
		repoDir:        repoDir,
		stateDir:       stateDir,
		profilesDir:    "/nix/var/nix/profiles",
		rollbackScript: filepath.Join(repoDir, "scripts", "rollback.sh"),
		lock: &fileLock{
			path: "/run/deploy.lock",
		},
		audit: audit,
		run:   execRunner,
	}
}

// SetRollbackScript makes Rollback run path instead of the repository's
// scripts/rollback.sh; the API is given the packaged copy so it never runs
// a working copy's (possibly uncommitted) script (issue #125). Empty keeps
// the current script.
func (d *deploymentService) SetRollbackScript(path string) {
	if path != "" {
		d.rollbackScript = path
	}
}

// Deploy runs a GitOps reconcile of the branch head by starting the
// reconciler and waiting for that run to finish (a polkit rule lets the
// operator start exactly this unit; no sudo). It fails when the run fails.
// The reconciler records the details in last-deploy.json. An explicit
// commit is refused: under GitOps a commit is deployed by merging it.
func (d *deploymentService) Deploy(ctx context.Context, opts DeployOpts) (*DeploymentRecord, error) {
	if opts.Commit != "" {
		return nil, fmt.Errorf("cannot deploy commit %s directly: merge it to the GitOps branch; the reconciler deploys the branch head", opts.Commit)
	}

	now := time.Now()
	host, _ := os.Hostname()
	record := &DeploymentRecord{
		ID:          fmt.Sprintf("%s-%s", now.Format("20060102-150405"), host),
		Actor:       opts.Actor,
		Source:      opts.Source,
		Timestamp:   now,
		State:       StateRequested,
		PreviousGen: d.getCurrentGeneration(ctx),
	}

	// No sudo: the API runs with NoNewPrivileges, where sudo cannot work; a
	// polkit rule lets the operator start exactly this unit (issue #121).
	// Blocking start: for a oneshot it returns when the reconcile run ends
	// and fails when the run fails, so the caller gets the real outcome.
	out, err := d.run(ctx, nil, "/run/current-system/sw/bin/systemctl", "start", "gitops-reconciler.service")
	if err != nil {
		record.State = StateFailed
		record.Error = fmt.Sprintf("gitops-reconciler run failed: %v: %s", err, strings.TrimSpace(string(out)))
		d.auditDeployment(ctx, record, "failed")
		return record, fmt.Errorf("%s", record.Error)
	}
	record.State = StateComplete
	record.Generation = d.getCurrentGeneration(ctx)
	d.auditDeployment(ctx, record, "success")
	return record, nil
}

// Rollback runs scripts/rollback.sh. With a generation it rolls back to that
// generation's exact system (ROLLBACK_TARGET); without one, rollback.sh
// picks the newest generation older than the running system. rollback.sh
// owns locking, cooldown, activation (directly as root, else through
// gitops-activate) and the post-rollback health gate.
func (d *deploymentService) Rollback(ctx context.Context, opts RollbackOpts) (*RollbackResult, error) {
	startTime := time.Now()
	result := &RollbackResult{FromGen: d.getCurrentGeneration(ctx)}

	var env []string
	if opts.Generation > 0 {
		link := filepath.Join(d.profilesDir, fmt.Sprintf("system-%d-link", opts.Generation))
		target, err := filepath.EvalSymlinks(link)
		if err != nil {
			return nil, fmt.Errorf("generation %d does not exist", opts.Generation)
		}
		env = append(env, "ROLLBACK_TARGET="+target)
	}

	out, err := d.run(ctx, env, d.rollbackScript)
	if err != nil {
		result.Error = fmt.Sprintf("rollback failed: %v: %s", err, strings.TrimSpace(string(out)))
	} else {
		result.Success = true
		result.HealthPassed = true // rollback.sh exits non-zero when the post-rollback health gate fails
		result.ToGen = opts.Generation
		if result.ToGen == 0 {
			result.ToGen = d.getCurrentGeneration(ctx)
		}
	}

	if d.audit != nil {
		status := "success"
		if !result.Success {
			status = "failed"
		}
		_ = d.audit.Log(ctx, AuditEntry{
			Timestamp:  startTime,
			Actor:      opts.Actor,
			Action:     "rollback",
			Target:     fmt.Sprintf("generation:%d", opts.Generation),
			Result:     status,
			Generation: result.ToGen,
			Error:      result.Error,
		})
	}
	if !result.Success {
		return result, fmt.Errorf("%s", result.Error)
	}
	return result, nil
}

func (d *deploymentService) Status(ctx context.Context) (*DeploymentRecord, error) {
	// Try to read last deployment state
	statePath := filepath.Join(d.stateDir, "last-deploy.json")
	data, err := os.ReadFile(statePath)
	if err != nil {
		// No deployment record — construct from current state
		return &DeploymentRecord{
			Generation: d.getCurrentGeneration(ctx),
			CommitSHA:  d.getCurrentCommit(ctx),
			State:      StateComplete,
			Status:     "no deployment record",
			Timestamp:  time.Now(),
		}, nil
	}

	var record DeploymentRecord
	if err := json.Unmarshal(data, &record); err != nil {
		return nil, fmt.Errorf("parse deployment state: %w", err)
	}
	return &record, nil
}

func (d *deploymentService) History(ctx context.Context, limit int) ([]DeploymentRecord, error) {
	historyDir := filepath.Join(d.stateDir, "history")
	entries, err := os.ReadDir(historyDir)
	if err != nil {
		return nil, nil
	}

	var records []DeploymentRecord
	for i := len(entries) - 1; i >= 0 && len(records) < limit; i-- {
		if entries[i].IsDir() {
			continue
		}
		data, err := os.ReadFile(filepath.Join(historyDir, entries[i].Name()))
		if err != nil {
			continue
		}
		var record DeploymentRecord
		if err := json.Unmarshal(data, &record); err != nil {
			continue
		}
		records = append(records, record)
	}
	return records, nil
}

func (d *deploymentService) AcquireLock(ctx context.Context) (func(), error) {
	d.lock.mu.Lock()
	defer d.lock.mu.Unlock()

	fd, err := os.OpenFile(d.lock.path, os.O_CREATE|os.O_RDWR, 0660)
	if err != nil {
		return nil, fmt.Errorf("open lock file: %w", err)
	}

	if err := syscallFlock(fd); err != nil {
		fd.Close()
		return nil, fmt.Errorf("acquire lock: %w", err)
	}

	d.lock.fd = fd

	release := func() {
		_ = syscallFlockUnlock(fd)
		fd.Close()
	}
	return release, nil
}

func (d *deploymentService) auditDeployment(ctx context.Context, record *DeploymentRecord, result string) {
	if d.audit == nil {
		return
	}
	_ = d.audit.Log(ctx, AuditEntry{
		Timestamp:  record.Timestamp,
		Actor:      record.Actor,
		Action:     "deploy",
		Target:     record.CommitSHA,
		Source:     record.Source,
		Result:     result,
		CommitSHA:  record.CommitSHA,
		Generation: record.Generation,
		Error:      record.Error,
	})
}

func (d *deploymentService) getCurrentGeneration(ctx context.Context) int {
	return nixutil.CurrentGeneration()
}

func (d *deploymentService) getCurrentCommit(ctx context.Context) string {
	out, err := exec.CommandContext(ctx, "git", "-C", d.repoDir, "rev-parse", "HEAD").CombinedOutput()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func cleanHistory(dir string, maxEntries int) {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return
	}
	if len(entries) <= maxEntries {
		return
	}
	for i := 0; i < len(entries)-maxEntries; i++ {
		os.Remove(filepath.Join(dir, entries[i].Name()))
	}
}
