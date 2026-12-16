#!/usr/bin/env bash
# 05-vault-secrets.sh — write the bootstrap secrets every ExternalSecret in the
# repo reads (kv/*). Interactive; skips paths that already exist.
#
# Covers every `remoteRef.key` / `dataFrom.extract.key` under apps/ and root/
# as of 2026-12-16. Add a block here when a new ExternalSecret lands.
#
# MIGRATING FROM firelink: some values must be COPIED, not regenerated, or the
# data they protect becomes unreadable. Read them from firelink's Vault first:
#   vault kv get -format=json kv/n8n/encryption            (n8n credentials)
#   vault kv get -format=json kv/opencloud/service-account (OpenCloud config)
#   vault kv get -format=json kv/vaultwarden/admin
#   vault kv get -format=json kv/harbor/registry-secret
# and paste them when prompted. Everything else can be fresh.

source "$(dirname "$0")/common.sh"
require_cmd kubectl vault jq openssl
require_cluster
# Token: the root token from vault-init.json (~/.local/share/ykube) if that file is here (the
# first run, right after vault:init), otherwise your own login, like the other
# Vault scripts: ykube-admins get full rights through authentik (06-vault-oidc.sh):
#   VAULT_ADDR=https://vault.urosevicvuk.dev vault login -method=oidc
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

prompt_secret() {
  local value
  read -r -s -p "$1: " value
  echo >&2
  printf '%s' "${value}"
}
prompt_value() {
  local value
  read -r -p "$1: " value
  printf '%s' "${value}"
}
kv_exists() { vault kv get -format=json "$1" >/dev/null 2>&1; }
section() {
  log "kv/$1"
  if kv_exists "kv/$1"; then
    warn "  already set — skipping"
    return 1
  fi
}

# --- Networking ---------------------------------------------------------

if section cert-manager/cloudflare-api-token; then
  vault kv put kv/cert-manager/cloudflare-api-token \
    api-token="$(prompt_secret '  Cloudflare API token for cert-manager DNS-01 (Zone:Read + DNS:Edit)')"
fi

if section external-dns/cloudflare-api-token; then
  vault kv put kv/external-dns/cloudflare-api-token \
    api-token="$(prompt_secret '  Cloudflare API token for external-dns (same or a separate token)')"
fi

if section cloudflared/credentials; then
  path="$(prompt_value '  Path to the cloudflared tunnel credentials JSON (~/.cloudflared/<tunnel-id>.json)')"
  path="${path/#\~/$HOME}"  # read does not expand ~
  [[ -f "${path}" ]] || die "File not found: ${path}"
  vault kv put kv/cloudflared/credentials credentials.json="@${path}"
fi

if section tailscale/operator-oauth; then
  log "  Tailscale admin console -> Settings -> Trust credentials (OAuth client), scopes per"
  log "  apps/system/networking/tailscale-operator/secrets.yaml"
  vault kv put kv/tailscale/operator-oauth \
    client_id="$(prompt_value '  client_id')" \
    client_secret="$(prompt_secret '  client_secret')"
fi

# --- Platform -----------------------------------------------------------

if section argocd/webhook; then
  secret="$(prompt_secret '  GitHub webhook secret used by the repo webhooks (empty = generate)')"
  [[ -n "${secret}" ]] || secret="$(openssl rand -hex 32)"
  vault kv put kv/argocd/webhook github-secret="${secret}"
  log "  set the same value as the secret of each GitHub repo webhook (ykube, morelrs/infra)"
fi

if section argocd/repos/morel-infra; then
  vault kv put kv/argocd/repos/morel-infra \
    username="$(prompt_value '  Git username for morelrs/infra (e.g. morel-argocd)')" \
    password="$(prompt_secret '  Fine-grained PAT, Contents: read on morelrs/infra')"
fi

if section grafana/admin; then
  vault kv put kv/grafana/admin admin-user=admin \
    admin-password="$(prompt_secret '  Grafana admin password')"
