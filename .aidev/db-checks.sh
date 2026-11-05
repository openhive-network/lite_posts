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
# tests/integration/haf-local-tools) is baked into the image at /haf_src and the two
# apps this one installs on at /l2_framework and /lite_account by .aidev/runtime/Dockerfile.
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

step_install() {
    # The framework, then lite_account (the app's install needs schemas l2 and
    # lite_account), as the e2e does. The app install includes the hivemind serving seam
    # (db/hivemind_wrapper.sql), which must install without hivemind in the database.
    /l2_framework/scripts/install_app.sh "--postgres-url=$db_url" || return 1
    /lite_account/scripts/install_app.sh "--postgres-url=$db_url" || return 1
    scripts/install_app.sh "--postgres-url=$db_url" || return 1
    check_stages "fresh install" || return 1
    # Reinstall over installed dependencies (what a haf_api_node `up` does): it must
    # notice the context and skip, not fail.
    scripts/install_app.sh "--postgres-url=$db_url" > "$out/install-again.log" 2>&1 || {
        cat "$out/install-again.log"; echo "second install failed"; return 1; }
    grep -q 'already exists' "$out/install-again.log" || {
        cat "$out/install-again.log"; echo "second install did not report the existing context"; return 1; }
    # A context created before the app declared stages: the reinstall gives it them.
    psql "$db_url" -v ON_ERROR_STOP=on -qc "UPDATE hafd.contexts SET stages = NULL WHERE name = 'lite_posts'" || return 1
    scripts/install_app.sh "--postgres-url=$db_url" > "$out/install-stages.log" 2>&1 || {
        cat "$out/install-stages.log"; echo "install over a context without stages failed"; return 1; }
    check_stages "reinstall over a context without stages" || return 1
    # --hivemind-role naming a role this HAF does not have: a warning, not a failure.
    scripts/install_app.sh "--postgres-url=$db_url" --hivemind-role=lite_posts_no_such_role \
        > "$out/install-no-role.log" 2>&1 || {
        cat "$out/install-no-role.log"; echo "install with a missing hivemind role failed"; return 1; }
    grep -q 'role lite_posts_no_such_role does not exist' "$out/install-no-role.log" || {
        cat "$out/install-no-role.log"; echo "install did not warn about the missing hivemind role"; return 1; }
}

step_e2e() {
    # As scripts/run_e2e_test.sh: the test modules are staged into the harness's
    # applications dir (it provides the haf_node fixture); only ours are run.
    local apps=/haf_src/tests/integration/system/applications
    cp "$src"/tests/integration/*.py "$apps/" || return 1
    # The staged test finds this repository through LITE_POSTS_DIR and the two apps it
    # installs first through L2_FRAMEWORK_DIR / LITE_ACCOUNT_DIR (its file location
    # would otherwise name the harness tree).
    export LITE_POSTS_DIR="$src" LITE_ACCOUNT_DIR=/lite_account L2_FRAMEWORK_DIR=/l2_framework \
        HIVED_PATH=/home/hived/bin/hived GET_DEV_KEY_PATH=/home/hived/bin/get_dev_key \
        CLI_WALLET_PATH=/home/hived/bin/cli_wallet BLOCK_LOG_UTIL_PATH=/home/hived/bin/block_log_util \
        COMPRESS_BLOCK_LOG_PATH=/home/hived/bin/compress_block_log DB_URL="$db_url"
    cd "$harness" || return 1
    poetry run pytest -p no:cacheprovider -o addopts= --junitxml="$out/e2e.xml" \
        "$apps/test_lite_posts.py"
}

for s in ${L2_CHECK_STEPS:?L2_CHECK_STEPS must list the steps}; do
    case "$s" in
        install) run install step_install ;;
        e2e) run e2e step_e2e ;;
        *) echo "unknown step: $s" >&2; status=1 ;;
    esac
done
exit "$status"
