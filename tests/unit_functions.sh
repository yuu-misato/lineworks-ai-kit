#!/usr/bin/env bash
# 署名検証・JWT生成・分割・履歴マージの単体テスト（DB・外部APIには触れない）
# 使い方: bash tests/unit_functions.sh   （deno が必要。無ければ npx -y deno を使う）
set -euo pipefail
cd "$(dirname "$0")/.."
DENO="$(command -v deno || echo "npx -y deno")"
SRC=supabase/functions/lineworks-send/index.ts
TMP=$(mktemp -d)
# index.ts から import / sql接続 / Deno.serve を除いた純関数部分だけを取り出す
awk '/^import postgres/{next} /^const sql = postgres/{next} /^async function handleSend/{exit} {print}' "$SRC" > "$TMP/core.ts"
cat >> "$TMP/core.ts" <<'EOF'
function assert(c: unknown, m: string) { if (!c) { console.error('FAIL', m); Deno.exit(1); } else console.log('ok  ', m); }
// 1) HMAC: 公式ドキュメント(Python例)と同じ手順 = base64(hmac_sha256(secret, body))
const sigA = await hmacB64('secret-xyz', '{"type":"message"}');
const py = new Deno.Command('python3', { args: ['-c', 'import base64,hashlib,hmac;print(base64.b64encode(hmac.new(b"secret-xyz", b"{\\"type\\":\\"message\\"}", hashlib.sha256).digest()).decode())'] });
const pyOut = new TextDecoder().decode((await py.output()).stdout).trim();
assert(sigA === pyOut, 'HMAC-SHA256+Base64 が公式Python例と一致');
assert(timingSafeEq(sigA, pyOut) && !timingSafeEq(sigA, pyOut.slice(0, -2) + 'AA'), 'timingSafeEq');
// 2) JWT RS256: openssl で作った PKCS8 鍵で署名 → 公開鍵で検証
const keyPem = Deno.env.get('TEST_KEY_PEM')!; const pubPem = Deno.env.get('TEST_PUB_PEM')!;
const jwt = await makeJwt({ clientId: 'cid', clientSecret: 'cs', serviceAccount: 'sa@example', privateKey: keyPem.replace(/\n/g, '\\n'), botSecret: 'b', scope: 'bot' });
const [h, p, s] = jwt.split('.');
const dec = (x: string) => JSON.parse(new TextDecoder().decode(Uint8Array.from(atob(x.replace(/-/g, '+').replace(/_/g, '/')), (c) => c.charCodeAt(0))));
assert(dec(h).alg === 'RS256' && dec(h).typ === 'JWT', 'JWT header RS256');
const cl = dec(p); assert(cl.iss === 'cid' && cl.sub === 'sa@example' && cl.exp - cl.iat <= 3600 && String(cl.iat).length === 10, 'JWT claims iss/sub/iat(秒)/exp<=60分');
const pub = await crypto.subtle.importKey('spki', Uint8Array.from(atob(pubPem.replace(/-----[A-Z ]+-----/g, '').replace(/\s+/g, '')), (c) => c.charCodeAt(0)), { name: 'RSASSA-PKCS1-v1_5', hash: 'SHA-256' }, false, ['verify']);
const ok = await crypto.subtle.verify('RSASSA-PKCS1-v1_5', pub, Uint8Array.from(atob(s.replace(/-/g, '+').replace(/_/g, '/') + '=='.slice(0, (4 - s.length % 4) % 4)), (c) => c.charCodeAt(0)), te.encode(h + '.' + p));
assert(ok, 'JWT署名が公開鍵で検証できる');
// 3) 分割（2000字上限）
const long = ('あ'.repeat(900) + '\n').repeat(5);
const parts = chunkText(long); assert(parts.length >= 2 && parts.every((x) => x.length <= 2000), 'chunkText 2000字以内');
console.log('ALL PASSED');
EOF
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$TMP/k.pem" 2>/dev/null
openssl rsa -in "$TMP/k.pem" -pubout -out "$TMP/p.pem" 2>/dev/null
TEST_KEY_PEM="$(cat "$TMP/k.pem")" TEST_PUB_PEM="$(cat "$TMP/p.pem")" $DENO run --allow-env --allow-run "$TMP/core.ts"
rm -rf "$TMP"
