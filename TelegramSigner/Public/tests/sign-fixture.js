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
const {directory,repack} = new Function(src.split('self.onmessage =')[0]+
  ';return {directory,repack}')();
const engine = gzipSync(readFileSync(dir+'/SignKit.wasm'),{level:1});
const get = name=>new Uint8Array(Buffer.from(f[name],'base64'));
const tampered = get('profile'); tampered[tampered.length-15] ^= 1;
const widget = await openAsBlob(dir+'/widget.ipa');
const entries = await directory(widget);
const watch = repack(entries.map(e => ({...e,path:e.path.replace('PlugIns/Widget.appex/','Watch/Widget.app/')})));

// Exercise the packaged worker protocol with the isolated test engine. Never
// submit an approval unless the worker asked for the expected, explicit changes.
async function sign(ipa, names, {review, decline, failure, output}={}) {
  const profiles = names.map(n => new Blob([n==='tampered' ? tampered : get(n)]));
  const data = {action:'sign',engine,ipa,profiles,key:new Blob([get('modern')]),passphrase:f.phrase};
  let result, changes;
  const worker = {close(){}, postMessage(m) {
    if (m.type==='review') {
      changes=m.changes.join(' ');
      worker.onmessage({data:{action:review && !decline ? 'approve' : 'decline'}});
    } else if (m.type!=='working') result=m;
  }};
  new Function('self',src)(worker);
  await worker.onmessage({data});
  assert.equal(data.passphrase,'');
  if (review) assert.match(changes,review);
  else assert.equal(changes,undefined);
  if (failure) {
    assert.equal(result.type,'failed');
    assert.match(result.message,failure);
    assert.equal(result.output,undefined);
    return;
  }
  assert.equal(result.type,'signed',result.message);
  await pipeline(result.output.stream(),createWriteStream(dir+'/'+output+'.ipa'));
  console.log(output,'signed bytes:',result.output.size);
}

await sign(widget,['app','tampered'],{failure:/authenticate/});
await sign(widget,['unrelated'],{failure:/app “org.test.Test”.*extension “org.test.Test.Widget”.*org.example.\*/});
await sign(watch,['app'],{failure:/nested app or service “org.test.Test.Widget”/});
await sign(widget,['app'],{review:/Leave out.*org.test.Test.Widget/,decline:true,failure:/extension “org.test.Test.Widget”/});
await sign(widget,['profile','widget','app'],{output:'exact'});
await sign(widget,['profile','scoped'],{output:'wildcard'});
await sign(widget,['app'],{review:/Leave out.*org.test.Test.Widget/,output:'omit'});
await sign(widget,['other'],{review:/org.test.Test to org.example.not-this-app.*Leave out.*org.test.Test.Widget/,output:'rename'});
await sign(await openAsBlob(dir+'/small.ipa'),['other'],{review:/Change the app ID/,output:'binary'});
await sign(await openAsBlob(dir+'/fixture.ipa'),['profile'],{output:'output'});
console.log('Peak Node RSS (MiB):',Math.ceil(process.resourceUsage().maxRSS/1024));
