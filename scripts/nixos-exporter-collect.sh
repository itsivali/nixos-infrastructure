#!/usr/bin/env bash
# nixos-exporter-collect.sh — collect nixos-exporter's metrics into a file
#
# Run every 30 s by nixos-exporter-collect.timer (observability/
# nixos-exporter.nix). The HTTP side (scripts/nixos-exporter-serve.sh) only
# serves this file, so a scrape costs a `cat`.
#
# Before (issue #112) every scrape ran nix-env twice, git twice and jq four
# times under CPUQuota=0.25% and MemoryMax=16M; scrapes piled up until the
# exporter stopped answering. It also reported values it could not see: the
# repo was hidden by ProtectHome (git metrics always 0) and the health
# marker lived in a private /tmp (health status always 0).
#
# Rule: a source that cannot be read is omitted (absent = unknown in
# Prometheus), never reported as 0.
set -uo pipefail

METRICS_FILE="${EXPORTER_METRICS_FILE:-/var/lib/nixos-exporter/metrics.prom}"
CACHE_FILE="${EXPORTER_CACHE_FILE:-/var/cache/nixos-exporter/metrics}"
PROFILE_DIR="${EXPORTER_PROFILE_DIR:-/nix/var/nix/profiles}"
REPO_DIR="${EXPORTER_REPO_DIR:-/home/ivali/nixos-infrastructure}"
HEALTH_RESULTS="${EXPORTER_HEALTH_RESULTS:-/var/lib/deployment-health/last-results.json}"
PROC_UPTIME="${EXPORTER_PROC_UPTIME:-/proc/uptime}"

# gauge <name> <help> <value>: emit only when value is a non-negative integer.
gauge() {
  [[ "${3:-}" =~ ^[0-9]+$ ]] || return 0
  printf '# HELP %s %s\n# TYPE %s gauge\n%s %s\n' "$1" "$2" "$1" "$1" "$3"
}

collect() {
  # Generations: the profile links themselves (system -> system-<n>-link).
  local current total
  current="$(readlink "${PROFILE_DIR}/system" 2>/dev/null | sed -n 's/^system-\([0-9]*\)-link$/\1/p')"
  total="$(find "$PROFILE_DIR" -maxdepth 1 -name 'system-*-link' 2>/dev/null | wc -l)"
  gauge nixos_generation_current "Current NixOS system generation number" "$current"
  [[ -d "$PROFILE_DIR" ]] && gauge nixos_generations "Number of NixOS system generations" "$total"

  gauge nixos_system_uptime_seconds "System uptime in seconds" "$(awk '{print int($1)}' "$PROC_UPTIME" 2>/dev/null)"

  # Git: the operator's checkout, read-only (no index refresh). The service
  # runs as root, so the checkout is marked safe for this command only.
  local git=(git -c "safe.directory=${REPO_DIR}" --no-optional-locks -C "$REPO_DIR")
  if "${git[@]}" rev-parse --git-dir >/dev/null 2>&1; then
    local changes
    if changes="$("${git[@]}" status --porcelain 2>/dev/null)"; then
      gauge nixos_git_dirty "Whether the infrastructure checkout has uncommitted changes (1=yes, 0=no)" \
        "$([[ -n "$changes" ]] && echo 1 || echo 0)"
    fi
    gauge nixos_git_behind "Commits the infrastructure checkout is behind its upstream" \
      "$("${git[@]}" rev-list --count 'HEAD..@{u}' 2>/dev/null)"
  fi

  # Deployment health: the last results written by deployment-health.sh.
  local health
  if health="$(jq -c '{passed, warned, failed, duration_seconds}' "$HEALTH_RESULTS" 2>/dev/null)" && [[ -n "$health" ]]; then
    local failed
    failed="$(jq -r '.failed // empty' <<<"$health")"
    if [[ "$failed" =~ ^[0-9]+$ ]]; then
      gauge nixos_deployment_health_status "Last deployment health check result (1=no failed checks, 0=failed)" \
        "$([[ "$failed" -eq 0 ]] && echo 1 || echo 0)"
    fi
    gauge nixos_deployment_health_passed "Passed checks in the last health check" "$(jq -r '.passed // empty' <<<"$health")"
    gauge nixos_deployment_health_warned "Warned checks in the last health check" "$(jq -r '.warned // empty' <<<"$health")"
    gauge nixos_deployment_health_failed "Failed checks in the last health check" "$failed"
    gauge nixos_deployment_health_duration_seconds "Duration of the last health check" "$(jq -r '.duration_seconds // empty' <<<"$health")"
    gauge nixos_deployment_health_last_check_timestamp "When the last health check finished (Unix time)" \
      "$(stat -c %Y "$HEALTH_RESULTS" 2>/dev/null)"
  fi

  # Hourly fragment (scripts/nixos-exporter-cache.sh). It is another job's
  # output, so pass through only comments and well-formed samples: one bad
  # line would make the whole exposition unscrapable.
  if [[ -r "$CACHE_FILE" ]]; then
    grep -E '^(#.*|[a-zA-Z_:][a-zA-Z0-9_:]*(\{[^}]*\})? +[-+]?([0-9]+(\.[0-9]*)?([eE][-+]?[0-9]+)?|NaN|Inf))$' "$CACHE_FILE" || true
  fi

  gauge nixos_exporter_collected_timestamp_seconds "When these metrics were collected (Unix time)" "$(date +%s)"
}

mkdir -p "$(dirname "$METRICS_FILE")"
tmp="$(mktemp "${METRICS_FILE}.XXXXXX")"
collect > "$tmp"
chmod 0644 "$tmp"
mv -f "$tmp" "$METRICS_FILE"
