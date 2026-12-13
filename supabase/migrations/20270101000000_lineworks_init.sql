-- =============================================================================
-- lineworks : LINE WORKS Bot × Grok Bot × Supabase 導入キット 初期マイグレーション
--   受信: Edge Function lineworks-callback（署名検証 → 保存 → 許可チェック → Grok Bot のルーチン webhook へ転送）
--   返信: Grok Bot が execute_sql で lineworks.send_text(...) → outbox → pg_net → lineworks-send → LINE WORKS Bot API
--   ナレッジ: Grok Bot が lineworks.search_knowledge(q, role) で社内ナレッジを検索
-- 会社固有の値は入れない（テナント・Bot の登録は supabase/sql/tenant_setup.sql を setup.sh が実行）。
-- 秘密はすべて Vault（<vault_prefix>_client_id / _client_secret / _service_account / _private_key / _bot_secret /
--   _forward_url / _forward_key、共通の lw_internal_send_key / lw_send_url）。
-- 全テーブル RLS 有効 + FORCE。postgres / service_role だけが読める。
-- スキーマ名を変えたい場合は、このファイルと functions/*/index.ts の "lineworks." を一括置換する。
-- 「@supabase-only」の行は Supabase 上でだけ意味がある行（ローカル試験ではスタブに置き換える）。
-- =============================================================================
create schema if not exists extensions;
create extension if not exists pg_net with schema extensions;   -- @supabase-only
create extension if not exists pg_trgm with schema extensions;
do $$ begin
  if to_regclass('vault.decrypted_secrets') is null then
    raise exception 'Supabase Vault (supabase_vault) が見つかりません。Dashboard > Integrations > Vault で有効にしてください';
  end if;
end $$;

create schema if not exists lineworks;
revoke all on schema lineworks from public, anon, authenticated;
grant usage on schema lineworks to service_role;

create or replace function lineworks.touch_updated_at()
returns trigger language plpgsql set search_path = '' as $$
begin new.updated_at := now(); return new; end $$;

-- テナント（1プロジェクト1社が基本。複数社を1プロジェクトに入れる場合も tenant で分ける）
create table lineworks.tenants (
  tenant_id   uuid primary key default gen_random_uuid(),
  slug        text not null unique check (slug ~ '^[a-z0-9][a-z0-9-]{1,30}$'),
  name        text not null,
  kind        text not null default 'client' check (kind in ('internal','client')),
  data_mode   text not null default 'shared' check (data_mode in ('shared','dedicated')),
  active      boolean not null default true,
  note        text,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);

-- Bot 設定（秘密でないものだけ）
create table lineworks.bot_settings (
  tenant_id        uuid primary key references lineworks.tenants(tenant_id) on delete cascade,
  lw_bot_id        bigint not null unique,
  lw_domain_id     bigint,
  vault_prefix     text not null unique check (vault_prefix ~ '^lw_[a-z0-9_]{2,30}$'),
  bot_display_name text not null check (length(btrim(bot_display_name)) > 0),  -- AI の名前（導入時に先方が決める）
  forward_enabled  boolean not null default true,
  auto_allow_domain_members boolean not null default false,  -- true: 同じ LINE WORKS ドメインのメンバーを role=member で自動許可
  lw_scope         text not null default 'bot',
  note             text,
  created_at       timestamptz not null default now(),
  updated_at       timestamptz not null default now()
);

create table lineworks.allowed_users (
  tenant_id uuid not null references lineworks.tenants(tenant_id) on delete cascade,
  user_id text not null, label text not null, active boolean not null default true,
  role text not null default 'member' check (role in ('owner','member')),
  approved_by text not null, note text,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  primary key (tenant_id, user_id)
);
create table lineworks.allowed_channels (
  tenant_id uuid not null references lineworks.tenants(tenant_id) on delete cascade,
  channel_id text not null, label text not null, active boolean not null default true,
  auto_allowed boolean not null default false,
  approved_by text not null, note text,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  primary key (tenant_id, channel_id)
);
create table lineworks.users (
  tenant_id uuid not null references lineworks.tenants(tenant_id) on delete cascade,
  user_id text not null, display_name text, email text,
  updated_at timestamptz not null default now(),
  primary key (tenant_id, user_id)
);
create table lineworks.candidates (
  tenant_id uuid not null references lineworks.tenants(tenant_id) on delete cascade,
  kind text not null check (kind in ('user','channel')),
  external_id text not null,
  first_message_id bigint, last_message_id bigint,
  event_count int not null default 1,
  status text not null default 'pending' check (status in ('pending','approved','rejected','left')),
  note text,
  first_seen_at timestamptz not null default now(), last_seen_at timestamptz not null default now(),
  primary key (tenant_id, kind, external_id)
);

-- 受信
create table lineworks.messages (
  id           bigint generated always as identity primary key,
  tenant_id    uuid not null references lineworks.tenants(tenant_id) on delete cascade,
  dedupe_key   text not null,
  event_type   text,
  content_type text,
  source_type  text check (source_type in ('user','channel')),
  user_id      text,
  channel_id   text,
  domain_id    bigint,
  sender_name  text,
  text         text,
  file_id      text,
  issued_at    timestamptz,
  allowed      boolean not null default false,
  status       text not null default 'new'
               check (status in ('new','ignored','pending_user','pending_channel','forwarded','forward_error','replied','done')),
  forwarded_at timestamptz,
  error        text,
  note         text,
  raw          jsonb,
  received_at  timestamptz not null default now(),
  unique (tenant_id, dedupe_key)
);
create index messages_conv_idx on lineworks.messages (tenant_id, coalesce(channel_id, user_id), id desc);
create index messages_status_idx on lineworks.messages (tenant_id, status, received_at desc);

-- 送信
create table lineworks.outbox (
  id            bigint generated always as identity primary key,
  tenant_id     uuid not null references lineworks.tenants(tenant_id) on delete cascade,
  to_user_id    text,
  to_channel_id text,
  text          text not null,
  reply_to      bigint references lineworks.messages(id) on delete set null,
  status        text not null default 'queued' check (status in ('queued','sending','sent','error')),
  request_id    bigint,
  lw_message_ids jsonb,
  error         text,
  created_at    timestamptz not null default now(),
  sent_at       timestamptz,
  check ((to_user_id is null) <> (to_channel_id is null))
);
create index outbox_status_idx on lineworks.outbox (status, created_at desc);

-- 署名検証で弾いた Callback の記録（Bot Secret の写し間違いの調査用）
create table lineworks.callback_failures (
  id       bigint generated always as identity primary key,
  at       timestamptz not null default now(),
  reason   text,
  bot_id   text,
  sig      text,
  body     text,
  body_len integer
);
create index callback_failures_at_idx on lineworks.callback_failures (at desc);

-- 社内ナレッジ（visibility: member = 社員にも答えてよい / owner = 社長だけ）
create table lineworks.knowledge (
  id          bigint generated always as identity primary key,
  tenant_slug text not null references lineworks.tenants(slug) on update cascade on delete cascade,
  category    text not null,
  title       text not null,
  body        text not null,
  keywords    text,
  visibility  text not null default 'owner' check (visibility in ('member','owner')),
  source      text not null,
  as_of       date not null default current_date,
  updated_at  timestamptz not null default now(),
  search_text text generated always as (lower(category || ' ' || title || ' ' || coalesce(keywords, '') || ' ' || body)) stored,
  unique (tenant_slug, title)
);
create index knowledge_search_trgm on lineworks.knowledge using gin (search_text extensions.gin_trgm_ops);
create index knowledge_tenant_vis on lineworks.knowledge (tenant_slug, visibility);

do $$ declare t text; begin
  foreach t in array array['tenants','bot_settings','allowed_users','allowed_channels','users','knowledge'] loop
    execute format('create trigger trg_touch before update on lineworks.%I for each row execute function lineworks.touch_updated_at()', t);
  end loop;
  foreach t in array array['tenants','bot_settings','allowed_users','allowed_channels','users','candidates','messages','outbox','callback_failures','knowledge'] loop
    execute format('alter table lineworks.%I enable row level security', t);
    execute format('alter table lineworks.%I force row level security', t);
    execute format('revoke all on lineworks.%I from public, anon, authenticated', t);
    execute format('grant select, insert, update, delete on lineworks.%I to service_role', t);
    execute format('create policy lineworks_service_all on lineworks.%I for all to postgres, service_role using (true) with check (true)', t);
  end loop;
end $$;
grant usage, select on all sequences in schema lineworks to service_role;
revoke all on function lineworks.touch_updated_at() from public, anon, authenticated;

-- ---------------------------------------------------------------------------
-- 返信: Grok Bot が execute_sql で呼ぶ
--   select lineworks.send_text(tenant_slug => '<slug>', user_id => '<userId>', text => '本文', reply_to => <messages.id>);
--   select lineworks.send_text(tenant_slug => '<slug>', channel_id => '<channelId>', text => '本文', reply_to => <messages.id>);
-- 許可済みの人/トークルームにだけ送れる。送信先 URL は Vault の lw_send_url（setup.sh が登録）。
-- ---------------------------------------------------------------------------
create or replace function lineworks.send_text(
  tenant_slug text, user_id text default null, channel_id text default null, text text default null, reply_to bigint default null)
returns bigint language plpgsql security definer set search_path = '' as $$
#variable_conflict use_column
declare
  v_slug text := $1; v_user text := nullif(btrim($2), ''); v_chan text := nullif(btrim($3), '');
  v_text text := $4; v_reply bigint := $5;
  v_tid uuid; v_key text; v_url text; v_id bigint; v_req bigint;
begin
  select t.tenant_id into v_tid from lineworks.tenants t
    join lineworks.bot_settings b on b.tenant_id = t.tenant_id
   where t.slug = v_slug and t.active;
  if v_tid is null then raise exception 'unknown or inactive tenant'; end if;
  if (v_user is null) = (v_chan is null) then raise exception 'specify exactly one of user_id or channel_id'; end if;
  if v_text is null or length(btrim(v_text)) = 0 or length(v_text) > 10000 then raise exception 'bad text length (1..10000)'; end if;
  if v_user is not null and not exists (select 1 from lineworks.allowed_users a
       where a.tenant_id = v_tid and a.user_id = v_user and a.active) then
    raise exception 'user not in allowed_users';
  end if;
  if v_chan is not null and not exists (select 1 from lineworks.allowed_channels a
       where a.tenant_id = v_tid and a.channel_id = v_chan and a.active) then
    raise exception 'channel not in allowed_channels';
  end if;
  if v_reply is not null and not exists (select 1 from lineworks.messages m
       where m.id = v_reply and m.tenant_id = v_tid
         and ((v_chan is not null and m.channel_id = v_chan) or (v_chan is null and m.channel_id is null and m.user_id = v_user))) then
    raise exception 'reply_to does not belong to this conversation';
  end if;
  select decrypted_secret into v_key from vault.decrypted_secrets where name = 'lw_internal_send_key' limit 1;
  if v_key is null then raise exception 'internal send key not set (run setup.sh)'; end if;
  select decrypted_secret into v_url from vault.decrypted_secrets where name = 'lw_send_url' limit 1;
  if v_url is null or v_url !~ '^https://' then raise exception 'lw_send_url not set (run setup.sh)'; end if;
  insert into lineworks.outbox (tenant_id, to_user_id, to_channel_id, text, reply_to)
    values (v_tid, v_user, v_chan, v_text, v_reply) returning id into v_id;
  -- 本文は送らず outbox_id だけ渡す（pg_net は JSON を並べ替えるので、署名が要る本文の転送には使わない）
  select net.http_post(
    url := v_url,
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-lw-internal-key', v_key),
    body := jsonb_build_object('outbox_id', v_id),
    timeout_milliseconds := 30000) into v_req;
  update lineworks.outbox set request_id = v_req where id = v_id;
  if v_reply is not null then
    update lineworks.messages set status = 'replied' where id = v_reply;
  end if;
  return v_id;
end $$;
revoke all on function lineworks.send_text(text, text, text, text, bigint) from public, anon, authenticated;
grant execute on function lineworks.send_text(text, text, text, text, bigint) to service_role;

-- ---------------------------------------------------------------------------
-- ナレッジ検索: select * from lineworks.search_knowledge('<質問の要点>', '<owner|member>');
--   role が owner 以外なら visibility=member の行だけを返す。p_tenant 省略時は有効なテナントが1つならそれを使う。
-- ---------------------------------------------------------------------------
create or replace function lineworks.search_knowledge(q text, role text default 'member', max_results integer default 8, p_tenant text default null)
returns table(id bigint, category text, title text, body text, visibility text, source text, as_of date, score numeric)
language sql stable security definer set search_path = '' as $$
  with params as (
    select lower(coalesce(q,'')) as ql,
           case when role = 'owner' then array['member','owner'] else array['member'] end as vis,
           coalesce(p_tenant, (select case when count(*) = 1 then min(t.slug) end
                                from lineworks.tenants t where t.active)) as tslug
  ),
  terms as (
    select distinct t from params, regexp_split_to_table(params.ql, '[[:space:]、。，．,.!?！？「」『』（）()・/：:のはがをにでともへや]+') t
    where char_length(t) >= 2
  ),
  stripped as (
    select regexp_replace(params.ql, '[ぁ-ん[:space:]、。，．,.!?！？「」『』（）()・/：:]', '', 'g') as s from params
  ),
  grams as (
    select distinct substr(s, i, 2) as g from stripped, generate_series(1, greatest(char_length(s) - 1, 0)) i
  ),
  scored as (
    select k.*,
      coalesce((select sum(
          (case when position(t in lower(k.title)) > 0 then 3 else 0 end)
        + (case when position(t in lower(coalesce(k.keywords,''))) > 0 then 2 else 0 end)
        + (case when position(t in k.search_text) > 0 then 1 else 0 end)) from terms), 0)::numeric as term_score,
      coalesce((select sum(
          (case when position(g in regexp_replace(lower(k.title || ' ' || coalesce(k.keywords,'')), '[ぁ-ん[:space:]]', '', 'g')) > 0 then 0.6 else 0 end)
        + (case when position(g in regexp_replace(k.search_text, '[ぁ-ん[:space:]]', '', 'g')) > 0 then 0.3 else 0 end)) from grams), 0)::numeric as gram_score
    from lineworks.knowledge k, params
    where k.tenant_slug = params.tslug and k.visibility = any(params.vis)
  )
  select s.id, s.category, s.title, s.body, s.visibility, s.source, s.as_of, round(s.term_score + s.gram_score, 2) as score
  from scored s
  where s.term_score > 0 or s.gram_score >= 0.9
  order by score desc, s.as_of desc
  limit greatest(least(coalesce(max_results, 8), 30), 1);
$$;
revoke all on function lineworks.search_knowledge(text, text, integer, text) from public, anon, authenticated;
grant execute on function lineworks.search_knowledge(text, text, integer, text) to service_role;
