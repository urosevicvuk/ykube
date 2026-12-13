# Backups

Off-site copies in Cloudflare R2 of everything that is **small and
irreplaceable**. Bulk data is deliberately not backed up: the Immich library,
OpenCloud, Harbor's image blobs, Prometheus/Loki/Tempo. Those rely on Ceph's
replicas only; losing the cluster loses them.

No PVC is backed up either. Checked 2026-12-13: n8n's encryption key comes
from Vault and its data lives in Postgres, Forgejo hosts no repositories yet,
and Vaultwarden's volume holds only `rsa_key.pem` (losing it logs everyone
out, nothing more) and an icon cache. Revisit when that changes (Forgejo
hosting original repos, Vaultwarden attachments): VolSync with restic, from
the `ceph-block` CSI snapshots, is the intended tool.

| What | How | Bucket | Schedule | Kept |
|---|---|---|---|---|
| Postgres (all 8 platform CNPG clusters) | Barman Cloud plugin: WAL archiving + base backup | `ykube-postgres` | WAL continuously, base 03:00 UTC | 14 days, point-in-time |
| Vault | CronJob: Raft snapshot → rclone | `ykube-vault` | 02:00 UTC | R2 lifecycle rule (30 days) |
| etcd | RKE2's built-in snapshots (ynix) | `ykube-etcd` | every 6 h | 28 (RKE2) |

Measured 2026-12-12: the nine databases total ~515 MB. Everything together
stays well inside R2's free 10 GB-month, and R2
charges nothing for egress, so a restore costs nothing either.

Where the pieces live:

- `blueprints/components/cnpg-backup-r2/`: the ObjectStore, credentials, ScheduledBackup
  and Cluster patch, pulled into each app with `components:`.
- `apps/system/storage/cloudnative-pg/`: the Barman Cloud plugin.
- `apps/system/security/vault/snapshot-cronjob.yaml` + `bootstrap/scripts/08-vault-snapshots.sh`.
- Alerts: `backups` group in `kube-prometheus-stack/platform-alerts.yaml`.

## Wiring it up (once)

Order matters. A Cluster whose WAL archiving can't reach R2 keeps every WAL
segment on its own (small, SSD) volume, so the credentials and endpoint must
be right **before** Argo syncs the Postgres changes.

### 1. Cloudflare R2

1. **Buckets**: `ykube-postgres`, `ykube-vault`, `ykube-etcd`
   (location hint: Eastern Europe, or whatever is closest).
2. **API token** (R2 → Manage API tokens → Create): permission *Object Read &
   Write*, *Apply to specific buckets only* → the three buckets. One token for
   all of them (what runs here): its Access Key ID and Secret Access Key go
   into both `backup/*` paths in Vault and the etcd config, and Bitwarden
   (shown once). It lands in a Secret in every namespace with a backed-up
   Postgres, and from any of them it can delete every backup, which is what
   the bucket locks (5.) are for. One token per bucket instead narrows a leak
   to one kind of backup.
3. **Account ID**: R2 → Overview. The S3 endpoint is
   `https://<account id>.r2.cloudflarestorage.com`. Not a secret.
4. **Lifecycle rules** (bucket → Settings → Object lifecycle rules), only where
   nothing else manages retention:
   - `ykube-vault`: delete objects after 30 days.
   - `ykube-etcd`: delete after 60 days (a safety net; RKE2 prunes to 28 itself).
   - **Not** on `ykube-postgres`: Barman manages its own retention, and a
     lifecycle rule deleting its files breaks the backup chain.
5. **Bucket lock**, so a stolen token can't wipe recent backups: `ykube-vault` 7 days, `ykube-etcd` 3 days (shorter than
   RKE2's own pruning, which would otherwise fail).

### 2. Vault

`task -d bootstrap vault:secrets` prompts for the two `backup/*` paths
(it skips anything already set). Or by hand:

```bash
vault kv put kv/backup/postgres access-key-id=... secret-access-key=...
vault kv put kv/backup/vault    endpoint=https://<account id>.r2.cloudflarestorage.com \
  access-key-id=... secret-access-key=...
```

Vault snapshots need the unseal keys from `vault-init.json` (Bitwarden);
Postgres backups are plain, protected by the bucket's token.

Then the Vault role for the snapshot CronJob:

```bash
task -d bootstrap vault:snapshots
```

### 3. The one literal in Git

