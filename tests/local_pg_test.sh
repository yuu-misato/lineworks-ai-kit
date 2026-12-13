#!/usr/bin/env bash
# マイグレーションと SQL のローカル適用テスト（Supabase 固有の vault / pg_net / ロールはスタブで代用）
#   bash tests/local_pg_test.sh      必要: PostgreSQL 15 以上のサーバー（initdb, pg_ctl）と pg_trgm（contrib）
set -euo pipefail
KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PGBIN="${PGBIN:-$(ls -d /usr/lib/postgresql/*/bin 2>/dev/null | sort -V | tail -1)}"
[[ -x "$PGBIN/initdb" ]] || { echo "initdb が見つかりません（PGBIN を指定）"; exit 1; }
D="$(mktemp -d)"; PORT=${PORT:-54329}
cleanup() { "$PGBIN/pg_ctl" -D "$D/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$D"; }
trap cleanup EXIT
"$PGBIN/initdb" -D "$D/data" -U postgres -A trust >/dev/null
"$PGBIN/pg_ctl" -D "$D/data" -o "-p $PORT -k $D -c listen_addresses=''" -l "$D/log" start >/dev/null
P() { psql -X -q -v ON_ERROR_STOP=1 -h "$D" -p "$PORT" -U postgres -d postgres "$@"; }
echo "== スタブ（Supabase のロール・vault・pg_net）"
P <<'SQL'
create role anon nologin; create role authenticated nologin; create role service_role nologin bypassrls;
create schema vault;
create table vault.secrets (id uuid primary key default gen_random_uuid(), name text unique, secret text, description text);
create view vault.decrypted_secrets as select id, name, secret as decrypted_secret from vault.secrets;
create function vault.create_secret(new_secret text, new_name text default null, new_description text default '') returns uuid
  language sql as $$ insert into vault.secrets(name, secret, description) values (new_name, new_secret, new_description) returning id $$;
create function vault.update_secret(secret_id uuid, new_secret text default null, new_name text default null, new_description text default null) returns void
  language sql as $$ update vault.secrets set secret = coalesce(new_secret, secret), name = coalesce(new_name, name) where id = secret_id $$;
create schema net;
create table net.calls (id bigint generated always as identity, url text, headers jsonb, body jsonb);
create function net.http_post(url text, body jsonb default '{}', params jsonb default '{}', headers jsonb default '{}', timeout_milliseconds int default 5000)
  returns bigint language sql as $$ insert into net.calls(url, headers, body) values (url, headers, body) returning id $$;
SQL
echo "== マイグレーション適用"
for m in "$KIT"/supabase/migrations/*.sql; do
  grep -v '@supabase-only' "$m" | P -f - && echo "✓ $(basename "$m")"
done
echo "== テナント登録（2回流して冪等か）"
for i in 1 2; do
P -At -v slug=test-co -v company='テスト株式会社' -v ai_name='テストAI' -v bot_id=1234567 -v domain_id=7654321 -v prefix=lw_test_co \
  -v auto_allow=true -v scope=bot -v owner_user_id=owner-uuid-0001 -v owner_name='テスト社長' -f "$KIT/supabase/sql/tenant_setup.sql"
done
echo "== Vault 登録（ops/lib.sh と同じ psql の書き方）"
S="$D/s"; printf 'secret-value-%s' 1 > "$S"
for n in lw_test_co_bot_secret lw_test_co_bot_secret; do
P -v name="$n" -v f="$S" >/dev/null <<'SQL'
\set val `cat :'f'`
select vault.update_secret(id, :'val', :'name', 'LINE WORKS kit') from vault.secrets where name = :'name';
select vault.create_secret(:'val', :'name', 'LINE WORKS kit') where not exists (select 1 from vault.secrets where name = :'name');
SQL
done
P -At -c "select 'vault rows='||count(*)||' value_ok='||bool_and(secret='secret-value-1') from vault.secrets"
echo "== ナレッジ取り込み"
P -At -v slug=test-co -v csv="$KIT/docs/knowledge_template.csv" -f "$KIT/supabase/sql/knowledge_import.sql"
echo "== 検証"
P -At <<'SQL'
\set ON_ERROR_STOP 1
do $$ declare n int; m int; o int; begin
  select count(*) into n from lineworks.search_knowledge('営業時間を教えて', 'member');
  select count(*) into o from lineworks.search_knowledge('営業時間を教えて', 'owner');
  if n < 1 then raise exception 'search_knowledge(member) が0件'; end if;
  select count(*) into m from lineworks.search_knowledge('役員報酬', 'member') where visibility = 'owner';
  if m > 0 then raise exception 'member に owner 限定のナレッジが見えている'; end if;
  select count(*) into m from lineworks.search_knowledge('役員報酬', 'owner') where visibility = 'owner';
  if m < 1 then raise exception 'owner で owner 限定ナレッジが出ない'; end if;
  raise notice 'search_knowledge OK (member=%, owner=%)', n, o;
end $$;
-- send_text: 鍵が無いと止まる
do $$ begin perform lineworks.send_text(tenant_slug => 'test-co', user_id => 'owner-uuid-0001', text => 'x');
  raise exception 'should fail'; exception when others then if sqlerrm not like '%internal send key%' then raise; end if; end $$;
select vault.create_secret('k'||repeat('0',40), 'lw_internal_send_key');
select vault.create_secret('https://example.invalid/functions/v1/lineworks-send', 'lw_send_url');
insert into lineworks.messages (tenant_id, dedupe_key, event_type, source_type, user_id, text, allowed, status)
  select tenant_id, 'd1', 'message', 'user', 'owner-uuid-0001', 'こんにちは', true, 'forwarded' from lineworks.tenants where slug='test-co';
select 'send_text outbox_id=' || lineworks.send_text(tenant_slug => 'test-co', user_id => 'owner-uuid-0001', text => 'テスト返信',
  reply_to => (select max(id) from lineworks.messages));
select 'net.http_post url=' || url || ' body=' || body::text from net.calls order by id desc limit 1;
select 'reply status=' || status from lineworks.messages order by id desc limit 1;
do $$ begin perform lineworks.send_text(tenant_slug => 'test-co', user_id => 'stranger', text => 'x');
  raise exception 'should fail'; exception when others then if sqlerrm not like '%not in allowed_users%' then raise; end if; end $$;
do $$ begin perform lineworks.send_text(tenant_slug => 'test-co', channel_id => 'ch-x', text => 'x');
  raise exception 'should fail'; exception when others then if sqlerrm not like '%not in allowed_channels%' then raise; end if; end $$;
-- bot_display_name は空にできない
do $$ begin update lineworks.bot_settings set bot_display_name = ' ';
  raise exception 'should fail'; exception when check_violation then null; end $$;
select 'send_text 拒否ケース OK';
-- 権限: anon / authenticated は読めない
set role anon;
do $$ begin perform 1 from lineworks.knowledge; raise exception 'anon が読めてしまう';
  exception when insufficient_privilege then raise notice 'anon は拒否 OK'; end $$;
reset role;
set role service_role;
select 'service_role から search_knowledge 件数=' || count(*) from lineworks.search_knowledge('料金', 'member');
reset role;
select 'RLS forced tables=' || count(*) from pg_class where relnamespace = 'lineworks'::regnamespace and relkind='r' and relrowsecurity and relforcerowsecurity;
SQL
echo "ALL PASSED"
