package commands

import (
	"testing"

	"github.com/spf13/cobra"

	"github.com/itsivali/nixos-infrastructure/internal/app"
)

// ivali flow is called non-interactively by AI agents and CI. It must never
// spawn another AI agent (opencode, then kilo, then agy) on their behalf
// unless --implement was given explicitly: on 2026-12-22 `ivali flow start`
// from a non-TTY started opencode, which tried to edit the working tree and
// asked the operator for a device code.
func TestImplementWanted(t *testing.T) {
	cases := []struct {
		name                         string
		changed, value, ai, fallback bool
		want                         bool
	}{
		{"start, interactive, flag absent", false, false, false, false, false},
		{"start, non-TTY, flag absent", false, false, true, false, false},
		{"start, non-TTY, --implement", true, true, true, false, true},
		{"start, interactive, --implement", true, true, false, false, true},
		{"run, interactive, flag absent keeps its default", false, true, false, true, true},
		{"run, non-TTY, flag absent", false, true, true, true, false},
		{"run, non-TTY, --implement=false", true, false, true, true, false},
		{"run, non-TTY, --implement", true, true, true, true, true},
		{"run, interactive, --implement=false", true, false, false, true, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			if got := implementWanted(c.changed, c.value, c.ai); got != c.want {
				t.Errorf("implementWanted(changed=%v, value=%v, ai=%v) = %v, want %v", c.changed, c.value, c.ai, got, c.want)
			}
		})
	}
}

// The start and run commands must route their flag through implementWanted:
// with no --implement on the command line and no TTY, neither asks for AI.
func TestFlowCommandsDoNotImplementByDefaultWithoutTTY(t *testing.T) {
	for _, name := range []string{"start", "run"} {
		cmd := flowSubcommand(t, name)
		if err := cmd.ParseFlags([]string{}); err != nil {
			t.Fatal(err)
		}
		value, _ := cmd.Flags().GetBool("implement")
		if implementWanted(cmd.Flags().Changed("implement"), value, true) {
			t.Errorf("flow %s: AI implementation requested without --implement in non-TTY mode", name)
		}
	}
}

func flowSubcommand(t *testing.T, name string) *cobra.Command {
	t.Helper()
	for _, c := range CmdFlow(&app.App{}).Commands() {
		if c.Name() == name {
			return c
		}
	}
	t.Fatalf("flow %s not found", name)
	return nil
}

// GNOME Remote Desktop was retired with GNOME (2026-12-22): `ivali remote`
// drove an ivali-remote-desktop helper that no longer exists, so the
// command is gone rather than left to fail at runtime.
func TestRootHasNoRemoteDesktopCommand(t *testing.T) {
	for _, c := range Root(&app.App{}).Commands() {
		if c.Name() == "remote" {
			t.Fatal("ivali remote (GNOME Remote Desktop) is still registered")
		}
	}
}
