#! /bin/bash
# Install the lite_posts HAF app into a database that already has a running HAF instance,
# the l2_framework app (schema/context `l2`), the lite_account app (schema/context
# `lite_account`) AND reputation_tracker (context --reptracker-schema, default
# `reptracker_app`, the name hivemind uses). lite_posts is a consumer of all three: it uses
# l2.app_main / l2.setup_app_tables / l2.process_block_range, resolves attest_post authority
# against lite-account authority via l2.resolve_authority, and computes its lite reputation
# ledger from reputation_tracker's voter reputations (it is registered as depending on it, so
# reputation_tracker is installed first; without its context the install is refused). It
# needs a HAF built with the l2_framework crypto C functions (hive.l2_transaction_digest,
# used for content hashing).
#
# The schema and HAF context are `lite_posts` (fixed: index_bridge_comments / the SET
# search_path clauses reference it). The custom_json id this installation listens on
# (= the in-body `app` field = the json_metadata key of the gate's disavowal marker)
# defaults to `lite_posts` and can be overridden with --app-id so a test deployment uses
# its own on-chain namespace (e.g. lite_posts_test) and the release never has to filter
# test data out.
#
# It also installs the hivemind serving seam (db/hivemind_wrapper.sql: lite_posts.intercept
# and the bridge/condenser/lite wrappers). No hivemind is needed at install time: hivemind's
# functions are resolved when called. --hivemind-role grants hivemind's DB role what the
# seam uses and turns the seam on for this database (ALTER DATABASE ... SET
# hivemind.lite_intercept = 'on'; pooled connections pick that up only when they reconnect;
# the off switch is ALTER DATABASE <db> RESET hivemind.lite_intercept). A role that does
# not exist (a HAF without hivemind) is skipped with a warning. The role is recorded
# (app_config `hivemind_role`) so that regenerating the intercept -- on every install, and
# whenever an extension app registers with lite_posts.register_intercept_extension -- keeps
# its grant. Registered extensions survive a reinstall: the intercept is rebuilt from them.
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
    echo "  --hivemind-role=NAME      Grant this DB role (hivemind's PostgREST role) the serving seam and"
    echo "                            turn the seam on (hivemind.lite_intercept = on for this database)"
    echo "  --render-base=URL         'View properly' link base of the attribution header (database"
    echo "                            default of lite_posts.render_base; unset: https://hive.blog)"
    echo "  --reptracker-schema=NAME  reputation_tracker's schema/context, installed before lite_posts"
    echo "                            (default: reptracker_app)"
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
RENDER_BASE=${RENDER_BASE:-""}
REPTRACKER_SCHEMA=${REPTRACKER_SCHEMA:-"reptracker_app"}
# reported by lite.get_info; the image sets it from the build's commit. A full sha is cut
# to the 8 chars of the image tag, so get_info names the tag operators pin.
VERSION=${LITE_POSTS_VERSION:-$(git -C "$SRCPATH" rev-parse --short=8 HEAD 2>/dev/null || echo unknown)}
if [[ "$VERSION" =~ ^[0-9a-f]{40}$ ]]; then
  VERSION=${VERSION:0:8}
fi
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
    --render-base=*)    RENDER_BASE="${1#*=}" ;;
    --reptracker-schema=*) REPTRACKER_SCHEMA="${1#*=}" ;;
    --help)             print_help; exit 0 ;;
    *) echo "ERROR: '$1' is not a valid option"; print_help; exit 1 ;;
  esac
  shift
done

POSTGRES_ACCESS=${POSTGRES_URL:-"postgresql://$POSTGRES_USER@$POSTGRES_HOST:$POSTGRES_PORT/haf_block_log?application_name=${POSTGRES_APP_NAME}"}

if ! [[ "$REPTRACKER_SCHEMA" =~ ^[a-z_][a-z0-9_]*$ ]]; then
  echo "ERROR: --reptracker-schema '${REPTRACKER_SCHEMA}' is not a schema name"
  exit 1
fi
# As hivemind's install_preconditions.sql: refuse before creating anything. (db/lite_posts.sql
# checks it again for a direct psql install.)
if [ "$(psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on -tAc "SELECT hive.app_context_exists('${REPTRACKER_SCHEMA}')")" != "t" ]; then
  echo "ERROR: reputation_tracker context '${REPTRACKER_SCHEMA}' does not exist: install reputation_tracker (schema ${REPTRACKER_SCHEMA}) before lite_posts, or name its schema with --reptracker-schema"
  exit 1
fi

echo "Installing lite_posts into schema/context '${SCHEMA}' (custom_json id '${APP_ID:-$SCHEMA}', reputation_tracker '${REPTRACKER_SCHEMA}')..."

psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
  -c "CREATE SCHEMA IF NOT EXISTS ${SCHEMA};"

psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
  -c "SET custom.is_forking = '$IS_FORKING'; SET custom.app_id = '$APP_ID'; SET custom.start_block = '$START_BLOCK'; SET custom.version = '$VERSION'; SET custom.hivemind_role = '$HIVEMIND_ROLE'; SET custom.reptracker_schema = '$REPTRACKER_SCHEMA'; SET SEARCH_PATH TO ${SCHEMA};" \
  -f "$SRCPATH/db/lite_posts.sql" \
  -f "$SRCPATH/db/hivemind_wrapper.sql"

if [ -n "$RENDER_BASE" ]; then
  echo "Setting lite_posts.render_base = '${RENDER_BASE}' (database default)..."
  DBNAME=$(psql "$POSTGRES_ACCESS" -tAc "SELECT current_database()")
  psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
    -c "ALTER DATABASE \"${DBNAME}\" SET lite_posts.render_base = '${RENDER_BASE}';"
fi

echo "lite_posts installed."
