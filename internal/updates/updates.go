// Package updates reports prague's NixOS update state for the Caelestia
// shell's Updates page (and `ivali updates`), and requests a GitOps deploy.
//
// It is read-only except for Apply, which only starts the GitOps
// reconciler. The reconciler builds unprivileged and the root
// gitops-activate service performs the activation, so neither this package
// nor the shell ever runs nixos-rebuild or holds root.
package updates

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// SchemaVersion is bumped on any incompatible change to Status.
const SchemaVersion = 1

// System is one NixOS system closure.
type System struct {
	Generation int    `json:"generation"` // 0 when no profile link points at it
	Path       string `json:"path"`
}

// Deploy is the last GitOps deployment record (/var/lib/deployment/last-deploy.json).
type Deploy struct {
	State     string `json:"state"` // complete | staged | failed | unknown
	Commit    string `json:"commit"`
	Timestamp string `json:"timestamp"`
	Error     string `json:"error"`
}

// Status is the JSON contract consumed by the Caelestia Updates page.
type Status struct {
	Schema          int    `json:"schema"`
	Running         System `json:"running"`
	Boot            System `json:"boot"`
	RebootPending   bool   `json:"rebootPending"`
	Deploy          Deploy `json:"deploy"`
	RemoteCommit    string `json:"remoteCommit"` // "" when not checked or unreachable
	UpdateAvailable bool   `json:"updateAvailable"`
	Reconciler      string `json:"reconciler"` // systemd ActiveState of gitops-reconciler.service
}

// Inputs are the raw observations Build turns into a Status.
type Inputs struct {
	Running         string         // resolved /run/current-system
	Boot            string         // resolved /nix/var/nix/profiles/system
	Generations     map[int]string // generation number -> resolved system path
	DeployState     []byte         // contents of last-deploy.json (nil if absent)
	RemoteCommit    string
	ReconcilerState string
}

// Build derives the update status. An update is available when the
// remote branch head is known and differs from the last commit that was
// deployed (complete) or staged for the next boot.
func Build(in Inputs) Status {
	s := Status{
		Schema:       SchemaVersion,
		Running:      System{Generation: generationOf(in.Generations, in.Running), Path: in.Running},
		Boot:         System{Generation: generationOf(in.Generations, in.Boot), Path: in.Boot},
		Deploy:       Deploy{State: "unknown"},
		RemoteCommit: in.RemoteCommit,
		Reconciler:   in.ReconcilerState,
	}
	s.RebootPending = in.Boot != "" && in.Running != "" && in.Boot != in.Running

	if len(in.DeployState) > 0 {
		var raw struct {
			State     string `json:"state"`
			CommitSHA string `json:"commit_sha"`
			Timestamp string `json:"timestamp"`
			Error     string `json:"error"`
		}
		if err := json.Unmarshal(in.DeployState, &raw); err != nil {
			s.Deploy.Error = fmt.Sprintf("unreadable deploy state: %v", err)
		} else {
			s.Deploy = Deploy{State: raw.State, Commit: raw.CommitSHA, Timestamp: raw.Timestamp, Error: raw.Error}
		}
	}

	deployed := s.Deploy.State == "complete" || s.Deploy.State == "staged"
	s.UpdateAvailable = in.RemoteCommit != "" && (!deployed || s.Deploy.Commit != in.RemoteCommit)
	return s
}

func generationOf(links map[int]string, path string) int {
	for n, p := range links {
		if p == path {
			return n
		}
	}
	return 0
}

// Paths locates the observations on a NixOS host.
type Paths struct {
	CurrentSystem string // /run/current-system
	SystemProfile string // /nix/var/nix/profiles/system
	DeployState   string // /var/lib/deployment/last-deploy.json
	Remote        string // git remote URL of the GitOps branch
	Branch        string
}

// DefaultPaths are prague's locations.
func DefaultPaths() Paths {
	return Paths{
		CurrentSystem: "/run/current-system",
		SystemProfile: "/nix/var/nix/profiles/system",
		DeployState:   "/var/lib/deployment/last-deploy.json",
		Remote:        "git@gitlab.com:willisivali/nixos-infrastructure.git",
		Branch:        "main",
	}
}

var generationLink = regexp.MustCompile(`^system-(\d+)-link$`)

// Collect reads the host state. With checkRemote it also asks the GitOps
// remote for its branch head (git ls-remote; nothing is fetched or
// changed). Errors reading individual sources degrade to empty values.
func Collect(ctx context.Context, p Paths, checkRemote bool) Status {
	in := Inputs{
		Running:     resolve(p.CurrentSystem),
		Boot:        resolve(p.SystemProfile),
		Generations: map[int]string{},
	}
	if entries, err := os.ReadDir(filepath.Dir(p.SystemProfile)); err == nil {
		for _, e := range entries {
			if m := generationLink.FindStringSubmatch(e.Name()); m != nil {
				n, _ := strconv.Atoi(m[1])
				in.Generations[n] = resolve(filepath.Join(filepath.Dir(p.SystemProfile), e.Name()))
			}
		}
	}
	if b, err := os.ReadFile(p.DeployState); err == nil {
		in.DeployState = b
	}
	if checkRemote {
		in.RemoteCommit = remoteHead(ctx, p.Remote, p.Branch)
	}
	in.ReconcilerState = unitState(ctx, "gitops-reconciler.service")
	return Build(in)
}

func resolve(path string) string {
	r, err := filepath.EvalSymlinks(path)
	if err != nil {
		return ""
	}
	return r
}

var fullSHA = regexp.MustCompile(`^[0-9a-f]{40}$`)

func remoteHead(ctx context.Context, remote, branch string) string {
	ctx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "git", "ls-remote", remote, "refs/heads/"+branch).Output()
	if err != nil {
		return ""
	}
	fields := strings.Fields(string(out))
	if len(fields) == 0 || !fullSHA.MatchString(fields[0]) {
		return ""
	}
	return fields[0]
}

func unitState(ctx context.Context, unit string) string {
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	out, _ := exec.CommandContext(ctx, "systemctl", "show", "-p", "ActiveState", "--value", unit).Output()
	if s := strings.TrimSpace(string(out)); s != "" {
		return s
	}
	return "unknown"
}

// Apply requests a deploy by starting the GitOps reconciler (non-blocking).
// The operator's sudo policy allows exactly this without a password
// (`systemctl start gitops-reconciler*`, so the unit name comes right after
// "start" and --no-block last); -n makes it fail instead of
// prompting when that rule is absent.
func Apply(ctx context.Context) error {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "sudo", "-n", "/run/current-system/sw/bin/systemctl", "start", "gitops-reconciler.service", "--no-block")
	if out, err := cmd.CombinedOutput(); err != nil {
		return fmt.Errorf("start gitops-reconciler: %w: %s", err, strings.TrimSpace(string(out)))
	}
	return nil
}
