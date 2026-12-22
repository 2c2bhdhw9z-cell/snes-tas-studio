'use strict';
const el = id => document.getElementById(id);
const fields = [
  { id: 'ipa', suffix: /\.ipa$/i, max: IPA_LIMIT_MIB },
  { id: 'keyFile', suffix: /\.(p12|pfx)$/i, max: 4 },
  { id: 'profile', suffix: /\.mobileprovision$/i, max: 16 },
];
const hints = new Map(fields.map(({ id }) => [id, el(id).parentElement.querySelector('.sub').textContent]));
let mode, active, timer, resultFile, resultURL;

function notify(message = '', error = false) {
  el('status').classList.toggle('error', error);
  el('status').textContent = message;
}

function updateFiles() {
  let ready = el('agree').checked;
  for (const { id, suffix, max } of fields) {
    const field = el(id);
    const files = Array.from(field.files);
    const row = field.parentElement;
    if (files.length > (id === 'profile' ? 16 : 1) || files.some(f => !suffix.test(f.name) || !f.size) ||
        files.reduce((sum,f) => sum+f.size,0) > max * 1024 ** 2) {
      field.value = '';
      notify(id === 'profile' ? 'Choose 1–16 nonempty .mobileprovision files, up to 16 MiB total.'
        : `Choose a nonempty ${hints.get(id).split(' ·')[0]} file up to ${max} MiB.`, true);
    }
    const picked = field.files[0];
    if (field.required && !picked) ready = false;
    row.classList.toggle('ready', !!picked);
    row.querySelector('.sub').textContent = field.files.length > 1 ? `${files.length} profiles selected`
      : picked ? picked.name : hints.get(id);
    row.querySelector('.state use').setAttribute('href', picked ? '#tick' : '#plus');
  }
  el('runJob').disabled = !!active || !ready;
}

function conceal() {
  el('passphrase').value = '';
  el('passphrase').type = 'password';
  el('reveal').textContent = 'Show';
}

function dismissReview() {
  el('review').hidden = true;
  el('changes').replaceChildren();
  el('editor').hidden = false;
}

function reviewChanges(changes) {
  notify();
  el('editor').hidden = true;
  el('changes').replaceChildren(...changes.map(message => {
    const p = document.createElement('p');
    p.textContent = message;
    return p;
  }));
  el('review').hidden = false;
  el('reviewTitle').focus();
}

function stopJob() {
  dismissReview();
  clearTimeout(timer);
  active?.terminate();
  active = null;
  el('inputs').disabled = false;
  el('cancel').hidden = true;
  el('runJob').hidden = false;
  conceal();
}

function clearJob() {
  stopJob();
  el('job').reset();
  if (resultURL) URL.revokeObjectURL(resultURL);
  resultURL = resultFile = null;
  el('save').removeAttribute('href');
  el('result').hidden = true;
  notify();
  updateFiles();
}

function choose(next) {
  if (mode === next) return;
  mode = next;
  const sign = next === 'sign';
  el('sign').setAttribute('aria-pressed', String(sign));
  el('check').setAttribute('aria-pressed', String(!sign));
  el('heading').textContent = sign ? 'Sign an app' : 'Check a P12';
  el('intro').textContent = sign ? 'Choose your developer build and signing files. Nothing is uploaded.'
    : 'Test your password and verify that your certificate matches its private key. Nothing is uploaded.';
  el('filesHeading').textContent = sign ? 'Signing files' : 'Certificate file';
  el('ipaRow').hidden = el('profileRow').hidden = !sign;
  el('ipa').required = el('profile').required = sign;
  el('confirmation').textContent = sign ? 'I’m authorized to sign this app with this identity.'
    : 'I’m authorized to check this identity.';
  el('verb').textContent = sign ? 'Sign IPA' : 'Check P12';
  clearJob();
}

function fail(message) {
  stopJob();
  el('agree').checked = false;
  updateFiles();
  notify(message, true);
  el('status').focus();
}