`blueprints/components/cnpg-backup-r2/objectstore.yaml` carries the account ID in
`endpointURL` (the Vault job reads the endpoint from Vault; the
ObjectStore CRD can't). A new Cloudflare account means changing it there.

### 4. Merge and check

Argo syncs the plugin first (a system app), then the apps. Each
CNPG cluster restarts once (replica, then a switchover) when the plugin
sidecar is injected.

```bash
# Postgres: WAL archiving works and the first base backup ran (`immediate`)
kubectl get backups -A
kubectl -n immich get cluster immich-pg -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")]}'

# Vault: run the job now instead of waiting for 02:00
kubectl -n vault create job --from=cronjob/vault-snapshot vault-snapshot-test
kubectl -n vault logs -f job/vault-snapshot-test -c upload

```

Failures alert through ntfy: `CNPGWALArchivingFailing` (critical),
`CNPGBackupTooOld`, `CNPGBackupFailed`, `VaultSnapshotMissing`, and the
default `KubeJobFailed` for a failed snapshot Job.

## etcd (ynix)

The hosts take etcd snapshots every 6 h already (`etcd-snapshot-*` in
`ynix/modules/features/server/rke2.nix`); this adds an off-site copy. In
`rke2Config`:

```nix
etcd-s3 = true;
etcd-s3-endpoint = "<account id>.r2.cloudflarestorage.com"; # no https://
etcd-s3-bucket = "ykube-etcd";
etcd-s3-region = "auto";
etcd-snapshot-compress = true;
```

Credentials as environment variables from sops, never in the Nix store (RKE2
reads `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` for the `etcd-s3-*-key`
flags):

```nix
sops.secrets."rke2/etcd-s3" = {
  sopsFile = ../../../secrets/cluster/etcd-s3.env;  # AWS_ACCESS_KEY_ID=... / AWS_SECRET_ACCESS_KEY=...
  format = "dotenv";
};
systemd.services.rke2-server.serviceConfig.EnvironmentFile =
  config.sops.secrets."rke2/etcd-s3".path;
```

Check with `rke2 etcd-snapshot ls` on a node after the next 6-hour mark: entries
with location `s3://ykube-etcd/...`.

**An etcd snapshot can only be restored with the cluster token**
(`/var/lib/rancher/token`, the same on all nodes): RKE2 encrypts its bootstrap
data, including the Secrets encryption key, with it. Keep the token in
Bitwarden next to `vault-init.json`.

## Restore

### Postgres (CNPG)

Restore into a **new** Cluster (new name, or a new `serverName` for its own
archive). Barman refuses to archive into a folder that already holds the old
timeline, which protects the original backups. In the app's
`cnpg-cluster.yaml`:

```yaml
spec:
  bootstrap:
    recovery:
      source: origin
      # recoveryTarget:
      #   targetTime: "2026-12-12 10:00:00+00"   # point in time; omit = latest
  externalClusters:
    - name: origin
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: r2
          serverName: immich-pg          # the folder to restore FROM
  plugins:
    - name: barman-cloud.cloudnative-pg.io
      isWALArchiver: true
      parameters:
        barmanObjectName: r2
        serverName: immich-pg-2          # archive the new timeline separately
```

(The component's patch sets `plugins` without a `serverName`; during a restore
put the full block in the Cluster and drop the component until done, or patch
`serverName` in.)

### Vault

On a running, initialised, unsealed Vault (on a rebuilt cluster that is a
fresh `vault:init`, whose keys you then throw away):

```bash
rclone copy r2:ykube-vault/vault-<timestamp>.snap .
vault operator raft snapshot restore -force vault-<timestamp>.snap
```

Vault is then the old Vault, sealed: unseal it with the **old** keys from
Bitwarden (`task -d bootstrap vault:unseal` with the old `vault-init.json`).

### etcd

Whole-cluster rollback; read RKE2's "Restoring a snapshot from S3" first.
On one server, with RKE2 stopped on all three:

```bash
rke2 server --cluster-reset \
  --etcd-s3 --etcd-s3-bucket=ykube-etcd --etcd-s3-endpoint=<account id>.r2.cloudflarestorage.com \
  --etcd-s3-region=auto --cluster-reset-restore-path=<snapshot name> \
  --token="$(cat /var/lib/rancher/token)"
```

Then wipe `/var/lib/rancher/rke2/server/db` on the other two and start them
so they rejoin.

## Tenants

A tenant's databases live in its own repo, so its backups do too, but the
bucket and credentials are the platform's to hand out:

1. Create a bucket `ykube-tenant-<tenant>` and a token scoped to it.
2. `vault kv put tenants/<tenant>/backup/r2 access-key-id=... secret-access-key=...`
   (under the tenant's prefix, readable through its `vault-<tenant>` store).
3. In the tenant repo: an ExternalSecret from `vault-<tenant>`, an ObjectStore
   pointing at the tenant's bucket, the `plugins:` block on its Cluster and a
   ScheduledBackup, the same shape as `blueprints/components/cnpg-backup-r2/`.

One bucket per tenant: no tenant token can read another tenant's dumps, and
the bucket's size is that tenant's share of the R2 bill.
