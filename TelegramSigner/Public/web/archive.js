// The browser provides streaming raw deflate. SignKit sees uncompressed chunks,
// not an in-memory file tree. Unmodified ZIP members remain slices of the input.
const damaged = 'This IPA is damaged or uses an unsupported ZIP layout.';
const view = a => new DataView(a.buffer, a.byteOffset, a.length);
const u16 = (a, p) => view(a).getUint16(p, true);
const u32 = (a, p) => view(a).getUint32(p, true);
const put16 = (a, p, n) => view(a).setUint16(p, n, true);
const put32 = (a, p, n) => view(a).setUint32(p, n, true);
const read = async blob => new Uint8Array(await blob.arrayBuffer());
const crcTable = Uint32Array.from({length:256}, (_, n) => {
  for (let j = 0; j < 8; j++) n = (n >>> 1) ^ ((n & 1) ? 0xedb88320 : 0);
  return n;
});
function crc(bytes, previous = 0) {
  let n = ~previous;
  for (const byte of bytes) n = (n >>> 8) ^ crcTable[(n ^ byte) & 255];
  return ~n >>> 0;
}

async function directory(file) {
  demand(file.size >= 22 && file.size <= ipaLimit * MiB, damaged);
  const tail = await read(file.slice(-65557));
  let end = tail.length - 22;
  while (end >= 0 && (u32(tail, end) !== 0x06054b50 || end + 22 + u16(tail, end + 20) !== tail.length)) end--;
  demand(end >= 0 && u32(tail, end + 4) === 0, damaged);
  const count = u16(tail, end + 10), start = u32(tail, end + 16), length = u32(tail, end + 12);
  demand(count && count < 65535 && count === u16(tail, end + 8) && length <= 24 * MiB &&
    start + length === file.size - tail.length + end, damaged);
  const table = await read(file.slice(start, start + length));
  const entries = [], paths = new Set(), dirs = new Set(), files = new Set();
  let pos = 0, expanded = 0;
  for (let i = 0; i < count; ++i) {
    demand(pos + 46 <= length && u32(table, pos) === 0x02014b50, damaged);
    const nameLen = u16(table,pos+28), flags = u16(table,pos+8), method = u16(table,pos+10);
    const compressed = u32(table,pos+20), size = u32(table,pos+24), offset = u32(table,pos+42);
    const mode = u32(table,pos+38) >>> 16;
    const next = pos + 46 + nameLen + u16(table,pos+30) + u16(table,pos+32);
    demand(nameLen && nameLen <= 1024 && next <= length && offset + 30 + nameLen + compressed <= start &&
      !(flags & ~0x080e) && (method === 8 || (method === 0 && compressed === size)) &&
      u16(table,pos+34) === 0, damaged);
    const path = decodeText.decode(table.subarray(pos+46, pos+46+nameLen));
    const isDir = path.endsWith('/');
    const normalized = (isDir ? path.slice(0,-1) : path).normalize('NFC').toLowerCase();
    const parts = normalized.split('/');
    demand(!paths.has(normalized) && !/[\\:\x00-\x1f\x7f]/.test(path) && parts.length <= 64 &&
      parts.every(p => p && p !== '.' && p !== '..') && (!isDir || size === 0), damaged);
    paths.add(normalized);
    let parent = '';
    for (const part of parts.slice(0,-1)) {
      parent = parent ? parent+'/'+part : part;
      demand(!files.has(parent), damaged);
      dirs.add(parent);
    }
    if (!isDir) {
      demand(!dirs.has(normalized), damaged); files.add(normalized);
    }
    demand([0,0x4000,0x8000].includes(mode & 0xf000), 'Links and special files aren’t supported in the Mini App.');
    expanded += size;
    demand(size <= 512 * MiB && expanded <= 2048 * MiB, 'Limit: 512 MiB per expanded file and 2 GiB total.');
    entries.push({path, flags, nameLen, method, size, compressed, offset, mode, crc:u32(table,pos+16)});
    pos = next;
  }
  demand(pos === table.length, damaged);
  entries.sort((a,b) => a.offset - b.offset);
  // Cache nearby local headers together to avoid a separate filesystem round trip for every small file.
  let base = -1, window;
  for (let i=0; i<entries.length; ++i) {
    const e = entries[i];
    if (!window || base + window.length < e.offset + 30 + e.nameLen) {
      base = e.offset;
      window = await read(file.slice(base, Math.min(start, base + MiB)));
    }
    const p = e.offset-base;
    demand(u32(window,p) === 0x04034b50 && u16(window,p+6) === e.flags && u16(window,p+8) === e.method &&
      u16(window,p+26) === e.nameLen && decodeText.decode(window.subarray(p+30,p+30+e.nameLen)) === e.path, damaged);
    const data = e.offset + 30 + e.nameLen + u16(window,p+28);
    demand(data + e.compressed <= (entries[i+1]?.offset ?? start), damaged);
    e.bytes = file.slice(data, data + e.compressed);
  }
  return entries;
}

