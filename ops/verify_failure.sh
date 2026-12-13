#!/usr/bin/env bash
# 直近の署名エラー（lineworks.callback_failures）を、手元の Bot Secret で計算し直して比べる。
# 「本物の LINE WORKS の署名」と「手元の Bot Secret」が合うかが分かる。本文と署名は表示しない。
source "$(dirname "$0")/lib.sh"; load_config; validate_config >/dev/null
bs="$(secret_file lw_bot_secret 'Bot Secret')"
b="$TMP_SECRETS/fail_body"; s="$TMP_SECRETS/fail_sig"
psql_db -At -c "select reason||' '||at from lineworks.callback_failures where reason='invalid_signature' order by id desc limit 1" || true
psql_db -At -c "select body from lineworks.callback_failures where reason='invalid_signature' order by id desc limit 1" > "$b"
psql_db -At -c "select sig from lineworks.callback_failures where reason='invalid_signature' order by id desc limit 1" | tr -d '\n' > "$s"
[[ -s "$s" ]] || die "invalid_signature の記録がありません"
truncate -s -1 "$b"   # psql が足す末尾の改行を外す
mine=$(openssl dgst -sha256 -mac HMAC -macopt "key:$(tr -d '\r\n' < "$bs")" -binary < "$b" | base64)
if [[ "$mine" == "$(cat "$s")" ]]; then
  ok "手元の Bot Secret は正しい。Vault に古い値が入っている → bash setup.sh --secrets-only（再デプロイで5分キャッシュも切れる）"
else
  warn "手元の Bot Secret でも合わない → Developer Console の Bot 詳細から写し直す（「再発行」は押さない）。"
  warn "テスト用 POST（pg_net 経由など）の場合は、本文が並べ替えられて署名が合わないことがある。本物のメッセージで確かめる"
fi
