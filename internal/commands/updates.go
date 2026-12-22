package commands

import (
	"encoding/json"
	"fmt"

	"github.com/spf13/cobra"

	"github.com/itsivali/nixos-infrastructure/internal/app"
	"github.com/itsivali/nixos-infrastructure/internal/updates"
)

// CmdUpdates reports NixOS update state and requests a GitOps deploy. It is
// the control-plane contract behind the Caelestia shell's Updates page:
//
//	ivali updates --json            status (no network)
//	ivali updates --check --json    status plus the GitOps remote head
//	ivali updates apply             start the GitOps reconciler
func CmdUpdates(a *app.App) *cobra.Command {
	var check bool
	cmd := &cobra.Command{
		Use:   "updates",
		Short: "Show NixOS update status (generations, deploy state, remote)",
		Long: `Show prague's update state: the running and boot-default generations,
whether a reboot is pending, the last GitOps deploy, and (with --check) whether
the GitOps branch has a newer commit. With --json the output is the stable
schema the Caelestia Updates page reads.`,
		RunE: func(cmd *cobra.Command, args []string) error {
			s := updates.Collect(cmd.Context(), updates.DefaultPaths(), check)
			if a.JSONOutput {
				data, err := json.MarshalIndent(s, "", "  ")
				if err != nil {
					return err
				}
				fmt.Println(string(data))
				return nil
			}
			t := a.Term
			fmt.Println()
			fmt.Println(t.Section("Updates"))
			fmt.Println()
			fmt.Printf("  %s generation %d\n", t.Dim("Running:"), s.Running.Generation)
			fmt.Printf("  %s generation %d\n", t.Dim("Boot:   "), s.Boot.Generation)
			if s.RebootPending {
				fmt.Printf("  %s\n", t.Code("Reboot pending: the boot default differs from the running system"))
			}
			fmt.Printf("  %s %s %s\n", t.Dim("Deploy: "), s.Deploy.State, shortSHA(s.Deploy.Commit))
			if check {
				switch {
				case s.RemoteCommit == "":
					fmt.Printf("  %s remote unreachable\n", t.Dim("Remote: "))
				case s.UpdateAvailable:
					fmt.Printf("  %s %s (update available)\n", t.Dim("Remote: "), shortSHA(s.RemoteCommit))
				default:
					fmt.Printf("  %s %s (up to date)\n", t.Dim("Remote: "), shortSHA(s.RemoteCommit))
				}
			}
			fmt.Printf("  %s %s\n", t.Dim("Reconciler:"), s.Reconciler)
			fmt.Println()
			return nil
		},
	}
	cmd.Flags().BoolVar(&check, "check", false, "also query the GitOps remote for its branch head")

	cmd.AddCommand(&cobra.Command{
		Use:   "apply",
		Short: "Request a deploy (starts the GitOps reconciler)",
		Long: `Start the GitOps reconciler, which fetches, builds and activates the
GitOps branch through the root gitops-activate service. Returns immediately;
follow progress with: journalctl -fu gitops-reconciler`,
		RunE: func(cmd *cobra.Command, args []string) error {
			if err := updates.Apply(cmd.Context()); err != nil {
				return err
			}
			if a.JSONOutput {
				fmt.Println(`{"requested": true}`)
				return nil
			}
			fmt.Println("  Deploy requested: gitops-reconciler started")
			return nil
		},
	})
	return cmd
}
