package updates

import (
	"encoding/json"
	"testing"
)

const (
	gen4 = "/nix/store/1hfag2skark4yxsnffqhrm8s4flgn3ch-nixos-system-prague-26.11"
	gen6 = "/nix/store/wplhcj24423j6198j455alrfm4v6qcpa-nixos-system-prague-26.11"
	shaA = "306b71679e97dbe0d87a9ec6f92e7d9401bc5e75"
	shaB = "1cb15083c2a4f1e0d6b7a8c9e0f1a2b3c4d5e6f7"
)

func links() map[int]string { return map[int]string{4: gen4, 5: "/nix/store/x-5", 6: gen6} }

func TestBuildRebootPendingWhenBootDiffersFromRunning(t *testing.T) {
	s := Build(Inputs{Running: gen4, Boot: gen6, Generations: links()})
	if s.Running.Generation != 4 || s.Boot.Generation != 6 {
		t.Fatalf("generations: running %d boot %d, want 4 and 6", s.Running.Generation, s.Boot.Generation)
	}
	if !s.RebootPending {
		t.Error("boot default differs from the running system: reboot must be pending")
	}
}

func TestBuildNoRebootWhenBootIsRunning(t *testing.T) {
	s := Build(Inputs{Running: gen6, Boot: gen6, Generations: links()})
	if s.RebootPending {
		t.Error("boot default is the running system: no reboot pending")
	}
}

func TestBuildUnknownGenerationIsZero(t *testing.T) {
	s := Build(Inputs{Running: "/nix/store/unknown-system", Boot: gen6, Generations: links()})
	if s.Running.Generation != 0 {
		t.Errorf("unknown running path: generation %d, want 0", s.Running.Generation)
	}
}

func deployJSON(t *testing.T, state, sha string) []byte {
	t.Helper()
	b, err := json.Marshal(map[string]any{"state": state, "commit_sha": sha, "timestamp": "2026-12-22T20:00:00+03:00", "error": ""})
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func TestBuildUpdateAvailable(t *testing.T) {
	cases := []struct {
		name   string
		state  string
		deploy string
		remote string
		want   bool
	}{
		{"remote ahead of the deployed commit", "complete", shaA, shaB, true},
		{"deployed commit is the remote head", "complete", shaB, shaB, false},
		{"staged (reboot pending) counts as deployed", "staged", shaB, shaB, false},
		{"a failed deploy of the remote head is still pending", "failed", shaB, shaB, true},
		{"remote unknown: never claim an update", "complete", shaA, "", false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			s := Build(Inputs{Running: gen6, Boot: gen6, Generations: links(), DeployState: deployJSON(t, c.state, c.deploy), RemoteCommit: c.remote})
			if s.UpdateAvailable != c.want {
				t.Errorf("updateAvailable = %v, want %v", s.UpdateAvailable, c.want)
			}
		})
	}
}

func TestBuildMissingDeployState(t *testing.T) {
	s := Build(Inputs{Running: gen6, Boot: gen6, Generations: links(), RemoteCommit: shaB})
	if s.Deploy.State != "unknown" {
		t.Errorf("deploy state = %q, want unknown", s.Deploy.State)
	}
	if !s.UpdateAvailable {
		t.Error("nothing recorded as deployed while the remote has a commit: update available")
	}
}

func TestBuildCorruptDeployStateIsReported(t *testing.T) {
	s := Build(Inputs{Running: gen6, Boot: gen6, Generations: links(), DeployState: []byte("{not json")})
	if s.Deploy.State != "unknown" || s.Deploy.Error == "" {
		t.Errorf("corrupt state file: got state %q error %q, want unknown with an error", s.Deploy.State, s.Deploy.Error)
	}
}

func TestStatusJSONSchema(t *testing.T) {
	s := Build(Inputs{Running: gen4, Boot: gen6, Generations: links(), DeployState: deployJSON(t, "staged", shaB), RemoteCommit: shaB, ReconcilerState: "inactive"})
	b, err := json.Marshal(s)
	if err != nil {
		t.Fatal(err)
	}
	var m map[string]any
	if err := json.Unmarshal(b, &m); err != nil {
		t.Fatal(err)
	}
	for _, k := range []string{"schema", "running", "boot", "rebootPending", "deploy", "remoteCommit", "updateAvailable", "reconciler"} {
		if _, ok := m[k]; !ok {
			t.Errorf("JSON is missing %q: %s", k, b)
		}
	}
	if m["schema"] != float64(1) {
		t.Errorf("schema = %v, want 1", m["schema"])
	}
}
