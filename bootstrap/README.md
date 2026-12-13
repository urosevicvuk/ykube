# bootstrap/

Bootstrap for the RKE2 cluster on **kiln1-3** (bare-metal NixOS). Takes it
from "three RKE2 servers up, nodes NotReady" to "Argo CD reconciling this
repo, Vault unsealed". The why and the phases are in [`PLAN.md`](PLAN.md);
this file is the runbook. First install, from a NixOS USB stick to a running
cluster, step by step: [`INSTALL.md`](INSTALL.md).

The hosts themselves (OS, network, RKE2, keepalived, fans) are declared in
`ynix` (`modules/features/kiln/`, `modules/hosts/kilnN/`,
`modules/sites/office.nix`). Nothing here touches them.

## Prerequisites

- Dev shell: `nix develop` (kubectl, helm, yq, jq, vault, task, cilium, ...).
- SSH to the nodes as your user, with sudo (the kubeconfig is root-only).
- The API VIP from `ynix/modules/sites/office.nix` (`ykube.cluster.lan.apiVip`).

## 1. Hosts (in ynix, once per host)

Full procedure (ISO, facts, cable checks, host keys, install order, setting
the password): [`INSTALL.md`](INSTALL.md) steps 0–7. Short form:

```bash
cd ~/Projects/urosevicvuk/ynix

# Facts: NIC MACs/PCI paths and disk IDs, from any live Linux on the box
ssh root@<host> 'bash -s' < modules/features/kiln/_collect-facts.sh
# -> fill in modules/hosts/kilnN/configuration.nix, set ykube.node.factsVerified = true

# SSH host key, pre-generated so sops can encrypt the cluster token to it
# (full steps: secrets/kiln/README.md)

nix build .#checks.x86_64-linux.kiln-hosts      # all three evaluate
nixos-anywhere --flake .#kilnN --extra-files /tmp/kilnN root@<host>
```

Install kiln1 first: it's `bootstrapNode` and creates the cluster. kiln2 and
kiln3 join through the VIP as soon as they boot. Then set
`ykube.cluster.bootstrapNode = null` in `office.nix` and redeploy kiln1 (a
bootstrap node that lost its etcd would otherwise start a second, empty
cluster).

On a host (as root; `KUBECONFIG`, `CRI_CONFIG_FILE` and `ETCDCTL_*` are preset):

```bash
kubectl get nodes -o wide          # 3 nodes, NotReady until Cilium
crictl ps                          # etcd, kube-apiserver, -scheduler, -controller-manager
etcdctl member list                # 3 members on 10.10.0.x
bridge link show                   # mesh: one port blocking across the three hosts
journalctl -u kiln-fanctl -f       # M5 fans
```

## 2. Cluster bootstrap (from the workstation)

```bash
nix develop
API_VIP=192.168.1.10 task -d bootstrap kubeconfig   # -> ~/.local/share/ykube/kubeconfig.yaml
task -d bootstrap cluster:bootstrap                 # stages 01 -> 05
task -d bootstrap check                             # exit checks
```

| Task | Stage | What it does |
|---|---|---|
| `kubeconfig` | 00 | Copies `/etc/rancher/rke2/rke2.yaml` off a node (sudo), points it at the VIP, context `ykube`. |
| `crds` | 01 | Gateway API + Envoy Gateway CRDs (version from the envoy kustomization) and Prometheus Operator CRDs (version = kube-prometheus-stack's appVersion). |
| `cilium` | 02 | Installs Cilium with the chart version and `values.yaml` Argo reconciles; waits for nodes Ready; applies the LB pool, L2 policy and kube-system policy. |
| `argocd` | 03 | Installs Argo CD from `root/` and applies `root/app-of-apps.yaml`. GitOps from here. |
| `vault:init` | 04 | Waits for Vault (Argo deploys it), `operator init` (5 keys, threshold 3) into `vault-init.json (~/.local/share/ykube)`, unseals all three replicas, enables kv-v2 + Kubernetes auth + the external-secrets role. |
| `vault:secrets` | 05 | Prompts for every bootstrap secret the repo's ExternalSecrets read. When migrating from firelink, paste the values it marks as must-copy. |

**Back up `~/.local/share/ykube/vault-init.json` to Bitwarden immediately.**
Without it a sealed Vault can't be opened again. Local secrets (that file,
the kubeconfig, Vault exports) live in `~/.local/share/ykube`, outside the
repo (`YKUBE_SECRETS_DIR` overrides it): a git-ignored file inside the working
tree was once deleted by a branch switch, with the only copy of the keys.

