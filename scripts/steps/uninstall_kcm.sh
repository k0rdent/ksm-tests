#!/usr/bin/env bash
set -euo pipefail

# Take KCM out of the management cluster and assert it left nothing wedged.
#
#   ./scripts/steps/uninstall_kcm.sh     # against ./kcfg_k0rdent
#
# The inverse of steps/deploy_kcm.sh, and destructive in a way the rest of the
# teardown is not: remove_k0rdent.sh throws the containers away, so nothing
# else here ever uninstalls KCM from a cluster that keeps running. That is the
# gap this closes -- it is what a user does, and until now no scenario did it.
#
# What it is really for is the last step. Helm never deletes the CRDs a chart
# installed, so an uninstall leaves the sveltos ones behind and deleting them
# is the next thing anyone does. Each then waits on its own objects through the
# customresourcecleanup finalizer -- and those objects carry finalizers that
# only the sveltos controllers remove, which this script has just uninstalled.
# Nothing is left to release them and the CRD hangs forever. KCM has to release
# them while its own controllers are still running; when it stops doing that,
# this is where it shows.
#
# Scoped to sveltos on purpose. k0rdent's and CAPI's CRDs are removed by the
# Management's own spec.cleanup, and widening this to every CRD in the cluster
# would buy flakes from things KCM never installed.

# shellcheck source=scripts/lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
# shellcheck source=scripts/lib/k8s.sh
source "$SCRIPTS_DIR/lib/k8s.sh"

require_cmd kubectl helm

export KUBECONFIG="$KUBECONFIG_MGMT"
require_cluster

time_phase "Uninstall KCM"

# The Management removal is the slow part by a wide margin: KCM uninstalls each
# provider's HelmRelease in turn, with a requeue between them. Minutes, and a
# generous budget costs nothing on a run that is not broken.
UNINSTALL_TIMEOUT="${UNINSTALL_TIMEOUT:-900}"     # 15 min
NAMESPACE_TIMEOUT="${NAMESPACE_TIMEOUT:-300}"     # 5 min
# The CRDs go in seconds once nothing holds them, so a minute of waiting is
# already a wedged finalizer and sitting on it only delays the report.
CRD_TIMEOUT="${CRD_TIMEOUT:-120}"                 # 2 min

# sveltos_crds -- the names of the CRDs sveltos installed, one per line.
sveltos_crds() {
    kube get crd -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null \
        | grep -E '\.projectsveltos\.io$' || true
}

# why_stuck CRD -- printed rather than summarised: the name of the finalizer
# that is left says which controller was supposed to remove it, and that is the
# whole diagnosis.
why_stuck() {
    local crd="$1" resource
    echo "── CRD $crd"
    kube get crd "$crd" -o jsonpath=\
'{"deletionTimestamp: "}{.metadata.deletionTimestamp}{"\nfinalizers: "}{.metadata.finalizers}{"\n"}' \
        2>/dev/null || true
    resource="$(kube get crd "$crd" -o jsonpath='{.spec.names.plural}.{.spec.group}' 2>/dev/null || true)"
    [[ -n "$resource" && "$resource" != "." ]] || return 0
    echo "── objects of $resource still holding it"
    kube get "$resource" -A -o jsonpath=\
'{range .items[*]}{.metadata.namespace}{"/"}{.metadata.name}{" finalizers="}{.metadata.finalizers}{"\n"}{end}' \
        2>/dev/null || true
}

# sveltos_state -- every sveltos CRD and what is holding it. The Management
# removal can wedge on this too, not only the sweep at the end: KCM removes the
# provider HelmReleases first, and uninstalling the sveltos one deletes its
# CRDs, which cannot finish while an object of theirs still holds a finalizer.
# The Management then waits on a Helm release that waits on a finalizer whose
# owner is on its way out -- so a timeout up there needs the same diagnosis.
sveltos_state() {
    local crd
    while read -r crd; do
        [[ -n "$crd" ]] || continue
        why_stuck "$crd"
    done < <(sveltos_crds)
}

# ── The Management object ────────────────────────────────────────────────────
# By name rather than by a hardcoded "kcm": there is only ever one, and a
# lookup cannot be wrong about it.
step "Deleting the Management object"
mgmt="$(kube get management -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
if [[ -z "$mgmt" ]]; then
    log "No Management object -- nothing to delete"
else
    kube delete management "$mgmt" --wait=false
    log "Deletion of Management/$mgmt requested"
    if ! wait_for_absence Management "$mgmt" "" "$UNINSTALL_TIMEOUT" 10; then
        sveltos_state >&2
        die "Management/$mgmt was not removed in ${UNINSTALL_TIMEOUT}s
If a provider HelmRelease is still listed above, that is what it is waiting
for -- and a sveltos object still holding a finalizer is what that Helm
uninstall is waiting for in turn."
    fi
fi

# ── The chart ────────────────────────────────────────────────────────────────
step "Uninstalling the '$KCM_HELM_RELEASE_NAME' helm release"
if helm status "$KCM_HELM_RELEASE_NAME" -n "$NAMESPACE" >/dev/null 2>&1; then
    helm uninstall "$KCM_HELM_RELEASE_NAME" -n "$NAMESPACE" --wait --timeout 10m
    ok "Helm release '$KCM_HELM_RELEASE_NAME' uninstalled"
else
    log "No '$KCM_HELM_RELEASE_NAME' release in '$NAMESPACE' -- nothing to uninstall"
fi

# ── The namespaces ───────────────────────────────────────────────────────────
# This is what finishes off the sveltos controllers, and so what arms the trap
# the CRD removal below walks into.
step "Removing the '$NAMESPACE' and 'projectsveltos' namespaces"
for ns in "$NAMESPACE" projectsveltos; do
    kube delete namespace "$ns" --ignore-not-found --wait=false
done
for ns in "$NAMESPACE" projectsveltos; do
    wait_for_absence Namespace "$ns" "" "$NAMESPACE_TIMEOUT" 5 \
        || die "Namespace '$ns' was not removed in ${NAMESPACE_TIMEOUT}s"
done

# ── The CRDs ─────────────────────────────────────────────────────────────────
step "Removing the sveltos CRDs"
mapfile -t crds < <(sveltos_crds)
if (( ${#crds[@]} == 0 )); then
    ok "No *.projectsveltos.io CRDs to remove"
else
    log "Deleting ${#crds[@]} CRD(s): ${crds[*]}"
    kube delete crd "${crds[@]}" --ignore-not-found --wait=false
fi

elapsed=0
left=()
while (( elapsed < CRD_TIMEOUT )); do
    mapfile -t left < <(sveltos_crds)
    (( ${#left[@]} == 0 )) && break
    if (( elapsed % 30 == 0 )); then
        log "⏳ ${#left[@]} sveltos CRD(s) still present (${elapsed}s)"
    fi
    sleep 5
    elapsed=$(( elapsed + 5 ))
done

if (( ${#left[@]} )); then
    warn "${#left[@]} sveltos CRD(s) survived the uninstall:"
    for crd in "${left[@]}"; do
        why_stuck "$crd" >&2
    done
    die "Sveltos CRDs are stuck after the uninstall: ${left[*]}
A CRD waits on its own objects, and those carry a finalizer only a sveltos
controller removes -- which this uninstall has already taken away. KCM has to
release them while its controllers are still running."
fi

ok "KCM uninstalled and nothing left behind"
