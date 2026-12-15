#!/usr/bin/env bash
# Installs everything the E2E suite needs, from scratch and re-runnable:
#   1. tools, custom widget type and agents (sql/setup_agents.sql)
#   2. the E2E app 2641 "UC AI Chat E2E" (app/f2641.sql, built by app/build-app.mjs)
#   3. the UC AI Chat plug-in into app 2641
#   4. an empty chat history for the E2E users (sql/reset_chat_data.sql)
#
# Environment (all optional):
#   SQLCL_CONN      SQLcl connection, default "-name local-apex242-uc_ai"
#   MOCK_BASE_URL   mock LLM as the database sees it,
#                   default http://host.docker.internal:11999/api
#   PLUGIN_EXPORT   plug-in component export to import. Default: the release
#                   file at the uc-ai repo root, which must hold the 23-attribute
#                   plug-in (it declares resume_latest).
set -euo pipefail

cd "$(dirname "$0")"

SQLCL_CONN=${SQLCL_CONN:-"-name local-apex242-uc_ai"}
MOCK_BASE_URL=${MOCK_BASE_URL:-"http://host.docker.internal:11999/api"}
PLUGIN_EXPORT=${PLUGIN_EXPORT:-"$(cd ../.. && pwd)/region_type_plugin_com_united_codes_uc_ai_chat.sql"}

if ! grep -q "p_static_id=>'resume_latest'" "$PLUGIN_EXPORT"; then
  echo "error: $PLUGIN_EXPORT is not the release plug-in (no resume_latest attribute)." >&2
  echo "       Set PLUGIN_EXPORT to a component export of the 23-attribute plug-in." >&2
  exit 1
fi

run_sql() {
  # shellcheck disable=SC2086 # SQLCL_CONN holds several words on purpose
  sql -S $SQLCL_CONN "$@" < /dev/null
}

echo "==> building app/f2641.sql"
node app/build-app.mjs

echo "==> tools, widget type, agents"
run_sql @sql/setup_agents.sql "$MOCK_BASE_URL"

echo "==> app 2641"
run_sql @sql/import_app.sql

echo "==> plug-in from $PLUGIN_EXPORT"
run_sql @sql/import_plugin.sql "$PLUGIN_EXPORT"

echo "==> chat data of the E2E users"
run_sql @sql/reset_chat_data.sql

echo "==> done: https://localhost:8543/ords/r/uc_ai/uc-ai-chat-e2e/basics"
