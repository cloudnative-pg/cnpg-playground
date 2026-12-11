#!/usr/bin/env bash
##
## Copyright © contributors to CloudNativePG, established as
## CloudNativePG a Series of LF Projects, LLC.
##
## Licensed under the Apache License, Version 2.0 (the "License");
## you may not use this file except in compliance with the License.
## You may obtain a copy of the License at
##
##     http://www.apache.org/licenses/LICENSE-2.0
##
## Unless required by applicable law or agreed to in writing, software
## distributed under the License is distributed on an "AS IS" BASIS,
## WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
## See the License for the specific language governing permissions and
## limitations under the License.
##
## SPDX-License-Identifier: Apache-2.0
##

#
# End-to-end test: runs the commands the READMEs tell users to run, so that
# dependency bumps and script changes that break them are caught in CI.
#
# The documented commands are listed in tests/e2e/docs-commands.txt and run here
# with run_doc. See usage() for the scenarios.
#

# Sets "set -euo pipefail", checks kind, kubectl and the container provider,
# and provides REPO_ROOT, KUBE_CONFIG_PATH, K8S_BASE_NAME, RUSTFS_BASE_NAME,
# CONTAINER_PROVIDER and get_cluster_context.
# shellcheck source=../../scripts/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/../../scripts/common.sh"

# setup.sh writes the contexts of the clusters here, and info.sh tells users
# to export it
export KUBECONFIG="${KUBE_CONFIG_PATH}"

READMES=(README.md demo/README.md monitoring/README.md)
DOC_COMMANDS="${REPO_ROOT}/tests/e2e/docs-commands.txt"

# Checked before a scenario starts, so that a missing tool does not cost a
# cluster creation. helm is used by the Klio scenarios only.
REQUIRED_TOOLS=(jq curl envsubst kubectl-cnpg cmctl helm)

# Seconds to wait for:
TIMEOUT_GONE=120    # deleted objects to go away
TIMEOUT_READY=300   # nodes and deployments to be ready, new objects to appear
TIMEOUT_CLUSTER=600 # a PostgreSQL cluster to be ready or to receive data
TIMEOUT_BACKUP=900  # a backup to complete

usage() {
    cat <<'EOF'
Usage: tests/e2e/e2e.sh <scenario> | docs-sync | diagnose

Each scenario is an install variant that the READMEs document. It creates
the playground, checks it, and removes it:

  default       2 regions (eu, na): setup, monitoring, distributed topology
                demo with the Barman Cloud Plugin, replication, scheduled
                backups, Prometheus scraping, monitoring teardown
  klio          1 region: Barman Cloud Plugin + Klio, backups and restores
  klio-only     1 region: Klio alone, backup and restore
  legacy        1 region: in-tree Barman, scheduled backup, demo redeployed after its teardown
  csi-hostpath  1 region: CSI hostpath driver, plus a snapshot backup and
                restore with the manifests in tests/e2e/fixtures

Other commands:

  docs-sync     check that tests/e2e/docs-commands.txt and the READMEs agree
                (no cluster needed)
  diagnose      collect diagnostics of the running playground

Environment:

  E2E_DIAG_DIR  directory for steps.log (the output of the scenario) and for
                the diagnostics, collected when a scenario fails
EOF
}

# --- Output ---

STEPS_LOG=/dev/null
if [ -n "${E2E_DIAG_DIR:-}" ]; then
    mkdir -p "${E2E_DIAG_DIR}"
    STEPS_LOG="${E2E_DIAG_DIR}/steps.log"
fi

log() { echo "$*" | tee -a "${STEPS_LOG}"; }

# fail <message>: report the failure and exit
fail() {
    log "❌ $*" >&2
    if [ -n "${GITHUB_ACTIONS:-}" ]; then
        echo "::error::$*"
        echo "❌ \`${SCENARIO}\`: $*" >>"${GITHUB_STEP_SUMMARY}"
    fi
    exit 1
}

# --- Documented commands ---

