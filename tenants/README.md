# Tenants

A **tenant** is someone whose workloads run on this cluster but whose
manifests the platform doesn't write: a company (morel), a school project
(raf), a side project (ofnir). This repository is the **platform**: it decides
what each tenant gets and what it may do. The tenant decides what to run,
inside that.

```
ykube (the platform)                        the tenant's repo
────────────────────                        ─────────────────
tenants/raf/tenant.yaml    ← a few values           apps/web/      deployment.yaml, service.yaml,
blueprints/charts/tenant/      ← the template                          httproute.yaml, externalsecret.yaml
        │                                    apps/worker/   ...
        ▼                                            │
   the ENVELOPE: what raf gets                       ▼
                                             the WORKLOADS: what raf runs
```

## How it fits together

Three layers, each owned by a different thing:

| Layer | What | Where | Applies to |
|---|---|---|---|
| 1. Guardrails | rules no tenant can break, whoever asks | `apps/system/security/tenant-guardrails/` | every tenant namespace (by label) |
| 2. Envelope | a tenant's namespace(s), AppProject, ApplicationSet, deployer, secret store, domains, budget | `blueprints/charts/tenant` + `tenants/<name>/tenant.yaml` | one tenant |
| 3. Workloads | Deployments, Services, routes, databases... | the tenant's repo | the tenant's namespace(s) |

In Argo CD terms:

```
root (Application)
├── AppProject tenant-onboarding, ApplicationSet tenants      ← root/, root/projects/, root/appsets/
│
└── Application tenant-raf          (one per tenants/*/tenant.yaml, project tenant-onboarding)
    renders blueprints/charts/tenant with tenants/raf/tenant.yaml:
      Namespace raf                     labels: ykube.urosevicvuk.dev/tenant=raf, Pod Security baseline
      ServiceAccount raf/deployer       + RoleBinding to ykube-tenant-deployer
      ResourceQuota + LimitRange        (when the values set a budget)
      ClusterSecretStore vault-raf      reads tenants/raf/* in Vault
      Certificate + ListenerSet raf-external   raf-project.com on the public gateway
      AppProject raf                    the boundary; deploys AS raf/deployer
      ApplicationSet raf                one Application per tenants/raf/apps/<dir>
      └── Applications raf-web, raf-worker, ...   (project raf) → namespace raf
```

### Why the envelope has its own project (`tenant-onboarding`)

The envelope creates the tenant's AppProject, so it can't run *in* that
project (an Application needs its project to exist first). And the envelope's
whole job is what the tenant must not be able to do: create namespaces,
quotas, listeners, its secret store and its project. If it ran in the
tenant's project, that project would need those rights, and the tenant's own
apps share the project. So it runs in a platform project, and a narrow one:
`tenant-onboarding` may only create the kinds the chart renders, where
`system` could create anything. Same split as Flux's multi-tenancy reference:
the platform applies `tenants/` with admin rights; each tenant's repo is
applied as the tenant's own account.

### Impersonation: who deploys

Argo CD's controller is cluster-admin. Tenant Applications don't use that
power: their AppProject maps each tenant namespace to its `deployer`
ServiceAccount (`destinationServiceAccounts`), and Argo CD performs every sync
and prune **as that account** (sync impersonation, `root/values.yaml`). What
the deployer may create is the ClusterRole `ykube-tenant-deployer`
(`apps/system/security/tenant-guardrails/deployer-role.yaml`), an allow-list bound in
the tenant's own namespace(s) only. Anything else in the tenant's repo is
refused by Kubernetes with "forbidden", and the sync fails with that message.

Platform projects (`default`, `system`, `homelab`, `tenant-onboarding`) map to
the controller itself, so nothing changes for them. Every tenant project maps
only to deployers; the `tenant-appprojects` admission policy refuses anything
else.

The deployer is a robot identity for applying. People are separate: who may
see or sync a tenant's apps in the Argo CD UI is AppProject roles mapped to
authentik groups (not set up yet; only `ykube-admins` today).

### Defence in depth

A tenant trying to step outside its namespace has to get past, in order:

1. **Its AppProject** (Argo CD): only its repo, only its namespaces, no
   cluster-scoped kinds, a blacklist of namespaced kinds that reach past the
   namespace.
2. **Kubernetes RBAC**: the deployer's allow-list; escalation prevention stops
   a tenant Role from granting more.
3. **Admission policies** (inside the API server, for every request in a
   tenant namespace, even from a tenant pod with full rights there): no
   LoadBalancer/NodePort/ExternalName Services, no hand-written endpoints, no
   quotas, no system-* priority classes, no widened tenant AppProject, and no
   taking over an existing namespace (the tenant label is set at creation
   only).
4. **Its listeners**: the ListenerSet for its zone only accepts routes from
   its own namespaces; the platform's zone rejects tenant routes entirely.
5. **Its secret store**: ESO refuses `vault-<tenant>` outside the tenant's
   namespaces, and Vault only lets it read `tenants/<tenant>/*`.

`blueprints/charts/tenant/tests/run.sh` proves all of this on a throwaway kind
cluster, and `tests/collisions.sh` checks that no tenant reuses a platform
namespace or another tenant's (CI runs both on every PR that touches the
boundary).

