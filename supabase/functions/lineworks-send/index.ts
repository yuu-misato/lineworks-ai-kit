// lineworks-send（LINE WORKS × Grok Bot × Supabase 導入キット）
// (1) POST /lineworks-send … lineworks.send_text() が pg_net で呼ぶ。ヘッダ x-lw-internal-key を Vault(lw_internal_send_key) と照合。
//     body {outbox_id}。outbox の queued 行だけを送る（任意の宛先・本文は受け付けない）。
//     Service Account + JWT(RS256) → https://auth.worksmobile.com/oauth2/v2.0/token → Bot API で送信。長文は 2000 字ごとに分割。
// 鍵の登録・入れ直しは setup.sh / ops/set_secret.sh が psql で直接 Vault に行う（この関数には鍵を書き込む入口を持たせない）。
// verify_jwt=false。秘密はすべて Vault（5分キャッシュ）。
import postgres from 'npm:postgres@3.4.4';
const sql = postgres(Deno.env.get('SUPABASE_DB_URL')!, { prepare: false, max: 2 });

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
function errMsg(e: unknown) { return String((e as Error)?.message ?? e).slice(0, 300); }

const TOKEN_URL = 'https://auth.worksmobile.com/oauth2/v2.0/token';
const API_BASE = 'https://www.worksapis.com/v1.0';
const LW_TEXT_MAX = 2000; // テキスト1通の上限
const MAX_CHUNKS = 5;
const json = (o: unknown, status = 200) => new Response(JSON.stringify(o), { status, headers: { 'content-type': 'application/json' } });