# doc_commands <readme>: print "<readme><TAB><command>" for each command of the
# ```bash blocks, in the form tests/e2e/docs-commands.txt describes.
#
# Other blocks are not commands (```console is output, blocks without a
# language are diagrams, configuration and host setup), so they are not
# compared. To keep commands from hiding there, a ```sh, ```shell or ```zsh
# block fails, and so does a line of another block that starts like a
# playground command (./script, kubectl, kind, helm).
doc_commands() {
    awk -v readme="$1" '
        function bad(msg) {
            printf "❌ %s:%d: %s\n", readme, NR, msg > "/dev/stderr"
            rc = 1
        }
        # A fence may be indented and longer than three backticks. The
        # closing one has no language and is at least as long as the opening.
        /^[[:space:]]*```/ {
            fence = $0
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", fence)
            ticks = match(fence, /[^`]/) ? RSTART - 1 : length(fence)
            if (!open) {
                open = ticks
                lang = substr(fence, ticks + 1)
                if (lang ~ /^(sh|shell|zsh)$/)
                    bad("use ```bash for commands, not ```" lang)
                next
            }
            if (ticks >= open && length(fence) == ticks) {
                if (cmd != "") bad("the block ends inside a command")
                open = 0; cmd = ""; depth = 0; continued = 0
                next
            }
        }
        !open { next }
        lang != "bash" {
            if ($0 ~ /^[[:space:]]*(\$ )?([A-Z_]+=[^ ]* )*(\.\/|kubectl |kind |helm )/)
                bad("command outside a ```bash block")
            next
        }
        {
            line = $0
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
            if (line == "" || line ~ /^#/) {
                if (continued) bad("blank line or comment after a \\ continuation")
                next
            }
            if (!continued && line ~ /^(for|while|until|if) /) depth++
            cmd = (cmd == "" ? line : cmd joiner line)
            continued = (line ~ /\\$/)
            sub(/[[:space:]]*\\$/, "", cmd)
            # Inside a for/while/if block, lines are joined as on one shell line
            joiner = (continued || line ~ /(^|[ ;])(do|then|else)$/) ? " " : "; "
            if (!continued && line ~ /^(done|fi)$/) depth--
            if (!continued && depth == 0) { print readme "\t" cmd; cmd = "" }
        }
        END {
            if (open) bad("unclosed ``` block")
            exit rc
        }' "${REPO_ROOT}/$1"
}

