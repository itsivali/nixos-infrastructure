package commands

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/itsivali/nixos-infrastructure/internal/api"
)

// IVALI_API_RESTARTABLE_UNITS comes from Nix (the same list the polkit rule
// allows); empty means the API's built-in allowlist (issue #121).
func TestParseUnitList(t *testing.T) {
	cases := map[string][]string{
		"":                                     nil,
		"nginx.service":                        {"nginx.service"},
		" nginx.service, prometheus.service ,": {"nginx.service", "prometheus.service"},
	}
	for in, want := range cases {
		got := parseUnitList(in)
		if strings.Join(got, "|") != strings.Join(want, "|") {
			t.Errorf("parseUnitList(%q) = %q, want %q", in, got, want)
		}
	}
}

// Operators come from a manifest Nix writes (issue #123): name, role and the
// path of the SOPS secret holding the token. The manifest has no secrets;
// each token is read from its file, trailing newline removed.
func TestLoadOperators(t *testing.T) {
	dir := t.TempDir()
	write := func(name, content string) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
		return p
	}
	adminTok := write("admin", strings.Repeat("a", 40)+"\n")
	adminKey := write("admin-key", strings.Repeat("k", 40)+"\n")
	viewTok := write("view", strings.Repeat("v", 40))
	// Operators and admins sign with their own key (issue #134); viewers
	// have none.
	manifest := write("ops.json", `[{"name":"ivali","role":"admin","token_file":"`+adminTok+`","signing_key_file":"`+adminKey+`"},`+
		`{"name":"ci","role":"viewer","token_file":"`+viewTok+`"}]`)

	ops, err := loadOperators(manifest)
	if err != nil {
		t.Fatalf("loadOperators: %v", err)
	}
	if len(ops) != 2 || ops[0].Name != "ivali" || ops[0].Role != api.RoleAdmin || ops[0].Token != strings.Repeat("a", 40) ||
		ops[1].Name != "ci" || ops[1].Role != api.RoleViewer || ops[1].Token != strings.Repeat("v", 40) ||
		ops[0].SigningKey != strings.Repeat("k", 40) || ops[1].SigningKey != "" {
		t.Errorf("loadOperators = %+v", ops)
	}

	for name, content := range map[string]string{
		"missing token file": `[{"name":"ivali","role":"admin","token_file":"` + filepath.Join(dir, "nope") + `"}]`,
		"unknown role":       `[{"name":"ivali","role":"root","token_file":"` + adminTok + `"}]`,
		"unknown field":      `[{"name":"ivali","role":"admin","token":"inline","token_file":"` + adminTok + `"}]`,
		"empty token file":   `[{"name":"ivali","role":"admin","token_file":"` + write("empty", "\n") + `"}]`,
		"missing key file":   `[{"name":"ivali","role":"admin","token_file":"` + adminTok + `","signing_key_file":"` + filepath.Join(dir, "nokey") + `"}]`,
		"empty key file":     `[{"name":"ivali","role":"admin","token_file":"` + adminTok + `","signing_key_file":"` + write("emptykey", "") + `"}]`,
		"not json":           `nope`,
	} {
		if _, err := loadOperators(write("bad.json", content)); err == nil {
			t.Errorf("%s: accepted", name)
		} else if strings.Contains(err.Error(), strings.Repeat("a", 40)) {
			t.Errorf("%s: the error quotes a token: %v", name, err)
		}
	}
	if _, err := loadOperators(filepath.Join(dir, "absent.json")); err == nil {
		t.Error("missing manifest accepted")
	}
}
