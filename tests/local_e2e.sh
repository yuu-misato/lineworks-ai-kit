#!/usr/bin/env bash
# ローカル結合テスト: ローカル PostgreSQL（スタブ）+ deno で lineworks-callback を動かし、
# ops/test_callback.sh（正しい署名・署名違い・同ドメインメンバー）と ops/verify_failure.sh を通す。Grok Bot 役も手元で受ける。
#   bash tests/local_e2e.sh     必要: PostgreSQL サーバー, deno（無ければ npx -y deno）, python3
set -euo pipefail
KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PGBIN="${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -1)}"
DENO="$(command -v deno || echo "npx -y deno")"
D="$(mktemp -d)"; PGPORT=54331; FNPORT=54332; HOOKPORT=54333
pids=()
cleanup() { pkill -f -- "functions/lineworks-callback/index.ts"  2>/dev/null || true; for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done; "$PGBIN/pg_ctl" -D "$D/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$D"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$D/data" -U postgres -A trust >/dev/null
"$PGBIN/pg_ctl" -D "$D/data" -o "-p $PGPORT -k $D -c listen_addresses=127.0.0.1" -l "$D/log" start >/dev/null || { cat "$D/log"; exit 1; }
DBURL="postgresql://postgres@127.0.0.1:$PGPORT/postgres"
P() { psql -X -q -v ON_ERROR_STOP=1 -d "$DBURL" "$@"; }
# スタブとマイグレーション（local_pg_test.sh と同じ）
sed -n "/^P <<'SQL'$/,/^SQL$/p" "$KIT/tests/local_pg_test.sh" | sed '1d;$d' | P
for m in "$KIT"/supabase/migrations/*.sql; do grep -v '@supabase-only' "$m" | P -f -; done
# 作業用のキット設定
W="$D/kit"; mkdir -p "$W"; cp -r "$KIT/." "$W/"; cd "$W"; mkdir -m 700 secrets-local
cat > config.env <<EOF
AI_NAME="テストAI"
COMPANY_NAME="テスト株式会社"
OWNER_DISPLAY_NAME="テスト社長"
TENANT_SLUG="test-co"
LW_BOT_ID="1234567"
LW_DOMAIN_ID="7654321"
LW_CLIENT_ID="AbCdEfGhIjKlMnOp"
LW_SERVICE_ACCOUNT="abcde.serviceaccount@example.com"
SUPABASE_PROJECT_REF="abcdefghijklmnopqrst"
GROKBOT_WEBHOOK_URL="http://127.0.0.1:$HOOKPORT/hook"
EOF
openssl rand -base64 24 | tr -d '\n' > secrets-local/lw_bot_secret
openssl rand -hex 24 | tr -d '\n' > secrets-local/grokbot_webhook_secret
echo "$DBURL" > secrets-local/db_url
export KIT_TEST_ALLOW_LOCAL_HTTP=1
source ops/lib.sh; load_config
trap 'cleanup; rm -rf "$TMP_SECRETS"' EXIT   # lib.sh の trap を上書き（テスト用プロセスも止める）
P -At -v slug=test-co -v company='テスト株式会社' -v ai_name='テストAI' -v bot_id=1234567 -v domain_id=7654321 -v prefix=lw_test_co \
  -v auto_allow=true -v scope=bot -v owner_user_id='' -v owner_name='テスト社長' -f supabase/sql/tenant_setup.sql >/dev/null
tr -d '\n' < secrets-local/lw_bot_secret > "$D/v1"; vault_put lw_test_co_bot_secret "$D/v1"
printf '%s' "$GROKBOT_WEBHOOK_URL" > "$D/v2"; vault_put lw_test_co_forward_url "$D/v2"
cp secrets-local/grokbot_webhook_secret "$D/v3"; vault_put lw_test_co_forward_key "$D/v3"
# Grok Bot 役（受けた JSON を保存。Bearer を確認）
python3 - "$HOOKPORT" "$D/hook.jsonl" "$(cat secrets-local/grokbot_webhook_secret)" <<'PY' &
import http.server, sys
port, out, key = int(sys.argv[1]), sys.argv[2], sys.argv[3]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        b = self.rfile.read(int(self.headers.get('content-length', 0)))
        ok = self.headers.get('authorization') == 'Bearer ' + key
        open(out, 'ab').write(b + (b'\n' if ok else b' AUTH_NG\n'))
        self.send_response(200 if ok else 401); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', port), H).serve_forever()
PY
pids+=($!)
DENO_SERVE_ADDRESS="tcp:127.0.0.1:$FNPORT" SUPABASE_DB_URL="$DBURL" $DENO run --allow-net --allow-env --allow-read --allow-sys "$KIT/supabase/functions/lineworks-callback/index.ts" >"$D/fn.log" 2>&1 &
pids+=($!)
for i in $(seq 1 90); do curl -s -o /dev/null "http://127.0.0.1:$FNPORT" && break; sleep 1; done
export CALLBACK_URL="http://127.0.0.1:$FNPORT"
echo "== 正しい署名（他ドメイン）"; bash ops/test_callback.sh
echo "== 署名違い"; bash ops/test_callback.sh --bad-sig
echo "== 同ドメインのメンバー（自動許可 → Grok Bot 役へ転送）"; bash ops/test_callback.sh --member >/dev/null; sleep 1
P -At -c "select 'messages: '||string_agg(status||'/'||coalesce(note,'-'), ', ' order by id) from lineworks.messages"
P -At -c "select 'allowed_users: '||string_agg(user_id||'/'||role||'/'||approved_by, ', ') from lineworks.allowed_users"
P -At -c "select 'callback_failures: '||string_agg(reason, ', ') from lineworks.callback_failures"
grep -q '"role":"member"' "$D/hook.jsonl" && grep -q '"ai_name":"テストAI"' "$D/hook.jsonl" && ! grep -q AUTH_NG "$D/hook.jsonl" \
  && echo "✓ Grok Bot 役が role=member・ai_name 付きで受信（Bearer 認証 OK）" || { cat "$D/hook.jsonl" 2>/dev/null; tail -20 "$D/fn.log"; exit 1; }
echo "== verify_failure（記録された署名違いを手元の鍵で検算 → 不一致になるはず）"
bash ops/verify_failure.sh 2>&1 | tail -2
echo "== 手元と同じ鍵の署名を失敗として記録 → 一致になるはず"
printf '%s' '{"type":"message","x":1}' > "$D/b"; s=$(openssl dgst -sha256 -mac HMAC -macopt "key:$(cat secrets-local/lw_bot_secret)" -binary < "$D/b" | base64)
P -v b="$(cat "$D/b")" -v s="$s" <<'SQL'
insert into lineworks.callback_failures (reason, bot_id, sig, body, body_len) values ('invalid_signature', '1234567', :'s', :'b', 0);
SQL
bash ops/verify_failure.sh 2>&1 | tail -1
echo "E2E PASSED"
