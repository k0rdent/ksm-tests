#!/usr/bin/env bash
# kubectl helpers. Expects scripts/lib/common.sh to be sourced first.

# kube ... -- kubectl against the management cluster.
kube() {
    kubectl --kubeconfig "$KUBECONFIG_MGMT" "$@"
}

# kube_child ... -- kubectl against the deployed child cluster.
kube_child() {
    kubectl --kubeconfig "$KUBECONFIG_CHILD" "$@"
}

# helm_child ... -- helm against the child cluster. Release state there is the
# ground truth for an upgrade: the ServiceSet says what KCM intended, the helm
# revision and chart say what actually happened.
helm_child() {
    helm --kubeconfig "$KUBECONFIG_CHILD" "$@"
}

# release_info NAME NAMESPACE -- "revision|chart|status", empty if no release.
# Helm 3 defaults to showing only deployed releases; -a shows all statuses.
# Helm 4 shows all statuses by default and removed the -a flag entirely.
# Passing --deployed --failed --pending --uninstalled --superseded works in both.
release_info() {
    helm_child list --deployed --failed --pending --uninstalled --superseded \
        -n "$2" -o json 2>/dev/null \
        | jq -r --arg n "$1" '.[] | select(.name == $n) | "\(.revision)|\(.chart)|\(.status)"'
}

# wait_release NAME NAMESPACE TIMEOUT -- until helm reports the release
# deployed. Checking the namespace instead is not enough: namespaces outlive
# the services that created them, so a leftover one passes instantly and a
# CRD-only service is never verified at all.
wait_release() {
    local name="$1" ns="$2" timeout="${3:-600}" elapsed=0 info status
    while (( elapsed < timeout )); do
        info="$(release_info "$name" "$ns")"
        status="$(cut -d'|' -f3 <<< "$info")"
        [[ "$status" == "deployed" ]] && { log "── $name: $info"; return 0; }
        if (( elapsed % 30 == 0 )); then
            log "⏳ helm release '$name' in '$ns' is '${status:-<absent>}' (${elapsed}s)"
        fi
        sleep 5
        elapsed=$(( elapsed + 5 ))
    done
    warn "helm release '$name' in '$ns' never reached deployed: ${info:-<absent>}"
    return 1
}

# pod_uids NAMESPACE -- one uid per line, sorted. Unchanged uids are the
# strongest evidence a service was left alone: a rollout replaces the pods.
pod_uids() {
    kube_child get pods -n "$1" -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' \
        2>/dev/null | sort
}

# require_cluster -- fail loudly if the API is unreachable. Without this a
# "does not exist, nothing to do" check silently passes against a dead cluster.
require_cluster() {
    # The kubeconfig is the whole contract: deploy_k0rdent.sh writes it, and a
    # cluster you built yourself works just as well if you put one there.
    [[ -f "$KUBECONFIG_MGMT" ]] || die "No kubeconfig at ${KUBECONFIG_MGMT#"$PROJECT_ROOT"/}.
Run KCM=<version> ./scripts/deploy_k0rdent.sh, or put the kubeconfig of your
own k0rdent cluster there."
    kube version --request-timeout=10s >/dev/null 2>&1 \
        || die "Cannot reach the management cluster API using $KUBECONFIG_MGMT"
}

# resource_exists KIND NAME [NAMESPACE]
resource_exists() {
    local kind="$1" name="$2" ns="${3:-}" out rc
    # --ignore-not-found, so "it is not there" is a successful empty answer and
    # a non-zero exit means the API did not answer at all. Without it the two
    # are the same exit status, and a teardown reading an expired token or an
    # unreachable apiserver as absence reports success over a cluster that is
    # still running and still billing.
    if [[ -n "$ns" ]]; then
        out="$(kube get "$kind" "$name" -n "$ns" --ignore-not-found -o name 2>/dev/null)"
    else
        out="$(kube get "$kind" "$name" --ignore-not-found -o name 2>/dev/null)"
    fi
    rc=$?
    (( rc == 0 )) || return 2
    [[ -n "$out" ]]
}

# condition_status KIND NAME NAMESPACE TYPE -- prints True/False/"" for a
# status.conditions entry. Never fails, so it is safe inside `until` loops.
condition_status() {
    local kind="$1" name="$2" ns="$3" type="$4"
    local args=(get "$kind" "$name")
    [[ -n "$ns" ]] && args+=(-n "$ns")
    args+=(-o "jsonpath={.status.conditions[?(@.type==\"$type\")].status}")
    kube "${args[@]}" 2>/dev/null || true
}

