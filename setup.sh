#!/usr/bin/env bash
# =============================================================================
# LINE WORKS AI秘書 導入キット セットアップ
#   bash setup.sh                全部（チェック → DB → 関数 → Vault → テナント登録 → プロンプト生成）
#   bash setup.sh --check-only   config.env と鍵のチェックだけ
#   bash setup.sh --tenant-only  テナント・owner 登録だけやり直す（OWNER_USER_ID を後から入れたとき）
#   bash setup.sh --secrets-only Vault の鍵だけ入れ直す（入れ直した後は関数を再デプロイ＝このスクリプトが自動で実行）
# 必要なもの: supabase CLI（supabase login 済み）, psql, openssl, curl, python3
# 鍵は画面・コマンド引数に出さない。
# =============================================================================
source "$(dirname "$0")/ops/lib.sh"
MODE="${1:-all}"
cd "$KIT_DIR"

need() { command -v "$1" >/dev/null || die "$1 が見つかりません（$2）"; }
need psql "PostgreSQL クライアント: apt install postgresql-client / brew install libpq"
need openssl "openssl"; need curl "curl"; need python3 "python3"
[[ "$MODE" == --check-only || "$MODE" == --tenant-only ]] || need supabase "Supabase CLI: https://supabase.com/docs/guides/cli （導入後 supabase login）"

echo "== 1. 設定と鍵のチェック"
load_config; validate_config
source ops/check_secrets.sh
[[ "$MODE" == --check-only ]] && exit 0

echo "== 2. データベース接続"
psql_db -c 'select 1' >/dev/null || die "接続できません（接続文字列・パスワード・IPv4 なら Session pooler を使う）"
ok "接続 OK"

deploy_functions() {
  for fn in lineworks-callback lineworks-send; do
    supabase functions deploy "$fn" --no-verify-jwt --project-ref "$SUPABASE_PROJECT_REF" --workdir "$KIT_DIR" --use-api >/dev/null 2>&1 \
      || supabase functions deploy "$fn" --no-verify-jwt --project-ref "$SUPABASE_PROJECT_REF" --workdir "$KIT_DIR" \
      || die "$fn のデプロイに失敗（supabase login 済みか確認）"
    ok "関数をデプロイ: $fn（verify_jwt=false）"
  done
}

put_secrets() {
  local t="$TMP_SECRETS"
  printf '%s' "$LW_CLIENT_ID" > "$t/v_client_id";             vault_put "${VAULT_PREFIX}_client_id" "$t/v_client_id"
  printf '%s' "$LW_SERVICE_ACCOUNT" > "$t/v_sa";              vault_put "${VAULT_PREFIX}_service_account" "$t/v_sa"
  printf '%s' "$GROKBOT_WEBHOOK_URL" > "$t/v_furl";           vault_put "${VAULT_PREFIX}_forward_url" "$t/v_furl"
  tr -d '\r\n' < "$(secret_file lw_client_secret 'Client Secret')" > "$t/v_cs";         vault_put "${VAULT_PREFIX}_client_secret" "$t/v_cs"
  tr -d '\r\n' < "$(secret_file lw_bot_secret 'Bot Secret')" > "$t/v_bs";               vault_put "${VAULT_PREFIX}_bot_secret" "$t/v_bs"
  tr -d '\r\n' < "$(secret_file grokbot_webhook_secret 'Grok Bot webhook シークレット')" > "$t/v_fk"; vault_put "${VAULT_PREFIX}_forward_key" "$t/v_fk"
  local pk; pk="$(secret_file lw_private_key.pem '秘密鍵ファイル')"
  if grep -q 'BEGIN RSA PRIVATE KEY' "$pk"; then openssl pkcs8 -topk8 -nocrypt -in "$pk" -out "$t/v_pk" 2>/dev/null; else cp "$pk" "$t/v_pk"; fi
  vault_put "${VAULT_PREFIX}_private_key" "$t/v_pk"
  printf '%s' "https://${SUPABASE_PROJECT_REF}.supabase.co/functions/v1/lineworks-send" > "$t/v_surl"; vault_put lw_send_url "$t/v_surl"
  if [[ "$(psql_db -At -c "select count(*) from vault.secrets where name='lw_internal_send_key'")" == 0 ]]; then
    openssl rand -hex 32 | tr -d '\n' > "$t/v_ik"; vault_put lw_internal_send_key "$t/v_ik"
  else ok "lw_internal_send_key は登録済み（そのまま）"; fi
}

register_tenant() {
  psql_db -P pager=off -v slug="$TENANT_SLUG" -v company="$COMPANY_NAME" -v ai_name="$AI_NAME" -v bot_id="$LW_BOT_ID" \
    -v domain_id="$LW_DOMAIN_ID" -v prefix="$VAULT_PREFIX" -v auto_allow="${AUTO_ALLOW_DOMAIN_MEMBERS:-true}" -v scope="${LW_SCOPE:-bot}" \
    -v owner_user_id="${OWNER_USER_ID:-}" -v owner_name="$OWNER_DISPLAY_NAME" -f supabase/sql/tenant_setup.sql
  ok "テナント・Bot 設定を登録（AI名: $AI_NAME）"
}

if [[ "$MODE" == --tenant-only ]]; then register_tenant; exit 0; fi
if [[ "$MODE" == --secrets-only ]]; then put_secrets; deploy_functions; exit 0; fi

echo "== 3. マイグレーション（supabase link → db push）"
export SUPABASE_DB_PASSWORD
SUPABASE_DB_PASSWORD="$(python3 -c 'import sys,urllib.parse as u; print(u.unquote(u.urlsplit(open(sys.argv[1]).read().strip()).password or ""))' "$(db_url_file)")"
supabase link --project-ref "$SUPABASE_PROJECT_REF" --workdir "$KIT_DIR" >/dev/null || die "supabase link に失敗（supabase login 済みか、プロジェクトIDが正しいか）"
supabase db push --linked --workdir "$KIT_DIR" --include-all || die "db push に失敗"
unset SUPABASE_DB_PASSWORD
psql_db -At -c "select to_regclass('lineworks.tenants') is not null" | grep -q t || die "lineworks スキーマができていません"
ok "スキーマ lineworks を作成"

echo "== 4. Vault に鍵を登録"
put_secrets

echo "== 5. Edge Functions をデプロイ"
deploy_functions

echo "== 6. テナント・Bot 設定"
register_tenant

echo "== 7. Grok Bot ルーチンのプロンプトを生成"
bash grokbot/render_prompt.sh > grokbot/routine_prompt.md && ok "grokbot/routine_prompt.md を作成（Grok Bot のルーチンに貼る）"

cat <<EOF

============================================================
 完了。LINE WORKS Developer Console の Bot に、次の Callback URL を登録してください:
   https://${SUPABASE_PROJECT_REF}.supabase.co/functions/v1/lineworks-callback
 （受信するメッセージタイプ: テキスト。トーク：1:1 と 複数人 を有効に）

 動作テスト:
   bash ops/test_token.sh        # アクセストークンが取れるか（送信側の鍵の確認）
   bash ops/test_callback.sh     # 署名付きテスト POST（受信側の鍵の確認）
 その後 LINE WORKS で「$AI_NAME」に 1:1 とグループで話しかける（docs/導入手順.md の 6 章）
============================================================
EOF
