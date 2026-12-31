#!/usr/bin/env bash
# Teardown in remove_services.sh removes every ServiceTemplate a scenario creates.
# shellcheck source=scripts/tests/bash/helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

BIN_DIR="$REPO_ROOT/.bin"
export BIN_DIR
PATH="$BIN_DIR:$PATH"
if ! yq --version 2>&1 | grep -i mikefarah >/dev/null; then
    echo "  ! mikefarah/yq not installed, skipping"
    exit 0
fi

setup_mock_bin
WORKDIR="$(mktemp -d)"
KUBE_LOG="$WORKDIR/kubectl.log"
KUBECONFIG_MGMT="$WORKDIR/kubeconfig"
echo "fake" > "$KUBECONFIG_MGMT"

export WORKDIR KUBE_LOG KUBECONFIG_MGMT
export KUBECONFIG_CHILD="$KUBECONFIG_MGMT"

# Mock kubectl: succeed on cluster-info and delete (logging deleted resources),
# report resources absent on get so teardown skips waits.
write_mock kubectl <<'EOF'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in
        cluster-info) exit 0 ;;
        delete)
            echo "$*" >> "$KUBE_LOG"
            exit 0
            ;;
        get)
            # resource_exists checks exit code; return 1 for multiclusterservice
            # so remove_one skips waiting, and empty output for lists.
            for a in "$@"; do
                [[ "$a" == "MultiClusterService" ]] && exit 1
            done
            exit 0
            ;;
    esac
done
exit 0
EOF

write_mock helm <<'EOF'
#!/usr/bin/env bash
echo "[]"
EOF

write_mock jq <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
EOF

run_remove() {
    : > "$KUBE_LOG"
    SCENARIO="$1" bash -c "unset SERVICES_FILE MCS_NAME; bash '$SCRIPTS_DIR/steps/remove_services.sh'" >/dev/null 2>&1
}

deleted_templates() {
    awk '/delete servicetemplate / { for (i = 1; i <= NF; i++) if ($i == "servicetemplate") print $(i+1) }' "$KUBE_LOG"
}

# ── 101_basic: flat scenario without upgrade ─────────────────────────────────
run_remove 101_basic
assert_eq "101_basic exits 0" 0 "$?"
assert_eq "101_basic deletes its single ServiceTemplate once" \
    "traefik-41-2-0" "$(deleted_templates | tr '\n' ' ' | sed 's/ $//')"

# ── 301_upgrade: upgraded chart version and templateVersion ──────────────────
run_remove 301_upgrade
assert_eq "301_upgrade exits 0" 0 "$?"
tmpls="$(deleted_templates)"
assert_contains "301_upgrade deletes initial traefik template" "$tmpls" "traefik-41-2-0"
assert_contains "301_upgrade deletes re-templated traefik template" "$tmpls" "traefik-41-2-1"
assert_contains "301_upgrade deletes initial cert-manager template" "$tmpls" "cert-manager-1-19-3"
assert_contains "301_upgrade deletes upgraded cert-manager template" "$tmpls" "cert-manager-1-21-3"
assert_contains "301_upgrade deletes kserve-crd template" "$tmpls" "kserve-crd-0-18-0"

# ── 302_upgrade_invalid_atomic: failed upgrade still created the template ────
run_remove 302_upgrade_invalid_atomic
assert_eq "302_upgrade_invalid_atomic exits 0" 0 "$?"
tmpls="$(deleted_templates)"
assert_contains "302 deletes initial cert-manager template" "$tmpls" "cert-manager-1-19-3"
assert_contains "302 deletes upgraded cert-manager template" "$tmpls" "cert-manager-1-21-3"

# ── 401_mcsdep_valid: services across multiple MultiClusterServices ──────────
run_remove 401_mcsdep_valid
assert_eq "401_mcsdep_valid exits 0" 0 "$?"
tmpls="$(deleted_templates)"
assert_contains "401 deletes MCS 0 cert-manager template" "$tmpls" "cert-manager-1-19-3"
assert_contains "401 deletes MCS 1 traefik template" "$tmpls" "traefik-41-2-0"

# ── 504_stepwise_chain: all versions on the chain ────────────────────────────
run_remove 504_stepwise_chain
assert_eq "504_stepwise_chain exits 0" 0 "$?"
tmpls="$(deleted_templates)"
assert_contains "504 deletes initial chain template" "$tmpls" "cert-manager-1-19-3"
assert_contains "504 deletes intermediate chain template" "$tmpls" "cert-manager-1-20-3"
assert_contains "504 deletes target chain template" "$tmpls" "cert-manager-1-21-3"

rm -rf "$WORKDIR" "$MOCK_BIN"
finish
