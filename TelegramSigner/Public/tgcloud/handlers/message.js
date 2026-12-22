import { api, cache } from 'sdk';

// Standalone BotFather → Serverless → Handlers → message. No user files or keys.
const launch = 'https://t.me/SignerKitbot?startapp=';
const signing = { text: 'Sign an IPA', url: launch + 'sign' };
const checking = { text: 'Check a P12', url: launch + 'check' };

export default async function (m) {
  const id = m?.from?.id;
  if (m?.chat?.type !== 'private' || !Number.isSafeInteger(id) || id <= 0 ||
      m.chat.id !== id || m.from.is_bot !== false || m.sender_chat ||
      m.business_connection_id || m.sender_business_bot || m.via_bot ||
      m.forward_origin || m.forward_date || m.is_automatic_forward ||
      (!m.document && typeof m.text !== 'string')) return;

  // No user database: suppress repeated deliveries and bursts for one minute.
  if (await cache.incr(`rate:${id}`, 1, { ttl: 60 }) > 15) return;
  if (!await cache.add(`seen:${id}:${m.message_id}`, 1, { ttl: 60 })) return;

  const command = m.document ? 'file' : m.text.trim().split(/\s+/, 1)[0].toLowerCase()
    .replace(/@signerkitbot$/, '');
  let text, buttons = [[signing], [checking]];
  switch (command) {
    case '/start': case '/sign':
      text = 'SignerKit · Sign your own iOS app\n\nOpen the Mini App and choose your IPA, P12 and Apple provisioning profile on your device. Save the result to Files.\n\nNever send files or passwords in chat. /help · /privacy';
      break;
    case '/check':
      text = 'Check whether your P12 opens locally. This does not check revocation or device eligibility.';
      buttons = [[checking]];
      break;
    case '/help':
      text = '1. Save your own files to Files.\n2. Tap Sign an IPA. Choose your app, identity and matching profile.\n3. Confirm, sign and save the IPA.\n\nSigning does not install an app or register a device. If saving is unavailable, open the Mini App in Safari before choosing files.';
      break;
    case '/privacy':
      text = 'The Mini App works locally. No signing files or passwords go to this bot. The bot uses chat and message IDs for short-lived rate limits and duplicate checks. Telegram handles messages and app hosting. Bot chats are not end-to-end encrypted. Keep the signed IPA private: it can include device IDs.';
      break;
    default:
      text = 'I don’t process chat uploads or personal information. Remove anything sensitive you sent. Use the Mini App instead. /help · /privacy';
  }
  await api.sendMessage({ chat_id: id, text, reply_markup: { inline_keyboard: buttons } });
}
