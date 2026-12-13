-- ナレッジ CSV の取り込み（psql 変数: slug, csv）
--   CSV の列: category,title,body,keywords,visibility,source,as_of（1行目は見出し、UTF-8）
--   visibility は member（社員にも答えてよい）か owner（社長だけ）。空なら owner。as_of が空なら今日。
create temp table k_in (category text, title text, body text, keywords text, visibility text, source text, as_of text);
-- \copy は psql 変数を展開しないので、コマンド文字列を組み立てて実行する
\set copy_cmd '\\copy k_in from ' :'csv' ' with (format csv, header true, encoding ''UTF8'')'
:copy_cmd
do $$ begin
  if exists (select 1 from k_in where coalesce(btrim(title),'') = '' or coalesce(btrim(body),'') = '' or coalesce(btrim(category),'') = '') then
    raise exception 'category / title / body が空の行があります';
  end if;
  if exists (select 1 from k_in where coalesce(nullif(btrim(visibility),''),'owner') not in ('member','owner')) then
    raise exception 'visibility は member か owner';
  end if;
end $$;
insert into lineworks.knowledge (tenant_slug, category, title, body, keywords, visibility, source, as_of)
select :'slug', btrim(category), btrim(title), btrim(body), nullif(btrim(keywords),''),
       coalesce(nullif(btrim(visibility),''),'owner'), coalesce(nullif(btrim(source),''),'ナレッジ確認シート'),
       coalesce(nullif(btrim(as_of),'')::date, current_date)
from k_in
on conflict (tenant_slug, title) do update set category = excluded.category, body = excluded.body, keywords = excluded.keywords,
  visibility = excluded.visibility, source = excluded.source, as_of = excluded.as_of;
select visibility, count(*) from lineworks.knowledge where tenant_slug = :'slug' group by 1 order by 1;
