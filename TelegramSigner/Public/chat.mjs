// Separate from the static signer. Only a Cloudflare scheduled event can register the bot.
const app = 'https://signerkit.2c2bhdhw9z.workers.dev/';
const hook = 'https://signerkit-chat.2c2bhdhw9z.workers.dev/telegram';
const header = 'X-Telegram-Bot-Api-Secret-Token';
const encoder = new TextEncoder();
const scope = encoder.encode('SignerKit:chat:v1:' + hook);
const empty = (status = 204) => new Response(null, { status });

function key(env) {
  return crypto.subtle.importKey('raw', encoder.encode(env.BOT_TOKEN),
    { name: 'HMAC', hash: 'SHA-256' }, false, ['sign', 'verify']);
}

async function scheduled(event, env) {
  // Bound setup to a short deployment window. No public setup route or chat command.
  if (!env.BOT_TOKEN || !(Date.now() < Number(env.SETUP_UNTIL))) return;
  async function api(method, data = {}) {
    const response = await fetch('https://api.telegram.org/bot' + env.BOT_TOKEN + '/' + method, {
      method: 'POST', redirect: 'manual', headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify(data)
    });
    if (!response.ok) throw Error();
    const result = await response.json();
    if (!result.ok || !result.result) throw Error();
    return result.result;
  }
  try {
    const me = await api('getMe');
    if (!me.is_bot || me.username?.toLowerCase() !== 'signerkitbot') return;
    const info = await api('getWebhookInfo');
    if (info.url !== '') return; // Never replace an existing webhook.
    const tag = new Uint8Array(await crypto.subtle.sign('HMAC', await key(env), scope));
    const secret_token = Array.from(tag, n => n.toString(16).padStart(2, '0')).join('');
    await api('setWebhook', { url: hook, secret_token, allowed_updates: ['message'] });
  } catch {
    throw Error('Telegram setup failed. Check the Worker settings.');
  }
}

function menu(m) {
  const id = m?.from?.id;
  if (!Number.isSafeInteger(id) || id <= 0 || m.from.is_bot !== false ||
      m.chat?.type !== 'private' || m.chat.id !== id || m.via_bot || m.sender_chat ||
      m.forward_origin || m.forward_date || m.is_automatic_forward || m.business_connection_id ||
      m.sender_business_bot || (!m.document && typeof m.text !== 'string')) return empty();
  const command = m.document ? 'file' : m.text.trim().split(/\s+/, 1)[0].toLowerCase().replace(/@signerkitbot$/, '');
  const sign = { text: 'Sign IPA', web_app: { url: app } };
  const check = { text: 'Check P12', web_app: { url: app + '?tgWebAppStartParam=check' } };
  let text;
  switch (command) {
    case '/start': case '/sign':
      text = 'Welcome to SignerKit.\n\nSign your own iOS app or check your certificate on this device. Choose your files inside the Mini App. Never send files or passwords in chat.';
      break;
    case '/check':
      text = 'Check if your P12 opens on this device. This does not check revocation or device eligibility.';
      break;
    case '/help':
      text = 'Tap Sign IPA. Choose your IPA, P12 and matching Apple profile in the Mini App, then sign and save the result to Files. Installation is separate.';
      break;
    case '/privacy':
      text = 'Signing runs on your device. Telegram and Cloudflare process chat messages. This bot does not download attachments. Keep the signed IPA private: the profile may include device IDs.';
      break;
    default:
      text = 'Choose an action below. Do not send files or passwords in chat. Delete anything sensitive you sent.';
  }
  return Response.json({ method: 'sendMessage', chat_id: id, text,
    reply_markup: { inline_keyboard: command === '/check' ? [[check]] : [[sign], [check]] } });
}

async function receive(request, env) {
  if (request.url !== hook || request.method !== 'POST') return empty(404);
  const tag = request.headers.get(header);
  if (!env.BOT_TOKEN || !tag || !/^[a-f0-9]{64}$/.test(tag)) return empty(403);
  const bytes = Uint8Array.from(tag.match(/../g), pair => parseInt(pair, 16));
  if (!await crypto.subtle.verify('HMAC', await key(env), bytes, scope)) return empty(403);
  if (Number(request.headers.get('Content-Length')) > 65536) return empty();
  try {
    return menu((await request.json())?.message);
  } catch {
    return empty();
  }
}

export default { scheduled, fetch: receive };
