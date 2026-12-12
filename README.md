# ykube

GitOps source of truth for a small professional Kubernetes platform - built
to host workloads and services for multiple companies and domains under one cluster,
with tenant isolation, observability, and a clean public surface.

Runs on **RKE2** (CIS profile) on three bare-metal **NixOS** hosts, kiln1-3:
every host is a control plane, etcd member and worker. The hosts are joined
by a 25G full mesh (direct DAC cables, one L2 segment with spanning tree),
and **Rook-Ceph** provides block and S3 storage on their raw disks. The hosts
are declared in [`ynix`](https://github.com/urosevicvuk/ynix)
(`modules/features/kiln/`); the cluster bootstrap and the plan live in
[`seed/rke2/`](seed/rke2/README.md). The live cluster is still the
single-node k3s on the NixOS host `firelink` ([`seed/k3s/`](seed/k3s/README.md))
until the migration; the abandoned Proxmox + Talos design is in `seed/talos/`
until it is deleted.

ArgoCD reconciles everything in this repo into the cluster; nothing is
applied imperatively after the initial bootstrap.

```
            ┌──────────────────────────────────────────────────────────┐
            │                root/app-of-apps.yaml                     │
            │       (one-shot kubectl apply, default proj; also        │
            │        renders the argo-cd chart — self-managed)         │
            └─────────────────────────┬────────────────────────────────┘
                                      │ creates
            ┌─────────────────────────┼────────────────────────────────┐
            │  AppProjects            │  ApplicationSets               │
            │  default (root) ·       │  system · homelab              │
            │  system · homelab ·     │  tenants → tenant-<name>, one  │
            │  tenant-onboarding ·    │    envelope per tenants/*.yaml │
            │  morel (legacy)         │    (charts/tenant)             │
            └─────────────────────────┴────────────────────────────────┘
                                      │
            ┌─────────────────────────▼────────────────────────────────┐
            │   Generated Applications, isolated by AppProject.        │
            │   Platform apps: a kustomization wrapping a Helm chart   │
            │   (helmCharts:) plus per-app resources. Tenant apps:     │
            │   from the tenant's repo, synced AS the tenant's         │
            │   `deployer` (sync impersonation, docs/tenants.md).      │
            └──────────────────────────────────────────────────────────┘
```

## Layout

```
ykube/
├── root/                     # app-of-apps source: argo-cd chart (+ sync impersonation) + aggregator + argocd HTTPRoute
├── projects/                 # platform AppProjects: default (root), system, homelab, tenant-onboarding; morel (legacy)
├── appsets/                  # platform ApplicationSets: system, homelab, tenants; morel (legacy)
├── charts/tenant/            # the tenant envelope (Helm): namespaces, AppProject, AppSet, deployer, store, domains
├── tenants/                  # one file per tenant: raf, ofnir, eko-servis (docs/tenants.md)
├── apps/
│   ├── system/               # cluster plumbing + shared services (one AppProject, one AppSet)
│   │   ├── security/         # vault, external-secrets, authentik, kyverno, tenants (tenant guardrails)
│   │   ├── storage/          # rook-ceph (block + S3), cloudnative-pg (+ barman plugin), dragonfly-operator
│   │   ├── networking/       # cilium (+ cluster-policies), cert-manager, external-dns, cloudflared, envoy (+ gateway-external, gateway-internal), tailscale-operator
│   │   ├── platform/         # harbor, forgejo, attic, argo-workflows, argo-events
│   │   └── observability/    # kube-prometheus-stack, loki, alloy, tempo, pyroscope
│   ├── homelab/              # personal apps on urosevicvuk.dev (excalidraw, opencloud, stirling-pdf, ...)
│   └── raf/, ofnir/, eko-servis/   # workloads of tenants hosted in this repo (apps/<tenant>/<app>/)
├── components/               # kustomize Components shared by apps (cnpg-backup-r2)
├── tests/tenant-boundary/    # proves the tenant boundary on a throwaway kind cluster (CI)
├── docs/                     # backups.md (R2 backups, restore), tenants.md (tenant model, onboarding)
├── seed/rke2/                # RKE2 cluster bootstrap (Taskfile stages 00-08) + PLAN.md
├── seed/k3s/                 # old k3s/firelink (NixOS) bootstrap
├── flake.nix                 # dev shell: kubectl, helm, kustomize, argocd, cilium, hubble, vault, shellcheck
└── renovate.json             # PR-only, no automerge
```