# known_commands: print "<readme><TAB><id><TAB><command>" for each line of
# tests/e2e/docs-commands.txt (see its header for the format)
known_commands() {
    awk '
        /^(#|$)/ { next }
        $1 == "@" { readme = $2; next }
        {
            id = $1
            sub(/^[^[:space:]]+[[:space:]]+/, "")
            print readme "\t" id "\t" $0
        }' "${DOC_COMMANDS}"
}

# doc_command <id>: print the documented command with that id
doc_command() {
    local cmd
    cmd=$(known_commands | awk -F'\t' -v id="$1" '$2 == id { print $3; exit }')
    [ -n "${cmd}" ] || fail "no command '$1' in ${DOC_COMMANDS}"
    echo "${cmd}"
}

# run_step <command>: run a command line from the repository root (or from
# RUN_DIR), keeping its output in ${STEP_OUT}. A failure ends the test, unless
# MAY_FAIL is set: then the caller gets the exit status and must check it.
run_step() {
    local cmd=$1 start=${SECONDS} rc=0
    [ -z "${GITHUB_ACTIONS:-}" ] || echo "::group::${cmd}"
    log "▶️  ${cmd}"
    (cd "${RUN_DIR:-${REPO_ROOT}}" && eval "${cmd}") 2>&1 |
        tee "${STEP_OUT}" | tee -a "${STEPS_LOG}" || rc=$?
    [ -z "${GITHUB_ACTIONS:-}" ] || echo "::endgroup::"
    if [ "${rc}" -eq 0 ]; then
        log "✅ Done in $((SECONDS - start))s"
    elif [ -z "${MAY_FAIL:-}" ]; then
        fail "exit ${rc} after $((SECONDS - start))s: ${cmd}"
    fi
    return "${rc}"
}

# run_doc <id> [region...]: run a documented command as written. Regions are
# appended where the docs use the default ones.
run_doc() {
    local cmd
    cmd=$(doc_command "$1") || exit 1
    shift
    run_step "${cmd}${*:+ $*}"
}

# run_doc_local <id>: run a documented command whose example uses the "eu"
# region against the "local" region, as the README tells the reader to do.
# This is the only rewrite of a documented command.
run_doc_local() {
    local cmd
    cmd=$(doc_command "$1") || exit 1
    cmd=${cmd//pg-eu/pg-local}
    run_step "${cmd//kind-k8s-eu/kind-k8s-local}"
}

# report <heading> <lines>: print the heading and the lines, if there are any
report() {
    [ -n "$2" ] || return 0
    printf '❌ %s\n%s\n\n' "$1" "$(sed $'s/^/    /; s/\t/: /' <<<"$2")" >&2
    return 1
}

# docs_sync: fail unless the READMEs and tests/e2e/docs-commands.txt hold the same
# commands, file by file, and every command with an id is run by this script
docs_sync() {
    local -x LC_ALL=C
    local readme out docs="" known tested ids id unused="" rc=0
    for readme in "${READMES[@]}"; do
        out=$(doc_commands "${readme}") || rc=1
        docs+="${out}"$'\n'
    done
    docs=$(sort -u <<<"${docs}" | grep .)
    known=$(known_commands)
    tested=$(awk -F'\t' '$2 != "-"' <<<"${known}")
    ids=$(cut -f2 <<<"${tested}" | sort -u)

    report "In a README but not in tests/e2e/docs-commands.txt. Add each one to the section of its README, as \"<id> <command>\" and call \`run_doc <id>\` in tests/e2e/e2e.sh, or as \"- <command>\" below a comment that says why it is not run:" \
        "$(comm -23 <(echo "${docs}") <(cut -f1,3 <<<"${known}" | sort -u))" || rc=1
    report "In tests/e2e/docs-commands.txt but not in that README. Change the line to match the README, or remove it:" \
        "$(comm -13 <(echo "${docs}") <(cut -f1,3 <<<"${known}" | sort -u))" || rc=1
    report "Listed both with an id and with \"-\" in tests/e2e/docs-commands.txt. Keep one:" \
        "$(comm -12 <(cut -f3 <<<"${tested}" | sort -u) <(awk -F'\t' '$2 == "-" { print $3 }' <<<"${known}" | sort -u))" || rc=1
    report "Ids used for different commands in tests/e2e/docs-commands.txt. Give each command its own id:" \
        "$(cut -f2,3 <<<"${tested}" | sort -u | cut -f1 | uniq -d)" || rc=1
    for id in ${ids}; do
        grep -Eq "run_doc(_local)? ${id}( |;|\$)" "${BASH_SOURCE[0]}" || unused+="${id}"$'\n'
    done
    report "Ids in tests/e2e/docs-commands.txt that tests/e2e/e2e.sh never runs. Call \`run_doc <id>\`, or replace the id with \"-\" below a comment that says why the command is not run:" \
        "${unused%$'\n'}" || rc=1

    [ "${rc}" -eq 0 ] || fail "the READMEs and tests/e2e/docs-commands.txt differ, see above"
    log "✅ The READMEs and tests/e2e/docs-commands.txt agree"
}

# --- Helpers ---

# kube <region> <kubectl arguments...>
kube() { kubectl --context "$(get_cluster_context "$1")" "${@:2}"; }

# retry <seconds> <description> <command...>: run the command every 5 seconds
# until it succeeds. On timeout, print its last output and fail.
retry() {
    local deadline=$((SECONDS + $1)) desc=$2 out
    shift 2
    log "⏳ Waiting for ${desc}"
    until out=$("$@" 2>&1); do
        if ((SECONDS >= deadline)); then
            [ -z "${out}" ] || log "${out}"
            fail "timeout waiting for ${desc}"
        fi
        sleep 5
    done
}

# The functions below marked "probe" are run by retry, by name: shellcheck
# cannot see those calls and reports the functions as unused (SC2329).

# check_nodes <region>: every node of k8s/kind-cluster.yaml must be Ready
check_nodes() {
    local nodes
    nodes=$(grep -c '^- role:' "${REPO_ROOT}/k8s/kind-cluster.yaml")
    retry "${TIMEOUT_READY}" "the ${nodes} nodes of $1 to be Ready" nodes_ready "$1" "${nodes}"
}

# shellcheck disable=SC2329 # probe
nodes_ready() {
    local ready
    kube "$1" get nodes
    ready=$(kube "$1" get nodes -o json | jq '[.items[]
        | select(any(.status.conditions[]; .type == "Ready" and .status == "True"))] | length')
    [ "${ready}" -eq "$2" ]
}

# sql <region> <cluster> <sql>: run SQL on the primary. There is no terminal
# in CI, so no TTY and no stdin.
sql() {
    kubectl cnpg psql "$2" --context "$(get_cluster_context "$1")" \
        --tty=false --stdin=false -- -tAc "$3"
}

# insert_row <region> <cluster>: write the row that assert_row looks for
insert_row() {
    log "✏️  Writing the test row in $2"
    sql "$1" "$2" 'create table e2e (i int); insert into e2e values (42)'
}

# assert_row <region> <cluster>
assert_row() { retry "${TIMEOUT_READY}" "the test row in $2" has_row "$1" "$2"; }

# shellcheck disable=SC2329 # probe
has_row() { [ "$(sql "$1" "$2" 'select i from e2e')" = 42 ]; }

# shellcheck disable=SC2329 # probe
# row_replicated <region> <cluster> <replica region> <replica cluster>: the
# replica cluster reads the WAL archive, so close the current WAL file first
row_replicated() {
    sql "$1" "$2" 'select pg_switch_wal()'
    has_row "$3" "$4"
}

# backup_names <region> <cluster>: names of the Backups of the cluster
backup_names() {
    kube "$1" get backups.postgresql.cnpg.io -o json |
        jq -r --arg c "$2" '.items[] | select(.spec.cluster.name == $c) | .metadata.name'
}

# shellcheck disable=SC2329 # probe
# has_backups <region> <cluster> <count>
has_backups() {
    local names
    names=$(backup_names "$1" "$2")
    [ "$(grep -c . <<<"${names}")" -ge "$3" ]
}

# wait_backup <region> <backup>: the Backup must complete
wait_backup() {
    local region=$1 name=$2 phase deadline=$((SECONDS + TIMEOUT_BACKUP))
    [ -n "${name}" ] || fail "no Backup to wait for"
    log "⏳ Waiting for Backup ${name}"
    while ((SECONDS < deadline)); do
        phase=$(kube "${region}" get "backups.postgresql.cnpg.io/${name}" -o jsonpath='{.status.phase}') || true
        case ${phase} in
            completed) return 0 ;;
            failed) break ;;
        esac
        sleep 5
    done
    kube "${region}" describe "backups.postgresql.cnpg.io/${name}" || true
    fail "Backup ${name} is in phase '${phase}': $(kube "${region}" get "backups.postgresql.cnpg.io/${name}" -o jsonpath='{.status.error}')"
}

