#! /bin/bash
# Install the lite_posts HAF app into a database that already has a running HAF instance,
# the l2_framework app (schema/context `l2`), AND the lite_account app (schema/context
# `lite_account`). lite_posts is a consumer of both: it uses l2.app_main /
# l2.setup_app_tables / l2.process_block_range and resolves attest_post authority against
# lite-account authority via l2.resolve_authority. It needs a HAF built with the
# l2_framework crypto C functions (hive.l2_transaction_digest, used for content hashing).
#
# The schema and HAF context are `lite_posts` (fixed: index_bridge_comments / the SET
# search_path clauses reference it). The custom_json id this installation listens on
# (= the in-body `app` field = the json_metadata key of the gate's disavowal marker)
# defaults to `lite_posts` and can be overridden with --app-id so a test deployment uses
# its own on-chain namespace (e.g. lite_posts_test) and the release never has to filter
# test data out.
set -e
set -o pipefail

SCRIPTPATH="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 || exit 1; pwd -P )"
SRCPATH="${SCRIPTPATH}/.."

print_help () {
    echo "Usage: $0 [OPTION[=VALUE]]..."
    echo "  --host=VALUE              PostgreSQL host (default: haf)"
    echo "  --port=NUMBER             PostgreSQL port (default: 5432)"
    echo "  --postgres-url=URL        Full PostgreSQL URL (overrides host/port)"
    echo "  --is_forking=TRUE/FALSE   Whether the app context is forking (default: true)"
    echo "  --app-id=NAME             custom_json id (= in-body app) to listen on (default: lite_posts);"
    echo "                            use e.g. lite_posts_test to keep test traffic out of the release namespace"
    echo "  --start-block=NUMBER|head first block to scan (default: 1 = genesis). Blocks before it are"
    echo "                            never processed: only for a fresh deployment / new custom_json namespace"
    echo "  --hivemind-role=NAME      Grant SELECT on lite_posts.attested_posts to this DB role"
    echo "  --help"
}

POSTGRES_USER=${POSTGRES_USER:-"haf_admin"}
POSTGRES_HOST=${POSTGRES_HOST:-"haf"}
POSTGRES_PORT=${POSTGRES_PORT:-5432}
POSTGRES_URL=${POSTGRES_URL:-""}
IS_FORKING=${IS_FORKING:-"true"}
APP_ID=${APP_ID:-""}
START_BLOCK=${START_BLOCK:-""}
HIVEMIND_ROLE=${HIVEMIND_ROLE:-""}
SCHEMA="lite_posts"
POSTGRES_APP_NAME=lite_posts_install

while [ $# -gt 0 ]; do
  case "$1" in
    --host=*)          POSTGRES_HOST="${1#*=}" ;;
    --port=*)          POSTGRES_PORT="${1#*=}" ;;
    --postgres-url=*)   POSTGRES_URL="${1#*=}" ;;
    --is_forking=*)     IS_FORKING="${1#*=}" ;;
    --app-id=*)         APP_ID="${1#*=}" ;;
    --start-block=*)    START_BLOCK="${1#*=}" ;;
    --hivemind-role=*)  HIVEMIND_ROLE="${1#*=}" ;;
    --help)             print_help; exit 0 ;;
    *) echo "ERROR: '$1' is not a valid option"; print_help; exit 1 ;;
  esac
  shift
done

POSTGRES_ACCESS=${POSTGRES_URL:-"postgresql://$POSTGRES_USER@$POSTGRES_HOST:$POSTGRES_PORT/haf_block_log?application_name=${POSTGRES_APP_NAME}"}

echo "Installing lite_posts into schema/context '${SCHEMA}' (custom_json id '${APP_ID:-$SCHEMA}')..."

psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
  -c "CREATE SCHEMA IF NOT EXISTS ${SCHEMA};"

psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
  -c "SET custom.is_forking = '$IS_FORKING'; SET custom.app_id = '$APP_ID'; SET custom.start_block = '$START_BLOCK'; SET SEARCH_PATH TO ${SCHEMA};" \
  -f "$SRCPATH/db/lite_posts.sql"

if [ -n "$HIVEMIND_ROLE" ]; then
  echo "Granting SELECT on ${SCHEMA}.attested_posts to '${HIVEMIND_ROLE}'..."
  psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
    -c "GRANT USAGE ON SCHEMA ${SCHEMA} TO ${HIVEMIND_ROLE};
        GRANT SELECT ON ${SCHEMA}.attested_posts TO ${HIVEMIND_ROLE};"
fi

echo "lite_posts installed."