type Creds = { clientId: string; clientSecret: string; serviceAccount: string; privateKey: string };
const credCache = new Map<string, { c: Creds; at: number }>();
async function loadCreds(prefix: string): Promise<Creds> {
  const hit = credCache.get(prefix);
  if (hit && Date.now() - hit.at < 300_000) return hit.c;
  const names = ['client_id', 'client_secret', 'service_account', 'private_key'].map((x) => prefix + '_' + x);
  const r = await sql`select name, decrypted_secret from vault.decrypted_secrets where name = any(${names})`;
  const m: Record<string, string> = Object.fromEntries(r.map((x: any) => [x.name, x.decrypted_secret]));
  const missing = names.filter((n) => !m[n]);
  if (missing.length) throw new Error('vault secret missing: ' + missing.join(','));
  const c = { clientId: m[names[0]], clientSecret: m[names[1]], serviceAccount: m[names[2]], privateKey: m[names[3]] };
  credCache.set(prefix, { c, at: Date.now() });
  return c;
}
async function importPrivateKey(pemRaw: string) {
  const pem = pemRaw.replace(/\\n/g, '\n').trim();
  if (pem.includes('BEGIN RSA PRIVATE KEY')) throw new Error('private key is PKCS#1; convert to PKCS#8');
  const body = pem.replace(/-----BEGIN [A-Z ]+-----/, '').replace(/-----END [A-Z ]+-----/, '').replace(/\s+/g, '');
  const der = Uint8Array.from(atob(body), (ch) => ch.charCodeAt(0));
  return crypto.subtle.importKey('pkcs8', der, { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, false, ['sign']);
}
async function makeJwt(c: Creds) {
  const now = Math.floor(Date.now() / 1000); // 秒・UTC
  const head = b64url(JSON.stringify({ alg: 'RS256', typ: 'JWT' }));
  const claims = b64url(JSON.stringify({ iss: c.clientId, sub: c.serviceAccount, iat: now, exp: now + 3000 }));
  const sig = new Uint8Array(await crypto.subtle.sign('RSASSA-PKCS1-v1_5', await importPrivateKey(c.privateKey), te.encode(head + '.' + claims)));
  return head + '.' + claims + '.' + b64url(sig);
}
const tokenCache = new Map<string, { token: string; exp: number }>();
async function getToken(prefix: string, scope: string, force = false) {
  const hit = tokenCache.get(prefix);
  if (!force && hit && hit.exp - Date.now() > 300_000) return hit.token;
  const c = await loadCreds(prefix);
  const form = new URLSearchParams({ assertion: await makeJwt(c), grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
    client_id: c.clientId, client_secret: c.clientSecret, scope });
  const res = await fetch(TOKEN_URL, { method: 'POST', headers: { 'content-type': 'application/x-www-form-urlencoded' }, body: form, signal: AbortSignal.timeout(10000) });
  const j = await res.json().catch(() => ({}));
  if (!res.ok || !j.access_token) throw new Error('token request failed: ' + res.status + ' ' + String(j.error ?? '') + ' ' + String(j.error_description ?? '').slice(0, 120));
  tokenCache.set(prefix, { token: j.access_token, exp: Date.now() + (Number(j.expires_in) || 3600) * 1000 });
  return j.access_token as string;
}
function chunkText(text: string): string[] {
  const out: string[] = []; let rest = text.trim();
  while (rest.length > LW_TEXT_MAX && out.length < MAX_CHUNKS - 1) {
    let cut = rest.lastIndexOf('\n', LW_TEXT_MAX);
    if (cut < LW_TEXT_MAX / 2) cut = LW_TEXT_MAX;
    out.push(rest.slice(0, cut).trim()); rest = rest.slice(cut).trim();
  }
  if (rest) out.push(rest.slice(0, LW_TEXT_MAX));
  return out.filter(Boolean);
}

async function handleSend(req: Request) {
  const key = req.headers.get('x-lw-internal-key') ?? '';
  const kr = await sql`select decrypted_secret from vault.decrypted_secrets where name = 'lw_internal_send_key' limit 1`;
  const expect = (kr[0]?.decrypted_secret as string) ?? '';
  if (!expect || key.length < 20 || !timingSafeEq(key, expect)) { await new Promise((r) => setTimeout(r, 500)); return json({ error: 'unauthorized' }, 401); }
  let b: any; try { b = await req.json(); } catch { return json({ error: 'bad json' }, 400); }
  const oid = Number(b?.outbox_id);
  if (!Number.isInteger(oid) || oid <= 0) return json({ error: 'bad outbox_id' }, 400);
  const rows = await sql`update lineworks.outbox o set status = 'sending'
      from lineworks.bot_settings s join lineworks.tenants t using (tenant_id)
     where o.id = ${oid} and o.status = 'queued' and s.tenant_id = o.tenant_id and t.active
    returning o.id, o.to_user_id, o.to_channel_id, o.text, s.lw_bot_id::text as bot_id, s.vault_prefix, s.lw_scope`;
  if (!rows.length) return json({ error: 'not queued' }, 409);
  const o: any = rows[0];
  const path = o.to_channel_id
    ? '/bots/' + o.bot_id + '/channels/' + encodeURIComponent(o.to_channel_id) + '/messages'
    : '/bots/' + o.bot_id + '/users/' + encodeURIComponent(o.to_user_id) + '/messages';
  const ids: string[] = [];
  try {
    for (const part of chunkText(o.text)) {
      let res: Response | null = null;
      for (let attempt = 0; attempt < 2; attempt++) {
        const token = await getToken(o.vault_prefix, o.lw_scope, attempt > 0);
        res = await fetch(API_BASE + path, { method: 'POST', headers: { Authorization: 'Bearer ' + token, 'content-type': 'application/json' },
          body: JSON.stringify({ content: { type: 'text', text: part } }), signal: AbortSignal.timeout(10000) });
        if (res.status !== 401) break;
      }
      if (!res || (res.status !== 201 && res.status !== 200)) throw new Error('send failed: ' + res?.status + ' ' + (await res?.text())?.slice(0, 160));
      const j = await res.json().catch(() => ({}));
      if (j.messageId) ids.push(j.messageId);
    }
    await sql`update lineworks.outbox set status='sent', sent_at=now(), lw_message_ids=${sql.json(ids)}, error=null where id=${oid}`;
    return json({ ok: true, outbox_id: oid, parts: ids.length });
  } catch (e) {
    console.error('send', oid, errMsg(e));
    await sql`update lineworks.outbox set status='error', error=${errMsg(e)}, lw_message_ids=${sql.json(ids)} where id=${oid}`;
    return json({ ok: false, outbox_id: oid, error: errMsg(e) }, 502);
  }
}

Deno.serve(async (req) => {
  if (req.method !== 'POST') return new Response('ok');
  try {
    return await handleSend(req);
  } catch (e) { console.error('lineworks-send', errMsg(e)); return json({ error: 'internal error' }, 500); }
});
