#!/usr/bin/env bash
# blueprints/charts/tenant/tests/collisions.sh — tenants never collide with the
# platform or with each other. Render-only, no cluster; seconds once the Helm
# charts are cached. CI runs it before the kind tests.
#
# Checks, for every tenants/<dir>/tenant.yaml:
#   - `name` equals <dir> (the tenants AppSet names the Application after
#     `name` but loads the values from <dir>; a mismatch is a confusing tenant
#     with someone else's directory),
#   - its namespaces are unique across all tenants,
#   - none of its namespaces is one the platform renders (apps/, root/):
#     a tenant called `vault` would otherwise try to adopt Vault's namespace.
#     (The tenant-namespaces admission policy refuses that at the API too, and
#     values.schema.json reserves the Argo-level names: system, homelab, ...)
#
# Usage: blueprints/charts/tenant/tests/collisions.sh
# Needs: kustomize, helm, yq.

set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${HERE}/../../../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
FAILED=0
fail() { FAILED=1; printf 'FAIL  %s\n' "$*"; }

# Every namespace the platform renders: Namespace objects and the namespace
# of every namespaced object.
for d in $(find "${REPO_ROOT}/apps" "${REPO_ROOT}/root" -name kustomization.yaml \
  -not -path '*/charts/*' -exec dirname {} \; | sort); do
  kustomize build --enable-helm "${d}" |
    yq -N '(select(.kind == "Namespace") | .metadata.name), .metadata.namespace' |
    grep -vx -e null -e '' -e -- || true
done | sort -u >"${WORK}/platform"
echo "$(wc -l <"${WORK}/platform") platform namespaces"

: >"${WORK}/tenant-namespaces"
for t in "${REPO_ROOT}"/tenants/*/tenant.yaml; do
  dir="$(basename "$(dirname "${t}")")"
  name="$(yq -r .name "${t}")"
  [[ "${name}" == "${dir}" ]] || fail "tenants/${dir}/tenant.yaml: name is '${name}', must be '${dir}'"
  helm template "${name}" "${REPO_ROOT}/blueprints/charts/tenant" -f "${t}" |
    yq -N 'select(.kind == "Namespace") | .metadata.name' |
    sed "s|$| ${name}|" >>"${WORK}/tenant-namespaces"
done

while read -r ns tenant; do
  if grep -qx "${ns}" "${WORK}/platform"; then
    fail "tenant ${tenant}: namespace ${ns} is already the platform's"
  fi
done <"${WORK}/tenant-namespaces"

cut -d' ' -f1 "${WORK}/tenant-namespaces" | sort | uniq -d | while read -r ns; do
  fail "namespace ${ns} belongs to more than one tenant: $(grep "^${ns} " "${WORK}/tenant-namespaces" | cut -d' ' -f2 | tr '\n' ' ')"
done

if [[ "${FAILED}" == 0 ]]; then
  echo "PASS  $(wc -l <"${WORK}/tenant-namespaces") tenant namespaces, no collisions"
fi
[[ "${FAILED}" == 0 ]]
