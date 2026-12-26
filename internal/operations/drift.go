package operations

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"

	"github.com/itsivali/nixos-infrastructure/internal/nixutil"
)

// driftService implements DriftService.
type driftService struct {
	stateDir string
}

// NewDriftService creates a drift detection service reading the deployment
// domain's published state in /var/lib/deployment.
func NewDriftService() *driftService {
	return &driftService{stateDir: "/var/lib/deployment"}
}

func (d *driftService) Detect(ctx context.Context) (*DriftReport, error) {
	report := &DriftReport{
		Timestamp: time.Now(),
	}

	// Desired and deployed commits as the deployment domain publishes them
	// (issue #135): no git, no repository.
	report.GitDesiredCommit = desiredCommit(d.stateDir)
	report.GitDeployedCommit = deployedCommit(d.stateDir)

	// Check git drift
	report.GitDrift = report.GitDesiredCommit != report.GitDeployedCommit &&
		report.GitDesiredCommit != "" && report.GitDeployedCommit != ""

	// Get expected generation from deployment provenance
	report.GenExpected = d.getExpectedGenerationFromProvenance(ctx)

	// Get active generation (current running generation)
	report.GenActive = d.getActiveGeneration(ctx)

	// Check generation drift
	report.GenDrift = report.GenExpected != report.GenActive &&
		report.GenExpected > 0 && report.GenActive > 0

	// Check service drift
	driftedServices := d.checkServiceDrift(ctx)
	report.DriftedServices = driftedServices
	report.ServicesDrift = len(driftedServices) > 0

	// Overall drift
	report.OverallDrift = report.GitDrift || report.GenDrift || report.ServicesDrift

	return report, nil
}

// getExpectedGenerationFromProvenance reads the expected generation from deployment provenance
func (d *driftService) getExpectedGenerationFromProvenance(ctx context.Context) int {
	statePath := filepath.Join(d.stateDir, "last-deploy.json")
	data, err := os.ReadFile(statePath)
	if err != nil {
		// No provenance record, fallback to active generation
		return d.getActiveGeneration(ctx)
	}

	var record DeploymentRecord
	if err := json.Unmarshal(data, &record); err != nil {
		return d.getActiveGeneration(ctx)
	}

	if record.Generation > 0 {
		return record.Generation
	}

	return d.getActiveGeneration(ctx)
}

func (d *driftService) getActiveGeneration(ctx context.Context) int {
	return nixutil.CurrentGeneration()
}

func (d *driftService) checkServiceDrift(ctx context.Context) []string {
	// Check if critical services are running as expected
	criticalServices := []string{
		"sshd.service",
		"NetworkManager.service",
		"tailscaled.service",
		"operations-web-ui.service",
		"prometheus.service",
		"grafana-server.service",
	}

	var drifted []string
	for _, svc := range criticalServices {
		out, err := exec.CommandContext(ctx, "systemctl", "is-active", svc).CombinedOutput()
		status := strings.TrimSpace(string(out))
		if err != nil || status != "active" {
			drifted = append(drifted, svc)
		}
	}
	return drifted
}
