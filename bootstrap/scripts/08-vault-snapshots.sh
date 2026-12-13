#!/usr/bin/env bash
# 08-vault-snapshots.sh — the Vault half of the daily Raft snapshot CronJob
# (apps/system/security/vault/snapshot-cronjob.yaml).
#
# Writes
#   policy vault-snapshot: read sys/storage/raft/snapshot, nothing else
#   role   auth/kubernetes/role/vault-snapshot: bound to the ServiceAccount
#          vault/vault-snapshot that the CronJob runs as
# Safe to re-run.
#
# Token: the root token from vault-init.json (~/.local/share/ykube) if that file is here,
# otherwise your own login (ykube-admins, 06-vault-oidc.sh):
#   VAULT_ADDR=https://vault.urosevicvuk.dev vault login -method=oidc

source "$(dirname "$0")/common.sh"
require_cmd kubectl vault jq
require_cluster

if [[ -f "${VAULT_INIT_FILE}" ]]; then
  VAULT_TOKEN="$(jq -r .root_token "${VAULT_INIT_FILE}")"
  export VAULT_TOKEN
fi

export VAULT_ADDR="http://127.0.0.1:8200"
log "Port-forwarding to the active Vault replica"
kubectl -n vault port-forward svc/vault-active 8200:8200 >/dev/null 2>&1 &
pf_pid=$!
trap 'kill "${pf_pid}" 2>/dev/null || true' EXIT
for _ in $(seq 1 20); do
  vault status >/dev/null 2>&1 && break
  sleep 1
done
vault status >/dev/null || die "Vault is not reachable/unsealed through the port-forward."
vault token lookup >/dev/null 2>&1 ||
  die "No usable Vault token. Run: VAULT_ADDR=https://vault.urosevicvuk.dev vault login -method=oidc"

log "Vault policy + role vault-snapshot"
vault policy write vault-snapshot - >/dev/null <<'EOF'
path "sys/storage/raft/snapshot" {
  capabilities = ["read"]
}
EOF
vault write auth/kubernetes/role/vault-snapshot \
  bound_service_account_names=vault-snapshot \
  bound_service_account_namespaces=vault \
  policies=vault-snapshot \
  ttl=15m >/dev/null

log "Done. Test now instead of waiting for 02:00 UTC:"
log "  kubectl -n vault create job --from=cronjob/vault-snapshot vault-snapshot-manual"
