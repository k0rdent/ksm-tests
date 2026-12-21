#!/usr/bin/env bash
# The service sets and the manifests rendered from them.
# shellcheck source=scripts/tests/bash/helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

BIN_DIR="$REPO_ROOT/.bin"
export BIN_DIR
PATH="$BIN_DIR:$PATH"
if ! yq --version 2>&1 | grep -i mikefarah >/dev/null; then
    echo "  ! mikefarah/yq not installed, skipping"
    exit 0
fi

# shellcheck source=scripts/lib/common.sh
source "$SCRIPTS_DIR/lib/common.sh"
# shellcheck source=scripts/lib/services.sh
source "$SCRIPTS_DIR/lib/services.sh"

# ── SCENARIO picks the file ──────────────────────────────────────────────────
# Unset SERVICES_FILE: this test process has already sourced common.sh, which
# exports it, and the child would inherit it instead of deriving it.
set_file() {
    SCENARIO="$1" bash -c "unset SERVICES_FILE; source '$SCRIPTS_DIR/lib/common.sh'; echo \$SERVICES_FILE"
}
assert_contains "101_basic is the default" "$(set_file '')" "101_basic.yaml"
assert_contains "SCENARIO picks the file" "$(set_file 201_svcdep)" "201_svcdep.yaml"
assert_eq "scenarios are discovered from the directory" \
    "101_basic 102_reinstall 201_svcdep 202_svcdep_invalid 301_upgrade 302_upgrade_invalid_atomic 401_mcsdep_valid 402_mcsdep_invalid 403_mcsdep_diamond 501_no_chain 502_chain_boundary 503_direct_chain 504_stepwise_chain" \
    "$(list_scenarios | tr '\n' ' ' | sed 's/ $//')"

# A typo must say what is available rather than just refuse.
out=$(SCENARIO=nope bash -c "unset SERVICES_FILE; source '$SCRIPTS_DIR/lib/common.sh'; check_scenario" 2>&1)
assert_eq "an unknown scenario is rejected" 1 "$?"
assert_contains "lists the available scenarios" "$out" "201_svcdep"

# MCS_NAME and SERVICES_FILE are exported, and a child honours an inherited
# pair over its own SCENARIO. Running several scenarios from one process is
# exactly where that bites: eleven scenarios all deploying the first one's
# services, all green. A run that tests the wrong thing has to fail, not pass.
out=$(MCS_NAME=mcs-101-basic SCENARIO=504_stepwise_chain bash -c \
    "unset SERVICES_FILE; source '$SCRIPTS_DIR/lib/common.sh'; check_scenario" 2>&1)
assert_eq "an MCS_NAME from another scenario is rejected" 1 "$?"
assert_contains "and says what it should have been" "$out" "mcs-504-stepwise-chain"

# A scenario pinned to one mode has to refuse the other: CI reads testMode
# when it picks the jobs, but a local environment is built before anyone looks
# at the scenario file, so nothing else would notice the mismatch.
pinned="$(mktemp --suffix=.yaml)"
printf 'name: pinned\ntestMode: adopted\nservices: []\n' > "$pinned"
out=$(SERVICES_FILE="$pinned" bash -c "source '$SCRIPTS_DIR/lib/common.sh'; check_scenario" 2>&1)
assert_eq "a scenario pinned to adopted is refused in self mode" 1 "$?"
assert_contains "and says which mode it needs" "$out" "TEST_MODE=adopted"
SERVICES_FILE="$pinned" TEST_MODE=adopted bash -c \
    "source '$SCRIPTS_DIR/lib/common.sh'; check_scenario" >/dev/null 2>&1
assert_eq "and accepted in that one" 0 "$?"

# Underscores are legal in a filename but not in a Kubernetes object name, and
# the scenario reaches MCS_NAME.
slug="$(SCENARIO=201_svcdep bash -c "source '$SCRIPTS_DIR/lib/common.sh'; echo \$SCENARIO_SLUG")"
assert_eq "the slug has no underscores" "201-svcdep" "$slug"
mcs="$(SCENARIO=201_svcdep bash -c "unset MCS_NAME; source '$SCRIPTS_DIR/lib/common.sh'; echo \$MCS_NAME")"
assert_not_contains "MCS_NAME has no underscores" "$mcs" "_"

