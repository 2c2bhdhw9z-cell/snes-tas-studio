// Optional chat menu. Open App works with no bindings at all. No signing happens here.
const account = 'signerkitbot';
const reply = (text, status = 200) => new Response(text, {
  status, headers: { 'Cache-Control': 'no-store', 'Content-Type': 'text/plain; charset=utf-8' }
});

// Deployment-scoped webhook authentication, independent of any signing identity.
async function hookKey(env) {
  const bytes = new TextEncoder();
  const key = await crypto.subtle.importKey('raw', bytes.encode(env.BOT_TOKEN),
    { name: 'HMAC', hash: 'SHA-256' }, false, ['sign']);
  const tag = await crypto.subtle.sign('HMAC', key, bytes.encode(`SignerKit:hook:v1:${env.PUBLIC_HOST}`));
  return Array.from(new Uint8Array(tag), b => b.toString(16).padStart(2, '0')).join('');
}

async function connect(env, url) {
  // No caller-supplied destination, method, body, or token. Never replace another webhook.
  async function api(method, body = {}) {
    const response = await fetch(`https://api.telegram.org/bot${env.BOT_TOKEN}/${method}`, {
      method: 'POST', redirect: 'error', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(body)
    });
    if (!response.ok) throw Error();
    const answer = await response.json();
    if (!answer.ok) throw Error();
    return answer.result;
  }
  const me = await api('getMe');
  if (me.username?.toLowerCase() !== account) return reply('Bot name mismatch.', 409);
  const current = await api('getWebhookInfo');
  if (current.url && current.url !== url) return reply('A different webhook is configured. No change made.', 409);
  await api('setWebhook', { url, secret_token: await hookKey(env), allowed_updates: ['message'] });
  return reply('Connected. Open @SignerKitbot and send /start. Disable setup in Pages.');
}

function menu(m, origin) {
  const id = m?.from?.id;
  if (m?.chat?.type !== 'private' || !Number.isSafeInteger(id) || id <= 0 ||
      m.chat.id !== id || m.from.is_bot !== false || m.sender_chat || m.business_connection_id ||
      m.sender_business_bot || m.via_bot || m.forward_origin || m.forward_date || m.is_automatic_forward ||
      (!m.document && typeof m.text !== 'string')) return null;
  const command = m.document ? 'file' : m.text.trim().split(/\s+/, 1)[0].toLowerCase()
    .replace(/@signerkitbot$/, '');
  const sign = { text: 'Sign an IPA', web_app: { url: `${origin}/` } };
  const check = { text: 'Check a P12', web_app: { url: `${origin}/?tgWebAppStartParam=check` } };
  let text;
  switch (command) {
    case '/start': case '/sign':
      text = 'SignerKit · Sign your own iOS app\n\nSelect your IPA and matching Apple signing files in the Mini App. Signing runs on your device. Never send files or passwords in chat.\n\n/help · /privacy';
      break;
    case '/check':
      text = 'Check whether your P12 opens locally. This does not check revocation or device eligibility.';
      break;
    case '/help':
      text = '1. Save your own IPA, P12 and profile to Files.\n2. Tap Sign an IPA. Select them in the Mini App.\n3. Confirm, sign and save.\n\nInstallation is separate. If this browser cannot save, open the site in Safari before choosing files.';
      break;
    case '/privacy':
      text = 'The Mini App works locally. The bot does not download files or save identities. Telegram handles messages; bot chats are not end-to-end encrypted. Keep the signed IPA private: it may include device IDs.';
      break;
    default:
      text = 'Use the Mini App instead of sending chat uploads or personal information. Remove anything sensitive you sent. /help · /privacy';
  }
  return { method: 'sendMessage', chat_id: id, text,
    reply_markup: { inline_keyboard: command === '/check' ? [[check]] : [[sign], [check]] } };
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    if (!['/connect', '/telegram'].includes(url.pathname)) return env.ASSETS.fetch(request);
    if (url.protocol !== 'https:' || url.host !== env.PUBLIC_HOST || !env.BOT_TOKEN || url.search ||
        !/^[a-z0-9-]+\.pages\.dev$/.test(env.PUBLIC_HOST)) return reply('Not configured.', 404);
    try {
      if (url.pathname === '/connect') {
        // Operator explicitly enables this one operation through the hosting dashboard.
        if (!env.SETUP_CODE || env.SETUP_CODE.length < 24) return reply('Setup disabled.', 404);
        if (request.method === 'GET') return new Response(
          '<meta name="viewport" content="width=device-width"><form method="post" autocomplete="off"><label>Temporary setup code <input type="password" required name="code" autocomplete="off"></label><button>Connect @SignerKitbot to this site</button></form>',
          { headers: { 'Content-Type': 'text/html', 'Cache-Control': 'no-store',
            'Content-Security-Policy': "default-src 'none'; form-action 'self'; frame-ancestors 'none'" } });
        if (request.method !== 'POST' || request.headers.get('Origin') !== url.origin) return reply('Forbidden', 403);
        if (Number(request.headers.get('Content-Length')) > 4096 ||
            !request.headers.get('Content-Type')?.startsWith('application/x-www-form-urlencoded')) {
          return reply('Forbidden', 403);
        }
        const form = new URLSearchParams(await request.text());
        if (form.get('code') !== env.SETUP_CODE) return reply('Forbidden', 403);
        return await connect(env, url.origin + '/telegram');
      }
      if (request.method !== 'POST' || request.headers.get('X-Telegram-Bot-Api-Secret-Token') !== await hookKey(env)) {
        return reply('Forbidden', 403);
      }
      if (Number(request.headers.get('Content-Length')) > 65536) return new Response(null, { status: 204 });
      const message = (await request.json())?.message;
      const body = menu(message, url.origin);
      // Answer the webhook directly; nothing is queued, stored or re-sent to other chats.
      return body ? Response.json(body) : new Response(null, { status: 204 });
    } catch {
      return reply('Could not complete that request.', 502);
    }
  }
};
