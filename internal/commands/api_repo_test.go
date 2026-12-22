package commands

import (
	"os"
	"path/filepath"
	"testing"
)

// The web UI service sets REPO_DIR (services/web-ui); `ivali api` used to
// ignore it and fall back to a hard-coded path. The repository it serves
// must be the configured one and must contain the flake.
func TestAPIRepoDir(t *testing.T) {
	withFlake := func(t *testing.T) string {
		t.Helper()
		d := t.TempDir()
		if err := os.WriteFile(filepath.Join(d, "flake.nix"), []byte("{}"), 0o644); err != nil {
			t.Fatal(err)
		}
		return d
	}

	configured := withFlake(t)
	root := withFlake(t)

	if got, err := apiRepoDir(root, configured); err != nil || got != configured {
		t.Errorf("REPO_DIR set: got %q, %v; want %q", got, err, configured)
	}
	if got, err := apiRepoDir(root, ""); err != nil || got != root {
		t.Errorf("REPO_DIR unset: got %q, %v; want the repo root %q", got, err, root)
	}
	if _, err := apiRepoDir(root, t.TempDir()); err == nil {
		t.Error("REPO_DIR without a flake.nix was accepted")
	}
	if _, err := apiRepoDir(root, "relative/repo"); err == nil {
		t.Error("a relative REPO_DIR was accepted")
	}
	if got, err := apiRepoDir(root, configured+"/sub/.."); err != nil || got != configured {
		t.Errorf("REPO_DIR is not cleaned: got %q, %v; want %q", got, err, configured)
	}
	if _, err := apiRepoDir("", ""); err == nil {
		t.Error("no repository at all was accepted")
	}
}