# Metadata and filename must agree, or `make scenarios` and CI would disagree.
while read -r id; do
    [[ -n "$id" ]] || continue
    assert_eq "$id declares its own name" "$id" \
        "$(yq -r '.name' "$SCENARIOS_DIR/$id.yaml")"
    # The group is the outer layer of the hierarchy; without it a scenario
    # silently lands under "Ungrouped".
    assert_not_eq "$id declares a group" "" \
        "$(yq -r '.group // ""' "$SCENARIOS_DIR/$id.yaml")"
done < <(list_scenarios)

assert_eq "the dependency cases share one group" "Service dependencies" \
    "$(yq -r '.group' "$SCENARIOS_DIR/201_svcdep.yaml")"
assert_eq "both dependency cases are in it" "Service dependencies" \
    "$(yq -r '.group' "$SCENARIOS_DIR/202_svcdep_invalid.yaml")"

# Every chart must come from catalog's registry, which is what the values
# nesting below assumes.
all_repos="$(yq -r '.services[].repo' "$SCENARIOS_DIR"/*.yaml | grep -v '^---$' | sort -u)"
assert_eq "all charts come from the catalog registry" \
    "oci://ghcr.io/k0rdent/catalog/charts" "$all_repos"

# ── 101_basic ────────────────────────────────────────────────────────────
SERVICES_FILE="$SCENARIOS_DIR/101_basic.yaml"
assert_eq "01 has one service" 1 "$(service_count)"
assert_eq "traefik has no dependsOn" "" "$(service_field traefik dependsOn)"
assert_eq "traefik waits for its pods" "traefik-" "$(service_field traefik waitForPods)"

# ── 201_svcdep ──────────────────────────────────────────────────────
SERVICES_FILE="$SCENARIOS_DIR/201_svcdep.yaml"
assert_eq "02 has three services" 3 "$(service_count)"
assert_eq "declaration order puts dependencies first" \
    "cert-manager kserve-crd kserve-resources " \
    "$(services_rows | cut -d'|' -f1 | tr '\n' ' ')"
assert_eq "kserve-crd waits for cert-manager" "cert-manager" \
    "$(service_field kserve-crd dependsOn)"
assert_eq "kserve-resources waits for the CRDs" "kserve-crd" \
    "$(service_field kserve-resources dependsOn)"
assert_eq "namespaces are deduplicated" "cert-manager kserve" \
    "$(service_namespaces | tr '\n' ' ' | sed 's/ $//')"

# An empty optional field must not shift the later ones. A whitespace IFS
# collapses runs of separators, which silently moved waitForPods into dependsOn.
assert_eq "every row has 7 fields" 7 \
    "$(services_rows | sed -n 1p | awk -F'|' '{print NF}')"
while IFS="$SERVICE_SEP" read -r n _c _v _r _ns dep wait; do
    [[ "$n" == cert-manager ]] || continue
    assert_eq "cert-manager has no dependsOn" "" "$dep"
    assert_eq "cert-manager keeps its waitForPods" "cert-manager-" "$wait"
done < <(services_rows)

assert_eq "OCI repos are typed for flux" "oci" \
    "$(repo_type oci://ghcr.io/k0rdent/catalog/charts)"
assert_eq "HTTP repos use the default type" "default" \
    "$(repo_type https://traefik.github.io/charts)"

# Catalog's charts are wrappers that declare the upstream chart as a dependency
# of the same name, so values MUST be nested under it. Flatten them and helm
# silently ignores the lot.
assert_contains "cert-manager values are nested under the chart name" \
    "$(service_values cert-manager)" "cert-manager:"
assert_contains "kserve values are nested under the chart name" \
    "$(service_values kserve-resources)" "kserve-resources:"

# valuesTestModeSelf replaces values outright under self-management -- not
# merged, so the block has to be read whole and only for the service that
# declares one. values is what every other mode gets, now and later.
assert_contains "self mode takes valuesTestModeSelf" \
    "$(TEST_MODE=self service_values cert-manager)" "enabled: false"
assert_contains "and adopted mode takes the plain values" \
    "$(TEST_MODE=adopted service_values cert-manager)" "enabled: true"