// Always validate expanded bytes and CRC, even for raw-copied resources.
async function* chunks(e) {
  let stream = e.bytes.stream();
  if (e.method === 8) stream = stream.pipeThrough(new DecompressionStream('deflate-raw'));
  const reader = stream.getReader();
  let count = 0, checksum = 0;
  try {
    for (;;) {
      const {value, done} = await reader.read();
      if (done) break;
      count += value.length;
      demand(count <= e.size, damaged);
      checksum = crc(value, checksum);
      yield value;
    }
    demand(count === e.size && checksum === e.crc, damaged);
  } finally { await reader.cancel().catch(() => {}); }
}

async function collect(e, max) {
  demand(e.size <= max, 'Bundle metadata is too large.');
  const data = new Uint8Array(e.size);
  let n = 0;
  for await (const chunk of chunks(e)) { data.set(chunk,n); n += chunk.length; }
  return data;
}

function stored(path, data, mode = 0o644) {
  return {path, mode, method:0, size:data.length, crc:crc(data), bytes:new Blob([data])};
}

function repack(entries) {
  const output = [], directory = [];
  let offset = 0, length = 0;
  for (const e of entries) {
    const name = text.encode(e.path);
    const local = new Uint8Array(30 + name.length);
    put32(local,0,0x04034b50); put16(local,4,20); put16(local,6,0x800);
    put16(local,8,e.method); put16(local,12,33); put32(local,14,e.crc);
    put32(local,18,e.bytes.size); put32(local,22,e.size); put16(local,26,name.length);
    local.set(name,30);
    const record = new Uint8Array(46 + name.length);
    put32(record,0,0x02014b50); put16(record,4,0x0314);
    record.set(local.subarray(4,30),6);
    const mode = e.path.endsWith('/') ? 0o40755 : 0o100000 | ((e.mode & 0o755) || 0o644);
    put32(record,38,mode << 16); put32(record,42,offset); record.set(name,46);
    output.push(local,e.bytes); directory.push(record);
    offset += local.length + e.bytes.size; length += record.length;
  }
  demand(directory.length < 65535 && offset + length < 0xffffffff, 'The signed result needs ZIP64.');
  const end = new Uint8Array(22);
  put32(end,0,0x06054b50); put16(end,8,directory.length); put16(end,10,directory.length);
  put32(end,12,length); put32(end,16,offset);
  return new Blob(output.concat(directory,end), {type:'application/octet-stream'});
}

// Read enough to identify loose libraries and collect ordinary resource hashes
// in the same pass. Skip a second digest of the main executable.
async function hashEntry(kit, entry, progress) {
  let n = 0;
  const head = new Uint8Array(16);
  for await (const chunk of chunks(entry)) {
    if (n < 16) head.set(chunk.subarray(0, 16 - n), n);
    kit.hash(chunk);
    n += chunk.length;
    progress(chunk.length);
  }
  kit.endFile(entry.path);
  const magic = u32(head, 0);
  if (magic === 0xbebafeca || magic === 0xbfbafeca) {
    demand(new DataView(head.buffer).getUint32(4) > 31, 'Universal binaries aren’t supported yet. Use an arm64 build.');
  }
  return (magic === 0xfeedfacf || magic === 0xfeedface) && [2,6,8].includes(u32(head,12));
}

