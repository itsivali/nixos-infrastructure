package operations

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os/exec"
	"strconv"
	"strings"
	"time"

	"github.com/itsivali/nixos-infrastructure/internal/nixutil"
)

// healthService implements HealthService.
type healthService struct {
	stateDir string // /var/lib/deployment: the deployment domain's records

	// run executes a command and returns its combined output; lookupHost
	// resolves a name. Both are replaced in tests.
	run        func(ctx context.Context, name string, args ...string) ([]byte, error)
	lookupHost func(ctx context.Context, host string) ([]string, error)
}

// NewHealthService creates a health service.
func NewHealthService() *healthService {
	return &healthService{
		stateDir: "/var/lib/deployment",
		run: func(ctx context.Context, name string, args ...string) ([]byte, error) {
			// #nosec G204 -- callers pass fixed command names and arguments.
			return exec.CommandContext(ctx, name, args...).CombinedOutput()
		},
		lookupHost: net.DefaultResolver.LookupHost,
	}
}

func (h *healthService) Check(ctx context.Context) (*OverallHealth, error) {
	health := &OverallHealth{
		Timestamp:  time.Now(),
		Healthy:    true,
		Status:     "healthy",
		Components: make(map[string]ComponentHealth),
	}

	// Check systemd
	health.Components["systemd"] = h.checkSystemd(ctx)

	// Check network
	health.Components["network"] = h.checkNetwork(ctx)

	// Check Tailscale
	health.Components["tailscale"] = h.checkTailscale(ctx)

	// Check DNS
	health.Components["dns"] = h.checkDNS(ctx)

	// Check disk
	health.Components["disk"] = h.checkDisk(ctx, "/")

	// Check critical services
	services := []string{
		"sshd.service",
		"NetworkManager.service",
		"tailscaled.service",
		"nginx.service",
		"operations-web-ui.service",
		"prometheus.service",
		"grafana-server.service",
	}
	for _, svc := range services {
		if comp, present := h.serviceComponent(ctx, svc); present {
			health.Components[strings.TrimSuffix(svc, ".service")] = comp
		}
	}

	// Check NixOS generation
	health.NixOSGen = h.getCurrentGeneration(ctx)

	// Check git commit
	health.GitCommit = h.getCurrentCommit(ctx)

	// Determine overall status
	for _, comp := range health.Components {
		if !comp.Healthy {
			health.Healthy = false
			health.Status = "degraded"
			break
		}
	}

	return health, nil
}

func (h *healthService) CheckComponent(ctx context.Context, name string) (*ComponentHealth, error) {
	switch name {
	case "systemd":
		comp := h.checkSystemd(ctx)
		return &comp, nil
	case "network":
		comp := h.checkNetwork(ctx)
		return &comp, nil
	case "tailscale":
		comp := h.checkTailscale(ctx)
		return &comp, nil
	case "dns":
		comp := h.checkDNS(ctx)
		return &comp, nil
	case "disk":
		comp := h.checkDisk(ctx, "/")
		return &comp, nil
	default:
		// Try as systemd service
		comp := h.checkSystemdService(ctx, name)
		return &comp, nil
	}
}

func (h *healthService) checkSystemd(ctx context.Context) ComponentHealth {
	comp := ComponentHealth{Name: "systemd", Healthy: true, Status: "running"}
	out, err := h.run(ctx, "systemctl", "is-system-running")
	status := strings.TrimSpace(string(out))
	if err != nil || status != "running" {
		comp.Healthy = false
		comp.Status = status
		comp.Message = fmt.Sprintf("systemd state: %s", status)
	}
	return comp
}

func (h *healthService) checkNetwork(ctx context.Context) ComponentHealth {
	comp := ComponentHealth{Name: "network", Healthy: true, Status: "ok"}
	out, err := h.run(ctx, "curl", "-s", "-o", "/dev/null", "-w", "%{http_code}",
		"--max-time", "5", "https://1.1.1.1")
	// Any HTTP answer proves connectivity: https://1.1.1.1 answers 301
	// (to one.one.one.one), and requiring 200 reported "no internet" while
	// the network worked (issue #114). "000" means no answer.
	code := strings.TrimSpace(string(out))
	answered := strings.HasPrefix(code, "2") || strings.HasPrefix(code, "3")
	if err != nil || !answered {
		comp.Healthy = false
		comp.Status = "no internet"
		comp.Message = "internet connectivity check failed"
	}
	return comp
}

