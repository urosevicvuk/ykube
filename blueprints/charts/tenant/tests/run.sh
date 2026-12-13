#!/usr/bin/env bash
# blueprints/charts/tenant/tests/run.sh — proves the tenant boundary on a real API server.
#
# Spins up a throwaway kind cluster (never your real one), installs the CRDs
# the boundary touches at the versions this repo pins, applies the guardrails
# (apps/system/security/tenant-guardrails: admission policies + the deployer role) and
# every tenant envelope (blueprints/charts/tenant + tenants/*/tenant.yaml, plus the test tenant
# acme.yaml), then checks, as the identities Argo CD and a tenant would use:
#   - every real envelope (and the test tenant) is ACCEPTED,
#   - every way of widening a tenant AppProject is DENIED,
#   - a tenant's `deployer` (what Argo syncs as) can create normal workloads
#     in its namespace and nothing else,
#   - even an identity with full rights in a tenant namespace can't break out
#     (LoadBalancer/ExternalName/tailscale Services, hand-written endpoints,
#     quotas, system-* priority classes),
#   - Kubernetes itself and break-glass admins still can.
#
# Usage:   blueprints/charts/tenant/tests/run.sh
#   KEEP_CLUSTER=1   leave the kind cluster running afterwards (for poking)
#   KIND_NAME=...    cluster name (default ykube-tenant-boundary)
# Needs: kind, docker (or podman), kubectl, helm, kustomize, yq, jq.
# CI: .github/workflows/tenant-boundary.yaml runs it on every relevant PR.

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${HERE}/../../../.." && pwd)"
KIND_NAME="${KIND_NAME:-ykube-tenant-boundary}"
WORK="$(mktemp -d)"
KUBECONFIG="${WORK}/kubeconfig"
export KUBECONFIG

cleanup() {
  if [[ "${KEEP_CLUSTER:-0}" == 1 ]]; then
    echo "Cluster kept: KUBECONFIG=${KUBECONFIG} (kind delete cluster --name ${KIND_NAME})"
  else
    kind delete cluster --name "${KIND_NAME}" >/dev/null 2>&1 || true
    rm -rf "${WORK}"
  fi
}
trap cleanup EXIT

log() { printf '\n== %s\n' "$*"; }
chart_version() { yq -r ".helmCharts[] | select(.name == \"$2\") | .version" "$1"; }
crds() { yq 'select(.kind == "CustomResourceDefinition")'; }
apply() { kubectl apply --server-side --force-conflicts "$@" >/dev/null; }

# ---------------------------------------------------------------- cluster --
log "kind cluster ${KIND_NAME}"
kind delete cluster --name "${KIND_NAME}" >/dev/null 2>&1 || true
kind create cluster --name "${KIND_NAME}" --kubeconfig "${KUBECONFIG}" --wait 120s >/dev/null
kubectl version | tail -1

log "CRDs (versions from this repo)"
helm template gateway-crds oci://docker.io/envoyproxy/gateway-crds-helm \
  --version "$(chart_version "${REPO_ROOT}/apps/system/networking/envoy/kustomization.yaml" gateway-helm)" \
  --set crds.gatewayAPI.enabled=true --set crds.gatewayAPI.channel=experimental \
  --set crds.envoyGateway.enabled=true | apply -f -
helm template argocd argo-cd --repo https://argoproj.github.io/argo-helm \
  --version "$(chart_version "${REPO_ROOT}/root/kustomization.yaml" argo-cd)" \
  --include-crds | crds | apply -f -
helm template external-secrets external-secrets --repo https://charts.external-secrets.io \
  --version "$(chart_version "${REPO_ROOT}/apps/system/security/external-secrets/kustomization.yaml" external-secrets)" \
  --include-crds | crds | apply -f -
helm template cert-manager cert-manager --repo https://charts.jetstack.io \
  --version "$(chart_version "${REPO_ROOT}/apps/system/networking/cert-manager/kustomization.yaml" cert-manager)" \
  --set crds.enabled=true | crds | apply -f -
kubectl wait --for=condition=Established crd --all --timeout=60s >/dev/null

log "Guardrails (admission policies + deployer role)"
apply -f "${REPO_ROOT}/apps/system/security/tenant-guardrails/admission-policy.yaml" \
  -f "${REPO_ROOT}/apps/system/security/tenant-guardrails/deployer-role.yaml"
for ns in argocd envoy-gateway-system external-secrets; do kubectl create namespace "${ns}" >/dev/null; done
# Envelopes are applied by Argo CD's controller, which is cluster-admin, exactly
# as on the real cluster (the reserved-kinds policy lets only it write quotas).
kubectl -n argocd create serviceaccount argocd-application-controller >/dev/null
kubectl create clusterrolebinding argocd-application-controller \
  --clusterrole=cluster-admin --serviceaccount=argocd:argocd-application-controller >/dev/null
