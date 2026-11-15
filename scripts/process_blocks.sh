#! /bin/bash
# Start lite_posts block processing (the app's main loop). Run after install_app.sh.
set -e
set -o pipefail

print_help () {
    echo "Usage: $0 [OPTION[=VALUE]]..."
    echo "  --host=VALUE          PostgreSQL host (default: haf)"
    echo "  --port=NUMBER         PostgreSQL port (default: 5432)"
    echo "  --user=NAME           PostgreSQL role (default: haf_admin)"
    echo "  --postgres-url=URL    Full PostgreSQL URL (overrides host/port/user)"
    echo "  --stop-at-block=NUM   Stop after this block (default: run indefinitely)"
    echo "  --help"
}

POSTGRES_USER=${POSTGRES_USER:-"haf_admin"}
POSTGRES_HOST=${POSTGRES_HOST:-"haf"}
POSTGRES_PORT=${POSTGRES_PORT:-5432}
POSTGRES_URL=${POSTGRES_URL:-""}
SCHEMA="lite_posts"
BLOCK_LIMIT=${BLOCK_LIMIT:-null}

while [ $# -gt 0 ]; do
  case "$1" in
    --host=*)          POSTGRES_HOST="${1#*=}" ;;
    --port=*)          POSTGRES_PORT="${1#*=}" ;;
    --user=*)          POSTGRES_USER="${1#*=}" ;;
    --postgres-url=*)  POSTGRES_URL="${1#*=}" ;;
    --stop-at-block=*) BLOCK_LIMIT="${1#*=}" ;;
    --help)            print_help; exit 0 ;;
    *) echo "ERROR: '$1' is not a valid option"; print_help; exit 1 ;;
  esac
  shift
done

POSTGRES_ACCESS=${POSTGRES_URL:-"postgresql://$POSTGRES_USER@$POSTGRES_HOST:$POSTGRES_PORT/haf_block_log?application_name=lite_posts_processing"}

# With LOG_FILE set, all output is also appended to it (haf_api_node keeps it in the
# datadir). tee -i ignores a terminal's SIGINT to the process group, so it outlives the
# stop below; on exit this shell closes the pipe and waits for tee, which would otherwise
# be killed with the container's PID 1 before writing the last lines.
if [ -n "${LOG_FILE:-}" ]; then
  exec > >(exec tee -ia "$LOG_FILE") 2>&1
  log_pid=$!
  trap 'exec >&- 2>&-; wait "$log_pid" || true' EXIT
fi

echo "Starting lite_posts processing (stop-at=${BLOCK_LIMIT})..."

# Record startup time so a container healthcheck can confirm the processor started.
date -uIseconds > /tmp/lite_posts_startup_time.txt

# psql runs in the background so a stop (docker stop's SIGTERM, or SIGINT) reaches this
# shell: bash defers traps while a foreground child runs, and as a container's PID 1 it
# would otherwise ignore SIGTERM. The stop is passed on as SIGINT, which makes psql cancel
# CALL main (its transaction rolls back) and, under ON_ERROR_STOP, exit.
stop_requested=0
trap 'stop_requested=1' TERM INT

psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
  -c "\timing" \
  -c "SET SEARCH_PATH TO ${SCHEMA}, hive, hafd, public;" \
  -c "CALL main('${SCHEMA}'::hive.context_name, ${BLOCK_LIMIT});" &
psql_pid=$!

rc=0
wait "$psql_pid" || rc=$?

if [ "$stop_requested" = 1 ]; then
  echo "Stop requested; cancelling lite_posts processing..."
  # A background job starts with SIGINT ignored and psql installs its cancel handler only
  # once connected, so repeat the SIGINT until it takes; SIGTERM if it never does.
  for _ in $(seq 20); do
    kill -INT "$psql_pid" 2>/dev/null || break
    sleep 0.25
  done
  kill -TERM "$psql_pid" 2>/dev/null || true
  wait "$psql_pid" || true
  echo "lite_posts processing stopped."
  exit 0
fi
exit "$rc"