func (h *healthService) checkTailscale(ctx context.Context) ComponentHealth {
	comp := ComponentHealth{Name: "tailscale", Healthy: true, Status: "connected"}
	// The JSON BackendState, not text grepping: the text output never
	// contained the words the old check looked for (issue #114).
	out, err := h.run(ctx, "tailscale", "status", "--json")
	var st struct{ BackendState string }
	if err != nil || json.Unmarshal(out, &st) != nil || st.BackendState == "" {
		comp.Healthy = false
		comp.Status = "not running"
		comp.Message = "tailscale not available"
		return comp
	}
	switch st.BackendState {
	case "Running":
	case "NeedsLogin":
		comp.Healthy, comp.Status = false, "needs login"
	default:
		comp.Healthy, comp.Status = false, strings.ToLower(st.BackendState)
	}
	return comp
}

func (h *healthService) checkDNS(ctx context.Context) ComponentHealth {
	comp := ComponentHealth{Name: "dns", Healthy: true, Status: "ok"}
	// The resolver, not the `host` binary, which a service PATH may lack.
	if _, err := h.lookupHost(ctx, "gitlab.com"); err != nil {
		comp.Healthy = false
		comp.Status = "failed"
		comp.Message = err.Error()
	}
	return comp
}

func (h *healthService) checkDisk(ctx context.Context, mount string) ComponentHealth {
	comp := ComponentHealth{Name: "disk", Healthy: true, Status: "ok"}
	out, err := h.run(ctx, "df", "-h", mount)
	if err != nil {
		comp.Healthy = false
		comp.Status = "error"
		return comp
	}
	lines := strings.Split(strings.TrimSpace(string(out)), "\n")
	if len(lines) >= 2 {
		fields := strings.Fields(lines[1])
		if len(fields) >= 5 {
			pctStr := strings.TrimSuffix(fields[4], "%")
			if pct, err := strconv.Atoi(pctStr); err == nil {
				if pct >= 90 {
					comp.Healthy = false
					comp.Status = fmt.Sprintf("%d%% used (critical)", pct)
				} else if pct >= 80 {
					comp.Status = fmt.Sprintf("%d%% used (warning)", pct)
				} else {
					comp.Status = fmt.Sprintf("%d%% used", pct)
				}
			}
		}
	}
	return comp
}

func (h *healthService) checkSystemdService(ctx context.Context, name string) ComponentHealth {
	comp := ComponentHealth{Name: name, Healthy: false, Status: "inactive"}
	out, err := h.run(ctx, "systemctl", "is-active", name)
	status := strings.TrimSpace(string(out))
	if err == nil && status == "active" {
		comp.Healthy = true
		comp.Status = "active"
	} else {
		comp.Status = status
		comp.Message = fmt.Sprintf("service status: %s", status)
	}
	return comp
}

func (h *healthService) getCurrentGeneration(ctx context.Context) int {
	return nixutil.CurrentGeneration()
}

// getCurrentCommit is the deployed commit (issue #135), shortened to 12.
func (h *healthService) getCurrentCommit(ctx context.Context) string {
	c := deployedCommit(h.stateDir)
	if len(c) > 12 {
		c = c[:12]
	}
	return c
}

// serviceComponent reports a unit's health and whether it belongs in the
// report.
// A unit this host does not have (LoadState not-found) is omitted: it is
// not configured here, so "inactive" would be a false failure (issue #114).
func (h *healthService) serviceComponent(ctx context.Context, unit string) (ComponentHealth, bool) {
	out, err := h.run(ctx, "systemctl", "show", "-p", "LoadState", "--value", unit)
	if err == nil && strings.TrimSpace(string(out)) == "not-found" {
		return ComponentHealth{}, false
	}
	return h.checkSystemdService(ctx, unit), true
}