assert_eq "a service without one keeps its values" \
    "$(TEST_MODE=adopted service_values kserve-resources)" \
    "$(TEST_MODE=self service_values kserve-resources)"

# ── 202_svcdep_invalid: the expect block ────────────────────────────────────────
SERVICES_FILE="$SCENARIOS_DIR/101_basic.yaml"
assert_eq "101_basic expects no failure" "1" "$(expects_failure && echo 0 || echo 1)"
SERVICES_FILE="$SCENARIOS_DIR/201_svcdep.yaml"
assert_eq "the valid chain expects no failure" "1" "$(expects_failure && echo 0 || echo 1)"

SERVICES_FILE="$SCENARIOS_DIR/202_svcdep_invalid.yaml"
assert_eq "the invalid chain expects a failure" "0" "$(expects_failure && echo 0 || echo 1)"
assert_eq "it names the failing service" "cert-manager" "$(expect_field failed)"
assert_eq "graceSeconds is set" "120" "$(expect_field graceSeconds)"
assert_eq "one blocked service" "kserve-crd" "$(expect_list blocked | tr '\n' ' ' | sed 's/ $//')"
assert_eq "one already-deployed service" "traefik" "$(expect_list deployed | tr '\n' ' ' | sed 's/ $//')"

# A name that is not a service in the file would make the whole scenario
# vacuous: nothing would ever be checked and the run would go green.
known_services="$(services_rows | cut -d'|' -f1)"
check_names() { # check_names FIELD < names
    while read -r n; do
        [[ -n "$n" ]] || continue
        assert_contains "expect.$1 '$n' is a declared service" "$known_services" "$n"
    done
}
expect_field failed | check_names failed
expect_list blocked | check_names blocked
expect_list deployed | check_names deployed

# depends_transitively CHILD ANCESTOR -- follow dependsOn up the chain.
depends_transitively() {
    local cur="$1" guard=0
    while [[ -n "$cur" ]] && (( guard < 10 )); do
        cur="$(service_field "$cur" dependsOn)"
        [[ "$cur" == "$2" ]] && return 0
        guard=$(( guard + 1 ))
    done
    return 1
}

# The claims only mean something if the graph actually has this shape: blocked
# services must sit behind the failure, kept ones in front of it.
while read -r n; do
    [[ -n "$n" ]] || continue
    assert_eq "blocked '$n' really depends on the failing service" "0" \
        "$(depends_transitively "$n" "$(expect_field failed)" && echo 0 || echo 1)"
done < <(expect_list blocked)

while read -r n; do
    [[ -n "$n" ]] || continue
    assert_eq "kept '$n' does not depend on the failing service" "1" \
        "$(depends_transitively "$n" "$(expect_field failed)" && echo 0 || echo 1)"
done < <(expect_list deployed)

# ── Upgrades ─────────────────────────────────────────────────────────────────
SERVICES_FILE="$SCENARIOS_DIR/101_basic.yaml"
assert_eq "101_basic has no upgrade block" "1" "$(has_upgrade && echo 0 || echo 1)"

SERVICES_FILE="$SCENARIOS_DIR/301_upgrade.yaml"
assert_eq "the valid upgrade has one" "0" "$(has_upgrade && echo 0 || echo 1)"
assert_eq "it upgrades cert-manager and re-templates traefik" "cert-manager traefik" \
    "$(upgrade_names | tr '\n' ' ' | sed 's/ $//')"
assert_eq "to a version that exists" "1.21.3" "$(upgrade_field cert-manager version)"
assert_eq "it is not atomic" "null" \
    "$(SERVICES_FILE="$SERVICES_FILE" bash -c 'scenario_helm_options 0' 2>/dev/null | yq -r '.atomic')"
# The override must apply only in upgraded mode, or the first deploy would
# already install the new version and there would be nothing to upgrade.
assert_eq "the initial deploy keeps the old version" "1.19.3" \
    "$(effective_version cert-manager initial)"
assert_eq "the upgrade moves to the new one" "1.21.3" \
    "$(effective_version cert-manager upgraded)"
assert_eq "services with no override are unaffected" "41.2.0" \
    "$(effective_version traefik upgraded)"
# templateVersion moves the ServiceTemplate, not the chart.
assert_eq "a templateVersion leaves the chart version alone" "41.2.0" \
    "$(effective_version traefik upgraded)"
