// GK Beauty Salon · Cloudflare Worker that keeps the free Supabase project awake.
// Paste it into a Cloudflare Worker and add a daily Cron Trigger.
// It only calls a public function with the publishable (public) key; it reads no customer data.
const SUPABASE_URL = 'https://bxysrhterzbkrkkeoqgn.supabase.co';
const PUBLISHABLE_KEY = 'sb_publishable_CmpDYzf1_eovA5OviFqejQ_-H1u1Mfh';

async function ping() {
  try {
    const res = await fetch(SUPABASE_URL + '/rest/v1/rpc/get_public_settings', {
      method: 'POST',
      headers: { apikey: PUBLISHABLE_KEY, 'Content-Type': 'application/json' },
      body: '{}',
    });
    return res.ok ? 'OK ✅ Supabase απάντησε (' + res.status + ')'
                  : 'Πρόβλημα ❌ Supabase: ' + res.status;
  } catch (e) {
    return 'Πρόβλημα ❌ ' + e.message;
  }
}

export default {
  async scheduled(event, env, ctx) {
    ctx.waitUntil(ping());
  },
  async fetch() {
    return new Response(await ping(), { headers: { 'Content-Type': 'text/plain; charset=utf-8' } });
  },
};
