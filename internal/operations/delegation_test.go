package operations

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The Go deployment engine used to build the working tree and activate it
// with `sudo nixos-rebuild switch`. It never took its own lock, recorded HEAD
// whatever it had built, and rolled back with `--rollback`. Prague has one
// deployment authority: the GitOps reconciler, which builds the branch head
// unprivileged and activates through the root gitops-activate service.
// Deploy only requests it, and Rollback goes through scripts/rollback.sh.

type recordedCall struct {
	name string
	args []string
	env  []string
}

func recordingService(t *testing.T) (*deploymentService, *[]recordedCall) {
	t.Helper()
	dir := t.TempDir()
	d := NewDeploymentService(dir, nil)
	d.stateDir = filepath.Join(dir, "state")
	d.profilesDir = filepath.Join(dir, "profiles")
	d.rollbackScript = filepath.Join(dir, "scripts", "rollback.sh")
	if err := os.MkdirAll(d.profilesDir, 0o755); err != nil {
		t.Fatal(err)
	}
	var calls []recordedCall
	d.run = func(ctx context.Context, env []string, name string, args ...string) ([]byte, error) {
		calls = append(calls, recordedCall{name: name, args: args, env: env})
		return nil, nil
	}
	return d, &calls
}

func assertNoDirectActivation(t *testing.T, calls []recordedCall) {
	t.Helper()
	for _, c := range calls {
		line := c.name + " " + strings.Join(c.args, " ")
		if strings.Contains(line, "nixos-rebuild") || strings.Contains(line, "nix-env") || strings.Contains(line, "switch-to-configuration") {
			t.Errorf("deployment engine activated directly: %s", line)
		}
	}
}

func TestDeployRequestsTheGitOpsReconciler(t *testing.T) {
	d, calls := recordingService(t)
	record, err := d.Deploy(context.Background(), DeployOpts{Actor: "ivali-cli", Source: "cli"})
	if err != nil {
		t.Fatalf("Deploy: %v", err)
	}
	assertNoDirectActivation(t, *calls)
	if len(*calls) != 1 {
		t.Fatalf("expected exactly one command, got %v", *calls)
	}
	c := (*calls)[0]
	got := c.name + " " + strings.Join(c.args, " ")
	// No sudo: the API runs with NoNewPrivileges, so sudo can never work there
	// (issue #121); polkit lets the operator start exactly this unit. Blocking
	// (no --no-block): starting a oneshot waits for the reconcile run and
	// fails when it fails, so the job reports the run's real outcome.
	want := "/run/current-system/sw/bin/systemctl start gitops-reconciler.service"
	if got != want {
		t.Errorf("Deploy ran %q, want %q", got, want)
	}
	if record.State != StateComplete {
		t.Errorf("record state %q, want %q after a successful run", record.State, StateComplete)
	}
}

func TestDeployReportsAFailedReconcileRun(t *testing.T) {
	d, _ := recordingService(t)
	d.run = func(context.Context, []string, string, ...string) ([]byte, error) {
		return []byte("Job for gitops-reconciler.service failed"), errors.New("exit status 1")
	}
	record, err := d.Deploy(context.Background(), DeployOpts{Actor: "api", Source: "web-ui"})
	if err == nil {
		t.Fatal("Deploy returned no error for a failed reconcile run")
	}
	if record == nil || record.State != StateFailed || !strings.Contains(record.Error, "failed") {
		t.Errorf("record = %+v, want state failed with the error", record)
	}
}

func TestDeployRefusesAnExplicitCommit(t *testing.T) {
	d, calls := recordingService(t)
	if _, err := d.Deploy(context.Background(), DeployOpts{Commit: "306b71679e97dbe0d87a9ec6f92e7d9401bc5e75"}); err == nil {
		t.Fatal("Deploy accepted an explicit commit; GitOps deploys the branch head (merge the commit instead)")
	}
	if len(*calls) != 0 {
		t.Errorf("refused deploy still ran commands: %v", *calls)
	}
}

func TestRollbackToAGenerationTargetsItsExactSystem(t *testing.T) {
	d, calls := recordingService(t)
	sys := filepath.Join(t.TempDir(), "nixos-system-prague-7")
	if err := os.MkdirAll(sys, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(sys, filepath.Join(d.profilesDir, "system-7-link")); err != nil {
		t.Fatal(err)
	}

	res, err := d.Rollback(context.Background(), RollbackOpts{Generation: 7, Actor: "ivali-cli"})
	if err != nil {
		t.Fatalf("Rollback: %v", err)
	}
	assertNoDirectActivation(t, *calls)
	if len(*calls) != 1 || (*calls)[0].name != d.rollbackScript {
		t.Fatalf("Rollback must run %s once, ran %v", d.rollbackScript, *calls)
	}
	if !containsEnv((*calls)[0].env, "ROLLBACK_TARGET="+sys) {
		t.Errorf("ROLLBACK_TARGET not set to generation 7's system: %v", (*calls)[0].env)
	}
	if !res.Success || res.ToGen != 7 {
		t.Errorf("result %+v, want success to generation 7", res)
	}
}

func TestRollbackWithoutGenerationLetsRollbackShChoose(t *testing.T) {
	d, calls := recordingService(t)
	if _, err := d.Rollback(context.Background(), RollbackOpts{Actor: "ivali-cli"}); err != nil {
		t.Fatalf("Rollback: %v", err)
	}
	assertNoDirectActivation(t, *calls)
	if len(*calls) != 1 || (*calls)[0].name != d.rollbackScript {
		t.Fatalf("Rollback must run %s once, ran %v", d.rollbackScript, *calls)
	}
	for _, e := range (*calls)[0].env {
		if strings.HasPrefix(e, "ROLLBACK_TARGET=") {
			t.Errorf("no generation requested, but ROLLBACK_TARGET was set: %s", e)
		}
	}
}

func TestRollbackToAMissingGenerationFails(t *testing.T) {
	d, calls := recordingService(t)
	if _, err := d.Rollback(context.Background(), RollbackOpts{Generation: 42}); err == nil {
		t.Fatal("rollback to a generation that does not exist succeeded")
	}
	if len(*calls) != 0 {
		t.Errorf("missing generation still ran commands: %v", *calls)
	}
}

func containsEnv(env []string, kv string) bool {
	for _, e := range env {
		if e == kv {
			return true
		}
	}
	return false
}

// The API runs the packaged rollback.sh (issue #125): a store path from the
// deployment, never the repository working copy it reads state from, which
// may hold uncommitted edits.
func TestRollbackRunsTheConfiguredScript(t *testing.T) {
	d, calls := recordingService(t)
	d.SetRollbackScript("/nix/store/0000-scripts/rollback.sh")
	if _, err := d.Rollback(context.Background(), RollbackOpts{Actor: "ivali"}); err != nil {
		t.Fatalf("Rollback: %v", err)
	}
	if len(*calls) != 1 || (*calls)[0].name != "/nix/store/0000-scripts/rollback.sh" {
		t.Fatalf("Rollback ran %v, want the configured script once", *calls)
	}
	d.SetRollbackScript("") // empty keeps the current script
	if d.rollbackScript != "/nix/store/0000-scripts/rollback.sh" {
		t.Errorf("an empty path replaced the script: %q", d.rollbackScript)
	}
}