// Swift returns a replacement header, the old signature boundary, then the new
// seal. Preserve all body bytes. Feed complete 4 KiB pages except the last one.
async function signProgram(kit, entry, progress) {
  const source = chunks(entry);
  const prefix = new Uint8Array(Math.min(128 * 1024, entry.size));
  let n = 0, tail;
  while (n < prefix.length) {
    const part = await source.next();
    demand(!part.done, damaged);
    const used = Math.min(part.value.length, prefix.length - n);
    prefix.set(part.value.subarray(0, used),n);
    n += used;
    tail = part.value.subarray(used);
  }
  const edit = kit.header(prefix, entry.size);
  const stop = u32(edit, 0), header = edit.subarray(4);
  demand(header.length <= stop && stop <= entry.size && header.length <= prefix.length, damaged);
  prefix.set(header);
  let written = 0, checksum = 0;
  const block = new Uint8Array(MiB);
  let filled = 0;
  async function* signedChunks() {
    function* accept(data) {
      const count = Math.min(data.length, stop - written);
      let i = 0;
      while (i < count) {
        const take = Math.min(count - i, block.length - filled);
        block.set(data.subarray(i,i+take),filled);
        filled += take; i += take;
        if (filled === block.length) {
          kit.pages(block);
          yield block.slice();
          filled = 0;
        }
      }
      written += count;
      progress(count);
    }
    yield* accept(prefix);
    if (tail?.length) yield* accept(tail);
    for await (const chunk of source) yield* accept(chunk);
    demand(written === stop, damaged);
    const pad = (16 - stop % 16) % 16;
    if (filled) {
      block.fill(0,filled,filled+pad);
      const last = block.slice(0,filled+pad);
      kit.pages(last);
      yield last;
    }
    yield kit.seal();
  }
  let size = 0;
  const signed = signedChunks();
  const stream = new ReadableStream({
    async pull(controller) {
      const item = await signed.next();
      if (item.done) { controller.close(); return; }
      size += item.value.length;
      checksum = crc(item.value,checksum);
      controller.enqueue(item.value);
    },
    cancel() { return signed.return(); }
  });
  // Keep memory bounded even if a single binary accounts for most of the IPA.
  // The browser handles the output Blob; it never crosses the WASM boundary.
  const bytes = await new Response(stream.pipeThrough(new CompressionStream('deflate-raw'))).blob();
  return {path:entry.path, mode:0o755, method:8, size, crc:checksum, bytes};
}

