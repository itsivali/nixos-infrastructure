package operations

import (
	"context"
	"errors"
	"strings"
	"testing"
)

// Health must report what is true (issue #114). Through GET /api/v1/health
// on prague (2026-12-23) it said "no internet" and tailscale "disconnected"
// while both worked, and listed units prague does not have as "inactive".

// fakeRun answers commands by their joined command line; unknown commands
// fail like a missing binary.
type fakeRun map[string]struct {
	out string
	err error
}

func (f fakeRun) run(_ context.Context, name string, args ...string) ([]byte, error) {
	key := strings.Join(append([]string{name}, args...), " ")
	if r, ok := f[key]; ok {
		return []byte(r.out), r.err
	}
	return nil, errors.New("exec: " + name + ": not found")
}

func healthWith(f fakeRun) *healthService {
	h := NewHealthService("/nonexistent")
	h.run = f.run
	h.lookupHost = func(context.Context, string) ([]string, error) { return []string{"172.65.251.78"}, nil }
	return h
}

const curlNetwork = "curl -s -o /dev/null -w %{http_code} --max-time 5 https://1.1.1.1"

func TestHealthNetwork_RedirectMeansOnline(t *testing.T) {
	// https://1.1.1.1 answers 301 (to one.one.one.one). Any HTTP answer
	// proves connectivity; the old check required 200 and always failed.
	for _, code := range []string{"200", "301", "302"} {
		c := healthWith(fakeRun{curlNetwork: {out: code}}).checkNetwork(context.Background())
		if !c.Healthy {
			t.Errorf("HTTP %s: network reported unhealthy (%s)", code, c.Status)
		}
	}
}

func TestHealthNetwork_NoAnswerMeansOffline(t *testing.T) {
	c := healthWith(fakeRun{curlNetwork: {out: "000", err: errors.New("exit status 28")}}).checkNetwork(context.Background())
	if c.Healthy || c.Status != "no internet" {
		t.Errorf("no HTTP answer: got healthy=%v status=%q, want unhealthy \"no internet\"", c.Healthy, c.Status)
	}
}

func TestHealthTailscale_FromBackendState(t *testing.T) {
	cases := []struct {
		json    string
		healthy bool
		status  string
	}{
		{`{"BackendState":"Running","Self":{"Online":true}}`, true, "connected"},
		{`{"BackendState":"NeedsLogin"}`, false, "needs login"},
		{`{"BackendState":"Stopped"}`, false, "stopped"},
		{`{"BackendState":"Starting"}`, false, "starting"},
	}
	for _, tc := range cases {
		c := healthWith(fakeRun{"tailscale status --json": {out: tc.json}}).checkTailscale(context.Background())
		if c.Healthy != tc.healthy || c.Status != tc.status {
			t.Errorf("%s: got healthy=%v status=%q, want %v %q", tc.json, c.Healthy, c.Status, tc.healthy, tc.status)
		}
	}
}

func TestHealthTailscale_NotRunning(t *testing.T) {
	c := healthWith(fakeRun{}).checkTailscale(context.Background())
	if c.Healthy || c.Status != "not running" {
		t.Errorf("no tailscale: got healthy=%v status=%q, want unhealthy \"not running\"", c.Healthy, c.Status)
	}
}

func TestHealthDNS_UsesResolverNotHostBinary(t *testing.T) {
	h := healthWith(fakeRun{}) // no `host` binary
	if c := h.checkDNS(context.Background()); !c.Healthy {
		t.Errorf("DNS resolves but was reported %q (it must not depend on the host binary)", c.Status)
	}
	h.lookupHost = func(context.Context, string) ([]string, error) { return nil, errors.New("no such host") }
	if c := h.checkDNS(context.Background()); c.Healthy || c.Status != "failed" {
		t.Errorf("DNS failure: got healthy=%v status=%q", c.Healthy, c.Status)
	}
}

func TestHealthCheck_OmitsUnitsThisHostDoesNotHave(t *testing.T) {
	f := fakeRun{
		"systemctl is-system-running": {out: "running"},
		curlNetwork:                   {out: "301"},
		"tailscale status --json":     {out: `{"BackendState":"Running"}`},
		"df -h /":                     {out: "Filesystem Size Used Avail Use% Mounted\n/dev/x 100G 40G 60G 40% /"},
		"systemctl show -p LoadState --value sshd.service":              {out: "loaded"},
		"systemctl show -p LoadState --value NetworkManager.service":    {out: "loaded"},
		"systemctl show -p LoadState --value tailscaled.service":        {out: "loaded"},
		"systemctl show -p LoadState --value nginx.service":             {out: "loaded"},
		"systemctl show -p LoadState --value prometheus.service":        {out: "loaded"},
		"systemctl show -p LoadState --value operations-web-ui.service": {out: "not-found"},
		"systemctl show -p LoadState --value grafana-server.service":    {out: "not-found"},
		"systemctl is-active sshd.service":                              {out: "active"},
		"systemctl is-active NetworkManager.service":                    {out: "active"},
		"systemctl is-active tailscaled.service":                        {out: "active"},
		"systemctl is-active nginx.service":                             {out: "active"},
		"systemctl is-active prometheus.service":                        {out: "active"},
	}
	health, err := healthWith(f).Check(context.Background())
	if err != nil {
		t.Fatal(err)
	}
	for _, absent := range []string{"operations-web-ui", "grafana-server"} {
		if _, ok := health.Components[absent]; ok {
			t.Errorf("%s is not configured on this host but was reported", absent)
		}
	}
	if !health.Healthy || health.Status != "healthy" {
		var bad []string
		for n, c := range health.Components {
			if !c.Healthy {
				bad = append(bad, n+"="+c.Status)
			}
		}
		t.Errorf("everything works but health is %q: %v", health.Status, bad)
	}
}

func TestHealthCheck_ConfiguredButInactiveUnitIsUnhealthy(t *testing.T) {
	h := healthWith(fakeRun{
		"systemctl show -p LoadState --value nginx.service": {out: "loaded"},
		"systemctl is-active nginx.service":                 {out: "failed", err: errors.New("exit status 3")},
	})
	c, present := h.serviceComponent(context.Background(), "nginx.service")
	if !present || c.Healthy || c.Status != "failed" {
		t.Errorf("configured failed unit: present=%v healthy=%v status=%q", present, c.Healthy, c.Status)
	}
}
