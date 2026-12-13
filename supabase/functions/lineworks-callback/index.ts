// lineworks-callback（LINE WORKS × Grok Bot × Supabase 導入キット）
// LINE WORKS Bot の Callback を受ける:
//   署名検証(X-WORKS-Signature = Base64(HMAC-SHA256(Bot Secret, 生の body))) → テナント判定(X-WORKS-BotId)
//   → messages に保存（内容ハッシュで重複排除）→ 許可チェック → 許可分だけ Grok Bot のルーチン webhook へ転送
//   同じ LINE WORKS ドメインのメンバーは bot_settings.auto_allow_domain_members=true なら role=member で自動許可。
//   未登録の人/トークルームは保存＋candidates に記録し、本文・ID を含まない「登録待ち」の合図だけ送る。
//   AIは呼ばない・自動返信しない。返信は Grok Bot が lineworks.send_text(...) で出す。
// 秘密は Vault: <vault_prefix>_bot_secret / _forward_url / _forward_key（5分キャッシュ。鍵を変えたら再デプロイ）。
// verify_jwt=false（代わりに署名必須）。
import postgres from 'npm:postgres@3.4.4';
const sql = postgres(Deno.env.get('SUPABASE_DB_URL')!, { prepare: false, max: 3 });

const te = new TextEncoder();
function b64(bytes: Uint8Array) { let s = ''; for (const b of bytes) s += String.fromCharCode(b); return btoa(s); }
function b64url(input: Uint8Array | string) {
  const bytes = typeof input === 'string' ? te.encode(input) : input;
  return b64(bytes).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
function timingSafeEq(a: string, b: string) {
  if (a.length !== b.length) return false;
  let d = 0; for (let i = 0; i < a.length; i++) d |= a.charCodeAt(i) ^ b.charCodeAt(i); return d === 0;
}
async function hmacB64(secret: string, body: string) {
  const k = await crypto.subtle.importKey('raw', te.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  return b64(new Uint8Array(await crypto.subtle.sign('HMAC', k, te.encode(body))));
}
async function sha256Hex(s: string) {
  const d = new Uint8Array(await crypto.subtle.digest('SHA-256', te.encode(s)));
  return [...d].map((x) => x.toString(16).padStart(2, '0')).join('');
}
function errMsg(e: unknown) { return String((e as Error)?.message ?? e).slice(0, 300); }

type Bot = { tenant_id: string; slug: string; tenant_name: string; tenant_active: boolean; lw_bot_id: string;
  lw_domain_id: string | null; vault_prefix: string; bot_display_name: string; forward_enabled: boolean; auto_allow_domain_members: boolean };
type Keys = { botSecret?: string; furl?: string; fkey?: string; at: number };
const IN_TEXT_MAX = 8000;

async function findBot(botId: string): Promise<Bot | null> {
  if (!/^[0-9]{1,18}$/.test(botId)) return null;
  const r = await sql`select b.tenant_id, t.slug, t.name as tenant_name, t.active as tenant_active, b.lw_bot_id::text,
      b.lw_domain_id::text, b.vault_prefix, b.bot_display_name, b.forward_enabled, b.auto_allow_domain_members
    from lineworks.bot_settings b join lineworks.tenants t using (tenant_id)
    where b.lw_bot_id = ${botId}::bigint`;
  return (r[0] as unknown as Bot) ?? null;
}
const keyCache = new Map<string, Keys>();
async function keys(bot: Bot): Promise<Keys> {
  const hit = keyCache.get(bot.tenant_id);
  if (hit && Date.now() - hit.at < 300_000) return hit;
  const p = bot.vault_prefix;
  const r = await sql`select name, decrypted_secret from vault.decrypted_secrets where name in (${p + '_bot_secret'}, ${p + '_forward_url'}, ${p + '_forward_key'})`;
  const m: Record<string, string> = Object.fromEntries(r.map((x: any) => [x.name, x.decrypted_secret]));
  const k: Keys = { botSecret: m[p + '_bot_secret'], furl: m[p + '_forward_url'], fkey: m[p + '_forward_key'], at: Date.now() };
  keyCache.set(bot.tenant_id, k);
  return k;
}
async function forward(k: Keys, payload: Record<string, unknown>) {
  if (!k.furl || !k.fkey) return false;
  try {
    const res = await fetch(k.furl, { method: 'POST', headers: { 'content-type': 'application/json', authorization: 'Bearer ' + k.fkey },
      body: JSON.stringify(payload), signal: AbortSignal.timeout(8000) });
    return res.ok;
  } catch (_) { return false; }
}

async function handleEvent(bot: Bot, k: Keys, ev: any) {
  const type: string = ev.type ?? 'unknown';
  const s = ev.source ?? {};
  const userId: string | null = s.userId ?? null;
  const channelId: string | null = s.channelId ?? null; // 1:1 の message には付かない
  const domainId = s.domainId != null ? String(s.domainId) : null;
  const content = ev.content ?? {};
  const isMsg = type === 'message';
  const isText = isMsg && content.type === 'text' && typeof content.text === 'string';
  const sourceType = channelId && type !== 'begin' && type !== 'end' ? 'channel' : 'user';
  const text: string | null = isText ? String(content.text).slice(0, IN_TEXT_MAX) : null;
  const domainOk = !bot.lw_domain_id || !domainId || domainId === bot.lw_domain_id;

  //  同じドメイン(source.domainId = テナントの domain)の送信者は、bot_settings.auto_allow_domain_members=true なら自動許可。
  //  allowed_users.active=false / allowed_channels.active=false は明示的な拒否として優先し、自動許可で復活させない。
  const sameDomain = !!userId && !!bot.lw_domain_id && !!domainId && domainId === bot.lw_domain_id;
  const urow = userId ? (await sql`select active, role, label from lineworks.allowed_users where tenant_id=${bot.tenant_id} and user_id=${userId}`)[0] as any : undefined;
  const userDenied = !!urow && !urow.active;
  const autoOk = !!bot.auto_allow_domain_members && sameDomain && !userDenied;
  let role: 'owner' | 'member' = urow && urow.active && urow.role === 'owner' ? 'owner' : 'member';
  let userOk = false, chanOk = false, autoNoted: string | null = null;

  // 同じドメインのメンバーは allowed_users に role=member で登録（返信 send_text も allowed_users を見るため）
  if (autoOk && !urow) {
    const dn = (await sql`select display_name from lineworks.users where tenant_id=${bot.tenant_id} and user_id=${userId}`)[0] as any;
    await sql`insert into lineworks.allowed_users (tenant_id, user_id, label, active, approved_by, role, note)
      values (${bot.tenant_id}, ${userId}, ${dn?.display_name ?? '(自動許可メンバー)'}, true, 'auto:domain', 'member', '同ドメインのため自動許可')
      on conflict (tenant_id, user_id) do nothing`;
    autoNoted = 'auto-allowed user';
  }
  const userActive = !!urow ? !!urow.active : autoOk;

  if (sourceType === 'user') {
    userOk = !!userId && userActive && (!!urow || autoOk);
  } else if (channelId) {
    const crow = (await sql`select active from lineworks.allowed_channels where tenant_id=${bot.tenant_id} and channel_id=${channelId}`)[0] as any;
    if (crow) chanOk = !!crow.active && !userDenied; // 許可済みグループは従来どおり（ただし送信者が明示拒否なら不可）
    else if (autoOk) {
      await sql`insert into lineworks.allowed_channels (tenant_id, channel_id, label, active, approved_by, auto_allowed, note)
        values (${bot.tenant_id}, ${channelId}, '(自動許可グループ)', true, 'auto:domain', true, '同ドメインのメンバーの発言により自動許可')
        on conflict (tenant_id, channel_id) do nothing`;
      chanOk = true; autoNoted = (autoNoted ? autoNoted + '; ' : '') + 'auto-allowed channel';
    }
  }
  const allowed = domainOk && isMsg && (sourceType === 'user' ? userOk : chanOk);
  let status = allowed ? 'new' : 'ignored';
  if (!userDenied && domainOk && !allowed && sourceType === 'user' && userId && (type === 'begin' || isMsg)) status = 'pending_user';
  if (domainOk && sourceType === 'channel' && channelId && !chanOk && type !== 'leave' && type !== 'left') status = 'pending_channel';
  if (userDenied) autoNoted = 'sender explicitly deactivated';

  const dedupe = await sha256Hex([type, userId, channelId, ev.issuedTime, JSON.stringify(content)].join('|'));
  const ins = await sql`insert into lineworks.messages
      (tenant_id, dedupe_key, event_type, content_type, source_type, user_id, channel_id, domain_id, text, file_id, issued_at, allowed, status, note, raw)
    values (${bot.tenant_id}, ${dedupe}, ${type}, ${content.type ?? null}, ${sourceType}, ${userId}, ${channelId}, ${domainId}::bigint, ${text},
      ${content.fileId ?? null}, ${ev.issuedTime ? new Date(ev.issuedTime) : null}, ${allowed}, ${status}, ${!domainOk ? 'domain mismatch' : autoNoted}, ${sql.json(ev)})
    on conflict (tenant_id, dedupe_key) do nothing
    returning id, received_at`;
  if (!ins.length) return; // 重複
  const id = Number(ins[0].id);
  const receivedAt = ins[0].received_at;

  let firstCandidate = false;
  try {
    if (status === 'pending_user' || status === 'pending_channel') {
      const kind = status === 'pending_user' ? 'user' : 'channel';
      const ext = kind === 'user' ? userId : channelId;
      const c = await sql`insert into lineworks.candidates (tenant_id, kind, external_id, first_message_id, last_message_id)
          values (${bot.tenant_id}, ${kind}, ${ext}, ${id}, ${id})
        on conflict (tenant_id, kind, external_id) do update set last_message_id = excluded.last_message_id, last_seen_at = now(),
          event_count = lineworks.candidates.event_count + 1,
          status = case when lineworks.candidates.status = 'left' then 'pending' else lineworks.candidates.status end
        returning (xmax = 0) as inserted, status`;
      firstCandidate = !!c[0]?.inserted || (kind === 'channel' && type === 'join');
      if (c[0]?.status !== 'pending') firstCandidate = false;
    } else if ((type === 'leave') && channelId) {
      await sql`update lineworks.candidates set status='left', last_seen_at=now() where tenant_id=${bot.tenant_id} and kind='channel' and external_id=${channelId}`;
    }
  } catch (e) { console.error('candidates', errMsg(e)); }

  if (!bot.forward_enabled) return;
  const base = { account: 'LINE WORKS', tenant: bot.slug, tenant_name: bot.tenant_name, bot_name: bot.bot_display_name, ai_name: bot.bot_display_name, event_id: id };
  if (allowed) {
    const ok = await forward(k, { ...base, kind: 'message', event_type: type, source_type: sourceType, role, user_id: userId, channel_id: channelId,
      content_type: content.type ?? null, text, file_id: content.fileId ?? null, issued_at: ev.issuedTime ?? null, received_at: receivedAt,
      reply_sql: sourceType === 'user'
        ? "select lineworks.send_text(tenant_slug => '" + bot.slug + "', user_id => '<user_id>', text => '<本文>', reply_to => " + id + ");"
        : "select lineworks.send_text(tenant_slug => '" + bot.slug + "', channel_id => '<channel_id>', text => '<本文>', reply_to => " + id + ");" });
    if (ok) await sql`update lineworks.messages set status='forwarded', forwarded_at=now() where id=${id}`;
    else await sql`update lineworks.messages set status='forward_error', error='forward failed or not configured' where id=${id}`;
  } else if ((status === 'pending_user' && (type === 'begin' || isMsg) && firstCandidate) || (status === 'pending_channel' && firstCandidate)) {
    // 登録待ちの合図だけ（本文・userId・channelId は渡さない。Grok Bot は candidates / messages を表から読む）
    const ok = await forward(k, { ...base, kind: status === 'pending_user' ? 'user_pending' : 'channel_pending', role, event_type: type, received_at: receivedAt });
    if (ok) await sql`update lineworks.messages set forwarded_at=now() where id=${id}`;
  }
}

async function logFail(reason: string, botId: string, sig: string, body: string) {
  console.error('callback_reject', reason, 'bot=' + botId, 'siglen=' + sig.length, 'bodylen=' + body.length);
  try { await sql`insert into lineworks.callback_failures (reason, bot_id, sig, body, body_len) values (${reason}, ${botId}, ${sig}, ${body.slice(0, 20000)}, ${body.length})`; } catch (e) { console.error('logFail', errMsg(e)); }
}

Deno.serve(async (req) => {
  if (req.method !== 'POST') return new Response('ok');
  const body = await req.text();
  const sig = req.headers.get('x-works-signature') ?? '';
  if (!sig) { await logFail('missing_signature', req.headers.get('x-works-botid') ?? '', sig, body); return new Response('missing signature', { status: 401 }); }
  const bot = await findBot(req.headers.get('x-works-botid') ?? '');
  if (!bot || !bot.tenant_active) { await logFail('unknown_bot', req.headers.get('x-works-botid') ?? '', '', ''); return new Response('unauthorized', { status: 401 }); }
  const k = await keys(bot);
  if (!k.botSecret) return new Response('not configured', { status: 503 }); // Bot Secret 未登録のうちは何もしない
  if (!timingSafeEq(await hmacB64(k.botSecret, body), sig)) { await logFail('invalid_signature', bot.lw_bot_id, sig, body); return new Response('invalid signature', { status: 401 }); }
  let ev: any; try { ev = JSON.parse(body); } catch { return new Response('bad json', { status: 400 }); }
  const bg = (async () => { try { await handleEvent(bot, k, ev); } catch (e) { console.error('handleEvent', errMsg(e)); } })();
  // @ts-ignore Supabase Edge Runtime
  if (typeof EdgeRuntime !== 'undefined') EdgeRuntime.waitUntil(bg); else await bg;
  return new Response('ok');
});
