package commands

import (
	"context"
	"fmt"

	"github.com/spf13/cobra"

	"github.com/itsivali/nixos-infrastructure/internal/app"
	"github.com/itsivali/nixos-infrastructure/internal/operations"
)

func CmdReconcile(a *app.App) *cobra.Command {
	return &cobra.Command{
		Use:   "reconcile",
		Short: "Trigger GitOps reconciliation",
		Long: `Ask the GitOps reconciler to deploy the GitOps branch head now instead of
waiting for its timer. The reconciler fetches its own checkout, builds
unprivileged and activates through gitops-activate; this command only starts
it. Follow progress with: journalctl -fu gitops-reconciler`,
		RunE: func(cmd *cobra.Command, args []string) error {
			if !a.RequireRepo() {
				return nil
			}
			t := a.Term
			root := a.Repo.Root

			fmt.Println()
			fmt.Println(t.Section("Reconcile"))
			fmt.Println()

			if !confirmAction(t, "Start the GitOps reconciler now?") {
				fmt.Println("  " + t.Dim("Cancelled"))
				fmt.Println()
				return nil
			}

			// Create deployment service
			audit := operations.NewAuditLogger()
			deploy := operations.NewDeploymentService(root, audit)

			return runWithTimer(t, "Deploying", func() error {
				record, err := deploy.Deploy(context.Background(), operations.DeployOpts{
					Actor:  "ivali-cli",
					Source: "cli-reconcile",
				})
				if err != nil {
					return fmt.Errorf("deploy failed: %w", err)
				}

				fmt.Printf("  %s %s\n", t.Dim("Status:"), t.Code(record.Status))
				fmt.Printf("  %s %s\n", t.Dim("Generation:"), t.Code(fmt.Sprintf("%d", record.Generation)))
				fmt.Printf("  %s %s\n", t.Dim("Duration:"), t.Code(record.Duration))
				return nil
			})
		},
	}
}
