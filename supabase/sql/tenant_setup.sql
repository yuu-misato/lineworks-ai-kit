-- テナント・Bot 設定の登録（setup.sh が psql 変数を渡して実行。何度流しても同じ結果になる）
-- 変数: slug company ai_name bot_id domain_id prefix auto_allow scope owner_user_id owner_name
insert into lineworks.tenants (slug, name, kind, data_mode, note)
values (:'slug', :'company', 'client', 'dedicated', 'LINE WORKS AI秘書 導入キットで作成')
on conflict (slug) do update set name = excluded.name, active = true;

insert into lineworks.bot_settings (tenant_id, lw_bot_id, lw_domain_id, vault_prefix, bot_display_name, auto_allow_domain_members, lw_scope, forward_enabled)
select tenant_id, :'bot_id'::bigint, :'domain_id'::bigint, :'prefix', :'ai_name', :'auto_allow'::boolean, :'scope', true
from lineworks.tenants where slug = :'slug'
on conflict (tenant_id) do update set lw_bot_id = excluded.lw_bot_id, lw_domain_id = excluded.lw_domain_id,
  vault_prefix = excluded.vault_prefix, bot_display_name = excluded.bot_display_name,
  auto_allow_domain_members = excluded.auto_allow_domain_members, lw_scope = excluded.lw_scope;

-- 社長（owner）。owner_user_id が空なら何もしない
insert into lineworks.allowed_users (tenant_id, user_id, label, role, approved_by, note)
select tenant_id, :'owner_user_id', :'owner_name', 'owner', 'setup', 'owner（導入時に登録）'
from lineworks.tenants where slug = :'slug' and length(:'owner_user_id') > 0
on conflict (tenant_id, user_id) do update set role = 'owner', active = true, label = excluded.label;

select t.slug, t.name, b.lw_bot_id, b.lw_domain_id, b.vault_prefix, b.bot_display_name, b.auto_allow_domain_members,
       (select count(*) from lineworks.allowed_users a where a.tenant_id = t.tenant_id and a.role = 'owner') as owners
from lineworks.tenants t join lineworks.bot_settings b using (tenant_id) where t.slug = :'slug';
