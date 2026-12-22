import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import worker from '../chat.mjs';

const env = { BOT_TOKEN: randomUUID(), SETUP_UNTIL: String(Date.now() + 3600000) };
const app = 'https://signerkit.2c2bhdhw9z.workers.dev/';
const hook = 'https://signerkit-chat.2c2bhdhw9z.workers.dev/telegram';
const header = 'X-Telegram-Bot-Api-Secret-Token';
const message = (id, text) => ({ from: { id, is_bot: false }, chat: { id, type: 'private' }, text });
function mock(t, name = 'SignerKitbot', url = '') {
  const calls = [];
  t.mock.method(globalThis, 'fetch', async (input, options) => {
    assert.equal(new URL(input).origin, 'https://api.telegram.org');
    assert.equal(options.redirect, 'manual');
    const method = input.split('/').pop();
    calls.push({ method, body: JSON.parse(options.body) });
    const result = { getMe: { is_bot: true, username: name }, getWebhookInfo: { url }, setWebhook: true }[method];
    return Response.json({ ok: Boolean(result), result });
  });
  return calls;
}

test('only scheduled setup within the activation window can connect', async t => {
  const calls = mock(t);
  for (const config of [{}, { ...env, SETUP_UNTIL: '0' }, { ...env, SETUP_UNTIL: undefined }]) {
    await worker.scheduled({}, config);
  }
  for (const endpoint of [hook, app, hook.replace('telegram', 'connect')]) {
    assert.equal((await worker.fetch(new Request(endpoint), env)).status, 404);
  }
  assert.equal(calls.length, 0);
});

test('another bot is left alone', async t => {
  const calls = mock(t, 'OtherBot');
  await worker.scheduled({}, env);
  assert.deepEqual(calls.map(c => c.method), ['getMe']);
});

for (const url of [hook, 'https://other.example/']) {
  test('never replaces webhook at ' + url, async t => {
    const calls = mock(t, 'SignerKitbot', url);
    await worker.scheduled({}, env);
    assert.deepEqual(calls.map(c => c.method), ['getMe', 'getWebhookInfo']);
  });
}

test('Telegram-only private replies open the deployed Mini App on the selected tab', async t => {
  const calls = mock(t);
  await worker.scheduled({}, env);
  assert.deepEqual(calls.map(c => c.method), ['getMe', 'getWebhookInfo', 'setWebhook']);
  const registration = calls[2].body;
  assert.equal(registration.url, hook);
  assert.deepEqual(registration.allowed_updates, ['message']);
  const send = (m, tag = registration.secret_token, address = hook, extra = {}) => worker.fetch(
    new Request(address, { method:'POST', headers:{[header]: tag}, body:JSON.stringify({message:m}) }),
    { BOT_TOKEN:env.BOT_TOKEN, ...extra });
  const dm = message(25, '/start');
  assert.equal((await send(dm, '')).status, 403);
  assert.equal((await send(dm, 'a'.repeat(64))).status, 403);
  assert.equal((await send(dm, undefined, hook, { BOT_TOKEN: undefined })).status, 403);
  assert.equal((await send(dm, undefined, hook + '?preview')).status, 404);
  for (const changes of [{chat:{id:25,type:'group'}}, {from:{id:26,is_bot:false}}, {from:{id:25,is_bot:true}},
    {forward_origin:{}}, {business_connection_id:'external'}, {via_bot:{}}, {sender_chat:{}}]) {
    assert.equal((await send({...dm,...changes})).status, 204);
  }
  for (const m of [dm, message(26,'/start@SignerKitbot onboarding')]) {
    const body = await (await send(m)).json();
    assert.equal(body.method, 'sendMessage');
    assert.equal(body.chat_id, m.from.id);
    assert.deepEqual(body.reply_markup.inline_keyboard.flat(), [
      {text:'Sign IPA', web_app:{url:app}}, {text:'Check P12', web_app:{url:app+'?tgWebAppStartParam=check'}}
    ]);
  }
  const check = await (await send(message(25, '/check'))).json();
  assert.deepEqual(check.reply_markup.inline_keyboard.flat().map(b=>b.text), ['Check P12']);
  const doc = await (await send({...dm,document:{file_id:'never-read'}})).text();
  assert.doesNotMatch(doc,/never-read/);
  assert.match(doc,/Do not send/);
  assert.equal(calls.length, 3);
});
