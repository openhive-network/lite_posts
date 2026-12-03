#!/usr/bin/env bash
# The step functions are called indirectly, through `run`.
# shellcheck disable=SC2317,SC2329
# Runs inside the HAF testnet image as the maintenance script of its entrypoint,
# after PostgreSQL is up (.aidev/run-checks.sh starts it):
#
#   L2_CHECK_OUT=<report dir> L2_CHECK_STEPS="install e2e" \
#     /home/hived/docker_entrypoint.sh --execute-maintenance-script=/work/.aidev/db-checks.sh
#
# One case per step is appended to $L2_CHECK_OUT/cases.tsv (see run-checks.sh); the
# e2e step also writes its pytest junit there. The harness (HAF's
# tests/integration/haf-local-tools) is baked into the image at /haf_src and the three
# apps this one installs on at /l2_framework, /lite_account and /reputation_tracker by
# .aidev/runtime/Dockerfile.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
src="$PWD"
out="${L2_CHECK_OUT:?L2_CHECK_OUT must name the report directory}"
cases="$out/cases.tsv"
export PATH="$HOME/.local/bin:$PATH"
harness=/haf_src/tests/integration/haf-local-tools
db_url="postgresql://haf_admin@127.0.0.1:5432/haf_block_log"
status=0

run() {  # name command...
    local name="$1"; shift
    local log="$out/$name.log" t0=$SECONDS rc=0
    echo "== $name" >&2
    "$@" > "$log" 2>&1 < /dev/null || rc=$?
    if [ "$rc" -eq 0 ]; then
        printf 'case\t%s\tpass\t%s\t\n' "$name" "$((SECONDS - t0))" >> "$cases"
    else
        status=1
        printf 'case\t%s\tfail\t%s\texit %s\t%s\n' "$name" "$((SECONDS - t0))" "$rc" "$log" >> "$cases"
    fi
}

