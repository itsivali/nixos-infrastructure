package commands

import (
	"strings"
	"testing"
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
