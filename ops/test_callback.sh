#!/usr/bin/env bash
# 署名付きのテスト POST を lineworks-callback に送る
#   bash ops/test_callback.sh            他ドメイン扱いのテスト（保存されるだけ。Grok Bot へは転送しない）→ HTTP 200 を期待
#   bash ops/test_callback.sh --bad-sig  わざと違う署名 → HTTP 401 と callback_failures への記録を期待
#   bash ops/test_callback.sh --member   同ドメインの架空メンバー（kit-test-user）として送る → Grok Bot へ転送される。
#                                         Grok Bot 側で返信は失敗する（架空ユーザーのため）。後片付け SQL を最後に表示
source "$(dirname "$0")/lib.sh"; load_config; validate_config >/dev/null
MODE="${1:-}"
URL="${CALLBACK_URL:-https://${SUPABASE_PROJECT_REF}.supabase.co/functions/v1/lineworks-callback}"
bs="$(secret_file lw_bot_secret 'Bot Secret')"
dom=1; [[ "$MODE" == --member ]] && dom="$LW_DOMAIN_ID"
ts=$(date +%s%N)   # 毎回違う本文にする（同じ内容は重複として捨てられるため）
body="$TMP_SECRETS/body.json"
printf '{"type":"message","source":{"userId":"kit-test-user","domainId":%s},"issuedTime":"%s","content":{"type":"text","text":"導入キットの署名テスト %s"}}' \
  "$dom" "$(date -u +%Y-%m-%dT%H:%M:%S.000Z)" "$ts" > "$body"
if [[ "$MODE" == --bad-sig ]]; then sig="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
else sig=$(openssl dgst -sha256 -mac HMAC -macopt "key:$(tr -d '\r\n' < "$bs")" -binary < "$body" | base64); fi
code=$(curl -sS -o /dev/null -w '%{http_code}' -X POST -H 'content-type: application/json' -H "X-WORKS-BotId: $LW_BOT_ID" \
  -H "X-WORKS-Signature: $sig" --data-binary @"$body" "$URL")
echo "HTTP $code"
case "$MODE:$code" in
  --bad-sig:401) ok "署名違いを正しく拒否（lineworks.callback_failures に invalid_signature が記録される）";;
  *:200) ok "署名検証 OK。確認: select id,status,note from lineworks.messages order by id desc limit 1;";;
  *:401) die "401: Vault の Bot Secret と手元の Bot Secret が違う、または Bot ID 未登録。bash ops/verify_failure.sh で確認";;
  *:503) die "503: Vault に <prefix>_bot_secret が無い。bash setup.sh --secrets-only";;
  *) die "想定外の応答";;
esac
[[ "$MODE" == --member ]] && cat <<EOF
後片付け（テスト用の架空メンバーを消す）:
  delete from lineworks.allowed_users where user_id='kit-test-user';
  delete from lineworks.messages where user_id='kit-test-user';
EOF
true
