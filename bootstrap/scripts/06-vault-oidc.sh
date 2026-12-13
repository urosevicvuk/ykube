#!/usr/bin/env bash
# 06-vault-oidc.sh — let people log in to Vault with authentik. Members of the
# authentik group ykube-admins get the ykube-admin policy (everything); the
# root token stays the way in when authentik is down. Safe to re-run.
#
# Needs authentik reachable at https://auth.urosevicvuk.dev with the `vault`
# client from apps/system/security/authentik/blueprints.yaml applied, since
# Vault checks the discovery URL when the config is written.

source "$(dirname "$0")/common.sh"
require_cmd kubectl vault jq curl
require_cluster
[[ -f "${VAULT_INIT_FILE}" ]] || die "${VAULT_INIT_FILE} is missing."

export VAULT_ADDR="http://127.0.0.1:8200"
VAULT_TOKEN="$(jq -r .root_token "${VAULT_INIT_FILE}")"
export VAULT_TOKEN

log "Port-forwarding to the active Vault replica"
kubectl -n vault port-forward svc/vault-active 8200:8200 >/dev/null 2>&1 &
pf_pid=$!
trap 'kill "${pf_pid}" 2>/dev/null || true' EXIT
for _ in $(seq 1 20); do
  vault status >/dev/null 2>&1 && break
  sleep 1
done
vault status >/dev/null || die "Vault is not reachable/unsealed through the port-forward."

issuer="https://auth.urosevicvuk.dev/application/o/vault/"
curl -fsS "${issuer}.well-known/openid-configuration" >/dev/null ||
  die "authentik's vault client is not reachable at ${issuer} yet."

log "auth/oidc"
vault auth list -format=json | jq -e '."oidc/"' >/dev/null || vault auth enable oidc
vault write auth/oidc/config \
  oidc_discovery_url="${issuer}" \
  oidc_client_id=vault \
  oidc_client_secret="$(vault kv get -field=vault kv/authentik/oidc)" \
  default_role=authentik >/dev/null

vault write auth/oidc/role/authentik \
  role_type=oidc \
  user_claim=preferred_username \
  groups_claim=groups \
  oidc_scopes=openid,profile,email \
  allowed_redirect_uris=https://vault.urosevicvuk.dev/ui/vault/auth/oidc/oidc/callback \
  allowed_redirect_uris=http://localhost:8250/oidc/callback \
  token_policies=default \
  token_ttl=8h >/dev/null

log "policy ykube-admin + external group ykube-admins"
vault policy write ykube-admin - >/dev/null <<'EOF'
path "*" {
  capabilities = ["create", "read", "update", "patch", "delete", "list", "sudo"]
}
EOF
vault write identity/group name=ykube-admins type=external policies=ykube-admin >/dev/null
group_id="$(vault read -field=id identity/group/name/ykube-admins)"
accessor="$(vault auth list -format=json | jq -r '."oidc/".accessor')"
if [[ "$(vault read -format=json identity/group/name/ykube-admins | jq -r '.data.alias.name // empty')" != ykube-admins ]]; then
  vault write identity/group-alias name=ykube-admins mount_accessor="${accessor}" canonical_id="${group_id}" >/dev/null
fi

log "Done. Vault UI: method OIDC, role empty (default), Sign in with OIDC Provider."
log "  CLI: vault login -method=oidc"
