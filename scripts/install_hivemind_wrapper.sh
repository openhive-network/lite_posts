#! /bin/bash
# Install the lite_posts hivemind lite-aware wrapper (db/hivemind_wrapper.sql) into a DB
# that already has hivemind (schema `hivemind_endpoints`) AND the lite_posts app (schema
# `lite_posts`, providing the attested_posts view). It adds lite_posts.bridge_get_discussion,
# a serving-time wrapper over hivemind_endpoints.bridge_api_get_discussion — zero edits to
# hivemind's own functions.
#
# To make it reachable from clients, expose the `lite_posts` schema to PostgREST (its
# db-schemas / db-extra-search-path) or route to it from hivemind's dispatcher; and grant
# EXECUTE to the PostgREST role with --hivemind-role.
set -e
set -o pipefail

SCRIPTPATH="$( cd -- "$(dirname "$0")" >/dev/null 2>&1 || exit 1; pwd -P )"
SRCPATH="${SCRIPTPATH}/.."

print_help () {
    echo "Usage: $0 [OPTION[=VALUE]]..."
    echo "  --host=VALUE            PostgreSQL host (default: haf)"
    echo "  --port=NUMBER           PostgreSQL port (default: 5432)"
    echo "  --postgres-url=URL      Full PostgreSQL URL (overrides host/port)"
    echo "  --hivemind-role=NAME    Grant EXECUTE on the wrapper to this DB role"
    echo "  --render-base=URL       Default 'view properly' base (else the GUC default https://hive.blog)"
    echo "  --help"
}

POSTGRES_USER=${POSTGRES_USER:-"haf_admin"}
POSTGRES_HOST=${POSTGRES_HOST:-"haf"}
POSTGRES_PORT=${POSTGRES_PORT:-5432}
POSTGRES_URL=${POSTGRES_URL:-""}
HIVEMIND_ROLE=${HIVEMIND_ROLE:-""}
RENDER_BASE=${RENDER_BASE:-""}
POSTGRES_APP_NAME=lite_posts_wrapper_install

while [ $# -gt 0 ]; do
  case "$1" in
    --host=*)          POSTGRES_HOST="${1#*=}" ;;
    --port=*)          POSTGRES_PORT="${1#*=}" ;;
    --postgres-url=*)   POSTGRES_URL="${1#*=}" ;;
    --hivemind-role=*)  HIVEMIND_ROLE="${1#*=}" ;;
    --render-base=*)    RENDER_BASE="${1#*=}" ;;
    --help)             print_help; exit 0 ;;
    *) echo "ERROR: '$1' is not a valid option"; print_help; exit 1 ;;
  esac
  shift
done

POSTGRES_ACCESS=${POSTGRES_URL:-"postgresql://$POSTGRES_USER@$POSTGRES_HOST:$POSTGRES_PORT/haf_block_log?application_name=${POSTGRES_APP_NAME}"}

echo "Installing the lite_posts hivemind wrapper..."

# grant_role is read by the wrapper file's trailing GRANT block via a GUC; set it in the
# same session as the -f so the GRANT fires (empty -> the block skips the grant).
psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
  -c "SET lite_posts.grant_role = '${HIVEMIND_ROLE}';" \
  -f "$SRCPATH/db/hivemind_wrapper.sql"

if [ -n "$RENDER_BASE" ]; then
  echo "Setting lite_posts.render_base = '${RENDER_BASE}' (database default)..."
  DBNAME=$(psql "$POSTGRES_ACCESS" -tAc "SELECT current_database()")
  psql "$POSTGRES_ACCESS" -v ON_ERROR_STOP=on \
    -c "ALTER DATABASE ${DBNAME} SET lite_posts.render_base = '${RENDER_BASE}';"
fi

echo "lite_posts hivemind wrapper installed."
