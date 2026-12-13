#!/usr/bin/env bash
# 07-vault-tenants.sh — the Vault half of each tenant's ClusterSecretStore.
#
# Tenant secrets live in their own KV v2 mount, `tenants/`, one folder per
# tenant (tenants/morel/...), apart from the platform's `kv/` mount. A tenant
# name can then never collide with a platform path: with both in `kv/`, a
# tenant called `harbor` would have been granted kv/harbor/*, Harbor's own
# secrets. The external-secrets role (platform) can't read `tenants/`, and a
# tenant role can't read `kv/`.
#
# For every tenant with a secret store (tenants/*/tenant.yaml with `vault` not
# set to false), writes
#   policy tenant-<tenant>: read tenants/<tenant>/* and nothing else
#   role   auth/kubernetes/role/tenant-<tenant>: bound to the ServiceAccount
#          external-secrets/eso-tenant-<tenant> that the store logs in with
# and enables the `tenants/` mount if it isn't there yet.
#
# The tenant list comes from tenants/, so adding a tenant there and
# re-running this is the whole Vault side. Safe to re-run. (Tenant secrets
# themselves go in with `vault kv put tenants/<tenant>/<name> ...`.)
#
# Vault and token: see vault_connect in common.sh (the root token from
# vault-init.json if present, else your login:
#   VAULT_ADDR=https://vault.urosevicvuk.dev vault login -method=oidc).

source "$(dirname "$0")/common.sh"
require_cmd vault yq jq

mapfile -t tenants < <(
  for t in "${REPO_ROOT}"/tenants/*/tenant.yaml; do
    yq -r 'select(.vault != false) | .name' "${t}"
  done | sort -u
)
[[ ${#tenants[@]} -gt 0 ]] || die "No tenants with a secret store in tenants/*/tenant.yaml."

vault_connect

log "KV v2 mount tenants/"
vault secrets list -format=json | jq -e '."tenants/"' >/dev/null ||
  vault secrets enable -path=tenants -description="Tenant secrets, one folder per tenant" kv-v2

for tenant in "${tenants[@]}"; do
  [[ "${tenant}" =~ ^[a-z0-9-]+$ ]] || die "Unexpected tenant name '${tenant}'."

  log "Vault policy + role for tenant ${tenant} (tenants/${tenant}/*)"
  vault policy write "tenant-${tenant}" - >/dev/null <<POLICY
path "tenants/data/${tenant}/*" {
  capabilities = ["read"]
}
path "tenants/metadata/${tenant}/*" {
  capabilities = ["list", "read"]
}
POLICY
  vault write "auth/kubernetes/role/tenant-${tenant}" \
    bound_service_account_names="eso-tenant-${tenant}" \
    bound_service_account_namespaces=external-secrets \
    policies="tenant-${tenant}" \
    ttl=1h >/dev/null
done

log "Done: ${tenants[*]}. Tenant ExternalSecrets reference ClusterSecretStore vault-<tenant> (mount tenants/)."
