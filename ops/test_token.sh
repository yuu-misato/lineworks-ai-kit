#!/usr/bin/env bash
# Service Account の JWT でアクセストークンを取れるか確かめる（トークン自体は表示しない）
source "$(dirname "$0")/lib.sh"; load_config; validate_config >/dev/null
b64u() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
pk="$(secret_file lw_private_key.pem '秘密鍵ファイル')"
cs="$(secret_file lw_client_secret 'Client Secret')"
now=$(date +%s)
head=$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | b64u)
claims=$(printf '{"iss":"%s","sub":"%s","iat":%d,"exp":%d}' "$LW_CLIENT_ID" "$LW_SERVICE_ACCOUNT" "$now" "$((now+600))" | b64u)
sig=$(printf '%s' "$head.$claims" | openssl dgst -sha256 -sign "$pk" -binary | b64u)
form="$TMP_SECRETS/form"
{ printf 'assertion=%s&grant_type=%s&client_id=%s&scope=%s&client_secret=' "$head.$claims.$sig" 'urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer' "$LW_CLIENT_ID" "${LW_SCOPE:-bot}"
  tr -d '\r\n' < "$cs" | python3 -c 'import sys,urllib.parse as u; sys.stdout.write(u.quote(sys.stdin.read(), safe=""))'; } > "$form"
res="$TMP_SECRETS/res"
code=$(curl -sS -o "$res" -w '%{http_code}' -X POST -H 'content-type: application/x-www-form-urlencoded' --data-binary @"$form" https://auth.worksmobile.com/oauth2/v2.0/token)
if [[ "$code" == 200 ]] && grep -q access_token "$res"; then
  ok "トークン取得 OK（scope: $(python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); print(j.get("scope"), "/ 有効", j.get("expires_in"), "秒")' "$res")）"
else
  die "トークン取得 NG: HTTP $code $(python3 -c 'import json,sys; j=json.load(open(sys.argv[1])); print(j.get("error"), j.get("error_description"))' "$res" 2>/dev/null)
  よくある原因: Client ID/Secret の取り違え、Service Account と秘密鍵の組み合わせ違い、アプリの OAuth Scope に bot が無い"
fi
