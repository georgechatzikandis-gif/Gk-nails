/* GK Beauty Salon · /api/push (Cloudflare Pages Function)
 * Sends a Web Push notification to the owner's devices.
 * Called by the database (pg_net) and by the dashboard's "Δοκιμή" button.
 * Web Push (RFC 8291 aes128gcm + RFC 8292 VAPID) with the built-in WebCrypto — no libraries.
 */

const ALLOWED_HOSTS = [
  /(^|\.)push\.apple\.com$/,
  /^fcm\.googleapis\.com$/,
  /^android\.googleapis\.com$/,
  /(^|\.)push\.services\.mozilla\.com$/,
  /(^|\.)notify\.windows\.com$/,
];
const MAX_SUBS = 10;
const MAX_PAYLOAD = 3000;

const te = new TextEncoder();
const json = (obj, status = 200) => new Response(JSON.stringify(obj), {
  status,
  headers: { 'content-type': 'application/json', 'cache-control': 'no-store' },
});

function b64uEncode(bytes) {
  let s = '';
  const b = new Uint8Array(bytes);
  for (let i = 0; i < b.length; i++) s += String.fromCharCode(b[i]);
  return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}
function b64uDecode(str) {
  const s = String(str).replace(/-/g, '+').replace(/_/g, '/');
  const bin = atob(s + '='.repeat((4 - (s.length % 4)) % 4));
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}
function concat(...arrs) {
  const out = new Uint8Array(arrs.reduce((n, a) => n + a.length, 0));
  let o = 0;
  for (const a of arrs) { out.set(a, o); o += a.length; }
  return out;
}

async function hkdf(salt, ikm, info, length) {
  const key = await crypto.subtle.importKey('raw', ikm, 'HKDF', false, ['deriveBits']);
  return new Uint8Array(await crypto.subtle.deriveBits({ name: 'HKDF', hash: 'SHA-256', salt, info }, key, length * 8));
}

// RFC 8291: encrypt the payload for one subscription (aes128gcm, one record).
async function encryptPayload(plain, p256dh, authSecret) {
  const uaPublic = b64uDecode(p256dh);
  const auth = b64uDecode(authSecret);
  if (uaPublic.length !== 65 || auth.length < 16) throw new Error('bad subscription keys');
  const asKeys = await crypto.subtle.generateKey({ name: 'ECDH', namedCurve: 'P-256' }, true, ['deriveBits']);
  const asPublic = new Uint8Array(await crypto.subtle.exportKey('raw', asKeys.publicKey));
  const uaKey = await crypto.subtle.importKey('raw', uaPublic, { name: 'ECDH', namedCurve: 'P-256' }, false, []);
  const shared = new Uint8Array(await crypto.subtle.deriveBits({ name: 'ECDH', public: uaKey }, asKeys.privateKey, 256));
  const ikm = await hkdf(auth, shared, concat(te.encode('WebPush: info\0'), uaPublic, asPublic), 32);
  const salt = crypto.getRandomValues(new Uint8Array(16));
  const cek = await hkdf(salt, ikm, te.encode('Content-Encoding: aes128gcm\0'), 16);
  const nonce = await hkdf(salt, ikm, te.encode('Content-Encoding: nonce\0'), 12);
  const aes = await crypto.subtle.importKey('raw', cek, 'AES-GCM', false, ['encrypt']);
  const cipher = new Uint8Array(await crypto.subtle.encrypt({ name: 'AES-GCM', iv: nonce }, aes, concat(plain, new Uint8Array([2]))));
  const header = new Uint8Array(16 + 4 + 1 + 65);
  header.set(salt, 0);
  new DataView(header.buffer).setUint32(16, 4096);
  header[20] = 65;
  header.set(asPublic, 21);
  return concat(header, cipher);
}

// RFC 8292: VAPID JWT signed with ES256.
async function vapidAuth(endpoint, vapid) {
  const aud = new URL(endpoint).origin;
  const jwk = { ...vapid.privateKey };
  delete jwk.key_ops;
  jwk.ext = true;
  const key = await crypto.subtle.importKey('jwk', jwk, { name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign']);
  const header = b64uEncode(te.encode(JSON.stringify({ typ: 'JWT', alg: 'ES256' })));
  const claims = b64uEncode(te.encode(JSON.stringify({
    aud,
    exp: Math.floor(Date.now() / 1000) + 12 * 3600,
    sub: vapid.subject || 'https://gk-nails.pages.dev',
  })));
  const sig = await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, key, te.encode(`${header}.${claims}`));
  return `vapid t=${header}.${claims}.${b64uEncode(sig)}, k=${vapid.publicKey}`;
}

function validEndpoint(ep) {
  try {
    const u = new URL(ep);
    return u.protocol === 'https:' && ALLOWED_HOSTS.some((re) => re.test(u.hostname));
  } catch { return false; }
}

export async function onRequestPost({ request }) {
  let data;
  try { data = await request.json(); } catch { return json({ error: 'Invalid JSON' }, 400); }
  const { vapid, subscriptions, payload } = data || {};

  if (!vapid || typeof vapid.publicKey !== 'string' || !vapid.privateKey || typeof vapid.privateKey !== 'object') {
    return json({ error: 'Missing VAPID keys' }, 400);
  }
  if (!Array.isArray(subscriptions) || subscriptions.length === 0) return json({ error: 'No subscriptions' }, 400);
  if (subscriptions.length > MAX_SUBS) return json({ error: `At most ${MAX_SUBS} subscriptions` }, 400);
  for (const s of subscriptions) {
    if (!s || !validEndpoint(s.endpoint) || !s.keys || !s.keys.p256dh || !s.keys.auth) {
      return json({ error: 'Subscription not allowed' }, 400);
    }
  }
  const msg = {
    title: String(payload?.title || 'GK Beauty Salon').slice(0, 120),
    body: String(payload?.body || '').slice(0, 600),
    url: String(payload?.url || '/admin/'),
  };
  if (!msg.url.startsWith('/')) msg.url = '/admin/';
  const plain = te.encode(JSON.stringify(msg));
  if (plain.length > MAX_PAYLOAD) return json({ error: 'Payload too large' }, 400);

  const results = await Promise.all(subscriptions.map(async (s) => {
    try {
      const body = await encryptPayload(plain, s.keys.p256dh, s.keys.auth);
      const res = await fetch(s.endpoint, {
        method: 'POST',
        headers: {
          Authorization: await vapidAuth(s.endpoint, vapid),
          'Content-Type': 'application/octet-stream',
          'Content-Encoding': 'aes128gcm',
          TTL: '86400',
          Urgency: 'high',
        },
        body,
      });
      return { endpoint: s.endpoint, status: res.status, ok: res.status >= 200 && res.status < 300 };
    } catch (e) {
      return { endpoint: s.endpoint, status: 0, ok: false, error: String(e && e.message || e) };
    }
  }));

  return json({
    sent: results.filter((r) => r.ok).length,
    failed: results.filter((r) => !r.ok).map((r) => ({ status: r.status, error: r.error })),
    gone: results.filter((r) => r.status === 404 || r.status === 410).map((r) => r.endpoint),
  });
}