// Preflight before any hashing. Only show bounded bundle IDs, not arbitrary
// plist text, paths, team IDs, or device lists from the user's files.
const validID = id => /^[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*$/.test(id) && id.length <= 255;
function describeBundle(plan, root) {
  const type = plan.path === root ? 'app' : plan.path.endsWith('.appex/') ? 'extension' : 'nested app or service';
  return `${type} “${plan.id}”`;
}

async function matchProfiles(kit, paths, plans, profiles, review) {
  // Plans are ordered outermost first. Frameworks never require a profile.
  const [app, ...nested] = plans.filter(p => !p.path.endsWith('.framework/'));
  const root = app.path;
  const missing = [app, ...nested].filter(p => p.profileIndex == null);
  if (!missing.length) return plans;

  const ids = missing.slice(0, 5).map(p => describeBundle(p, root)).join(', ');
  const extra = missing.length > 5 ? ` and ${missing.length - 5} more` : '';
  const grants = profiles.map(p => p.pattern).join(', ');
  const reason = `No profile covers: ${ids}${extra}. Selected: ${grants}.`;
  const help = `${reason} Select matching profiles together or use a wildcard that covers every bundle ID.`;

  // Never rename an extension or share the main app's entitlement with it.
  // Only offer to omit uncovered, direct app extensions, not Watch apps,
  // services, or extensions containing other provisioned bundles.
  const omit = missing.filter(p => p !== app);
  const rename = app.profileIndex == null;
  const target = profiles[0].pattern;
  const canRename = profiles.length === 1 && validID(target) && omit.length === nested.length;
  const canOmit = omit.every(p => /^(PlugIns|Plug-ins|Extensions)\/[^/]+\.appex\/$/.test(p.path.slice(root.length)) &&
    !nested.some(child => child !== p && child.path.startsWith(p.path)));
  demand(review && canOmit && (!rename || canRename), help);
  const changes = [];
  if (rename) changes.push(`Change the app ID from ${app.id} to ${target}. Installing it may replace an app with that ID or affect access to its data.`);
  if (omit.length) changes.push(`Leave out ${omit.length === 1 ? 'this extension' : 'these extensions'}: ${omit.map(p => p.id).join(', ')}. Their features will be missing and the app may not work.`);
  demand(await review(changes) === true, help);

  if (rename) {
    const info = paths.get(root+'Info.plist');
    const updated = kit.useProfileID(await collect(info, 4*MiB));
    const checked = kit.info(updated);
    demand(checked.id === target && checked.profileIndex === 0 && checked.name === app.name, help);
    paths.set(info.path, stored(info.path, updated, info.mode));
    Object.assign(app, checked);
  }
  if (!omit.length) return plans;
  const excluded = path => omit.some(p => path.startsWith(p.path));
  for (const path of paths.keys()) if (excluded(path)) paths.delete(path);
  return plans.filter(p => !excluded(p.path));
}

async function signArchive(kit, file, profiles, notify, review) {
  demand(file.size > 0 && file.size <= ipaLimit * MiB, `Select an IPA up to ${ipaLimit} MiB.`);
  const entries = await directory(file);
  const paths = new Map(entries.map(e=>[e.path,e]));
  const roots = new Set(), bundles = new Set();
  for (const e of entries) {
    demand(!/\.(p12|pfx|pem|key)$/i.test(e.path), 'Remove private signing files from the IPA first.');
    const match = e.path.match(/^Payload\/[^/]+\.app\//);
    if (!match) continue;
    roots.add(match[0]);
    for (const part of e.path.matchAll(/[^/]+\.(app|appex|framework|xpc)\//g)) {
      bundles.add(e.path.slice(0,part.index + part[0].length));
    }
  }
  demand(roots.size === 1 && bundles.size <= 256, 'Choose an IPA containing one app in Payload.');
  const [root] = roots;
  const bundlesByDepth = [];
  for (const path of [...bundles].sort((a,b)=>a.length-b.length)) {
    const info = paths.get(path+'Info.plist');
    demand(info, 'Missing Info.plist in an app or framework.');
    const plan = kit.info(await collect(info,4*MiB));
    const {name, id} = plan;
    demand(!name.includes('/') && name !== '..' && paths.has(path+name), 'Missing bundle executable.');
    demand(path.endsWith('.framework/') || validID(id), 'Invalid app or extension bundle ID. Check the developer build.');
    bundlesByDepth.push({path,...plan});
  }
  const plans = await matchProfiles(kit, paths, bundlesByDepth, profiles, review);
  const programs = new Set();
  for (const {path, name, profileIndex} of plans) {
    programs.add(path+name);
    paths.delete(path+'CodeResources');
    paths.delete(path+'_CodeSignature/CodeResources');
    if (!path.endsWith('.framework/')) {
      const key = path+'embedded.mobileprovision';
      demand(profiles[profileIndex], 'Missing matching profile.');
      paths.set(key, {...profiles[profileIndex].entry, path:key});
    }
  }
  const loose = [];
  let done = 0, previous = -1;
  const total = [...paths.values()].reduce((sum,e)=>sum+e.size,0);
  function progress(amount) {
    done += amount;
    const pct = Math.min(99,Math.floor(100 * done/Math.max(total,1)));
    if (pct > previous) { previous = pct; notify(`Processing app · ${pct}%`); }
  }
  for (const e of paths.values()) {
    if (e.path.endsWith('/') || programs.has(e.path)) continue;
    if (!e.path.startsWith(root)) {
      // Preserve ancillary files in the ZIP but don't include them in the app seal.
      for await (const chunk of chunks(e)) progress(chunk.length);
      continue;
    }
    if (await hashEntry(kit, e, progress)) loose.push(e);
  }
  for (const e of loose) {
    kit.resources('','',e.path.split('/').pop().replace(/\.[^.]*$/,''));
    const signed = await signProgram(kit, e, ()=>{});
    paths.set(e.path,signed);
    await hashEntry(kit,signed,()=>{});
  }
  for (const {path,name,id} of plans.reverse()) {
    notify(path === root ? 'Sealing the app…' : 'Signing nested code…');
    const list = stored(path+'_CodeSignature/CodeResources',kit.resources(path,name,id));
    paths.set(list.path,list);
    const binary = await signProgram(kit,paths.get(path+name),progress);
    paths.set(binary.path,binary);
    if (path !== root) {
      await hashEntry(kit,list,()=>{});
      await hashEntry(kit,binary,()=>{});
    }
  }
  notify('Preparing the signed IPA…');
  return repack([...paths.values()]);
}