fi

if section forgejo/admin; then
  vault kv put kv/forgejo/admin \
    username="$(prompt_value '  Forgejo admin username')" \
    email="$(prompt_value '  Forgejo admin email')" \
    password="$(prompt_secret '  Forgejo admin password')"
fi

if section tangled/knot; then
  log "  Your atproto DID: tangled.org or bsky.app -> Settings, or"
  log "  curl -s 'https://bsky.social/xrpc/com.atproto.identity.resolveHandle?handle=<handle>'"
  vault kv put kv/tangled/knot \
    owner-did="$(prompt_value '  Knot owner DID (did:plc:...)')" \
    contact-email="$(prompt_value '  Contact email the knot publishes')" \
    master-key="$(openssl rand -base64 32)"
fi

if section tangled/atcr; then
  log "  atcr.io pulls need an atproto login: your handle + an app password"
  log "  (bsky.app or tangled.org -> Settings -> App passwords)."
  vault kv put kv/tangled/atcr \
    username="$(prompt_value '  atproto handle')" \
    app-password="$(prompt_secret '  App password')"
fi

# The bonfire pool's shared SSH host key. Its public half goes into ynix
# (known_hosts for remote builds and deploys); printed below.
if section bonfire/ssh; then
  tmpkey="$(mktemp -d)"
  ssh-keygen -q -t ed25519 -N '' -C bonfire -f "${tmpkey}/key"
  vault kv put kv/bonfire/ssh \
    ssh-host-key="$(cat "${tmpkey}/key")" \
    ssh-host-key-pub="$(cat "${tmpkey}/key.pub")"
  log "  bonfire public host key (for ynix): $(cat "${tmpkey}/key.pub")"
  rm -rf "${tmpkey}"
fi

# The bonfire pool pushes what it builds to attic's `ynix` cache. Attic makes
# the token itself (it holds the signing key, kv/attic/jwt):
#   kubectl -n attic exec deploy/attic -- atticadm -f /etc/attic/server.toml \
#     make-token --sub bonfire --validity 10y --pull ynix --push ynix
if section bonfire/attic; then
  vault kv put kv/bonfire/attic \
    token="$(prompt_secret '  attic token for bonfire (push+pull ynix; command above)')"
fi

if section harbor/admin; then
  vault kv put kv/harbor/admin password="$(prompt_secret '  Harbor admin password')"
fi

if section harbor/registry-secret; then
  if [[ "$(prompt_value '  Generate fresh Harbor internal secrets? [Y/n] (n = paste firelink values)')" =~ ^[Nn] ]]; then
    vault kv put kv/harbor/registry-secret \
      secret="$(prompt_secret '  secret')" core="$(prompt_secret '  core')" jobservice="$(prompt_secret '  jobservice')"
  else
    vault kv put kv/harbor/registry-secret \
      secret="$(openssl rand -hex 32)" core="$(openssl rand -hex 32)" jobservice="$(openssl rand -hex 32)"
  fi
fi

# --- Security -----------------------------------------------------------

if section authentik/core; then
  log "  The secret key is generated; never change it once authentik has started."
  log "  The bootstrap pair becomes the akadmin login on the first start only."
  vault kv put kv/authentik/core \
    secret-key="$(openssl rand -base64 60 | tr -d '\n')" \
    bootstrap-email="$(prompt_value '  akadmin email')" \
    bootstrap-password="$(prompt_secret '  akadmin password (store it in Vaultwarden)')"
fi

# One random secret per OIDC client in apps/system/security/authentik/
# blueprints.yaml; both authentik and the app read it from here. Nothing to
# type or keep: a missing client is generated, existing ones are left alone.
log "kv/authentik/oidc"
oidc_clients=(argocd grafana argo-workflows harbor vault forgejo immich romm filebrowser)
oidc_existing="$(vault kv get -format=json kv/authentik/oidc 2>/dev/null | jq -r '.data.data | keys[]' || true)"
oidc_new=()
for client in "${oidc_clients[@]}"; do
  grep -qx -- "${client}" <<<"${oidc_existing}" || oidc_new+=("${client}=$(openssl rand -hex 32)")
