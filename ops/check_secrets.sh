#!/usr/bin/env bash
# 鍵の長さ・形式をチェックする（値は表示しない）。setup.sh からも呼ばれる。
#   bash ops/check_secrets.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
[[ "${KIT_CONFIG_LOADED:-}" == 1 ]] || load_config
fail=0
chk() { if eval "$2"; then ok "$1"; else warn "$1 … NG（$3）"; fail=1; fi; }
has_ws() { tr -d '\n' < "$1" | grep -q '[[:space:]]'; }

f=$(secret_file lw_bot_secret "Bot Secret")
n=$(tr -d '\n\r' < "$f" | wc -c)
chk "Bot Secret: ${n}文字・空白なし" "! has_ws '$f' && [[ $n -ge 20 && $n -le 64 ]]" "空白が混ざっているか長さが想定外。Developer Console の Bot 詳細で文字数を数えて一致するか確認。「再発行」は押さない"
chk "Bot Secret: 英数字と記号のみ" "tr -d '\n' < '$f' | LC_ALL=C grep -qE '^[A-Za-z0-9+/=_-]+$'" "全角文字や見えない文字が混ざっている可能性"
# HMAC 自己テスト（公式の計算方法 base64(hmac_sha256(secret, body)) を openssl で計算できるか）
sig=$(printf '%s' '{"type":"message"}' | openssl dgst -sha256 -mac HMAC -macopt "key:$(tr -d '\n\r' < "$f")" -binary | base64)
chk "Bot Secret: HMAC-SHA256 計算 OK（署名長 ${#sig}）" "[[ ${#sig} -eq 44 ]]" "openssl が使えない"

f=$(secret_file lw_client_secret "Client Secret")
n=$(tr -d '\n\r' < "$f" | wc -c)
chk "Client Secret: ${n}文字・空白なし" "! has_ws '$f' && [[ $n -ge 8 && $n -le 64 ]]" "長さが想定外"

f=$(secret_file lw_private_key.pem "秘密鍵ファイル(private_xxx.key)")
if grep -q 'BEGIN RSA PRIVATE KEY' "$f"; then
  warn "秘密鍵が PKCS#1 形式です。登録時に PKCS#8 に変換します（元ファイルはそのまま）"
  t="$TMP_SECRETS/lw_private_key.pkcs8.pem"; openssl pkcs8 -topk8 -nocrypt -in "$f" -out "$t" 2>/dev/null; f="$t"
fi
chk "秘密鍵: PKCS#8 PEM" "grep -q 'BEGIN PRIVATE KEY' '$f'" "-----BEGIN PRIVATE KEY----- で始まるファイルを指定"
bits=$(openssl pkey -in "$f" -text -noout 2>/dev/null | grep -oE '[0-9]{4} bit' | head -1 | cut -d' ' -f1 || true)
chk "秘密鍵: RSA として読める（${bits:-?} bit）" "[[ -n '$bits' && '$bits' -ge 2048 ]]" "壊れている／別のファイル"

f=$(secret_file grokbot_webhook_secret "Grok Bot の webhook シークレット")
n=$(tr -d '\n\r' < "$f" | wc -c)
chk "Grok Bot webhook シークレット: ${n}文字・空白なし" "! has_ws '$f' && [[ $n -ge 16 ]]" "短すぎるか空白入り"

f=$(db_url_file)
chk "Supabase 接続文字列: postgresql:// 形式" "tr -d '\n' < '$f' | grep -qE '^postgres(ql)?://[^[:space:]]+@[^[:space:]]+:[0-9]+/[^[:space:]]+$'" "Dashboard > Connect の Session pooler の URI を使う（パスワード中の記号は URL エンコード）"
chk "Supabase 接続文字列: プロジェクト $SUPABASE_PROJECT_REF のもの" "grep -q '$SUPABASE_PROJECT_REF' '$f'" "別プロジェクトの接続文字列の可能性"

[[ $fail -eq 0 ]] && ok "鍵チェック すべて OK" || die "鍵チェックで NG があります"
