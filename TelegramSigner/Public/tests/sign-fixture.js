// Test-only WASM, built under a disposable test root, never the production package.
import {readFileSync, openAsBlob, createWriteStream} from 'node:fs';
import {gzipSync} from 'node:zlib';
import {pipeline} from 'node:stream/promises';
import assert from 'node:assert/strict';
if (!process.argv[2]) {
  throw new Error('This driver is invoked by integration.py, not a standalone test.');
}
const dir = process.argv[2];
const f = JSON.parse(readFileSync(0,'utf8'));
const page=readFileSync(new URL('../dist/index.html',import.meta.url),'utf8');
const src=page.match(/id="worker">([\s\S]*?)<\/script>/)[1];
const {loadSignKit,signArchive}=new Function(src.split('self.onmessage =')[0]+';return {loadSignKit,signArchive}')();
const kit = await loadSignKit(gzipSync(readFileSync(dir+'/SignKit.wasm'),{level:1}));
const get = name=>new Uint8Array(Buffer.from(f[name],'base64'));
kit.open(get('modern'),f.phrase);
const profile = get('profile');
const tampered = profile.slice(); tampered[tampered.length-15] ^= 1;
assert.throws(()=>kit.authorize(tampered),/authenticate/);
kit.authorize(get('other'));
const ipa=await openAsBlob(dir+'/fixture.ipa');
await assert.rejects(signArchive(kit,ipa,get('other'),()=>{}),/doesn’t cover/);
kit.authorize(profile);
const out=await signArchive(kit,ipa,profile,msg=>{ if(!msg.includes('%') || msg.endsWith('0%')) console.log(msg); });
await pipeline(out.stream(),createWriteStream(dir+'/output.ipa'));
console.log('Result bytes:',out.size,'Peak Node RSS (MiB):',Math.ceil(process.resourceUsage().maxRSS/1024));
