package architecture

import (
	"strings"
	"testing"
)

// A manifest that names files which no longer exist claims ownership of
// nothing: the domain boundary checks silently skip the missing module. The
// declared_paths check fails the run instead (ARCHITECTURE_AUDIT: stale
// theme/gruvbox/*, retired hosts).

const emptyDependencies = `
nix_imports: []
script_references: []
sops_references: []
option_namespace_reads: []
filesystem_access: []
cross_service_state: []
`

func declaredPathViolations(t *testing.T, files map[string]string) []Violation {
	t.Helper()
	linter, err := New(testRepo(t, files))
	if err != nil {
		t.Fatalf("New() error: %v", err)
	}
	result := linter.Run()
	var out []Violation
	for _, v := range result.Violations {
		if v.Check == "declared_paths" {
			out = append(out, v)
		}
	}
	if len(out) > 0 && result.Passed {
		t.Errorf("declared_paths violations did not fail the run")
	}
	return out
}

func TestDeclaredPathsMissingDomainModule(t *testing.T) {
	files := map[string]string{
		"architecture/domains.yaml": `
domains:
  hosts:
    level: 4
    paths: ["hosts/"]
    public: ["hosts/prague.nix", "hosts/tuscany.nix"]
    internal: ["hosts/prague/hardware-configuration.nix"]
    allowed_dependencies: ["*"]
    forbidden_dependencies: []
`,
		"architecture/dependencies.yaml":          emptyDependencies,
		"architecture/exceptions.yaml":            "exceptions: []\n",
		"hosts/prague.nix":                        `{ ... }: { }`,
		"hosts/prague/hardware-configuration.nix": `{ ... }: { }`,
	}

	got := declaredPathViolations(t, files)
	if len(got) != 1 {
		t.Fatalf("expected 1 declared_paths violation, got %d: %v", len(got), got)
	}
	if got[0].Severity != SeverityViolation || got[0].Source != "hosts" || !strings.Contains(got[0].Message, "hosts/tuscany.nix") {
		t.Errorf("unexpected violation: %s", FormatViolation(got[0]))
	}
}

func TestDeclaredPathsMissingDomainDirectory(t *testing.T) {
	files := map[string]string{
		"architecture/domains.yaml": `
domains:
  shared.theme:
    level: 2
    paths: ["theme/mokka/", "theme/gruvbox/"]
    public: ["theme/mokka/default.nix"]
    internal: []
    allowed_dependencies: []
    forbidden_dependencies: ["*"]
`,
		"architecture/dependencies.yaml": emptyDependencies,
		"architecture/exceptions.yaml":   "exceptions: []\n",
		"theme/mokka/default.nix":        `{ ... }: { }`,
	}

	got := declaredPathViolations(t, files)
	if len(got) != 1 || !strings.Contains(got[0].Message, "theme/gruvbox/") {
		t.Fatalf("expected one violation for theme/gruvbox/, got %v", got)
	}
}

func TestDeclaredPathsMissingDependencySource(t *testing.T) {
	files := map[string]string{
		"architecture/domains.yaml": `
domains:
  hosts:
    level: 4
    paths: ["hosts/"]
    public: ["hosts/prague/profile.nix"]
    internal: []
    allowed_dependencies: ["*"]
    forbidden_dependencies: []
`,
		"architecture/dependencies.yaml": `
nix_imports:
  - source: lib/host-templates/laptop.nix
    target: shared.secrets/tailscale.yaml
    type: sops_file
script_references: []
sops_references: []
option_namespace_reads: []
filesystem_access: []
cross_service_state: []
`,
		"architecture/exceptions.yaml": "exceptions: []\n",
		"hosts/prague/profile.nix":     `{ ... }: { }`,
	}

	got := declaredPathViolations(t, files)
	if len(got) != 1 || !strings.Contains(got[0].Message, "lib/host-templates/laptop.nix") {
		t.Fatalf("expected one violation for the stale dependency source, got %v", got)
	}
}

func TestDeclaredPathsAllPresent(t *testing.T) {
	files := map[string]string{
		"architecture/domains.yaml": `
domains:
  hosts:
    level: 4
    paths: ["hosts/"]
    public: ["hosts/prague.nix"]
    internal: []
    allowed_dependencies: ["*"]
    forbidden_dependencies: []
`,
		"architecture/dependencies.yaml": emptyDependencies,
		"architecture/exceptions.yaml":   "exceptions: []\n",
		"hosts/prague.nix":               `{ ... }: { }`,
	}

	if got := declaredPathViolations(t, files); len(got) != 0 {
		t.Fatalf("expected no declared_paths violations, got %v", got)
	}
}
