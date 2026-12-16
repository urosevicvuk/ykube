# ykube

GitOps source of truth for a small professional Kubernetes platform - built
to host workloads and services for multiple companies and domains under one cluster,
with tenant isolation, observability, and a clean public surface.

Runs on **RKE2** (CIS profile) on three bare-metal **NixOS** hosts, firelink1-3:
every host is a control plane, etcd member and worker. The hosts are joined
by a 25G full mesh (direct DAC cables, one L2 segment with spanning tree),
and **Rook-Ceph** provides block and S3 storage on their raw disks. The hosts
are declared in [`ynix`](https://github.com/urosevicvuk/ynix)
(`modules/features/server/`); the cluster bootstrap, its runbooks and the
original rebuild plan live in [`bootstrap/`](bootstrap/README.md).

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
            │  tenant-onboarding      │    envelope per tenant dir     │
            │  (+ one per tenant,     │    (blueprints/charts/tenant)  │
            │   from its envelope)    │                                │
            └─────────────────────────┴────────────────────────────────┘
                                      │
            ┌─────────────────────────▼────────────────────────────────┐
            │   Generated Applications, isolated by AppProject.        │
            │   Platform apps: a kustomization wrapping a Helm chart   │
            │   (helmCharts:) plus per-app resources. Tenant apps:     │
            │   from the tenant's repo, synced AS the tenant's         │
            │   `deployer` (sync impersonation, tenants/README.md).    │
            └──────────────────────────────────────────────────────────┘
```

## Layout

```
ykube/
├── root/                     # Argo CD itself (self-managed, sync impersonation) + what it needs to find the rest
│   ├── projects/             #   AppProjects: default (root), system, homelab, tenant-onboarding
│   └── appsets/              #   ApplicationSets: system, homelab, tenants
├── apps/                     # what the PLATFORM runs
│   ├── system/               #   cluster plumbing + shared services (one AppProject, one AppSet)
│   │   ├── security/         #     vault, external-secrets, authentik, kyverno, tenant-guardrails
│   │   ├── storage/          #     rook-ceph (block + S3), cloudnative-pg (+ barman plugin), dragonfly-operator
│   │   ├── networking/       #     cilium, cert-manager, external-dns, cloudflared, envoy (+ gateway-external, gateway-internal), tailscale-operator
│   │   ├── platform/         #     harbor, forgejo, tangled (knot), attic, bonfire (NixOS VM pool: Nix remote builders), argo-workflows, argo-events
│   │   ├── observability/    #     kube-prometheus-stack, loki, alloy, tempo, pyroscope
│   │   └── virtualization/   #     kubevirt, cdi (VMs as pods; disks on Ceph, live migration)
│   ├── homelab/              #   personal apps on urosevicvuk.dev (excalidraw, opencloud, stirling-pdf, ...)
│   └── archive/              #   parked apps, not deployed (tetragon: see its kustomization for how to bring it back)
├── tenants/                  # what each TENANT gets: <name>/tenant.yaml (+ <name>/apps/ when hosted here); README = the model
├── blueprints/               # building blocks, never deployed on their own
│   ├── charts/tenant/        #   the tenant envelope (Helm), with its boundary tests (tests/, kind)
│   └── components/           #   kustomize Components (cnpg-backup-r2)
├── bootstrap/                # cluster bootstrap (Taskfile stages 00-08) + runbooks: README, INSTALL, BACKUPS, PLAN
├── flake.nix                 # dev shell: kubectl, helm, kustomize, argocd, cilium, hubble, vault, shellcheck
└── renovate.json             # PR-only, no automerge
```

