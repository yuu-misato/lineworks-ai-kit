#!/usr/bin/env bash
# routine_prompt.template.md の {{...}} を config.env の値で置き換えて標準出力に出す
source "$(dirname "$0")/../ops/lib.sh"; load_config; validate_config >/dev/null
export OWNER_USER_ID="${OWNER_USER_ID:-（未登録。初回メッセージ後に setup.sh --tenant-only で登録し、ここも書き換える）}"
export OWNER_TITLE="${OWNER_TITLE:-社長}" SCHEMA="lineworks"
awk '/^<!--/{c=1} c{ if (/-->/) c=0; next }
{
  line=$0
  while (match(line, /\{\{[A-Z_]+\}\}/)) {
    k=substr(line, RSTART+2, RLENGTH-4); v=ENVIRON[k]
    if (v=="") { print "未設定のプレースホルダ: " k > "/dev/stderr"; exit 1 }
    line=substr(line,1,RSTART-1) v substr(line,RSTART+RLENGTH)
  }
  print line
}' "$KIT_DIR/grokbot/routine_prompt.template.md"
