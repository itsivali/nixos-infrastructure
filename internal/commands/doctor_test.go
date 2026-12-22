package commands

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/itsivali/nixos-infrastructure/internal/terminal"
)

// fakeLinterDir creates a temp dir with fake `name` executables that exit
// with the given code, and prepends it to PATH for the duration of the test.
func fakeLinterDir(t *testing.T, names map[string]int) string {
	t.Helper()
	bin := t.TempDir()
	for name, code := range names {
		script := "#!/bin/sh\nexit " + itoa(code) + "\n"
		if err := os.WriteFile(filepath.Join(bin, name), []byte(script), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	old := os.Getenv("PATH")
	t.Setenv("PATH", bin+string(os.PathListSeparator)+old)
	return bin
}

func itoa(n int) string {
	return string(rune('0' + n))
}

func TestRunLintToolAbsentIsPass(t *testing.T) {
	if got := runLintTool("definitely-not-a-real-linter-xyz", t.TempDir()); got != terminal.StatusPass {
		t.Errorf("expected PASS for missing optional linter, got %v", got)
	}
}

func TestRunLintToolCleanIsPass(t *testing.T) {
	fakeLinterDir(t, map[string]int{"deadnix": 0, "statix": 0})
	if got := runLintTool("deadnix", t.TempDir()); got != terminal.StatusPass {
		t.Errorf("expected PASS for clean deadnix, got %v", got)
	}
	if got := runLintTool("statix", t.TempDir()); got != terminal.StatusPass {
		t.Errorf("expected PASS for clean statix, got %v", got)
	}
}

func TestRunLintToolFindingsIsWarn(t *testing.T) {
	fakeLinterDir(t, map[string]int{"deadnix": 1, "statix": 1})
	if got := runLintTool("deadnix", t.TempDir()); got != terminal.StatusWarn {
		t.Errorf("expected WARN for dirty deadnix, got %v", got)
	}
	if got := runLintTool("statix", t.TempDir()); got != terminal.StatusWarn {
		t.Errorf("expected WARN for dirty statix, got %v", got)
	}
}

// prague is the only host: doctor checks its spec, hardware and profile
// (formerly it checked the hosts/hosts.nix multi-host registry, which no
// longer exists).
func TestPragueHostChecks(t *testing.T) {
	write := func(root, rel string) {
		t.Helper()
		p := filepath.Join(root, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, []byte("{ ... }: { }\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	statuses := func(items []terminal.CheckItem) map[string]terminal.CheckStatus {
		out := map[string]terminal.CheckStatus{}
		for _, it := range items {
			out[it.Label] = it.Status
		}
		return out
	}

	complete := t.TempDir()
	for _, rel := range []string{"hosts/prague.nix", "hosts/prague/hardware-configuration.nix", "hosts/prague/profile.nix"} {
		write(complete, rel)
	}
	got := statuses(pragueHostChecks(complete))
	if len(got) != 3 {
		t.Fatalf("expected 3 checks, got %v", got)
	}
	for label, st := range got {
		if st != terminal.StatusPass {
			t.Errorf("%s: expected PASS, got %v", label, st)
		}
	}

	noHardware := t.TempDir()
	write(noHardware, "hosts/prague.nix")
	write(noHardware, "hosts/prague/profile.nix")
	if st := statuses(pragueHostChecks(noHardware))["hosts/prague/hardware-configuration.nix missing"]; st != terminal.StatusFail {
		t.Errorf("missing hardware config: expected FAIL, got %v", st)
	}
}