# wait_scheduled_backups <region> <cluster> <count>: demo/setup.sh creates one
# ScheduledBackup per backup plugin, with "immediate: true". Each one must
# create a Backup, and every Backup must complete.
wait_scheduled_backups() {
    local name names
    retry "${TIMEOUT_READY}" "$3 scheduled Backup(s) of $2" has_backups "$1" "$2" "$3"
    names=$(backup_names "$1" "$2")
    for name in ${names}; do
        wait_backup "$1" "${name}"
    done
}

# backup_with <region> <cluster> <command...>: run a command that creates one
# Backup of the cluster, and wait for that Backup. Its name is left in BACKUP.
backup_with() {
    local region=$1 cluster=$2 before after
    shift 2
    before=$(backup_names "${region}" "${cluster}")
    "$@"
    after=$(backup_names "${region}" "${cluster}")
    BACKUP=$(comm -13 <(sort <<<"${before}") <(sort <<<"${after}"))
    [ "$(grep -c . <<<"${BACKUP}")" -eq 1 ] ||
        fail "expected one new Backup of ${cluster}, got: ${BACKUP:-none}"
    wait_backup "${region}" "${BACKUP}"
}

# check_restore <barman|klio>: wait for the cluster created by the documented
# restore command, check its data and remove it
check_restore() {
    local restore=pg-local-restore
    run_doc restore-wait
    assert_row local "${restore}"

    # The documented cleanup names the objects of the Klio restore too. After
    # a Barman restore they do not exist: kubectl deletes the cluster, reports
    # the others as NotFound and exits 1. Accept that output, and no other.
    if ! MAY_FAIL=1 run_doc restore-cleanup; then
        if [ "$1" != barman ] || grep -Evq ' deleted( from .* namespace)?$|^Error from server \(NotFound\)' "${STEP_OUT}"; then
            fail "cleanup of the $1 restore failed"
        fi
    fi
    # The next restore uses the same name
    retry "${TIMEOUT_GONE}" "${restore}, its pods and its PVCs to be gone" restore_gone "${restore}"
}