## Onboarding a tenant

1. **The file.** `tenants/<name>/tenant.yaml`, with `name` equal to the
   directory; `blueprints/charts/tenant/values.yaml` documents every key, and
   `values.schema.json` rejects typos and reserved names (`system`, `homelab`,
   the platform's area names, ...). The name must not be a namespace the
   platform already uses (`tests/collisions.sh` checks). Minimal:

   ```yaml
   name: acme
   repo:
     url: https://github.com/acme/infra          # its manifests: apps/<app>/
     credentials: argocd/repos/acme-infra        # only for a private repo
   domains:
     - zone: acme.com
       gateways: [external]                      # and/or internal (tailnet)
   ```

2. **A new zone** (if any): add it to the Cloudflare account, and to the two
   API tokens' zone list (cert-manager `kv/cert-manager/cloudflare-api-token`,
   external-dns `kv/external-dns/cloudflare-api-token`).
3. **Secrets.** The repo credentials (private repo) in the platform's mount:
   `vault kv put kv/argocd/repos/acme-infra username=... password=<PAT>`.
   The tenant's app secrets in its own folder: `vault kv put tenants/acme/<name> ...`.
4. **Vault role** for its store: `task -d bootstrap vault:tenants`.
5. **Merge.** The PR shows the rendered envelope; Argo CD creates
   `tenant-acme`, which creates everything else.

Offboarding: delete `tenants/<name>/tenant.yaml`. Its project, ApplicationSet,
listeners, certificates and store go away, so traffic stops and nothing more
deploys. Its namespace(s) and the data in them stay (`Delete=false`) until you
`kubectl delete namespace` them yourself.

### Values in short

| Key | What |
|---|---|
| `namespaces` | `[]` (default): one namespace `<name>`, every app dir deploys into it. A list `[{name: system}, {name: web}]`: namespaces `<name>-system`, `<name>-web`, app dir `<x>` into `<name>-<x>`. |
| `quota` / `namespaces[].quota` | ResourceQuota `spec.hard`: the tenant's budget (single namespace), or each namespace's (list; the total is the sum). A line like `ceph-block-ssd.storageclass.storage.k8s.io/requests.storage: "0"` keeps a tenant off the SSD tier. |
| `limitRange` | container defaults/maxima, so pods that declare nothing still fit the quota |
| `podSecurity` | `baseline` (default) or `restricted` |
| `vault` | the `vault-<name>` store (default true) |
| `domains` | zones and gateways (`external` = public via the tunnel, `internal` = tailnet) |
| `extraManifests` | one-off whole objects for this tenant; limited to the kinds the `tenant-onboarding` project allows |

What a tenant may **do** is not a value: it's fixed in the chart and checked
by the cluster. A tenant that needs a new kind (say a Kafka CR) gets it by
adding it to `ykube-tenant-deployer`, for everyone.

## What a tenant writes

In its repo, one directory per app under `apps/` (or the `repo.path` set in
its file), plain manifests or a kustomization. Things to know:

- **Namespace**: don't set one, or set the tenant's; Argo CD deploys each app
  into its tenant namespace.
- **Publishing** a hostname: an HTTPRoute whose parent is the tenant's
  **ListenerSet**, not the Gateway (a route on the Gateway never reaches a
  ListenerSet's listeners):

  ```yaml
  apiVersion: gateway.networking.k8s.io/v1
  kind: HTTPRoute
  metadata:
    name: web
    # tailnet routes only: keep Cloudflare from proxying a tailnet address
    # annotations: {external-dns.kubernetes.io/cloudflare-proxied: "false"}
  spec:
    parentRefs:
      - group: gateway.networking.k8s.io
        kind: ListenerSet
        name: acme-external            # or acme-internal
        namespace: envoy-gateway-system
    hostnames: [www.acme.com]
    rules:
      - backendRefs: [{name: web, port: 80}]
  ```

  external-dns publishes the record; TLS is the zone's wildcard certificate.
- **Secrets**: an ExternalSecret against the tenant's store; keys are relative
  to the `tenants` mount, so they start with the tenant's name:

  ```yaml
  spec:
    secretStoreRef: {kind: ClusterSecretStore, name: vault-acme}
    data:
      - secretKey: password
        remoteRef: {key: acme/db, property: password}
  ```

- **Allowed kinds**: whatever `ykube-tenant-deployer` lists (workloads,
  Services, config, PVCs, routes and route policies, ExternalSecrets, CNPG
  Postgres with backups, Dragonfly, S3 buckets, volume snapshots, ServiceMonitors and
  rules, Roles inside the namespace). Services are ClusterIP only.

## Not done yet

- **morel in one namespace**: it keeps `morel-system` + `morel-website` (list
  mode) because merging them moves `morel-pg`, a Postgres restore. A good
  first restore drill once the R2 backups run.
- **Budgets and network policies** (quota, LimitRange, default-deny) are the
  last hardening phase; the chart is ready (`quota`, `limitRange`).
- **People access** per tenant (AppProject roles from authentik groups).