# wait_for_condition KIND NAME NAMESPACE TYPE TIMEOUT_SECONDS [POLL_SECONDS] [CMD...]
#
# CMD, when given, is run on every poll and its output printed, instead of the
# terse line every 30s. For a wait where the object's own row says more than
# "not yet" -- a cluster being provisioned reports how far it has got, and
# fifteen silent minutes look the same as a hang.
#
# Polls until the condition reports True. On timeout it dumps the object's
# conditions -- that dump is usually the whole diagnosis, so keep it.
wait_for_condition() {
    local kind="$1" name="$2" ns="$3" type="$4" timeout="$5" poll="${6:-5}"
    shift 6 2>/dev/null || shift $#
    local progress=("$@")
    local elapsed=0 status=""

    log "Waiting for $kind/$name condition $type=True (timeout ${timeout}s)"
    while (( elapsed < timeout )); do
        status="$(condition_status "$kind" "$name" "$ns" "$type")"
        if [[ "$status" == "True" ]]; then
            ok "$kind/$name is $type"
            return 0
        fi
        if (( ${#progress[@]} )); then
            # Both, like catalog: the row says what the object is doing, the
            # tick says how long it has been doing it.
            "${progress[@]}" 2>/dev/null || true
            log "⏳ waiting for $kind/$name... (${elapsed}s elapsed)"
        elif (( elapsed % 30 == 0 )); then
            log "⏳ $kind/$name $type='${status:-<none>}' (${elapsed}s elapsed)"
        fi
        sleep "$poll"
        elapsed=$(( elapsed + poll ))
    done

    warn "Timeout after ${timeout}s waiting for $kind/$name $type=True"
    local args=(get "$kind" "$name")
    [[ -n "$ns" ]] && args+=(-n "$ns")
    args+=(-o yaml)
    kube "${args[@]}" 2>/dev/null | sed -n '/^status:/,$p' >&2 || true
    kcm_errors 20m >&2 || true
    return 1
}

# wait_for_valid KIND NAME NAMESPACE TIMEOUT_SECONDS [POLL_SECONDS]
# Templates expose readiness as status.valid rather than a condition.
wait_for_valid() {
    local kind="$1" name="$2" ns="$3" timeout="$4" poll="${5:-5}"
    local elapsed=0 valid="" err=""
    local args=(get "$kind" "$name")
    [[ -n "$ns" ]] && args+=(-n "$ns")

    while (( elapsed < timeout )); do
        valid="$(kube "${args[@]}" -o 'jsonpath={.status.valid}' 2>/dev/null || true)"
        if [[ "$valid" == "true" ]]; then
            log "✅ $kind/$name is valid"
            return 0
        fi
        if (( elapsed % 30 == 0 )); then
            err="$(kube "${args[@]}" -o 'jsonpath={.status.validationError}' 2>/dev/null || true)"
            log "⏳ $kind/$name valid='${valid:-<none>}' ${err:+($err)} (${elapsed}s)"
        fi
        sleep "$poll"
        elapsed=$(( elapsed + poll ))
    done

    warn "Timeout after ${timeout}s waiting for $kind/$name to become valid"
    kube "${args[@]}" -o yaml >&2 || true
    kcm_errors 20m >&2 || true
    return 1
}

# wait_for_ready KIND NAME NAMESPACE TIMEOUT_SECONDS [POLL_SECONDS]
# For objects exposing readiness as status.ready rather than a condition.
# Admission webhooks read that bool, so applying a dependent object without
# waiting here races the controller that sets it.
wait_for_ready() {
    local kind="$1" name="$2" ns="$3" timeout="$4" poll="${5:-5}"
    local elapsed=0 ready=""
    local args=(get "$kind" "$name")
    [[ -n "$ns" ]] && args+=(-n "$ns")

    while (( elapsed < timeout )); do
        ready="$(kube "${args[@]}" -o 'jsonpath={.status.ready}' 2>/dev/null || true)"
        if [[ "$ready" == "true" ]]; then
            ok "$kind/$name is ready"
            return 0
        fi
        if (( elapsed % 30 == 0 )); then
            log "⏳ $kind/$name ready='${ready:-<none>}' (${elapsed}s)"
        fi
        sleep "$poll"
        elapsed=$(( elapsed + poll ))
    done

    warn "Timeout after ${timeout}s waiting for $kind/$name to become ready"
    kube "${args[@]}" -o yaml >&2 2>/dev/null || true
    kcm_errors 10m >&2 || true
    return 1
}

# kcm_errors [SINCE] -- warning events and error log lines from the controllers,
# printed straight into the CI log. A stuck finalizer says nothing by itself;
# the reason is almost always in here.
kcm_errors() {
    local since="${1:-10m}"

    echo "── Warning events (last $since)"
    kube get events -A --field-selector type=Warning \
        --sort-by=.lastTimestamp -o custom-columns=\
'TIME:.lastTimestamp,NS:.metadata.namespace,OBJECT:.involvedObject.name,REASON:.reason,MESSAGE:.message' \
        2>/dev/null | tail -25 || true

    local ns pod
    for ns in "$NAMESPACE" projectsveltos; do
        kube get namespace "$ns" >/dev/null 2>&1 || continue
        while read -r pod; do
            [[ -n "$pod" ]] || continue
            local hits
            # Go's logger wraps long errors as `err=<` ... `>` across several
            # lines. Matching line by line drops the body, which is where the
            # actual reason lives -- keep the continuation lines too.
            hits="$(kube logs -n "$ns" "$pod" --all-containers --since="$since" 2>/dev/null \
                | awk '
                    /"level":"error"|level=error|^E[0-9]{4} |[Ee]rror|failed/ {
                        print; if ($0 ~ /err=<[[:space:]]*$/) inblock=1; next
                    }
                    inblock { print; if ($0 ~ /^[[:space:]]*>/) inblock=0 }
                  ' \
                | grep -viE 'errors?\.go|no error|error_|errorf' \
                | tail -20 || true)"
            [[ -n "$hits" ]] || continue
            echo "── $ns/${pod#pod/}"
            cut -c1-400 <<< "$hits"
        done < <(kube get pods -n "$ns" -o name 2>/dev/null)
    done
}

# describe_stuck KIND NAME NAMESPACE -- why an object will not go away.
describe_stuck() {
    local kind="$1" name="$2" ns="$3"
    local args=(get "$kind" "$name")
    [[ -n "$ns" ]] && args+=(-n "$ns")

    echo "── $kind/$name finalizers and status"
    kube "${args[@]}" -o jsonpath='{"finalizers: "}{.metadata.finalizers}{"\ndeletionTimestamp: "}{.metadata.deletionTimestamp}{"\n"}' 2>/dev/null || true
    kube "${args[@]}" -o yaml 2>/dev/null | sed -n '/^status:/,$p' | sed -n 1,40p || true

    echo "── ServiceSets"
    kube get servicesets -A -o wide 2>/dev/null || true
    echo "── HelmReleases"
    kube get helmreleases -A 2>/dev/null || true
}

# wait_for_absence KIND NAME NAMESPACE TIMEOUT_SECONDS [POLL_SECONDS]
#
# Every DIAG_INTERVAL seconds of waiting it dumps why the object is stuck, so a
# CI log shows the reason instead of a wall of identical "still present" lines.
wait_for_absence() {
    local kind="$1" name="$2" ns="$3" timeout="$4" poll="${5:-5}"
    shift 5 2>/dev/null || shift $#
    local progress=("$@")
    local elapsed=0 rc
    local diag_every="${DIAG_INTERVAL:-120}"

    log "Waiting for $kind/$name to disappear (timeout ${timeout}s)"
    while (( elapsed < timeout )); do
        # `|| rc=$?` rather than a bare call: callers run under `set -e`, where
        # an untested command returning non-zero -- which here is the ordinary
        # answer "it is gone" -- kills the script before $? is ever read.
        rc=0
        resource_exists "$kind" "$name" "$ns" || rc=$?
        case $rc in
            1) ok "$kind/$name is gone"; return 0 ;;
            # The API did not answer. Not an absence, and saying it is would
            # declare a cluster gone on the strength of a failed request.
            2) warn "Cannot reach the API to check $kind/$name -- still waiting" ;;
        esac
        if (( elapsed > 0 && elapsed % diag_every == 0 )); then
            warn "$kind/$name still present after ${elapsed}s -- diagnostics:"
            { describe_stuck "$kind" "$name" "$ns"; kcm_errors 5m; } >&2
        elif (( ${#progress[@]} )); then
            # See wait_for_condition: a removal that takes minutes needs to
            # show what it is still holding on to.
            "${progress[@]}" 2>/dev/null || true
            log "⏳ $kind/$name still present (${elapsed}s elapsed)"
        elif (( elapsed % 30 == 0 )); then
            log "⏳ $kind/$name still present (${elapsed}s elapsed)"
        fi
        sleep "$poll"
        elapsed=$(( elapsed + poll ))
    done

    warn "Timeout after ${timeout}s waiting for $kind/$name to be removed"
    { describe_stuck "$kind" "$name" "$ns"; kcm_errors 20m; } >&2
    return 1
}
