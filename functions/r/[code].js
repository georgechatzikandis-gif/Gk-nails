/* /r/<code> → serve the reply page (/r/index.html). The page reads the code from the address. */
export async function onRequest({ request, env }) {
  const res = await env.ASSETS.fetch(new URL('/r/', request.url));
  const out = new Response(res.body, res);
  out.headers.set('X-Robots-Tag', 'noindex, nofollow');
  out.headers.set('Cache-Control', 'no-store');
  out.headers.set('Referrer-Policy', 'no-referrer');
  return out;
}
