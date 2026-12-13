#!/usr/bin/env bash
# Vault の鍵を1つだけ入れ直す（値は表示しない）。入れ直した後は関数を再デプロイ（5分キャッシュを切る）。
#   bash ops/set_secret.sh bot_secret [--file <パス>]   … 省略時は画面に出さずに入力
#   名前: client_id client_secret service_account private_key bot_secret forward_url forward_key
source "$(dirname "$0")/lib.sh"; load_config; validate_config >/dev/null
key="${1:-}"; [[ "$key" =~ ^(client_id|client_secret|service_account|private_key|bot_secret|forward_url|forward_key)$ ]] || die "名前が不正: $key"
if [[ "${2:-}" == --file ]]; then src="${3:?パス}"; else
  t="$TMP_SECRETS/in"; echo -n "$key の値を貼り付けて Enter（表示されません）: " >&2; IFS= read -rs v; echo >&2; printf '%s' "$v" > "$t"; unset v; src="$t"; fi
v="$TMP_SECRETS/val"
if [[ "$key" == private_key ]]; then
  if grep -q 'BEGIN RSA PRIVATE KEY' "$src"; then openssl pkcs8 -topk8 -nocrypt -in "$src" -out "$v"; else cp "$src" "$v"; fi
  grep -q 'BEGIN PRIVATE KEY' "$v" || die "PKCS#8 PEM ではありません"
else tr -d '\r\n' < "$src" > "$v"; fi
[[ -s "$v" ]] || die "空の値"
vault_put "${VAULT_PREFIX}_$key" "$v"
if command -v supabase >/dev/null; then
  for fn in lineworks-callback lineworks-send; do supabase functions deploy "$fn" --no-verify-jwt --project-ref "$SUPABASE_PROJECT_REF" --workdir "$KIT_DIR" --use-api >/dev/null 2>&1 || supabase functions deploy "$fn" --no-verify-jwt --project-ref "$SUPABASE_PROJECT_REF" --workdir "$KIT_DIR"; done
  ok "再デプロイ済み（鍵キャッシュをリセット）"
else warn "supabase CLI が無いので再デプロイしていません。5分待つか、Dashboard から再デプロイしてください"; fi
