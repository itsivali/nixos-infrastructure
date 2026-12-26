package operations

import (
	"encoding/json"
	"os"
	"path/filepath"
	"sort"
)

// The deployment domain's published state (issue #135, finding 13). The
// GitOps reconciler writes, in /var/lib/deployment:
//
//	desired.json      the GitOps branch head it last fetched (gitops_write_desired)
//	last-deploy.json  its latest deploy attempt (write_deploy_state)
//	history/*.json    every attempt, newest last by name (<YYYYmmdd-HHMMSS>-<host>)
//
// The API reads these instead of running git in a repository: the operator's
// working copy says nothing about what is deployed, and fetching into the
// reconciler's checkout would mutate another service's state.

// StateStaged is a deploy installed for the next boot (the reconciler stages
// display-stack changes with `nixos-rebuild boot`). It counts as deployed.
const StateStaged DeploymentState = "staged"

type publishedCommit struct {
	State     DeploymentState `json:"state"`
	CommitSHA string          `json:"commit_sha"`
}

func readPublished(path string) (publishedCommit, bool) {
	data, err := os.ReadFile(path) // #nosec G304 -- fixed paths under the deployment state directory
	if err != nil {
		return publishedCommit{}, false
	}
	var p publishedCommit
	if json.Unmarshal(data, &p) != nil {
		return publishedCommit{}, false
	}
	return p, true
}

func deployed(p publishedCommit) bool {
	return p.CommitSHA != "" && (p.State == StateComplete || p.State == StateStaged)
}

// desiredCommit is the GitOps branch head the reconciler last fetched, or ""
// when it has not published one.
func desiredCommit(stateDir string) string {
	p, _ := readPublished(filepath.Join(stateDir, "desired.json"))
	return p.CommitSHA
}

// deployedCommit is the commit of the newest complete or staged deploy: the
// latest attempt when it succeeded, else the newest such entry in history.
// "" when none is recorded.
func deployedCommit(stateDir string) string {
	if p, ok := readPublished(filepath.Join(stateDir, "last-deploy.json")); ok && deployed(p) {
		return p.CommitSHA
	}
	entries, _ := filepath.Glob(filepath.Join(stateDir, "history", "*.json"))
	sort.Sort(sort.Reverse(sort.StringSlice(entries))) // names start with the timestamp
	for _, e := range entries {
		if p, ok := readPublished(e); ok && deployed(p) {
			return p.CommitSHA
		}
	}
	return ""
}