assert_eq "and applies only in upgraded mode" "" "$(template_version traefik initial)"

# An upgrade that changes nothing would pass every check while testing nothing.
before="$(mktemp)"; after="$(mktemp)"
render_mcs "$before" initial; render_mcs "$after" upgraded
assert_eq "the initial MCS pins the old template" "cert-manager-1-19-3" \
    "$(yq -r '.spec.serviceSpec.services[] | select(.name=="cert-manager") | .template' "$before")"
assert_eq "the upgraded MCS pins the new one" "cert-manager-1-21-3" \
    "$(yq -r '.spec.serviceSpec.services[] | select(.name=="cert-manager") | .template' "$after")"
assert_eq "untouched services keep their template" "kserve-crd-0-18-0" \
    "$(yq -r '.spec.serviceSpec.services[] | select(.name=="kserve-crd") | .template' "$after")"
assert_eq "the initial MCS pins traefik to its chart's template" "traefik-41-2-0" \
    "$(yq -r '.spec.serviceSpec.services[] | select(.name=="traefik") | .template' "$before")"
assert_eq "the upgraded MCS pins it to the templateVersion's" "traefik-41-2-1" \
    "$(yq -r '.spec.serviceSpec.services[] | select(.name=="traefik") | .template' "$after")"

# The re-templated traefik must differ in spec.version alone, or helm would have
# something to do and the scenario would no longer test a no-op dependency.
tmpl_before="$(mktemp)"; tmpl_after="$(mktemp)"
render_templates "$tmpl_before" initial; render_templates "$tmpl_after" upgraded
st() { yq -r "select(.kind==\"ServiceTemplate\" and .metadata.name==\"$2\") | $3" "$1"; }
assert_eq "the initial deploy renders no re-templated traefik" "" \
    "$(st "$tmpl_before" traefik-41-2-1 .metadata.name)"
assert_eq "the initial templates carry no spec.version" "" \
    "$(yq -r 'select(.kind=="ServiceTemplate") | .spec.version // ""' "$tmpl_before" | sort -u | tr -d '\n')"
assert_eq "the upgrade renders it with its own spec.version" "41.2.1" \
    "$(st "$tmpl_after" traefik-41-2-1 .spec.version)"
assert_eq "over the very same chart version" "41.2.0" \
    "$(st "$tmpl_after" traefik-41-2-1 .spec.helm.chartSpec.version)"
assert_eq "and the old template is still rendered" "41.2.0" \
    "$(st "$tmpl_after" traefik-41-2-0 .spec.helm.chartSpec.version)"

# How the MCS finds the cluster, which is the whole difference between the
# modes. Every one that has a ClusterDeployment selects it by label, and the
# label says which kind it is; only self has nothing to select and asks the
# provider for self-management instead. Rendering just one of them would miss
# the pairing: a selector with selfManagement still set deploys to the
# management cluster as well, and a provider mode with no selector deploys
# there instead of to the cluster it just paid for.
for mode in adopted aws azure gcp; do
    mcs="$(mktemp)"
    TEST_MODE="$mode" CLD_LABEL_VALUE="$mode" render_mcs "$mcs" initial
    assert_eq "$mode selects its own ClusterDeployment by label" "$mode" \
        "$(yq -r ".spec.clusterSelector.matchLabels.$CLD_LABEL_KEY" "$mcs")"
    assert_eq "$mode does not ask for self-management" "null" \
        "$(yq -r '.spec.serviceSpec.provider.selfManagement' "$mcs")"
done

self_mcs="$(mktemp)"; TEST_MODE=self render_mcs "$self_mcs" initial
assert_eq "self mode asks for self-management" "true" \
    "$(yq -r '.spec.serviceSpec.provider.selfManagement' "$self_mcs")"
assert_eq "and selects nothing" "null" \
    "$(yq -r '.spec.clusterSelector' "$self_mcs")"

SERVICES_FILE="$SCENARIOS_DIR/302_upgrade_invalid_atomic.yaml"
assert_eq "the atomic scenario sets atomic" "true" \
    "$(scenario_helm_options 0 | yq -r '.atomic')"