# shellcheck disable=SC2329 # probe
# restore_gone <cluster>
restore_gone() {
    local left
    left=$(kube local get "clusters.postgresql.cnpg.io/$1" --ignore-not-found -o name) &&
        left+=$(kube local get pods,pvc -l "cnpg.io/cluster=$1" -o name) &&
        [ -z "${left}" ]
}

# shellcheck disable=SC2329 # probe
# prometheus_scrapes <region>: Prometheus (monitoring/prometheus-instance) has
# at least one healthy target from the PodMonitor that demo/setup.sh creates
prometheus_scrapes() {
    kube "$1" get --raw \
        '/api/v1/namespaces/prometheus-operator/services/prometheus-operated:web/proxy/api/v1/targets' |
        jq -e --arg pool "podMonitor/default/pg-$1-podmonitor/0" \
            '[.data.activeTargets[] | select(.scrapePool == $pool and .health == "up")] | length > 0'
}

# monitoring_removed <region>: monitoring/teardown.sh removed the Prometheus
# operator and Grafana namespaces
monitoring_removed() {
    local ns
    for ns in prometheus-operator grafana; do
        [ -z "$(kube "$1" get namespace "${ns}" -o name --ignore-not-found)" ] || return 1
    done
}

# leftovers: print the Kind clusters and the RustFS containers of the
# playground. The registry cache containers are not listed: they are meant to
# survive teardown.
leftovers() {
    local clusters containers
    clusters=$(kind get clusters 2>/dev/null) || return
    containers=$(${CONTAINER_PROVIDER} ps -a --format '{{.Names}}') || return
    grep -E "^(${K8S_BASE_NAME}|${RUSTFS_BASE_NAME}-)" <<<"${clusters}"$'\n'"${containers}" || true
}

check_torn_down() {
    local left
    left=$(leftovers) || fail "cannot list the Kind clusters and the containers"
    [ -z "${left}" ] || fail "left behind after teardown: ${left//$'\n'/ }"
}

# The test ends with ./scripts/teardown.sh, which removes every playground
# cluster. Refuse to start if one exists, so that the test never removes a
# playground it did not create.
preflight() {
    local tool left
    for tool in "${REQUIRED_TOOLS[@]}"; do
        command -v "${tool}" >/dev/null || fail "missing command ${tool}"
    done
    left=$(leftovers) || fail "cannot list the Kind clusters and the containers"
    [ -z "${left}" ] ||
        fail "a playground exists (${left//$'\n'/ }). Remove it with ./scripts/teardown.sh first"
}

versions() {
    log "🔧 Tool versions"
    {
        kind version
        kubectl version --client
        kubectl cnpg version
        # cmctl fails on the context that a previous teardown left as current
        KUBECONFIG=/dev/null cmctl version --client --short
        helm version --short
        ${CONTAINER_PROVIDER} --version
    } 2>&1 | tee -a "${STEPS_LOG}"
}

# --- Diagnostics ---

