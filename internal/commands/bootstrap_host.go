package commands

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unicode"

	tea "github.com/charmbracelet/bubbletea"
	"github.com/spf13/cobra"

	"github.com/itsivali/nixos-infrastructure/internal/app"
	"github.com/itsivali/nixos-infrastructure/internal/template"
	"github.com/itsivali/nixos-infrastructure/internal/wizard"
)

func CmdBootstrapHost(a *app.App) *cobra.Command {
	var (
		hostName         string
		userName         string
		repoPath         string
		tags             []string
		tailnetDomain    string
		gitlabRunnerTags []string
		sshKeys          []string
		features         []string
		interactive      bool
		force            bool
	)

	cmd := &cobra.Command{
		Use:   "host [name]",
		Short: "Bootstrap a new laptop host configuration",
		Long: `Generate a complete laptop host configuration from the template.
This creates all necessary files in hosts/<name>/ and updates the host registry.

The configuration includes:
  • Hardware detection (auto-generated)
  • User account with zsh + Home Manager
  • Lean GNOME desktop
  • Security hardening (kernel, firewall, AppArmor, fail2ban)
  • Observability stack (Grafana, Prometheus, Loki, Alloy, Falco, OTEL)
  • GitOps control plane (health monitor, reconciler, rollback)
  • Tailscale zero-trust networking
  • SSH over Tailscale only
  • Telegram bot control plane
  • GitLab Runner

Features (enabled by default, use --no-* to disable):
  secrets, gitlab-runner, bot, tailscale, tailscale-exit-node, ssh`,
		Args: cobra.MaximumNArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			if !a.RequireRepo() {
				return nil
			}

			if interactive {
				return runInteractiveHostBootstrap(a)
			}

			if len(args) > 0 {
				hostName = args[0]
			}

			if hostName == "" {
				return fmt.Errorf("host name required (use --name or provide as argument)")
			}

			return runHostBootstrap(a, hostName, userName, repoPath, tags, tailnetDomain, gitlabRunnerTags, sshKeys, features, force)
		},
	}

	cmd.Flags().StringVarP(&hostName, "name", "n", "", "Host name (default: current hostname)")
	cmd.Flags().StringVarP(&userName, "user", "u", "", "Username (default: current user)")
	cmd.Flags().StringVarP(&repoPath, "repo", "r", "", "Repository path (default: ~/nixos-infrastructure)")
	cmd.Flags().StringSliceVar(&tags, "tags", []string{"tag:admin"}, "Tailscale ACL tags")
	cmd.Flags().StringVar(&tailnetDomain, "tailnet-domain", "codlet-trench.ts.net", "Tailnet DNS suffix")
	cmd.Flags().StringSliceVar(&gitlabRunnerTags, "gitlab-runner-tags", nil, "GitLab Runner tags (default: [nixos, <host>, self-hosted])")
	cmd.Flags().StringSliceVar(&sshKeys, "ssh-keys", nil, "SSH authorized keys (public keys)")
	cmd.Flags().StringSliceVar(&features, "features", nil, "Features to enable (secrets,bitwarden,gitlab-runner,bot,tailscale,tailscale-exit-node,ssh). Prefix with 'no-' to disable.")
	cmd.Flags().BoolVarP(&interactive, "interactive", "i", false, "Interactive mode with prompts")
	cmd.Flags().BoolVarP(&force, "force", "f", false, "Overwrite existing host configuration")

	return cmd
}

