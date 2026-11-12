#!/usr/bin/env bash
# The step functions are called indirectly, through `step`.
# shellcheck disable=SC2317,SC2329
# The checks AIDEV's verification slots run (.aidev/project.yaml), as one junit
# report per suite: each named step is a test case, its log the failure body.
#
#   .aidev/run-checks.sh <suite> <step>...
#
#   - static   shellcheck over every *.sh (fails on findings); scripts/check_openapi.py
#              (openapi/lite-api.json valid and naming exactly the lite.* methods served);
#              sqlfluff over the SQL, report-only as CI's lint_sql_scripts is (a skipped
#              case naming the count)
#   - install  the l2_framework and lite_account baked into the image, scripts/install_app.sh
#              (refused: no reputation_tracker yet), the image's reputation_tracker, then
#              scripts/install_app.sh, into the image's HAF database; then the app once
#              more: the second run must find the context and skip, not fail; then
#              scripts/process_blocks.sh, which must stop within seconds on SIGTERM (exit 0,
#              session gone) and exit non-zero with the database unreachable
#   - e2e      tests/integration/test_lite_posts.py under HAF's test-tools harness, as
#              CI's test_e2e runs it (scripts/run_e2e_test.sh), with the image's checkouts
#              as L2_FRAMEWORK_DIR, LITE_ACCOUNT_DIR and REPUTATION_TRACKER_DIR=/reputation_tracker:
#              e2e.xml
#
# install and e2e need PostgreSQL (and e2e hived), so they run inside the HAF
# testnet image (this project's runtime) through its own entrypoint, which starts
# PostgreSQL and then runs .aidev/db-checks.sh as a maintenance script with the
# requested steps. The entrypoint needs the image's sudo-capable `hived` user (uid 1000).
#
# Reports go to test-results/<suite>/: junit.xml (one case per step) plus the e2e
# step's pytest junit.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

suite="${1:?usage: $0 <suite> <step>...}"; shift
out="test-results/$suite"
rm -rf "$out"; mkdir -p "$out"
cases="$out/cases.tsv"; : > "$cases"
status=0

# record CASES_FILE NAME RC SECONDS LOG
record() {
    if [ "$3" -eq 0 ]; then
        printf 'case\t%s\tpass\t%s\t\n' "$2" "$4" >> "$1"
    else
        printf 'case\t%s\tfail\t%s\texit %s\t%s\n' "$2" "$4" "$3" "$5" >> "$1"
    fi
}

step() {
    local name="$1"; shift
    local log="$out/$name.log" t0=$SECONDS rc=0
    echo "== $name" >&2
    "$@" > "$log" 2>&1 < /dev/null || rc=$?
    [ "$rc" -eq 0 ] || { status=1; tail -40 "$log" >&2; }
    record "$cases" "$name" "$rc" "$((SECONDS - t0))" "$log"
}

static_shellcheck() {
    find . -name '*.sh' -not -path './.git/*' -print0 | xargs -0 shellcheck -x
}

# Report-only, like CI's lint_sql_scripts (`|| true`): the count goes into a skipped
# case so the findings are visible without failing the suite.
static_sqlfluff() {
    local log="$out/sqlfluff.log" summary
    sqlfluff lint --dialect postgres --format json --write-output "$out/sql-lint.json" db tests > "$log" 2>&1 < /dev/null || true
    summary=$(python3 -c '
import json, sys
try:
    files = json.load(open(sys.argv[1]))
except Exception as e:  # noqa: BLE001 - any problem reading the report is the message
    print(f"no report ({e})"); sys.exit()
hit = [f for f in files if f.get("violations")]
n = sum(len(f["violations"]) for f in hit)
print(f"{n} findings in {len(hit)} of {len(files)} files")
' "$out/sql-lint.json")
    printf 'case\tsqlfluff\tskip\t0\treport-only (as CI): %s, see sql-lint.json\n' "$summary" >> "$cases"
}

# The PostgreSQL-backed steps, in one entrypoint run; db-checks.sh appends their cases.
db_steps() {
    if [ "$(id -u)" != 1000 ] || ! sudo -n true 2>/dev/null; then
        echo "the HAF entrypoint needs the image's sudo-capable hived user (uid 1000); running as uid $(id -u)" >&2
        for s in "$@"; do printf 'case\t%s\tfail\t0\tnot run: needs uid 1000 with sudo\n' "$s" >> "$cases"; done
        status=1
        return
    fi
    echo "== postgres + $*" >&2
    L2_CHECK_OUT="$PWD/$out" L2_CHECK_STEPS="$*" \
        /home/hived/docker_entrypoint.sh --execute-maintenance-script="$PWD/.aidev/db-checks.sh" \
        > "$out/entrypoint.log" 2>&1 < /dev/null || status=1
    if grep -q $'\tfail\t' "$cases"; then status=1; tail -40 "$out/entrypoint.log" >&2; fi
}

db=()
for s in "$@"; do
    case "$s" in
        static) step shellcheck static_shellcheck; step openapi python3 scripts/check_openapi.py; static_sqlfluff ;;
        install|e2e) db+=("$s") ;;
        *) echo "unknown step: $s" >&2; exit 2 ;;
    esac
done
[ "${#db[@]}" -eq 0 ] || db_steps "${db[@]}"

python3 .aidev/junit_cases.py "$out/junit.xml" "$suite" "$cases"
exit "$status"