# diagnose: save in E2E_DIAG_DIR what explains a failure.
#   host.txt             containers, memory, disk, logs of the object stores
#   <region>-state.txt   CNPG status, resources and events of the cluster
#   <region>-logs.txt    logs of every pod, also of the previous run of the
#                        containers that restarted
#   <region>-kind/       output of `kind export logs`
# The tool versions are at the top of steps.log.
diagnose() {
    [ -n "${E2E_DIAG_DIR:-}" ] || return 0
    # The CI workflow calls this again after a failed scenario, for the case
    # where the scenario was killed before it could collect anything
    [ ! -e "${E2E_DIAG_DIR}/host.txt" ] || return 0
    log "🔎 Collecting diagnostics in ${E2E_DIAG_DIR}"
    set +e # collect what is available
    local region name namespace pod restarts kube_diag
    {
        ${CONTAINER_PROVIDER} ps -a
        free -m
        df -h
        for name in $(${CONTAINER_PROVIDER} ps -a --format '{{.Names}}' | grep "^${RUSTFS_BASE_NAME}-"); do
            echo "=== logs of ${name}"
            ${CONTAINER_PROVIDER} logs --tail 300 "${name}"
        done
    } >"${E2E_DIAG_DIR}/host.txt" 2>&1
    for region in $(kind get clusters 2>/dev/null | sed -n "s/^${K8S_BASE_NAME}//p"); do
        kube_diag=(kube "${region}" --request-timeout=30s)
        {
            for name in $("${kube_diag[@]}" get clusters.postgresql.cnpg.io -o jsonpath='{.items[*].metadata.name}'); do
                kubectl cnpg status "${name}" --context "$(get_cluster_context "${region}")" --request-timeout=30s
            done
            "${kube_diag[@]}" get clusters.postgresql.cnpg.io,backups.postgresql.cnpg.io,scheduledbackups.postgresql.cnpg.io,pods,pvc -A -o wide
            # Only with the CSI hostpath driver
            "${kube_diag[@]}" get volumesnapshots.snapshot.storage.k8s.io,volumesnapshotcontents.snapshot.storage.k8s.io -A
            "${kube_diag[@]}" describe clusters.postgresql.cnpg.io,backups.postgresql.cnpg.io -A
            "${kube_diag[@]}" get events -A --sort-by=.lastTimestamp
        } >"${E2E_DIAG_DIR}/${region}-state.txt" 2>&1
        "${kube_diag[@]}" get pods -A -o json |
            jq -r '.items[] | "\(.metadata.namespace) \(.metadata.name) \([.status.containerStatuses[]?.restartCount] | add // 0)"' |
            while read -r namespace pod restarts; do
                echo "=== ${namespace}/${pod}"
                "${kube_diag[@]}" logs -n "${namespace}" "${pod}" --all-containers --tail=300 </dev/null
                [ "${restarts}" -gt 0 ] || continue
                echo "=== ${namespace}/${pod} (previous run)"
                "${kube_diag[@]}" logs -n "${namespace}" "${pod}" --all-containers --tail=300 --previous </dev/null
            done >"${E2E_DIAG_DIR}/${region}-logs.txt" 2>&1
        kind export logs --name "${K8S_BASE_NAME}${region}" "${E2E_DIAG_DIR}/${region}-kind" >/dev/null 2>&1
    done
    set -e
}

# EXIT trap of a scenario. On failure the clusters are kept, in CI and
# locally, so that they can be inspected: collect the diagnostics and say how
# to remove them.
on_exit() {
    local rc=$?
    rm -f "${STEP_OUT}"
    [ "${rc}" -ne 0 ] || return 0
    log "❌ Scenario ${SCENARIO} failed"
    diagnose
    log "The clusters are kept for inspection. Remove them with ./scripts/teardown.sh"
}

# --- Scenarios ---
#
# A function named scenario_<name> is a scenario: `tests/e2e/e2e.sh <name>` runs it.

# One-region playground. See tests/e2e/docs-commands.txt for why it is "local".
setup_local() {
    run_doc setup-local
    check_nodes local
}

# Documented Klio backup, then documented Klio restore
klio_backup_and_restore() {
    backup_with local pg-local run_doc_local klio-backup
    run_doc restore-klio
    check_restore klio
}

finish() {
    run_doc demo-teardown
    run_doc teardown
    check_torn_down
}

scenario_default() {
    local region
    run_doc setup
    for region in eu na; do check_nodes "${region}"; done
    run_doc info
    run_doc get-nodes

    # Monitoring first, as the demo prerequisites say, so that demo/setup.sh
    # creates the PodMonitors. monitoring/README.md is written for its directory.
    RUN_DIR="${REPO_ROOT}/monitoring" run_doc monitoring
    for region in eu na; do
        kube "${region}" -n prometheus-operator rollout status deployment/prometheus-operator --timeout="${TIMEOUT_READY}s"
        kube "${region}" -n grafana rollout status deployment/grafana-operator-controller-manager --timeout="${TIMEOUT_READY}s"
        retry "${TIMEOUT_READY}" "the Grafana deployment in ${region}" kube "${region}" -n grafana get deployment/grafana-deployment
        kube "${region}" -n grafana rollout status deployment/grafana-deployment --timeout="${TIMEOUT_READY}s"
    done

    run_doc demo

    # Distributed topology: a row written in eu reaches na through the object store
    insert_row eu pg-eu
    retry "${TIMEOUT_CLUSTER}" "the test row to reach pg-na" row_replicated eu pg-eu na pg-na

    for region in eu na; do
        wait_scheduled_backups "${region}" "pg-${region}" 1
        retry "${TIMEOUT_READY}" "Prometheus to scrape pg-${region}" prometheus_scrapes "${region}"
    done

    RUN_DIR="${REPO_ROOT}/monitoring" run_doc monitoring-teardown
    for region in eu na; do
        retry "${TIMEOUT_READY}" "the monitoring of ${region} to be removed" monitoring_removed "${region}"
    done
    finish
}