Each stage is idempotent; re-run any of them. Cilium and Argo CD are
installed once and then owned by Argo CD (upgrades go through Git).

## Day 2

```bash
task -d bootstrap vault:status     # after reboots
task -d bootstrap vault:unseal     # replicas come back sealed (no auto-unseal)
task -d bootstrap check
```

Rolling host updates, Kubernetes upgrades and backups: `PLAN.md` →
*Operations*.

## Rebuilding Vault (unseal keys lost)

Without the unseal keys a running Vault keeps working, but any replica that
restarts comes back sealed for good, and nothing (new root token, rekey,
auto-unseal) can be done. Rebuild it **while it is still unsealed**: carry the
secrets over, re-initialise with new keys, recreate the configuration from
these scripts. Apps keep running throughout (their Kubernetes Secrets stay);
only ExternalSecret refreshes pause, for the minutes Vault is empty. Until it
is done: no node reboots or drains.

Everything below runs with your authentik login until step 4, then with the
new root token, which the scripts pick up from `vault-init.json`.

```bash
export VAULT_ADDR=https://vault.urosevicvuk.dev && vault login -method=oidc

# 1. Export every secret (kv/, tenants/) to ~/.local/share/ykube/vault-export-<ts>.json (0600)
task -d bootstrap vault:export

# 2. Wipe: delete the three raft volumes. Each PVC finishes deleting once its
#    pod is gone; the StatefulSet then needs its pods deleted once more to
#    create fresh volumes.
kubectl -n vault delete pvc data-vault-0 data-vault-1 data-vault-2 --wait=false
kubectl -n vault delete pod vault-0 vault-1 vault-2
kubectl -n vault wait --for=delete pvc/data-vault-0 pvc/data-vault-1 pvc/data-vault-2 --timeout=5m
kubectl -n vault delete pod vault-0 vault-1 vault-2
kubectl -n vault get pods,pvc      # 3 pods Running 0/1 (uninitialised), 3 new PVCs Bound

# 3. New Vault: init + unseal + kv/, kubernetes auth, ESO role
unset VAULT_ADDR VAULT_TOKEN     # from here: port-forward + the new root token
task -d bootstrap vault:init
#    -> ~/.local/share/ykube/vault-init.json: into Bitwarden NOW, before anything else.

# 4. The secrets, then the configuration that depends on them
task -d bootstrap vault:import -- ~/.local/share/ykube/vault-export-<ts>.json
task -d bootstrap vault:oidc        # needs kv/authentik/oidc, imported above
task -d bootstrap vault:tenants
task -d bootstrap vault:snapshots

# 5. Everything reading Vault again
kubectl annotate externalsecrets -A --all force-sync="$(date +%s)" --overwrite
kubectl get clustersecretstores    # all Valid
kubectl get externalsecrets -A     # all SecretSynced / Ready
VAULT_ADDR=https://vault.urosevicvuk.dev vault login -method=oidc   # your login works
kubectl -n vault create job --from=cronjob/vault-snapshot vault-snapshot-check

# 6. Delete the export (every secret in plain text)
shred -u ~/.local/share/ykube/vault-export-*.json
```

Expect `VaultNoActiveLeader` / `VaultReplicaNotReady` alerts and a Degraded
`security-vault` app between steps 2 and 3. The old raft data is destroyed in
step 2; it was unreadable without the old keys anyway.