function complete(output, expiry) {
  clearJob();
  el('editor').hidden = true;
  el('result').hidden = false;
  window.scrollTo(0, 0);
  el('share').hidden = el('save').hidden = true;
  if (output) {
    resultFile = new File([output], 'Signed.ipa', { type: 'application/octet-stream' });
    resultURL = URL.createObjectURL(resultFile);
    el('save').href = resultURL;
    el('save').hidden = false;
    el('share').hidden = !navigator.canShare?.({ files: [resultFile] });
    el('resultTitle').textContent = 'Your signed IPA is ready';
    el('detail').textContent = 'Save before closing. Keep this file private: the embedded profile may include device IDs. Installation is separate.';
  } else {
    el('resultTitle').textContent = 'Certificate and key match';
    const until = new Date(expiry).toLocaleDateString();
    el('detail').textContent = `SignKit unlocked the P12 and verified a test signature. Expires ${until}. This is not an Apple trust, device or revocation check.`;
  }
}

function decode(id) {
  const raw = atob(el(id).textContent);
  const bytes = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; ++i) bytes[i] = raw.charCodeAt(i);
  return bytes;
}

function run(event) {
  event.preventDefault();
  if (active || el('editor').hidden || el('runJob').disabled || !el('job').checkValidity()) return;
  let workerURL;
  try {
    const source = new Blob([el('worker').textContent], { type: 'text/javascript' });
    workerURL = URL.createObjectURL(source);
    const worker = new Worker(workerURL);
    active = worker;
    el('inputs').disabled = true;
    el('runJob').hidden = true;
    el('cancel').hidden = false;
    notify('Opening your signing identity…');
    timer = setTimeout(() => fail('SignKit timed out. Keep this page open and try again.'), mode === 'sign' ? 600000 : 90000);
    worker.onerror = event => {
      event.preventDefault();
      if (worker === active) fail('Signing stopped. Try opening this page in Safari.');
    };
    worker.onmessage = ({ data }) => {
      if (active !== worker) return;
      if (data.type === 'working') notify(data.message);
      else if (data.type === 'review' && mode === 'sign') reviewChanges(data.changes);
      else if (data.type === 'failed') fail(data.message);
      else if (data.type === 'checked' && mode === 'check') complete(null, data.expiry);
      else if (data.type === 'signed' && mode === 'sign' && data.output instanceof Blob && data.output.size) complete(data.output);
      else fail('No result. Check your files and try again.');
    };
    const engine = decode('engine');
    worker.postMessage({ engine, action: mode, key: el('keyFile').files[0],
      profiles: Array.from(el('profile').files), ipa: el('ipa').files[0], passphrase: el('passphrase').value },
      [engine.buffer]);
    conceal();
  } catch {
    fail('Local signing is unavailable. Open this page in a current browser.');
  } finally {
    if (workerURL) URL.revokeObjectURL(workerURL);
  }
}

el('job').addEventListener('submit', run);
el('inputs').addEventListener('change', event => {
  if (event.target.type === 'file') el('agree').checked = false;
  notify();
  updateFiles();
});
el('approve').onclick = () => {
  if (!active || el('review').hidden) return;
  dismissReview();
  notify('Preparing your signed copy…');
  active.postMessage({action:'approve'});
};
el('back').onclick = () => {
  stopJob();
  el('agree').checked = false;
  updateFiles();
  notify('Signing stopped. Select the app and extension profiles together, or choose a matching wildcard profile.');
  el('profile').focus();
};
el('cancel').onclick = el('clearFiles').onclick = el('again').onclick = clearJob;
el('reveal').onclick = () => {
  const hidden = el('passphrase').type === 'password';
  el('passphrase').type = hidden ? 'text' : 'password';
  el('reveal').textContent = hidden ? 'Hide' : 'Show';
};
el('share').onclick = async () => {
  try { await navigator.share({ files: [resultFile] }); }
  catch (e) { if (e.name !== 'AbortError') notify('Use Download signed IPA instead.', true); }
};
el('licenses').onclick = () => {
  const notices = el('notices');
  if (!notices.textContent) notices.textContent = new TextDecoder().decode(decode('credits'));
  notices.hidden = !notices.hidden;
};
el('sign').onclick = () => choose('sign');
el('check').onclick = () => choose('check');
window.addEventListener('pagehide', clearJob);
choose(new URLSearchParams(window.location.search).get('tgWebAppStartParam') === 'check' ? 'check' : 'sign');
