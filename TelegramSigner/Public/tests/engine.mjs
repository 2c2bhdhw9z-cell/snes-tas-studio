import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const page = readFileSync(new URL('../dist/index.html', import.meta.url),'utf8');
const engine = Buffer.from(page.match(/id="engine">([^<]+)/)[1], 'base64');
const source = page.match(/id="worker">([\s\S]*?)<\/script>/)[1];
const f = JSON.parse(execFileSync('python3', [fileURLToPath(new URL('fixtures.py',import.meta.url))]));
const file = encoded => new Blob([Buffer.from(encoded,'base64')]);
async function check(key, overrides={}) {
  const messages = [];
  const worker = { postMessage: m => messages.push(m), close() {} };
  new Function('self',source)(worker);
  const data = { action:'check', engine, key:file(key), passphrase:f.phrase, ...overrides };
  await worker.onmessage({data});
  assert.equal(data.passphrase.length,0);
  return messages.at(-1);
}

test('custom engine opens modern, legacy and unencrypted RSA pairs even without bundled intermediates', async () => {
  for (const format of ['modern','legacy','marked','unencrypted']) {
    const result = await check(f[format], format === 'unencrypted' ? {passphrase:''} : {});
    assert.equal(result.type,'checked',result.message);
    assert.ok(result.expiry > Date.now());
  }
});
test('distinguishes wrong password, expired identity and unreadable data',async () => {
  assert.match((await check(f.modern,{passphrase:''})).message,/did not unlock/);
  assert.match((await check(f.expired)).message,/expired/);
  assert.match((await check('',{key:new Blob([new Uint8Array(64)])})).message,/could not read/);
});
test('no approval to sign from key match alone and exact 500 MiB worker boundary',async () => {
  const args = { action:'sign',profiles:[file(f.profile)],ipa:{size:500*1024*1024} };
  const response = await check(f.modern,args);
  assert.equal(response.type,'failed');
  assert.match(response.message,/chain/);
  args.ipa.size++;
  assert.match((await check(f.modern,args)).message,/500 MiB/);
});
test('profile count and aggregate byte limit are checked before opening the identity', async () => {
  for (const profiles of [[],Array(17).fill({size:1}),[{size:1},{size:16*1024**2}],[{size:0}]]) {
    const result = await check(f.modern,{action:'sign',ipa:{size:1},profiles});
    assert.equal(result.type,'failed');
    assert.match(result.message,/1–16 provisioning profiles/);
  }
});
test('browser ZIP rebuild preserves compressed and stored data and rejects invalid paths and duplicates',async () => {
  const {directory,collect,stored,repack,crc} = new Function(source.split('self.onmessage =')[0]+';return {directory,collect,stored,repack,crc}')();
  const bytes = new TextEncoder().encode('123456789');
  const deflated = await new Response(new Blob([bytes]).stream().pipeThrough(new CompressionStream('deflate-raw'))).blob();
  const a=stored('Payload/A.app/A',bytes,0o755);
  const b={...stored('Payload/A.app/asset',bytes),method:8,bytes:deflated};
  const items=await directory(repack([a,b]));
  assert.equal(crc(bytes),0xcbf43926);
  for (const e of items) assert.deepEqual(await collect(e,100),bytes);
  await assert.rejects(collect({...items[0],crc:1},100));
  await assert.rejects(directory(repack([a,a])));
  await assert.rejects(directory(repack([{...a,path:'../other'}])));
});
