import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
import { randomUUID, createHash } from 'node:crypto';
import pages from '../pages/_worker.js';

const origin = 'https://example.pages.dev';
const contentType = 'application/x-www-form-urlencoded';
const config = { PUBLIC_HOST: new URL(origin).hostname, BOT_TOKEN: randomUUID(), SETUP_CODE: randomUUID() };
const req = (path, body, headers = {}) => new Request(origin + path, { method: 'POST', body, headers });
const msg = id => ({ chat: { type: 'private', id }, from: { id, is_bot: false }, message_id: 4, text: '/start' });

test('only the configured host and operator can set up; only Telegram can request replies', async t => {
  let hook;
  const calls = [];
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    const method = url.split('/').pop();
    calls.push(method);
    if (method === 'setWebhook') hook = JSON.parse(options.body);
    return Response.json({ ok: true, result: method === 'getMe' ? { username: 'SignerKitbot' } : {} });
  });
  const setup = code => req('/connect', new URLSearchParams({ code }), { Origin: origin, 'Content-Type': contentType });
  assert.equal((await pages.fetch(setup(''), {})).status, 404);
  assert.equal((await pages.fetch(setup(''), config)).status, 403);
  assert.equal((await pages.fetch(req('/telegram', '{}'), config)).status, 403);
  assert.equal((await pages.fetch(setup(config.SETUP_CODE), { ...config, PUBLIC_HOST: 'example.org' })).status, 404);
  assert.equal(calls.length, 0);
  assert.equal((await pages.fetch(setup(config.SETUP_CODE), config)).status, 200);
  assert.deepEqual(calls, ['getMe', 'getWebhookInfo', 'setWebhook']);
  assert.equal(hook.url, origin + '/telegram');
  assert.match(hook.secret_token, /^[a-f0-9]{64}$/);
  const send = message => pages.fetch(req('/telegram', JSON.stringify({ message }), {
    'X-Telegram-Bot-Api-Secret-Token': hook.secret_token
  }), { ...config, SETUP_CODE: undefined });
  for (const id of [22, 33]) {
    const reply = await (await send(msg(id))).json();
    assert.equal(reply.method, 'sendMessage');
    assert.equal(reply.chat_id, id);
    assert.equal(reply.reply_markup.inline_keyboard[0][0].web_app.url, origin + '/');
    const check = await (await send({ ...msg(id), text: '/check' })).json();
    assert.ok(check.reply_markup.inline_keyboard[0][0].web_app.url.endsWith('=check'));
  }
  for (const item of [{ chat:{ id:22, type:'group' } }, { from:{id:33,is_bot:false} },
    { from:{id:22,is_bot:true} }, { forward_origin:{} }, { via_bot:{} }]) {
    assert.equal((await send({ ...msg(22), ...item })).status, 204);
  }
  const doc = await (await send({ ...msg(22), document: { file_id: 'unread' } })).json();
  assert.doesNotMatch(JSON.stringify(doc), /unread/);
  assert.equal(calls.length, 3);
});

test('existing webhook is not replaced', async t => {
  t.mock.method(globalThis, 'fetch', async url => {
    if (url.endsWith('getMe')) return Response.json({ ok:true, result:{ username:'SignerKitbot' } });
    assert.ok(url.endsWith('getWebhookInfo'));
    return Response.json({ ok:true, result:{ url:'https://example.org/elsewhere' } });
  });
  const setup = req('/connect', new URLSearchParams({ code:config.SETUP_CODE }), { Origin:origin, 'Content-Type':contentType });
  assert.equal((await pages.fetch(setup, config)).status, 409);
});

test('pages worker has no signing credentials and packaged page does not need network', async () => {
  const page = readFileSync(new URL('../dist/index.html', import.meta.url),'utf8');
  assert.match(page, /connect-src 'none'/);
  assert.doesNotMatch(page, /<script[^>]+src=|BOT_TOKEN|SETUP_CODE|api\.telegram\.org/);
  const client = page.match(/<script>([\s\S]*?)<\/script>/)[1];
  assert.ok(page.includes('sha256-' + createHash('sha256').update(client).digest('base64')));
  const bytes = Buffer.from(page.match(/id="engine">([^<]+)/)[1],'base64');
  const wasm = await WebAssembly.compile(bytes);
  assert.ok(WebAssembly.Module.exports(wasm).some(x => x.name === 'wasmsigner_sign_ipa'));
  const source = page.match(/id="worker">([\s\S]*?)<\/script>/)[1];
  const messages=[];
  const self={ postMessage: event=>messages.push(event), close() {} };
  const context={ self, TextDecoder, TextEncoder, WebAssembly, Uint8Array };
  vm.runInNewContext(source, context);
  const data={ engine:bytes, key:new Blob(['Not a P12']), action:'check', passphrase:'' };
  await self.onmessage({data});
  assert.equal(messages.length,1);
  assert.equal(messages[0].type,'failed');
  assert.match(messages[0].message,/Apple signing identity/);
});