assert_eq "it expects a failure" "cert-manager" "$(upgrade_expect_field failed)"
assert_eq "and a rollback target" "1.19.3" "$(upgrade_expect_field rolledBackTo)"
# The rollback target must be the version actually deployed first, otherwise
# the assertion could pass against a version that was never running.
assert_eq "the rollback target is the deployed version" \
    "$(service_field cert-manager version)" "$(upgrade_expect_field rolledBackTo)"
assert_contains "the values override applies" "$(effective_values cert-manager upgraded)" \
    "replicaCount: -1"
# The upgrade must be a real version change too, not a bare values edit --
# otherwise it exercises a different code path in the provider.
assert_eq "the atomic upgrade also bumps the version" "1.21.3" \
    "$(effective_version cert-manager upgraded)"
assert_eq "and starts from the rollback target" "1.19.3" \
    "$(effective_version cert-manager initial)"
# The override replaces rather than merges, so anything that must survive the
# upgrade has to be repeated in it. Only replicaCount should differ.
assert_contains "the override repeats what must survive" \
    "$(effective_values cert-manager upgraded)" "crds:"
assert_not_contains "the initial values are not invalid" \
    "$(effective_values cert-manager initial)" "replicaCount"
# The self-management override replaces the whole block as well, so it has to
# carry the invalid value too -- without it the upgrade would succeed and the
# scenario would assert a rollback that never happened.
assert_contains "the self-management override still breaks the upgrade" \
    "$(TEST_MODE=self effective_values cert-manager upgraded)" "replicaCount: -1"
assert_contains "and keeps the CRDs out of KCM's way" \
    "$(TEST_MODE=self effective_values cert-manager upgraded)" "enabled: false"
assert_contains "while every other mode installs them" \
    "$(TEST_MODE=adopted effective_values cert-manager upgraded)" "enabled: true"

render_mcs "$after" upgraded
assert_eq "atomic reaches every service in the MCS" "true" \
    "$(yq -r '.spec.serviceSpec.services[] | select(.name=="cert-manager") | .helmOptions.atomic' "$after")"
assert_eq "the atomic upgrade pins the new chart version" "cert-manager-1-21-3" \
    "$(yq -r '.spec.serviceSpec.services[] | select(.name=="cert-manager") | .template' "$after")"
assert_contains "the invalid values are rendered" "$(cat "$after")" "replicaCount: -1"
# Sveltos keeps two revisions by default, which is fewer than a chain needs to
# prove the path it took. Every service gets the larger window, and a scenario
# option is merged on top rather than replacing it.
assert_eq "atomic keeps the history default too" "10" \
    "$(yq -r '.spec.serviceSpec.services[] | select(.name=="cert-manager") | .helmOptions.upgradeOptions.maxHistory' "$after")"
rm -f "$before" "$after"

SERVICES_FILE="$SCENARIOS_DIR/504_stepwise_chain.yaml"
chain_mcs="$(mktemp)"; render_mcs "$chain_mcs" initial
assert_eq "a chain scenario gets the history default" "10" \
    "$(yq -r '.spec.serviceSpec.services[0].helmOptions.upgradeOptions.maxHistory' "$chain_mcs")"
assert_eq "and it is overridable in one place" "3" \
    "$(HELM_MAX_HISTORY=3 bash -c "source '$SCRIPTS_DIR/lib/common.sh'; source '$SCRIPTS_DIR/lib/services.sh'; \
        SERVICES_FILE='$SERVICES_FILE' scenario_helm_options 0" | yq -r '.upgradeOptions.maxHistory')"
rm -f "$chain_mcs"

# Every name in upgrade.expect must be a real service, same trap as expect:.
known_services="$(services_rows | cut -d'|' -f1)"
for f in rolledOut untouched; do
    while read -r n; do
        [[ -n "$n" ]] || continue
        assert_contains "upgrade.expect.$f '$n' is a declared service" "$known_services" "$n"
    done < <(upgrade_expect_list "$f")
done

# ── Rendering 201_svcdep ────────────────────────────────────────────
# Back to the valid chain: the block above pointed SERVICES_FILE elsewhere.
SERVICES_FILE="$SCENARIOS_DIR/201_svcdep.yaml"
setup_mock_bin
write_mock kubectl <<'EOF'
#!/bin/bash
exit 0
EOF

