#!/usr/bin/env bash
# ナレッジ CSV を取り込む（同じ title は上書き）
#   bash ops/import_knowledge.sh docs/knowledge_template.csv
source "$(dirname "$0")/lib.sh"; load_config; validate_config >/dev/null
csv="${1:?CSV のパス}"; [[ -s "$csv" ]] || die "CSV がありません"
psql_db -P pager=off -v slug="$TENANT_SLUG" -v csv="$(cd "$(dirname "$csv")" && pwd)/$(basename "$csv")" -f "$KIT_DIR/supabase/sql/knowledge_import.sql"