func runHostBootstrap(a *app.App, hostName, userName, repoPath string, tags []string, tailnetDomain string, gitlabRunnerTags []string, sshKeys []string, features []string, force bool) error {
	t := a.Term

	// Defaults
	if userName == "" {
		userName = os.Getenv("USER")
		if userName == "" {
			userName = "ivali"
		}
	}

	if repoPath == "" {
		home, _ := os.UserHomeDir()
		repoPath = filepath.Join(home, "nixos-infrastructure")
	}

	if len(gitlabRunnerTags) == 0 {
		gitlabRunnerTags = []string{"nixos", hostName, "self-hosted"}
	}

	// Parse features (canonical dashed names, mapped to host-spec field names
	// in generateHostSpec).
	featureMap := map[string]bool{
		"secrets":             true,
		"bitwarden":           true,
		"gitlab-runner":       true,
		"bot":                 true,
		"tailscale":           true,
		"tailscale-exit-node": true,
		"ssh":                 true,
	}
	for _, f := range features {
		if strings.HasPrefix(f, "no-") {
			featureMap[strings.TrimPrefix(f, "no-")] = false
		} else {
			featureMap[f] = true
		}
	}

	// Build host spec
	spec := template.HostSpec{
		HostName:          hostName,
		UserName:          userName,
		RepoPath:          repoPath,
		Tags:              tags,
		TailnetDomain:     tailnetDomain,
		GitLabRunnerTags:  gitlabRunnerTags,
		SSHAuthorizedKeys: sshKeys,
		Features:          featureMap,
	}

	fmt.Println()
	fmt.Println(t.Section("Bootstrap Host: " + hostName))
	fmt.Println()

	fmt.Printf("  %s Host: %s\n", t.Info("➜"), t.Code(hostName))
	fmt.Printf("  %s User: %s\n", t.Info("➜"), t.Code(userName))
	fmt.Printf("  %s Repo: %s\n", t.Info("➜"), t.Code(repoPath))
	fmt.Printf("  %s Tailscale Tags: %s\n", t.Info("➜"), t.Code(strings.Join(tags, ", ")))
	fmt.Printf("  %s Tailnet Domain: %s\n", t.Info("➜"), t.Code(tailnetDomain))
	fmt.Printf("  %s GitLab Runner Tags: %s\n", t.Info("➜"), t.Code(strings.Join(gitlabRunnerTags, ", ")))
	fmt.Printf("  %s Features: ", t.Info("➜"))
	for k, v := range featureMap {
		status := t.Good("on")
		if !v {
			status = t.Warn("off")
		}
		fmt.Printf("%s=%s ", t.Code(k), status)
	}
	fmt.Println()
	fmt.Println()

	// Create host configuration
	gen := template.New(a.Repo.Root)
	files, err := gen.HostConfig(spec, force)
	if err != nil {
		return err
	}

	// Write files
	if err := gen.Write(files); err != nil {
		return err
	}

	fmt.Println()
	fmt.Println(t.Section("Generated Files"))
	fmt.Println()
	for _, f := range files {
		fmt.Println(t.Good("✓") + "  " + t.Dim(f.Path))
	}
	fmt.Println()

	// Create host spec file (hosts/<name>.nix)
	fmt.Println("  " + t.Dim("Creating host spec file..."))
	if err := createHostSpec(a.Repo.Root, spec, force); err != nil {
		return fmt.Errorf("create host spec: %w", err)
	}
	fmt.Println("  " + t.Good("✓ Host spec created: hosts/"+hostName+".nix"))
	fmt.Println()

	fmt.Println(t.Info("Next steps:"))
	fmt.Println("  1. " + t.Code("cd "+filepath.Join(a.Repo.Root, "hosts", hostName)))
	fmt.Println("  2. " + t.Code("sudo nixos-generate-config --show-hardware-config > hardware-configuration.nix"))
	fmt.Println("  3. " + t.Code("ivali scan") + "  to re-index")
	fmt.Println("  4. " + t.Code("sudo nixos-rebuild switch --flake .#"+hostName) + "  to deploy")
	fmt.Println()

	return nil
}

func runInteractiveHostBootstrap(a *app.App) error {
	t := a.Term
	p := tea.NewProgram(wizard.NewHostWizard(t), tea.WithAltScreen())
	if _, err := p.Run(); err != nil {
		return err
	}
	return nil
}

