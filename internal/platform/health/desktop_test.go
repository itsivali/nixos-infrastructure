package health

import (
	"strings"
	"testing"

	"github.com/itsivali/nixos-infrastructure/internal/state"
)

// fakeHost replaces the process and systemd lookups for one test.
func fakeHost(t *testing.T, procs []string, systemUnits, userUnits []string) {
	t.Helper()
	oldProc, oldUnit := processRunning, unitActive
	t.Cleanup(func() { processRunning, unitActive = oldProc, oldUnit })

	has := func(list []string, v string) bool {
		for _, x := range list {
			if x == v {
				return true
			}
		}
		return false
	}
	processRunning = func(name string) bool { return has(procs, name) }
	unitActive = func(user bool, unit string) bool {
		if user {
			return has(userUnits, unit)
		}
		return has(systemUnits, unit)
	}
}

var hyprlandSession = struct{ procs, system, user []string }{
	procs:  []string{"Hyprland"},
	system: []string{"greetd"},
	user:   []string{"graphical-session.target", "caelestia-shell", "hyprpolkitagent"},
}

func TestDesktopChecksHealthyHyprlandSession(t *testing.T) {
	fakeHost(t, hyprlandSession.procs, hyprlandSession.system, hyprlandSession.user)
	for _, c := range []CheckResult{CheckCompositor(), CheckDisplayManager(), CheckShell(), CheckPolkitAgent(), CheckLocker()} {
		if c.State != state.StateHealthy {
			t.Errorf("%s: %s (%s), want healthy", c.Name, c.State, c.Message)
		}
	}
}

func TestDesktopChecksFlagMissingPieces(t *testing.T) {
	// Hyprland runs but the shell, polkit agent and greetd are down.
	fakeHost(t, []string{"Hyprland"}, nil, []string{"graphical-session.target"})
	for _, c := range []CheckResult{CheckDisplayManager(), CheckShell(), CheckPolkitAgent(), CheckLocker()} {
		if c.State == state.StateHealthy {
			t.Errorf("%s reported healthy although its service is down: %s", c.Name, c.Message)
		}
	}
}

func TestCompositorNeedsUWSMSession(t *testing.T) {
	// Hyprland started outside UWSM: no graphical-session.target, so the
	// shell and polkit agent never start.
	fakeHost(t, []string{"Hyprland"}, []string{"greetd"}, nil)
	if c := CheckCompositor(); c.State == state.StateHealthy || !strings.Contains(c.Message, "graphical-session.target") {
		t.Errorf("compositor without graphical-session.target: %s (%s)", c.State, c.Message)
	}
}

func TestLockerIsNotAssumedFromWayland(t *testing.T) {
	// The old check reported "GNOME Shell built-in lock" for any Wayland
	// session. Without the Caelestia shell there is no lock screen.
	t.Setenv("XDG_SESSION_TYPE", "wayland")
	fakeHost(t, []string{"Hyprland"}, []string{"greetd"}, []string{"graphical-session.target"})
	if c := CheckLocker(); c.State == state.StateHealthy {
		t.Errorf("locker healthy without caelestia-shell: %s", c.Message)
	}
}

func TestRunAllDesktopChecksHasNoGNOME(t *testing.T) {
	fakeHost(t, hyprlandSession.procs, hyprlandSession.system, hyprlandSession.user)
	names := map[string]bool{}
	for _, c := range RunAllDesktopChecks() {
		names[c.Name] = true
		if strings.Contains(strings.ToLower(c.Name+c.Message), "gnome") || strings.Contains(strings.ToLower(c.Name), "gdm") {
			t.Errorf("GNOME-era check still present: %s (%s)", c.Name, c.Message)
		}
	}
	for _, want := range []string{"compositor", "display-manager", "caelestia-shell", "polkit-agent", "locker"} {
		if !names[want] {
			t.Errorf("RunAllDesktopChecks lacks %q", want)
		}
	}
}