ARGO=(kubectl --as=system:serviceaccount:argocd:argocd-application-controller)
# A policy whose CEL doesn't type-check reports it in status, not as an error.
for _ in $(seq 1 30); do
  pending="$(kubectl get validatingadmissionpolicy -o json |
    jq '[.items[] | select(.status.observedGeneration != .metadata.generation)] | length')"
  [[ "${pending}" == 0 ]] && break
  sleep 1
done
warnings="$(kubectl get validatingadmissionpolicy -o json |
  jq -r '.items[] | .metadata.name as $n | .status.typeChecking.expressionWarnings[]? | "\($n): \(.fieldRef): \(.warning)"')"
if [[ -n "${warnings}" ]]; then
  echo "${warnings}"
  echo "FAIL: admission policy CEL does not type-check"
  exit 1
fi

# ------------------------------------------------------------------ checks --
PASSED=0
FAILED=0
pass() { PASSED=$((PASSED + 1)); printf 'PASS  %s\n' "$1"; }
fail() { FAILED=$((FAILED + 1)); printf 'FAIL  %s\n      %s\n' "$1" "$2"; }
# allow <name> <command...>: the command must succeed.
allow() {
  local name="$1" out
  shift
  if out="$("$@" 2>&1)"; then pass "${name}"; else fail "${name}" "$(tail -1 <<<"${out}")"; fi
}
# deny <name> <command...>: the API server must refuse it.
deny() {
  local name="$1" out
  shift
  if out="$("$@" 2>&1)"; then
    fail "${name}" "was allowed"
  elif grep -qE 'denied request|is forbidden|Forbidden' <<<"${out}"; then
    pass "${name}"
  else
    fail "${name}" "failed, but not with a refusal: $(tail -1 <<<"${out}")"
  fi
}
manifest() { local f="${WORK}/m-$RANDOM.yaml"; cat >"${f}"; echo "${f}"; }

