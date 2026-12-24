package commands

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/spf13/cobra"

	"github.com/itsivali/nixos-infrastructure/internal/api"
	"github.com/itsivali/nixos-infrastructure/internal/app"
)

func CmdAPI(a *app.App) *cobra.Command {
	var addr string
	var insecure bool

	cmd := &cobra.Command{
		Use:   "api",
		Short: "Start the operations API server",
		Long: `Start the internal operations API server providing typed HTTP endpoints
for health, deployments, services, drift detection, and audit.

This server is intended to be run as a systemd service and accessed
via Tailscale Serve.

Authentication is required by default. Set the API token via:
  - IVALI_API_TOKEN environment variable
  - SOPS secret at /run/secrets/api_token

Mutating endpoints additionally require HMAC-SHA256 request signing
(contract v2): sign "<METHOD>\n<path>\n<unix-ts>\n<nonce>\n<hex sha256(body)>"
and send X-Request-Timestamp, X-Request-Nonce and X-Request-Signature. Each
nonce is accepted once within the 5-minute window. The served repository is
REPO_DIR (else the detected root) and must contain flake.nix. Set the HMAC
secret via:
  - IVALI_API_HMAC_TOKEN environment variable
  - SOPS secret at /run/secrets/api_hmac_secret

Routes: /api/v1 is the versioned contract (docs/api/openapi.yaml): JSON
envelopes, X-Request-ID on every response, internal errors without detail.
Deploys, rollbacks and service restarts run as durable background jobs
(POST → 202, then GET /api/v1/jobs/{id}); the unversioned /api/* routes
were removed. Privileged steps go through polkit (start the reconciler,
restart allowlisted units) and the gitops-activate boundary, never sudo.

Use --insecure to disable authentication (development only).`,
		RunE: func(cmd *cobra.Command, args []string) error {
			repoDir, err := apiRepoDir(a.RootDir, os.Getenv("REPO_DIR"))
			if err != nil {
				return err
			}

			// Read API token from environment or SOPS secret
			apiToken := os.Getenv("IVALI_API_TOKEN")
			if apiToken == "" {
				// Try reading from token file (SOPS secret path)
				// #nosec G703 -- path is operator-configured SOPS secret file,
				// not attacker-controlled user input.
				if tokenFile := os.Getenv("IVALI_API_TOKEN_FILE"); tokenFile != "" {
					if data, err := os.ReadFile(tokenFile); err == nil {
						apiToken = string(data)
						// Trim trailing newline common in SOPS-generated files
						if len(apiToken) > 0 && apiToken[len(apiToken)-1] == '\n' {
							apiToken = apiToken[:len(apiToken)-1]
						}
					}
				}
			}
			if apiToken == "" {
				// Try reading from default SOPS secret path
				// #nosec G703 -- fixed well-known secret path.
				if data, err := os.ReadFile("/run/secrets/api_token"); err == nil {
					apiToken = string(data)
					if len(apiToken) > 0 && apiToken[len(apiToken)-1] == '\n' {
						apiToken = apiToken[:len(apiToken)-1]
					}
				}
			}

			// HMAC secret for request signing (mutating endpoints)
			hmacSecret := os.Getenv("IVALI_API_HMAC_TOKEN")
			if hmacSecret == "" {
				// Try reading from HMAC secret file (SOPS secret path)
				// #nosec G703 -- path is operator-configured SOPS secret file,
				// not attacker-controlled user input.
				if hmacFile := os.Getenv("IVALI_API_HMAC_FILE"); hmacFile != "" {
					if data, err := os.ReadFile(hmacFile); err == nil {
						hmacSecret = string(data)
						if len(hmacSecret) > 0 && hmacSecret[len(hmacSecret)-1] == '\n' {
							hmacSecret = hmacSecret[:len(hmacSecret)-1]
						}
					}
				}
			}
			if hmacSecret == "" {
				// #nosec G703 -- fixed well-known secret path.
				if data, err := os.ReadFile("/run/secrets/api_hmac_secret"); err == nil {
					hmacSecret = string(data)
					if len(hmacSecret) > 0 && hmacSecret[len(hmacSecret)-1] == '\n' {
						hmacSecret = hmacSecret[:len(hmacSecret)-1]
					}
				}
			}

			cfg := api.Config{
				Addr:       addr,
				RepoDir:    repoDir,
				APIToken:   apiToken,
				HMACSecret: hmacSecret,
				Insecure:   insecure,
				// Set by services/web-ui (issue #121): where job records live
				// and which units may be restarted (the polkit rule's list).
				JobsDir:          os.Getenv("IVALI_API_JOBS_DIR"),
				RestartableUnits: parseUnitList(os.Getenv("IVALI_API_RESTARTABLE_UNITS")),
			}

			server := api.NewServer(cfg)
			if err := server.Start(); err != nil {
				return fmt.Errorf("api server failed: %w", err)
			}
			return nil
		},
	}

	cmd.Flags().StringVar(&addr, "addr", "127.0.0.1:8080", "Address to listen on")
	cmd.Flags().BoolVar(&insecure, "insecure", false, "Disable authentication (development only)")

	return cmd
}

func init() {
	// Register the api command when the app is created
	// This is called from root.go
}

// apiRepoDir picks the repository the API serves: REPO_DIR (set by the
// web UI service) wins over the detected repository root. Either way it
// must contain flake.nix, so the API never operates on an unrelated
// directory.
func apiRepoDir(rootDir, envDir string) (string, error) {
	dir := envDir
	if dir == "" {
		dir = rootDir
	}
	if dir == "" {
		return "", fmt.Errorf("no repository: set REPO_DIR or run inside the repository")
	}
	if !filepath.IsAbs(dir) {
		return "", fmt.Errorf("REPO_DIR must be an absolute path, got %q", dir)
	}
	dir = filepath.Clean(dir)
	// #nosec G703 -- operator-configured absolute repository path (the web UI
	// unit's REPO_DIR), cleaned above; only its flake.nix is stat'ed.
	if _, err := os.Stat(filepath.Join(dir, "flake.nix")); err != nil {
		return "", fmt.Errorf("REPO_DIR %s does not contain flake.nix", dir)
	}
	return dir, nil
}

// parseUnitList splits a comma-separated unit list, dropping blanks.
func parseUnitList(s string) []string {
	var units []string
	for _, u := range strings.Split(s, ",") {
		if u = strings.TrimSpace(u); u != "" {
			units = append(units, u)
		}
	}
	return units
}
