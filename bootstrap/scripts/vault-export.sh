#!/usr/bin/env bash
# vault-export.sh — every secret in Vault's KV v2 mounts, into one JSON file.
#
# For carrying Vault's contents into a fresh Vault (bootstrap/README.md,
# "Rebuilding Vault"):
#   {"<mount>/<path>": {"<key>": "<value>", ...}, ...}
# latest version of each secret. Configuration (auth methods, policies, roles)
# is not exported: vault:init, vault:oidc, vault:tenants and vault:snapshots
# recreate all of it.
#
# Writes ${SECRETS_DIR}/vault-export-<UTC timestamp>.json, mode 0600, outside
# the repository. It holds every secret in plain text: delete it once the
# import is verified. Prints paths, never values.
#
# Vault: $VAULT_ADDR if set, else a port-forward. Token: your login
#   VAULT_ADDR=https://vault.urosevicvuk.dev vault login -method=oidc
# Mounts: $VAULT_EXPORT_MOUNTS (default "kv tenants").

source "$(dirname "$0")/common.sh"
require_cmd vault jq
vault_connect

mounts="${VAULT_EXPORT_MOUNTS:-kv tenants}"
umask 077
mkdir -p "${SECRETS_DIR}"
out="${SECRETS_DIR}/vault-export-$(date -u +%Y%m%dT%H%M%SZ).json"
parts="$(mktemp -p "${SECRETS_DIR}" .vault-export.XXXXXX)"
trap 'rm -f "${parts}"; [[ -n "${VAULT_PF_PID:-}" ]] && kill "${VAULT_PF_PID}" 2>/dev/null; true' EXIT

count=0
for mount in ${mounts}; do
  log "kv mount ${mount}/"
  while read -r path; do
    # Values only ever travel through pipes (never argv, where `ps` sees them).
    entry="$(vault kv get -format=json "${path}" 2>/dev/null |
      jq -c --arg p "${path}" 'if .data.data then {($p): .data.data} else empty end')"
    if [[ -z "${entry}" ]]; then
      warn "  ${path}: no current version (deleted or destroyed), skipped"
      continue
    fi
    printf '%s\n' "${entry}" >>"${parts}"
    count=$((count + 1))
    log "  ${path}"
  done < <(vault_kv_paths "${mount}")
done

jq -s 'add // {}' "${parts}" >"${out}"
[[ "$(jq 'length' "${out}")" == "${count}" ]] || die "Wrote $(jq 'length' "${out}") secrets, expected ${count}."

log "Exported ${count} secrets to ${out}"
warn "Plain text, every secret. Keep it outside the repo and delete it after the import is verified."
