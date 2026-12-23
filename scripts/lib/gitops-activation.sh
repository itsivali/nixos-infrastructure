# shellcheck shell=bash
# gitops-activation.sh — request an activation from the root gitops-activate
# service (scripts/gitops-activate.sh). Shared by gitops-reconcile.sh and
# rollback.sh so there is one definition of the request contract.
# Sourced, not executed. Callers provide log().

# The reconciler is unprivileged (User=ivali, NoNewPrivileges=true): it never
# calls sudo. Activation goes through the root-owned gitops-activate service
# (scripts/gitops-activate.sh), started by gitops-activate.path when a
# request appears. Args: <toplevel> <switch|boot|rollback> <full commit sha>
gitops_activation_request() {
  jq -n --arg t "$1" --arg m "$2" --arg c "$3" '{toplevel: $t, mode: $m, commit: $c}'
}

# Write a request and wait for the activator's result for that commit and
# mode. Returns 0 only on status "ok". Args as gitops_activation_request.
gitops_request_activation() {
  local toplevel="$1" mode="$2" commit="$3"
  local dir="${GITOPS_ACTIVATE_DIR:-/var/lib/gitops-activate}"
  local timeout="${GITOPS_ACTIVATE_TIMEOUT:-1800}"
  local result="${dir}/result.json" tmp waited=0 status=""

  mkdir -p "$dir"
  rm -f "$result"
  tmp="$(mktemp "${dir}/.request.XXXXXX")"
  gitops_activation_request "$toplevel" "$mode" "$commit" > "$tmp"
  chmod 0644 "$tmp"
  mv -f "$tmp" "${dir}/request.json"

  while (( waited < timeout )); do
    if [[ -f "$result" ]]; then
      status="$(jq -r --arg c "$commit" --arg m "$mode" \
        'select(.commit == $c and .mode == $m) | .status' "$result" 2>/dev/null || true)"
      [[ -n "$status" ]] && break
      if [[ "$(jq -r '.status' "$result" 2>/dev/null)" == "rejected" ]]; then
        status=rejected
        break
      fi
    fi
    sleep 2
    waited=$(( waited + 2 ))
  done

  [[ -n "$status" ]] || { log "Activation (${mode}) timed out after ${timeout}s"; return 1; }
  log "Activation (${mode}) result: ${status} $(jq -r '.error // empty' "$result" 2>/dev/null)"
  [[ "$status" == "ok" ]]
}