func createHostSpec(root string, spec template.HostSpec, force bool) error {
	hostSpecPath := filepath.Join(root, "hosts", spec.HostName+".nix")

	// Check if host spec already exists
	if !force {
		if _, err := os.Stat(hostSpecPath); err == nil {
			return fmt.Errorf("host spec %s already exists (use --force to overwrite)", hostSpecPath)
		}
	}

	content := generateHostSpec(spec)
	return os.WriteFile(hostSpecPath, []byte(content), 0644)
}

func generateHostSpec(spec template.HostSpec) string {
	var b strings.Builder

	b.WriteString("##############################################################################\n")
	b.WriteString("#\n")
	b.WriteString("# " + titleCase(spec.HostName) + " — Host Spec\n")
	b.WriteString("#\n")
	b.WriteString("# Purpose\n")
	b.WriteString("# -------\n")
	b.WriteString("# Host spec for " + spec.HostName + ". flake.nix wires only hosts/prague.nix (nixosConfigurations.prague).\n")
	b.WriteString("# Generated by: ivali bootstrap host " + spec.HostName + "\n")
	b.WriteString("#\n")
	b.WriteString("##############################################################################\n")
	b.WriteString("\n")
	b.WriteString("{ lib, ... }:\n")
	b.WriteString("\n")
	b.WriteString("{\n")
	b.WriteString(fmt.Sprintf("  hostName = \"%s\";\n", spec.HostName))
	b.WriteString(fmt.Sprintf("  userName = \"%s\";\n", spec.UserName))
	b.WriteString(fmt.Sprintf("  repoPath = \"%s\";\n", spec.RepoPath))
	b.WriteString("  tags = [ ")
	for _, t := range spec.Tags {
		b.WriteString(fmt.Sprintf("\"%s\" ", t))
	}
	b.WriteString("];\n")
	if spec.TailnetDomain != "" {
		b.WriteString(fmt.Sprintf("  tailnetDomain = \"%s\";\n", spec.TailnetDomain))
	} else {
		b.WriteString("  tailnetDomain = null;\n")
	}
	b.WriteString("  gitlabRunnerTags = [ ")
	for _, t := range spec.GitLabRunnerTags {
		b.WriteString(fmt.Sprintf("\"%s\" ", t))
	}
	b.WriteString("];\n")
	b.WriteString("  sshAuthorizedKeys = [\n")
	for _, k := range spec.SSHAuthorizedKeys {
		// Nix list items are whitespace-separated: a trailing semicolon here
		// makes hosts/<host>.nix fail to parse.
		if k != "" {
			b.WriteString(fmt.Sprintf("    %q\n", k))
		}
	}
	b.WriteString("  ];\n")
	b.WriteString(fmt.Sprintf("  sopsKeyPath = \"/home/%s/.config/sops/age/keys.txt\";\n", spec.UserName))
	b.WriteString("  features = {\n")
	// Canonical dashed feature names → host-spec field names. Keep this list
	// in sync with scripts/install-fresh-nixos.sh register_host.
	featureFields := []struct{ flag, field string }{
		{"secrets", "secrets"},
		{"bitwarden", "bitwarden"},
		{"gitlab-runner", "gitlabRunner"},
		{"bot", "bot"},
		{"tailscale", "tailscale"},
		{"tailscale-exit-node", "tailscaleExitNode"},
		{"ssh", "ssh"},
	}
	for _, f := range featureFields {
		val := "false"
		if spec.Features[f.flag] {
			val = "true"
		}
		b.WriteString(fmt.Sprintf("    %s = %s;\n", f.field, val))
	}
	b.WriteString("  };\n")
	b.WriteString("  config = {\n")
	b.WriteString("    ivali.desktop.hyprland.enable = true;\n")
	b.WriteString("  };\n")
	b.WriteString("}\n")

	return b.String()
}

func titleCase(s string) string {
	if s == "" {
		return s
	}
	r := []rune(s)
	r[0] = unicode.ToUpper(r[0])
	return string(r)
}
