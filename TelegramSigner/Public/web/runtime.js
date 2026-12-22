'use strict';
const MiB = 1024 ** 2;
const ipaLimit = IPA_LIMIT_MIB;
const text = new TextEncoder();
const decodeText = new TextDecoder('utf-8', {fatal: true});
class UserError extends Error {}
const demand = (condition, reason) => { if (!condition) throw new UserError(reason); };

// SignKit is built as a WASI reactor. The standard library needs a clock and
// randomness; there is deliberately no filesystem, console or network access.
async function loadSignKit(engine) {
  const stream = new Blob([engine]).stream().pipeThrough(new DecompressionStream('gzip'));
  const mod = await WebAssembly.compile(await new Response(stream).arrayBuffer());
  let wasm;
  const memory = () => new DataView(wasm.memory.buffer);
  const empty = (n, bytes) => {
    memory().setUint32(n, 0, true);
    memory().setUint32(bytes, 0, true);
    return 0;
  };
  const wasi = {
    args_sizes_get: empty, environ_sizes_get: empty, args_get: () => 0, environ_get: () => 0,
    clock_res_get(id, ptr) { memory().setBigUint64(ptr, 1000000n, true); return 0; },
    clock_time_get(id, precision, ptr) {
      const ms = id === 0 ? Date.now() : performance.now();
      memory().setBigUint64(ptr, BigInt(Math.trunc(ms * 1000)) * 1000n, true);
      return 0;
    },
    random_get(ptr, length) {
      for (let n = 0; n < length; n += 65536) {
        crypto.getRandomValues(new Uint8Array(wasm.memory.buffer, ptr + n, Math.min(length - n, 65536)));
      }
      return 0;
    },
    proc_exit() { throw new Error('SignKit stopped'); }
  };
  for (const {module, name} of WebAssembly.Module.imports(mod)) {
    if (module !== 'wasi_snapshot_preview1') throw new Error('Unexpected import');
    if (!(name in wasi)) wasi[name] = () => 8; // WASI EBADF: no descriptors are open.
  }
  wasm = (await WebAssembly.instantiate(mod, {wasi_snapshot_preview1: wasi})).exports;
  wasm._initialize();
  const call = (op, data = new Uint8Array(), number = 0) => {
    const ptr = wasm.sk_buffer(data.length);
    new Uint8Array(wasm.memory.buffer, ptr, data.length).set(data);
    const size = wasm.sk_call(op, data.length, number);
    if (!size) return;
    const start = wasm.sk_result();
    const result = new Uint8Array(wasm.memory.buffer, start, Math.abs(size)).slice();
    if (size < 0) throw new UserError(decodeText.decode(result));
    return result;
  };
  return {
    open(bytes, phrase) {
      const pass = text.encode(phrase);
      const input = new Uint8Array(pass.length + bytes.length);
      try {
        input.set(pass); input.set(bytes, pass.length);
        return Number(decodeText.decode(call(1, input, pass.length))) * 1000;
      } finally { input.fill(0); pass.fill(0); bytes.fill(0); }
    },
    authorize: (profile, index = 0) => decodeText.decode(call(2, profile, index)),
    info: data => JSON.parse(decodeText.decode(call(3, data))),
    useProfileID: data => call(10, data),
    hash: chunk => call(4, chunk),
    endFile: path => call(5, text.encode(path)),
    resources: (path, name, id) => call(6, text.encode(JSON.stringify([path, name, id]))),
    header: (data, size) => call(7, data, size),
    pages: data => call(8, data),
    seal: () => call(9),
  };
}
