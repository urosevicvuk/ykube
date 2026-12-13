#!/usr/bin/env bash
# vault-import.sh <export.json> — write a vault-export.sh file back into Vault.
#
# Creates a missing KV v2 mount for each path's first segment (kv/, tenants/),
# writes every secret (a new version where one exists), then reads each one
# back and compares it with the file. Prints paths and the result, never
# values. Safe to re-run.
#
# Vault: $VAULT_ADDR if set, else a port-forward. Token: the root token of a
# freshly initialised Vault, or your login once vault:oidc has run.
#
# Usage: task -d bootstrap vault:import -- ~/.local/share/ykube/vault-export-<...>.json

source "$(dirname "$0")/common.sh"
require_cmd vault jq

file="${1:-}"
[[ -n "${file}" && -f "${file}" ]] || die "Usage: $0 <vault-export-....json>"
jq -e 'type == "object"' "${file}" >/dev/null || die "${file} is not a vault-export.sh file."
vault_connect

mapfile -t paths < <(jq -r 'keys[]' "${file}")
log "Importing ${#paths[@]} secrets from ${file}"

for mount in $(printf '%s\n' "${paths[@]}" | cut -d/ -f1 | sort -u); do
  if ! vault secrets list -format=json | jq -e --arg m "${mount}/" '.[$m]' >/dev/null; then
    log "kv mount ${mount}/ (KV v2)"
    vault secrets enable -path="${mount}" kv-v2 >/dev/null
  fi
done

for path in "${paths[@]}"; do
  jq -c --arg p "${path}" '.[$p]' "${file}" | vault kv put "${path}" - >/dev/null
  log "  ${path}"
done

log "Verifying: each secret read back and compared with the file"
mismatch=0
for path in "${paths[@]}"; do
  if ! diff -q \
    <(jq -S --arg p "${path}" '.[$p]' "${file}") \
    <(vault kv get -format=json "${path}" | jq -S '.data.data') >/dev/null; then
    warn "  ${path}: differs from the file"
    mismatch=$((mismatch + 1))
  fi
done
[[ "${mismatch}" == 0 ]] || die "${mismatch} secret(s) differ from ${file}."
log "All ${#paths[@]} secrets imported and verified."