log "Envelopes are accepted"
for t in "${REPO_ROOT}"/tenants/*/tenant.yaml "${HERE}/acme.yaml"; do
  name="$(yq -r .name "${t}")"
  helm template "${name}" "${REPO_ROOT}/blueprints/charts/tenant" -f "${t}" >"${WORK}/${name}.yaml"
  allow "envelope ${name} (${t#"${REPO_ROOT}/"})" "${ARGO[@]}" apply --server-side -f "${WORK}/${name}.yaml"
done

log "tenant-appprojects denies widened projects"
project() { yq 'select(.kind == "AppProject")' "${WORK}/acme.yaml" | yq "$1" | manifest; }
deny "cluster-scoped kind whitelisted" \
  "${ARGO[@]}" apply --server-side -f "$(project '.spec.clusterResourceWhitelist = [{"group": "", "kind": "Namespace"}]')"
deny "reserved kind dropped from the blacklist" \
  "${ARGO[@]}" apply --server-side -f "$(project 'del(.spec.namespaceResourceBlacklist[] | select(.kind == "EndpointSlice"))')"
deny "destination outside the tenant" \
  "${ARGO[@]}" apply --server-side -f "$(project '.spec.destinations += [{"server": "https://kubernetes.default.svc", "namespace": "vault"}]')"
deny "chart project deploying as the Argo CD controller" \
  "${ARGO[@]}" apply --server-side -f "$(project '.spec.destinationServiceAccounts[0].defaultServiceAccount = "argocd:argocd-application-controller"')"
deny "chart project with a wildcard destination SA" \
  "${ARGO[@]}" apply --server-side -f "$(project '.spec.destinationServiceAccounts[0].namespace = "*"')"
deny "applications from other namespaces" \
  "${ARGO[@]}" apply --server-side -f "$(project '.spec.sourceNamespaces = ["acme"]')"

log "The deployer: normal workloads in its namespace, nothing else"
D=(kubectl --as=system:serviceaccount:acme:deployer)
allow "Deployment" "${D[@]}" -n acme create deployment web --image=registry.k8s.io/pause:3.10
allow "ClusterIP Service" "${D[@]}" -n acme create service clusterip web --tcp=80:80
allow "Role + RoleBinding within its rights" \
  sh -c "${D[*]} -n acme create role reader --verb=get --resource=configmaps && ${D[*]} -n acme create rolebinding reader --role=reader --serviceaccount=acme:default"
allow "HTTPRoute on its own ListenerSet" "${D[@]}" -n acme apply --server-side -f "$(manifest <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: web}
spec:
  parentRefs: [{group: gateway.networking.k8s.io, kind: ListenerSet, name: acme-external, namespace: envoy-gateway-system}]
  hostnames: [www.acme.example]
  rules: [{backendRefs: [{name: web, port: 80}]}]
EOF
)"
deny "write in another namespace" "${D[@]}" -n raf create configmap x --from-literal=a=b
deny "create a Namespace" "${D[@]}" create namespace sneaky
deny "create a ResourceQuota" "${D[@]}" -n acme create quota q --hard=pods=1000
deny "delete the platform's ResourceQuota" "${D[@]}" -n acme delete resourcequota tenant
deny "create a DaemonSet" "${D[@]}" -n acme apply -f "$(manifest <<'EOF'
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: ds}
spec:
  selector: {matchLabels: {a: b}}
  template:
    metadata: {labels: {a: b}}
    spec: {containers: [{name: c, image: registry.k8s.io/pause:3.10}]}
EOF
)"
deny "a Role granting more than the deployer has" \
  "${D[@]}" -n acme create role escalate --verb=create --resource=resourcequotas
deny "create a Gateway" "${D[@]}" -n acme apply -f "$(manifest <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: gw}
spec: {gatewayClassName: eg-internal, listeners: [{name: h, port: 80, protocol: HTTP}]}
EOF
)"
deny "create an ExternalSecret store" "${D[@]}" -n acme apply -f "$(manifest <<'EOF'
apiVersion: external-secrets.io/v1
kind: SecretStore
metadata: {name: own}
spec: {provider: {vault: {server: http://vault.vault:8200, path: kv, auth: {tokenSecretRef: {name: t, key: t}}}}}
EOF
)"

log "Admission holds even for full rights inside the namespace"
kubectl -n acme create serviceaccount operator >/dev/null
kubectl -n acme create rolebinding operator-admin --clusterrole=cluster-admin --serviceaccount=acme:operator >/dev/null
O=(kubectl --as=system:serviceaccount:acme:operator)
deny "LoadBalancer Service" "${O[@]}" -n acme create service loadbalancer lb --tcp=80:80
deny "NodePort Service" "${O[@]}" -n acme create service nodeport np --tcp=80:80
deny "ExternalName Service" "${O[@]}" -n acme create service externalname alias --external-name=argocd-server.argocd.svc
deny "tailscale.com annotation" "${O[@]}" -n acme apply -f "$(manifest <<'EOF'
apiVersion: v1
kind: Service
metadata: {name: ts, annotations: {tailscale.com/expose: "true"}}
spec: {ports: [{port: 80}]}
EOF
)"
deny "hand-written EndpointSlice" "${O[@]}" -n acme apply -f "$(manifest <<'EOF'
apiVersion: discovery.k8s.io/v1
kind: EndpointSlice
metadata: {name: steal, labels: {kubernetes.io/service-name: web}}
addressType: IPv4
endpoints: [{addresses: [10.0.0.1]}]
ports: [{port: 8200}]
EOF
)"
deny "ResourceQuota" "${O[@]}" -n acme create quota q --hard=pods=1000
deny "system-node-critical pod" "${O[@]}" -n acme run pc --image=registry.k8s.io/pause:3.10 \
  --overrides='{"spec":{"priorityClassName":"system-node-critical"}}'

log "A namespace is a tenant's from birth, or never"
# A platform namespace that exists before any tenant (here: `vault`), and a
# tenant file that reuses its name by mistake. Argo applying that envelope
# must fail rather than take the namespace over.
kubectl create namespace vault >/dev/null
printf 'name: vault\nrepo: {url: https://github.com/example/vault}\n' >"${WORK}/vault-tenant.yaml"
helm template vault "${REPO_ROOT}/blueprints/charts/tenant" -f "${WORK}/vault-tenant.yaml" |
  yq 'select(.kind == "Namespace")' >"${WORK}/vault-envelope-ns.yaml"
deny "an envelope reusing a platform namespace's name (vault)" \
  "${ARGO[@]}" apply --server-side -f "${WORK}/vault-envelope-ns.yaml"
deny "moving a namespace to another tenant" \
  "${ARGO[@]}" label namespace acme ykube.urosevicvuk.dev/tenant=raf --overwrite
deny "removing a namespace from its tenant" \
  "${ARGO[@]}" label namespace acme ykube.urosevicvuk.dev/tenant-
allow "a new namespace born a tenant's" "${ARGO[@]}" apply --server-side -f "$(manifest <<'EOF'
apiVersion: v1
kind: Namespace
metadata: {name: acme-extra, labels: {ykube.urosevicvuk.dev/tenant: acme}}
EOF
)"

log "The platform still can"
# shellcheck disable=SC2016 # expanded by the inner sh, on purpose
allow "Kubernetes writes the EndpointSlices for acme/web" \
  sh -c 'for _ in $(seq 1 20); do kubectl -n acme get endpointslices -l kubernetes.io/service-name=web -o name | grep -q . && exit 0; sleep 1; done; exit 1'
allow "break-glass admin (system:masters, as on RKE2)" \
  kubectl --as=system:admin --as-group=system:masters -n acme create quota break-glass --hard=pods=50
allow "break-glass admin may fix a namespace's tenant label" \
  kubectl --as=system:admin --as-group=system:masters label namespace vault ykube.urosevicvuk.dev/tenant=vault

printf '\n%s passed, %s failed\n' "${PASSED}" "${FAILED}"
[[ "${FAILED}" == 0 ]]
