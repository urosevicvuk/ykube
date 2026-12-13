#!/usr/bin/env bash
# Common helpers for bootstrap/scripts/*.sh. Sourced, not executed.
# shellcheck disable=SC2034  # variables are used by the scripts that source this

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOOTSTRAP_DIR="$(dirname "${SCRIPT_DIR}")"
REPO_ROOT="$(cd "${BOOTSTRAP_DIR}/.." && pwd)"
# Local secrets (vault-init.json with the unseal keys and root token, the admin
# kubeconfig, Vault exports) live OUTSIDE the repository. A git-ignored file
# inside a working tree is still at the mercy of git: switching to a branch
# where its directory doesn't exist deleted the first vault-init.json, and with
# it the only copy of Vault's unseal keys. Bitwarden holds the real backup;
# this is the working copy. Override with YKUBE_SECRETS_DIR.
SECRETS_DIR="${YKUBE_SECRETS_DIR:-${XDG_DATA_HOME:-${HOME}/.local/share}/ykube}"
VAULT_INIT_FILE="${SECRETS_DIR}/vault-init.json"

# Every stage talks to the cluster through this kubeconfig (written by
# 00-kubeconfig.sh, pointing at the API VIP). Override by exporting KUBECONFIG.
export KUBECONFIG="${KUBECONFIG:-${SECRETS_DIR}/kubeconfig.yaml}"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[warn]\033[0m %s\n' "$*" >&2; }
die() {
  printf '\033[1;31m[error]\033[0m %s\n' "$*" >&2
  exit 1
}

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "${cmd}" >/dev/null 2>&1 || die "${cmd} is required but not on PATH (run inside \`nix develop\`)"
  done
}

require_cluster() {
  [[ -f "${KUBECONFIG}" ]] || die "No kubeconfig at ${KUBECONFIG}. Run \`task -d bootstrap kubeconfig\` first."
  kubectl get --raw /readyz >/dev/null 2>&1 || die "The API server at $(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}') is not reachable/ready."
}

# chart_version <kustomization.yaml> <chart name>
# Reads the pinned chart version from a kustomization's helmCharts, so the
# seed installs exactly what Argo CD will later reconcile.
chart_version() {
  local version
  version="$(yq -r ".helmCharts[] | select(.name == \"$2\") | .version" "$1")"
  [[ -n "${version}" && "${version}" != "null" ]] || die "No helmCharts entry named $2 in $1"
  printf '%s' "${version}"
}

# --- Vault --------------------------------------------------------------
# The chart runs Vault with VAULT_ADDR=http://127.0.0.1:8200 in each pod, so
# everything goes through `kubectl exec`: no port-forward, no local vault CLI.

vault_pods() {
  kubectl -n vault get pods -l app.kubernetes.io/name=vault,component=server \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | sort
}

vault_status_json() {
  kubectl -n vault exec "$1" -- vault status -format=json 2>/dev/null || true
}

# vault_unseal_pod <pod>: replay the threshold of unseal keys on one replica.
vault_unseal_pod() {
  local pod="$1" threshold key
  [[ -f "${VAULT_INIT_FILE}" ]] || die "Missing ${VAULT_INIT_FILE}. Restore it from Bitwarden before unsealing."
  if jq -e '.sealed == false' >/dev/null 2>&1 <<<"$(vault_status_json "${pod}")"; then
    log "  ${pod}: already unsealed"
    return 0
  fi
  threshold="$(jq -r '.unseal_threshold' "${VAULT_INIT_FILE}")"
  log "  ${pod}: unsealing (${threshold} keys)"
  while IFS= read -r key; do
    kubectl -n vault exec "${pod}" -- vault operator unseal "${key}" >/dev/null
  done < <(jq -r '.unseal_keys_b64[]' "${VAULT_INIT_FILE}" | head -n "${threshold}")
}

# vault_root_sh <pod> <script>: run a shell script inside the pod with the
# root token in VAULT_TOKEN. The token goes over stdin, never into argv.
vault_root_sh() {
  local pod="$1" script="$2"
  jq -r '.root_token' "${VAULT_INIT_FILE}" |
    kubectl -n vault exec -i "${pod}" -- sh -c "read -r VAULT_TOKEN; export VAULT_TOKEN; ${script}"
}

# vault_connect: point the local vault CLI at Vault. Uses $VAULT_ADDR when it's
# already set (e.g. https://vault.urosevicvuk.dev, from `vault login`),
# otherwise port-forwards to the active replica (stopped on exit). Then
# requires an unsealed Vault and a usable token.
vault_connect() {
  # Token: $VAULT_TOKEN if set, else the root token from vault-init.json if
  # present (a freshly initialised Vault), else your `vault login` token.
  if [[ -z "${VAULT_TOKEN:-}" && -f "${VAULT_INIT_FILE}" ]]; then
    VAULT_TOKEN="$(jq -r .root_token "${VAULT_INIT_FILE}")"
    export VAULT_TOKEN
  fi
  if [[ -z "${VAULT_ADDR:-}" ]]; then
    require_cmd kubectl
    require_cluster
    export VAULT_ADDR="http://127.0.0.1:8200"
    kubectl -n vault port-forward svc/vault-active 8200:8200 >/dev/null 2>&1 &
    VAULT_PF_PID=$!
    trap 'kill "${VAULT_PF_PID}" 2>/dev/null || true' EXIT
    for _ in $(seq 1 20); do
      vault status >/dev/null 2>&1 && break
      sleep 1
    done
  fi
  vault status >/dev/null 2>&1 || die "Vault at ${VAULT_ADDR} is not reachable, or sealed."
  vault token lookup >/dev/null 2>&1 ||
    die "No usable Vault token. Run: VAULT_ADDR=https://vault.urosevicvuk.dev vault login -method=oidc"
}

# vault_kv_paths <mount>: every secret path in a KV v2 mount, recursively,
# one per line as <mount>/<path>. Names only, never values.
vault_kv_paths() {
  local mount="$1" prefix="${2:-}" entry
  vault kv list -format=json "${mount}/${prefix}" 2>/dev/null | jq -r '.[]' |
    while read -r entry; do
      if [[ "${entry}" == */ ]]; then
        vault_kv_paths "${mount}" "${prefix}${entry}"
      else
        echo "${mount}/${prefix}${entry}"
      fi
    done
}