done
if ((${#oidc_new[@]} == 0)); then
  warn "  every client already has a secret — skipping"
elif [[ -n "${oidc_existing}" ]]; then
  vault kv patch kv/authentik/oidc "${oidc_new[@]}" >/dev/null
  log "  generated: ${oidc_new[*]%%=*}"
else
  vault kv put kv/authentik/oidc "${oidc_new[@]}" >/dev/null
  log "  generated: ${oidc_new[*]%%=*}"
fi

# --- Homelab ------------------------------------------------------------

if section n8n/encryption; then
  warn "  MIGRATING: paste firelink's key, or every stored n8n credential becomes unreadable."
  key="$(prompt_secret '  N8N encryption key (empty = generate, ONLY for a fresh n8n)')"
  [[ -n "${key}" ]] || key="$(openssl rand -hex 32)"
  vault kv put kv/n8n/encryption key="${key}"
fi

if section opencloud/service-account; then
  warn "  MIGRATING: paste firelink's id/secret (they're written into OpenCloud's config)."
  id="$(prompt_value '  Service account id (empty = generate, ONLY for a fresh OpenCloud)')"
  if [[ -z "${id}" ]]; then
    id="$(cat /proc/sys/kernel/random/uuid)"
    secret="$(openssl rand -hex 32)"
  else
    secret="$(prompt_secret '  Service account secret')"
  fi
  vault kv put kv/opencloud/service-account id="${id}" secret="${secret}"
fi

if section vaultwarden/admin; then
  log "  An argon2 hash: docker run --rm -it vaultwarden/server /vaultwarden hash"
  # shellcheck disable=SC2016  # literal $argon2id$ in the prompt
  vault kv put kv/vaultwarden/admin token="$(prompt_secret '  Vaultwarden admin token hash ($argon2id$...)')"
fi

if section romm/auth; then
  vault kv put kv/romm/auth secret-key="$(openssl rand -hex 32)"
fi

if section romm/metadata; then
  log "  Optional; leave any of them empty (add later with: vault kv patch kv/romm/metadata KEY=...)."
  log "  IGDB: a Twitch developer app (dev.twitch.tv/console). ScreenScraper: a screenscraper.fr account."
  vault kv put kv/romm/metadata \
    IGDB_CLIENT_ID="$(prompt_value '  IGDB client ID')" \
    IGDB_CLIENT_SECRET="$(prompt_secret '  IGDB client secret')" \
    SCREENSCRAPER_USER="$(prompt_value '  ScreenScraper username')" \
    SCREENSCRAPER_PASSWORD="$(prompt_secret '  ScreenScraper password')"
fi

# --- Backups (bootstrap/BACKUPS.md) ------------------------------------------
# An R2 API token with "Object Read & Write" on the backup buckets: one for all
# of them (enable the bucket locks then, bootstrap/BACKUPS.md), or one per
# bucket so a leak reaches one kind of backup. Endpoint:
# https://<account id>.r2.cloudflarestorage.com (R2 -> Overview).

if section backup/postgres; then
  vault kv put kv/backup/postgres \
    access-key-id="$(prompt_value '  R2 Access Key ID (bucket ykube-postgres)')" \
    secret-access-key="$(prompt_secret '  R2 Secret Access Key')"
fi

if section backup/vault; then
  vault kv put kv/backup/vault \
    endpoint="$(prompt_value '  R2 endpoint (https://<account id>.r2.cloudflarestorage.com)')" \
    access-key-id="$(prompt_value '  R2 Access Key ID (bucket ykube-vault)')" \
    secret-access-key="$(prompt_secret '  R2 Secret Access Key')"
fi

log "Done. ExternalSecrets refresh within a minute:"
log "  kubectl get externalsecrets -A"
