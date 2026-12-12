#!/usr/bin/env bash
# 07-vault-tenants.sh — the Vault half of each tenant's ClusterSecretStore.
#
# For every `vault-<tenant>` ClusterSecretStore in
# apps/system/security/tenants/secret-stores.yaml, writes
#   policy tenant-<tenant>: read kv/<tenant>/* and nothing else
#   role   auth/kubernetes/role/tenant-<tenant>: bound to the ServiceAccount
#          external-secrets/eso-tenant-<tenant> that the store logs in with
# The tenant list comes from that file, so adding a tenant there and re-running
# this is the whole Vault side. Safe to re-run.
#
# Token: the root token from secrets/vault-init.json if that file is here,
# otherwise your own login. ykube-admins get full rights through authentik
# (06-vault-oidc.sh), so this is enough:
#   VAULT_ADDR=https://vault.urosevicvuk.dev vault login -method=oidc

source "$(dirname "$0")/common.sh"
require_cmd kubectl vault yq jq
require_cluster

stores_file="${REPO_ROOT}/apps/system/security/tenants/secret-stores.yaml"
mapfile -t tenants < <(
  yq -r 'select(.kind == "ClusterSecretStore") | .metadata.name | sub("^vault-"; "")' "${stores_file}"
)
[[ ${#tenants[@]} -gt 0 ]] || die "No vault-<tenant> ClusterSecretStores in ${stores_file}."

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

for tenant in "${tenants[@]}"; do
  [[ "${tenant}" =~ ^[a-z0-9-]+$ ]] || die "Unexpected tenant name '${tenant}'."
  log "Vault policy + role for tenant ${tenant} (kv/${tenant}/*)"
  vault policy write "tenant-${tenant}" - >/dev/null <<EOF
path "kv/data/${tenant}/*" {
  capabilities = ["read"]
}
path "kv/metadata/${tenant}/*" {
  capabilities = ["list", "read"]
}
EOF
  vault write "auth/kubernetes/role/tenant-${tenant}" \
    bound_service_account_names="eso-tenant-${tenant}" \
    bound_service_account_namespaces=external-secrets \
    policies="tenant-${tenant}" \
    ttl=1h >/dev/null
done

log "Done: ${tenants[*]}. Tenant ExternalSecrets reference ClusterSecretStore vault-<tenant>."