scenario_klio() {
    setup_local
    run_doc demo-klio
    wait_scheduled_backups local pg-local 2
    insert_row local pg-local

    # Not documented: a Barman backup taken after the row was written, so
    # that the WAL archive holds the row before the Barman restore
    backup_with local pg-local kubectl cnpg backup pg-local --context "$(get_cluster_context local)" \
        --backup-target primary --method plugin --plugin-name barman-cloud.cloudnative-pg.io
    run_doc restore-barman
    check_restore barman

    klio_backup_and_restore
    finish
}

scenario_klio-only() {
    setup_local
    run_doc demo-klio-only
    wait_scheduled_backups local pg-local 1
    insert_row local pg-local
    klio_backup_and_restore
    finish
}

# demo/README.md says the demo teardown lets you recreate the demonstration
# without reinstalling the playground, so deploy it twice.
scenario_legacy() {
    setup_local
    run_doc demo-legacy
    wait_scheduled_backups local pg-local 1
    run_doc demo-teardown
    run_doc demo-legacy
    wait_scheduled_backups local pg-local 1
    finish
}

# README.md ("Volume Snapshots") documents how to deploy the driver, how to
# find the node of its plugin pod and how to install the requirements, then
# tells the reader to create a cluster. This scenario runs those commands and
# adds what the README leaves to the reader: a cluster on the driver
# (tests/e2e/fixtures), a snapshot backup and a restore from the snapshot.
scenario_csi-hostpath() {
    local node snapshot
    run_doc setup-csi local
    check_nodes local
    run_doc csi-plugin-pod
    run_doc requirements

    node=$(kube local get pods -n default -l app.kubernetes.io/name=csi-hostpathplugin \
        -o jsonpath='{.items[0].spec.nodeName}')
    # shellcheck disable=SC2016 # the variable is for envsubst
    NODE="${node}" envsubst '${NODE}' <"${REPO_ROOT}/tests/e2e/fixtures/csi-cluster.yaml" |
        kube local apply -f -
    kube local wait --timeout "${TIMEOUT_CLUSTER}s" --for=condition=Ready clusters.postgresql.cnpg.io/pg-csi
    insert_row local pg-csi

    backup_with local pg-csi kubectl cnpg backup pg-csi --context "$(get_cluster_context local)" \
        --method volumeSnapshot
    # The cold backup stopped the instance: it must come back
    assert_row local pg-csi
    snapshot=$(kube local get "backups.postgresql.cnpg.io/${BACKUP}" -o json |
        jq -r '.status.snapshotBackupStatus.elements[]? | select(.type == "PG_DATA") | .name')
    [ -n "${snapshot}" ] || fail "Backup ${BACKUP} has no VolumeSnapshot of PGDATA"

    # shellcheck disable=SC2016 # the variables are for envsubst
    NODE="${node}" SNAPSHOT="${snapshot}" envsubst '${NODE} ${SNAPSHOT}' \
        <"${REPO_ROOT}/tests/e2e/fixtures/csi-restore.yaml" | kube local apply -f -
    kube local wait --timeout "${TIMEOUT_CLUSTER}s" --for=condition=Ready clusters.postgresql.cnpg.io/pg-csi-restore
    assert_row local pg-csi-restore

    kube local delete clusters.postgresql.cnpg.io/pg-csi clusters.postgresql.cnpg.io/pg-csi-restore
    finish
}

# --- Main ---

SCENARIO=${1:-}
case ${SCENARIO} in
    docs-sync) docs_sync ;;
    diagnose) diagnose ;;
    *)
        if ! declare -F "scenario_${SCENARIO}" >/dev/null; then
            usage >&2
            exit 2
        fi
        preflight
        STEP_OUT=$(mktemp)
        trap on_exit EXIT
        versions
        "scenario_${SCENARIO}"
        log "✅ Scenario ${SCENARIO} passed"
        ;;
esac
