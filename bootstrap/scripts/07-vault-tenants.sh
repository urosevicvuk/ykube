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
# For every tenant with a secret store (tenants/*/tenant.yaml with `vault` not set to
# false, plus the legacy stores in apps/system/security/tenants/secret-stores.yaml
# until morel moves into blueprints/charts/tenant), writes
#   policy tenant-<tenant>: read tenants/<tenant>/* and nothing else
#   role   auth/kubernetes/role/tenant-<tenant>: bound to the ServiceAccount
#          external-secrets/eso-tenant-<tenant> that the store logs in with
# and enables the `tenants/` mount if it isn't there yet.
#
# Migration from the old layout (tenant secrets under kv/<tenant>/): every
# secret still under kv/<tenant>/ that doesn't exist yet under
# tenants/<tenant>/ is copied across (latest version only). Nothing is
# deleted; once the tenant's ExternalSecrets are Ready on the new store,
# remove the old copies by hand:
#   vault kv metadata delete kv/<tenant>/<path>   (per secret)
# The tenant's ExternalSecrets don't change: their keys (`morel/smtp-creds`)
# are relative to the store's mount, which is now `tenants`.
#
# The tenant list comes from those files, so adding a tenant there and
# re-running this is the whole Vault side. Safe to re-run.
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
  {
    for t in "${REPO_ROOT}"/tenants/*/tenant.yaml; do
      yq -r 'select(.vault != false) | .name' "${t}"
    done
    yq -r 'select(.kind == "ClusterSecretStore") | .metadata.name | sub("^vault-"; "")' "${stores_file}"
  } | sort -u
)
[[ ${#tenants[@]} -gt 0 ]] || die "No tenants found in tenants/*/tenant.yaml or ${stores_file}."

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

log "KV v2 mount tenants/"
vault secrets list -format=json | jq -e '."tenants/"' >/dev/null ||
  vault secrets enable -path=tenants -description="Tenant secrets, one folder per tenant" kv-v2

# Every secret path under <mount>/<prefix>, recursively (folders end in /).
list_secrets() {
  local mount="$1" prefix="$2" entry
  vault kv list -format=json "${mount}/${prefix}" 2>/dev/null | jq -r '.[]' |
    while read -r entry; do
      if [[ "${entry}" == */ ]]; then
        list_secrets "${mount}" "${prefix}${entry}"
      else
        echo "${prefix}${entry}"
      fi
    done
}

for tenant in "${tenants[@]}"; do
  [[ "${tenant}" =~ ^[a-z0-9-]+$ ]] || die "Unexpected tenant name '${tenant}'."

  log "Vault policy + role for tenant ${tenant} (tenants/${tenant}/*)"
  vault policy write "tenant-${tenant}" - >/dev/null <<EOF
path "tenants/data/${tenant}/*" {
  capabilities = ["read"]
}
path "tenants/metadata/${tenant}/*" {
  capabilities = ["list", "read"]
}
EOF
  vault write "auth/kubernetes/role/tenant-${tenant}" \
    bound_service_account_names="eso-tenant-${tenant}" \
    bound_service_account_namespaces=external-secrets \
    policies="tenant-${tenant}" \
    ttl=1h >/dev/null

  mapfile -t old < <(list_secrets kv "${tenant}/")
  for path in "${old[@]}"; do
    if vault kv get "tenants/${path}" >/dev/null 2>&1; then
      continue
    fi
    log "  copy kv/${path} -> tenants/${path}"
    vault kv get -format=json "kv/${path}" | jq '.data.data' |
      vault kv put "tenants/${path}" - >/dev/null
  done
  if [[ ${#old[@]} -gt 0 ]]; then
    warn "  ${#old[@]} secret(s) still under kv/${tenant}/. Delete them once the tenant's ExternalSecrets are Ready:"
    warn "    kubectl get externalsecrets -A | grep ${tenant}"
  fi
done

log "Done: ${tenants[*]}. Tenant ExternalSecrets reference ClusterSecretStore vault-<tenant> (mount tenants/)."