check_stages() {  # what
    local stages
    stages=$(psql "$db_url" -v ON_ERROR_STOP=on -tAc \
        "SELECT array_agg(s.name::text ORDER BY s.ord) FROM hafd.contexts c,
                unnest(c.stages) WITH ORDINALITY AS s(name, distance, blocks_limit, alarm, ord)
         WHERE c.name = 'lite_posts'") || return 1
    [ "$stages" = "{MASSIVE_PROCESSING,live}" ] || {
        echo "$1: lite_posts stages are '$stages', expected MASSIVE_PROCESSING then live"; return 1; }
}

# reputation_tracker's installer reads a version file generate_version_sql.sh writes from git,
# which the image's checkout has not: install from a staged copy carrying one.
install_reptracker() {
    local stage
    stage="$(mktemp -d)" || return 1
    cp -R /reputation_tracker/. "$stage/" || return 1
    [ -f "$stage/scripts/set_version_in_sql.pgsql" ] ||
        echo "TRUNCATE TABLE version; INSERT INTO version(git_hash) VALUES ('aidev');" \
            > "$stage/scripts/set_version_in_sql.pgsql"
    "$stage/scripts/install_app.sh" "--postgres-url=$db_url"
}

table_count() {  # the lite reputation ledger's tables that exist and are registered with HAF
    psql "$db_url" -v ON_ERROR_STOP=on -tAc \
        "SELECT count(*) FROM hafd.registered_tables
         WHERE origin_table_schema = 'lite_posts'
           AND origin_table_name IN ('lite_reputations', 'lite_active_votes', 'reputation_claims')"
}

step_install() {
    # The framework, then lite_account, then reputation_tracker (the app's install needs
    # schemas l2 and lite_account and the reptracker_app context), as the e2e does. The app
    # install includes the hivemind serving seam (db/hivemind_wrapper.sql), which must
    # install without hivemind in the database.
    /l2_framework/scripts/install_app.sh "--postgres-url=$db_url" || return 1
    /lite_account/scripts/install_app.sh "--postgres-url=$db_url" || return 1
    # Before reputation_tracker: refused, naming its schema, and nothing left behind.
    if scripts/install_app.sh "--postgres-url=$db_url" > "$out/install-no-reptracker.log" 2>&1; then
        cat "$out/install-no-reptracker.log"; echo "install without reputation_tracker succeeded"; return 1
    fi
    grep -q "reputation_tracker context 'reptracker_app' does not exist" "$out/install-no-reptracker.log" || {
        cat "$out/install-no-reptracker.log"; echo "the refusal does not name reptracker_app"; return 1; }
    [ "$(psql "$db_url" -tAc "SELECT hive.app_context_exists('lite_posts')")" = f ] || {
        echo "the refused install left a lite_posts context"; return 1; }
    install_reptracker || return 1
    scripts/install_app.sh "--postgres-url=$db_url" || return 1
    check_stages "fresh install" || return 1
    local deps
    deps=$(psql "$db_url" -v ON_ERROR_STOP=on -tAc \
        "SELECT string_agg(d.depends_on, ',' ORDER BY d.depends_on) FROM hafd.application_dependencies d
         WHERE d.application = 'lite_posts'") || return 1
    [ "$deps" = "l2,lite_account,reputation_tracker" ] || {
        echo "lite_posts depends on '$deps', expected l2, lite_account and reputation_tracker"; return 1; }
    [ "$(table_count)" = 3 ] || { echo "fresh install: the reputation tables are not all registered"; return 1; }
    # Reinstall over installed dependencies (what a haf_api_node `up` does): it must
    # notice the context and skip, not fail.
    scripts/install_app.sh "--postgres-url=$db_url" > "$out/install-again.log" 2>&1 || {
        cat "$out/install-again.log"; echo "second install failed"; return 1; }
    grep -q 'already exists' "$out/install-again.log" || {
        cat "$out/install-again.log"; echo "second install did not report the existing context"; return 1; }
    [ "$(psql "$db_url" -tAc "SELECT count(*) FROM hafd.application_dependencies
                               WHERE application = 'lite_posts' AND depends_on = 'reputation_tracker'")" = 1 ] || {
        echo "the reinstall lost the reputation_tracker dependency"; return 1; }
    # A deployment that predates the reputation ledger gets its tables from the next install
    # (lite_profiles, which reads one, is recreated by every install).
    psql "$db_url" -v ON_ERROR_STOP=on -qc "DROP VIEW lite_posts.lite_profiles" || return 1
    for t in lite_reputations lite_active_votes reputation_claims; do
        psql "$db_url" -v ON_ERROR_STOP=on -qc "DROP TABLE lite_posts.$t" || return 1
    done
    scripts/install_app.sh "--postgres-url=$db_url" > "$out/install-tables.log" 2>&1 || {
        cat "$out/install-tables.log"; echo "install over a context without the reputation tables failed"; return 1; }
    [ "$(table_count)" = 3 ] || { echo "the reinstall did not add the reputation tables"; return 1; }
    # A context created before the app declared stages: the reinstall gives it them.
    psql "$db_url" -v ON_ERROR_STOP=on -qc "UPDATE hafd.contexts SET stages = NULL WHERE name = 'lite_posts'" || return 1
    scripts/install_app.sh "--postgres-url=$db_url" > "$out/install-stages.log" 2>&1 || {
        cat "$out/install-stages.log"; echo "install over a context without stages failed"; return 1; }
    check_stages "reinstall over a context without stages" || return 1
    # A deployment from before bridge_gates.gateway_url, with a gate registered: the next
    # install adds the column (through HAF's registered-table event trigger) and the gate
    # reads NULL. The context has never run, so its shadow table is empty.
    psql "$db_url" -v ON_ERROR_STOP=on -qc "ALTER TABLE lite_posts.bridge_gates DROP COLUMN gateway_url" || return 1
    psql "$db_url" -v ON_ERROR_STOP=on -qc \
        "INSERT INTO lite_posts.bridge_gates(account_name, registered_block) VALUES ('old-gate', 1)" || return 1
    scripts/install_app.sh "--postgres-url=$db_url" > "$out/install-gateway-url.log" 2>&1 || {
        cat "$out/install-gateway-url.log"; echo "install over bridge_gates without gateway_url failed"; return 1; }
    [ "$(psql "$db_url" -v ON_ERROR_STOP=on -tAc "SELECT gateway_url IS NULL FROM lite_posts.bridge_gates
                                                  WHERE account_name = 'old-gate'")" = t ] || {
        echo "the reinstall did not add bridge_gates.gateway_url (NULL for the existing gate)"; return 1; }
    [ "$(psql "$db_url" -v ON_ERROR_STOP=on -tAc "SELECT 'gateway_url' = ANY(origin_table_columns)
                                                  FROM hafd.registered_tables WHERE origin_table_schema = 'lite_posts'
                                                    AND origin_table_name = 'bridge_gates'")" = t ] || {
        echo "HAF's registration of bridge_gates does not list gateway_url"; return 1; }
    psql "$db_url" -v ON_ERROR_STOP=on -qc "DELETE FROM lite_posts.bridge_gates WHERE account_name = 'old-gate'" || return 1
    # --hivemind-role naming a role this HAF does not have: a warning, not a failure.
    scripts/install_app.sh "--postgres-url=$db_url" --hivemind-role=lite_posts_no_such_role \
        > "$out/install-no-role.log" 2>&1 || {
        cat "$out/install-no-role.log"; echo "install with a missing hivemind role failed"; return 1; }
    grep -q 'role lite_posts_no_such_role does not exist' "$out/install-no-role.log" || {
        cat "$out/install-no-role.log"; echo "install did not warn about the missing hivemind role"; return 1; }
}

# Runs after step_install. docker stop's SIGTERM must end process_blocks.sh within seconds,
# with exit 0 and its CALL main cancelled server-side; a psql failure must stay non-zero.
step_process_blocks() {
    local log="$out/process-blocks.log" pid rc=0 t0 i active
    local session="SELECT count(*) FROM pg_stat_activity WHERE application_name = 'lite_posts_processing'"
    scripts/process_blocks.sh "--postgres-url=$db_url?application_name=lite_posts_processing" > "$log" 2>&1 &
    pid=$!
    for i in $(seq 120); do
        active=$(psql "$db_url" -tAc "$session AND state = 'active' AND query LIKE 'CALL main%'")
        [ "$active" = 1 ] && break
        kill -0 "$pid" 2>/dev/null || { cat "$log"; echo "process_blocks.sh exited before CALL main ran"; return 1; }
        sleep 0.5
    done
    [ "$active" = 1 ] || { cat "$log"; echo "CALL main never ran (try $i)"; kill -KILL "$pid"; return 1; }
    t0=$(date +%s)
    kill -TERM "$pid"
    wait "$pid" || rc=$?
    cat "$log"
    [ "$rc" = 0 ] || { echo "process_blocks.sh exited $rc on SIGTERM, expected 0"; return 1; }
    [ $(( $(date +%s) - t0 )) -lt 10 ] || { echo "process_blocks.sh took $(( $(date +%s) - t0 ))s to stop"; return 1; }
    for i in $(seq 20); do
        [ "$(psql "$db_url" -tAc "$session")" = 0 ] && break
        sleep 0.25
    done
    [ "$(psql "$db_url" -tAc "$session")" = 0 ] || { echo "the lite_posts_processing session outlived the stop"; return 1; }
    if scripts/process_blocks.sh "--postgres-url=postgresql://haf_admin@127.0.0.1:1/haf_block_log" > "$out/process-blocks-fail.log" 2>&1; then
        cat "$out/process-blocks-fail.log"; echo "process_blocks.sh exited 0 with the database unreachable"; return 1
    fi
}

step_e2e() {
    # As scripts/run_e2e_test.sh: the test modules are staged into the harness's
    # applications dir (it provides the haf_node fixture); only ours are run.
    local apps=/haf_src/tests/integration/system/applications
    cp "$src"/tests/integration/*.py "$apps/" || return 1
    # The staged test finds this repository through LITE_POSTS_DIR and the three apps it
    # installs first through L2_FRAMEWORK_DIR / LITE_ACCOUNT_DIR / REPUTATION_TRACKER_DIR
    # (its file location would otherwise name the harness tree).
    export LITE_POSTS_DIR="$src" LITE_ACCOUNT_DIR=/lite_account L2_FRAMEWORK_DIR=/l2_framework \
        REPUTATION_TRACKER_DIR=/reputation_tracker \
        HIVED_PATH=/home/hived/bin/hived GET_DEV_KEY_PATH=/home/hived/bin/get_dev_key \
        CLI_WALLET_PATH=/home/hived/bin/cli_wallet BLOCK_LOG_UTIL_PATH=/home/hived/bin/block_log_util \
        COMPRESS_BLOCK_LOG_PATH=/home/hived/bin/compress_block_log DB_URL="$db_url"
    cd "$harness" || return 1
    poetry run pytest -p no:cacheprovider -o addopts= --junitxml="$out/e2e.xml" \
        "$apps/test_lite_posts.py"
}

for s in ${L2_CHECK_STEPS:?L2_CHECK_STEPS must list the steps}; do
    case "$s" in
        install) run install step_install; run process_blocks step_process_blocks ;;
        e2e) run e2e step_e2e ;;
        *) echo "unknown step: $s" >&2; status=1 ;;
    esac
done
exit "$status"
