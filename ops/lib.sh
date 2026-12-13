#!/usr/bin/env bash
# 共通関数。鍵の値は画面・ログ・コマンド引数に出さない。
set -euo pipefail
KIT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
umask 077

die()  { echo "✗ $*" >&2; exit 1; }
ok()   { echo "✓ $*"; }
warn() { echo "! $*" >&2; }

load_config() {
  local f="${CONFIG_FILE:-$KIT_DIR/config.env}"
  [[ -f "$f" ]] || die "config.env がありません。cp config.example.env config.env して値を入れてください"
  # shellcheck disable=SC1090
  set -a; source "$f"; set +a
  SECRETS_DIR="${SECRETS_DIR:-./secrets-local}"
  [[ "$SECRETS_DIR" = /* ]] || SECRETS_DIR="$KIT_DIR/${SECRETS_DIR#./}"
  if [[ -z "${VAULT_PREFIX:-}" && -n "${TENANT_SLUG:-}" ]]; then VAULT_PREFIX="lw_${TENANT_SLUG//-/_}"; fi
  export SECRETS_DIR VAULT_PREFIX
  TMP_SECRETS="$(mktemp -d)"; export TMP_SECRETS
  trap 'find "$TMP_SECRETS" -type f -exec shred -u {} + 2>/dev/null; rm -rf "$TMP_SECRETS"' EXIT
  KIT_CONFIG_LOADED=1
}

validate_config() {
  local e=0 v
  req() { [[ -n "${!1:-}" ]] || { warn "$1 が空です"; e=1; }; }
  for v in AI_NAME COMPANY_NAME OWNER_DISPLAY_NAME TENANT_SLUG LW_BOT_ID LW_DOMAIN_ID LW_CLIENT_ID LW_SERVICE_ACCOUNT SUPABASE_PROJECT_REF GROKBOT_WEBHOOK_URL; do req "$v"; done
  [[ -z "${TENANT_SLUG:-}" || "$TENANT_SLUG" =~ ^[a-z0-9][a-z0-9-]{1,30}$ ]] || { warn "TENANT_SLUG は英小文字・数字・ハイフン 2〜31字"; e=1; }
  [[ -z "${VAULT_PREFIX:-}" || "$VAULT_PREFIX" =~ ^lw_[a-z0-9_]{2,30}$ ]] || { warn "VAULT_PREFIX は lw_ + 英小文字・数字・_"; e=1; }
  [[ -z "${LW_BOT_ID:-}" || "$LW_BOT_ID" =~ ^[0-9]{4,18}$ ]] || { warn "LW_BOT_ID は数字"; e=1; }
  [[ -z "${LW_DOMAIN_ID:-}" || "$LW_DOMAIN_ID" =~ ^[0-9]{4,18}$ ]] || { warn "LW_DOMAIN_ID は数字"; e=1; }
  [[ -z "${LW_SERVICE_ACCOUNT:-}" || "$LW_SERVICE_ACCOUNT" =~ ^[A-Za-z0-9._-]+\.serviceaccount@[A-Za-z0-9._-]+$ ]] || { warn "LW_SERVICE_ACCOUNT は xxx.serviceaccount@ドメイン の形"; e=1; }
  [[ -z "${LW_CLIENT_ID:-}" || "$LW_CLIENT_ID" =~ ^[A-Za-z0-9_-]{10,64}$ ]] || { warn "LW_CLIENT_ID の形式が想定外（英数字10〜64字）"; e=1; }
  [[ -z "${SUPABASE_PROJECT_REF:-}" || "$SUPABASE_PROJECT_REF" =~ ^[a-z]{20}$ ]] || { warn "SUPABASE_PROJECT_REF は英小文字20字"; e=1; }
  [[ -z "${GROKBOT_WEBHOOK_URL:-}" || "$GROKBOT_WEBHOOK_URL" =~ ^https://[^[:space:]]+$ || ( "${KIT_TEST_ALLOW_LOCAL_HTTP:-}" == 1 && "$GROKBOT_WEBHOOK_URL" =~ ^http://127\.0\.0\.1: ) ]] || { warn "GROKBOT_WEBHOOK_URL は https:// で始まる URL"; e=1; }
  [[ "${AUTO_ALLOW_DOMAIN_MEMBERS:-true}" =~ ^(true|false)$ ]] || { warn "AUTO_ALLOW_DOMAIN_MEMBERS は true/false"; e=1; }
  [[ -z "${OWNER_USER_ID:-}" || "$OWNER_USER_ID" =~ ^[A-Za-z0-9._@-]{4,100}$ ]] || { warn "OWNER_USER_ID の形式が想定外"; e=1; }
  [[ $e -eq 0 ]] || die "config.env を直してください"
  ok "config.env の形式チェック OK（AI名: $AI_NAME / テナント: $TENANT_SLUG / Vault接頭辞: $VAULT_PREFIX）"
}

# secret_file <名前> <説明>  → 鍵ファイルのパスを標準出力に返す（無ければ非表示で尋ねて一時ファイルに保存）
secret_file() {
  local name="$1" label="$2" f="$SECRETS_DIR/$1"
  if [[ -s "$f" ]]; then echo "$f"; return; fi
  local t="$TMP_SECRETS/$name"
  if [[ -s "$t" ]]; then echo "$t"; return; fi
  [[ -t 0 ]] || die "$f が無く、対話入力もできません"
  if [[ "$name" == *.pem ]]; then
    echo "$label のファイルパスを入力（中身は表示しません）:" >&2
    local p; read -r p; p="${p/#\~/$HOME}"; [[ -s "$p" ]] || die "ファイルがありません"
    cp "$p" "$t"
  else
    echo -n "$label を貼り付けて Enter（表示されません）: " >&2
    local v; IFS= read -rs v; echo >&2
    printf '%s' "$v" > "$t"; unset v
  fi
  echo "$t"
}

db_url_file() { secret_file db_url "Supabase の接続文字列（Session pooler）"; }

# psql を鍵ファイル経由で実行（接続文字列はコマンド引数に載せず環境変数で渡す）
psql_db() {
  local u; u="$(db_url_file)"
  PGCONNECT_TIMEOUT=15 PSQL_URL="$(tr -d '\r\n' < "$u")" bash -c 'exec psql -d "$PSQL_URL" -X -q -v ON_ERROR_STOP=1 "$@"' psql "$@"
}

# vault_put <vault名> <値のファイル>  … 値は psql 変数に読み込んで渡す（画面・引数に出ない）
vault_put() {
  local name="$1" file="$2"
  [[ "$name" =~ ^lw_[a-z0-9_]{2,60}$ ]] || die "Vault 名が不正: $name"
  psql_db -v name="$name" -v f="$file" >/dev/null <<'SQL'
\set val `cat :'f'`
select vault.update_secret(id, :'val', :'name', 'LINE WORKS kit') from vault.secrets where name = :'name';
select vault.create_secret(:'val', :'name', 'LINE WORKS kit') where not exists (select 1 from vault.secrets where name = :'name');
SQL
  ok "Vault に登録: $name"
}