WORKDIR="$(mktemp -d)"
export WORKDIR
# require_cluster wants a regular file, and the mocked kubectl answers for it.
KUBECONFIG_MGMT="$WORKDIR/kubeconfig"
export KUBECONFIG_MGMT
echo "fake" > "$KUBECONFIG_MGMT"
export SERVICES_FILE

# The mocked kubectl never reports a template as valid, so cap the wait: this
# test is about what gets rendered, not about the cluster converging.
TEMPLATES_TIMEOUT=1 bash "$SCRIPTS_DIR/steps/install_servicetemplate.sh" >/dev/null 2>&1 || true
tmpls="$(cat "$WORKDIR/service-templates.rendered.yaml" 2>/dev/null)"
assert_contains "renders the cert-manager ServiceTemplate" "$tmpls" "name: cert-manager-1-19-3"
assert_contains "renders the kserve ServiceTemplate" "$tmpls" "name: kserve-resources-0-18-0"
assert_contains "labels the repo for flux" "$tmpls" "k0rdent.mirantis.com/managed"
assert_contains "marks the catalog repo as OCI" "$tmpls" "type: oci"
# Anchored: sourceRef.kind says HelmRepository too.
assert_eq "one HelmRepository per service" 3 "$(grep -c '^kind: HelmRepository' <<< "$tmpls")"
assert_eq "one ServiceTemplate per service" 3 "$(grep -c '^kind: ServiceTemplate' <<< "$tmpls")"

MCS_TIMEOUT=1 bash "$SCRIPTS_DIR/steps/deploy_mcs.sh" >/dev/null 2>&1 || true
mcs="$(cat "$WORKDIR/service-mcs.rendered.yaml" 2>/dev/null)"
assert_contains "MCS lists cert-manager" "$mcs" "- template: cert-manager-1-19-3"
assert_contains "MCS targets the kserve namespace" "$mcs" "namespace: kserve"
assert_eq "MCS lists every service" 3 "$(grep -c '^      - template:' <<< "$mcs")"

# The values block must stay indented under the service, or the MCS is invalid.
assert_contains "values are nested under the service" "$mcs" "        values: |"
assert_contains "values keep their own indentation" "$mcs" "          cert-manager:"

# Confirm the rendered MCS is valid YAML with the shape KCM expects.
echo "$mcs" > "$WORKDIR/mcs.yaml"
assert_eq "rendered MCS parses as YAML" "MultiClusterService" \
    "$(yq -r '.kind' "$WORKDIR/mcs.yaml" 2>/dev/null)"
assert_eq "kserve-resources depends on kserve-crd" "kserve-crd" \
    "$(yq -r '.spec.serviceSpec.services[] | select(.name=="kserve-resources") | .dependsOn[0].name' "$WORKDIR/mcs.yaml" 2>/dev/null)"
assert_eq "the dependency carries its namespace" "cert-manager" \
    "$(yq -r '.spec.serviceSpec.services[] | select(.name=="kserve-crd") | .dependsOn[0].namespace' "$WORKDIR/mcs.yaml" 2>/dev/null)"
# Independent services must have no dependsOn at all -- a stray one makes KCM
# wait forever for a service that is never deployed.
assert_eq "cert-manager has no dependsOn in the MCS" "null" \
    "$(yq -r '.spec.serviceSpec.services[] | select(.name=="cert-manager") | .dependsOn' "$WORKDIR/mcs.yaml" 2>/dev/null)"
# The values must survive as a nested block, since the chart is a wrapper.
# crds is off on purpose: KCM's own release owns the cert-manager CRDs in the
# cluster the services now deploy into, and a second owner cannot import them.
vals="$(yq -r '.spec.serviceSpec.services[] | select(.name=="cert-manager") | .values' "$WORKDIR/mcs.yaml" 2>/dev/null)"
assert_eq "cert-manager values reach the subchart" "false" \
    "$(yq -r '.["cert-manager"].crds.enabled' <<< "$vals")"
assert_eq "and rename it away from KCM's own" "scenario-cert-manager" \
    "$(yq -r '.["cert-manager"].fullnameOverride' <<< "$vals")"

rm -rf "$WORKDIR" "$MOCK_BIN"
finish
