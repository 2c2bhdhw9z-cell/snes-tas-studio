"""Build one self-contained desktop/iPhone page and a Pages Direct Upload archive."""
import base64
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parent
REV = 'ecf3c3595832351217ebf85464bd89bd7da27b5f'
SHA = '2118eafb05f5a9b1ef048260549160fb04b7c3ac3792a5873c6d7d74a908845d'
TARGET = 'wasm32-unknown-unknown'
BINDGEN = '0.2.128'


def fetch(url, digest):
    with urllib.request.urlopen(url, timeout=60) as response:
        data = response.read()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(f'Unexpected dependency content: {url}')
    return data


def use_browser_clock(rust):
    # This revision's two legacy WASM validity checks use a constant date.
    # Use the same real verification time as its profile validator instead.
    core = rust / 'crates/zsign-core'
    manifest = core / 'Cargo.toml'
    target = "[target.'cfg(target_arch = \"wasm32\")'.dependencies]"
    cargo = manifest.read_text()
    if cargo.count(target) != 1:
        raise ValueError('Unexpected WASM dependencies')
    manifest.write_text(cargo.replace(target, target + '\njs-sys = "0.3"'))
    # js-sys already ships in this workspace. Do not resolve new versions.
    lock = rust / 'Cargo.lock'
    content = lock.read_text()
    index = content.index('dependencies = [\n', content.index('name = "zsign-core"'))
    index = content.index('\n', index)
    lock.write_text(content[:index] + '\n "js-sys",' + content[index:])
    for filename in ('cert.rs', 'cms_verify.rs'):
        source = core / 'src/crypto' / filename
        old = 'time::OffsetDateTime::from_unix_timestamp(1_800_000_000).unwrap()'
        actual = ('time::OffsetDateTime::from_unix_timestamp_nanos('
                  '(js_sys::Date::now() as i128) * 1_000_000).expect("invalid browser time")')
        code = source.read_text()
        if code.count(old) != 1:
            raise ValueError(f'Unexpected clock in {filename}')
        source.write_text(code.replace(old, actual))


def build_engine(work):
    source = work / 'source.tar.gz'
    source.write_bytes(fetch(f'https://codeload.github.com/jveko/zsign-rs/tar.gz/{REV}', SHA))
    with tarfile.open(source) as archive:
        archive.extractall(work, filter='data')
    rust = work / f'zsign-rs-{REV}'
    use_browser_clock(rust)
    if subprocess.check_output(['wasm-bindgen', '--version'], text=True).strip() != f'wasm-bindgen {BINDGEN}':
        sys.exit(f'Expected wasm-bindgen {BINDGEN}')
    subprocess.run(['cargo', 'build', '--locked', '--release', '-p', 'zsign-wasm', '--target', TARGET],
                   cwd=rust, check=True, env=dict(os.environ, CARGO_TARGET_DIR=str(rust / 'target')))
    pkg = work / 'pkg'
    subprocess.run(['wasm-bindgen', '--target', 'no-modules', '--no-typescript', '--out-dir', pkg,
                    rust / 'target' / TARGET / 'release/zsign_wasm.wasm'], check=True)
    return rust, pkg


def licenses(rust):
    # Include the upstream notices in the downloadable page, not just this repository.
    tree = subprocess.check_output(['cargo', 'tree', '--locked', '--offline', '-p', 'zsign-wasm',
                                    '--target', TARGET, '--prefix', 'none', '--edges',
                                    'normal,no-proc-macro', '--format', '{p} {l}'], cwd=rust, text=True)
    registry = Path(os.environ.get('CARGO_HOME', Path.home() / '.cargo')) / 'registry/src'
    notices = {}
    for item in sorted(set(tree.replace(' (*)', '').splitlines())):
        name, version, *_ = item.split()
        paths = [root / f'{name}-{version[1:]}' for root in registry.glob('*')]
        folder = rust if name.startswith('zsign-') else next(p for p in paths if p.is_dir())
        texts = [p.read_text(errors='replace') for p in sorted(folder.iterdir()) if p.is_file()
                 and re.match('licen[cs]e|copying|notice', p.name, re.I)]
        if name == 'cms' and not texts:
            texts = [fetch('https://raw.githubusercontent.com/RustCrypto/formats/master/cms/LICENSE-MIT',
                           'ae9baa7beea910273c2f384c2a6b721fb7bd02bda3436074a1072e4ee689f985').decode()]
        if not texts:
            sys.exit(f'Missing notices: {name}')
        for text in texts:
            notices.setdefault(text, []).append(f'{name} {version}')
    original = fetch('https://raw.githubusercontent.com/zhlynn/zsign/master/LICENSE',
                     '57a50ade7eafe84091e7f97169e2c555980513e5d425ba8b21c76ce7458f602c').decode()
    notices[original] = ['zhlynn/zsign']
    return f'zsign-rs {REV} · WASM certificate validity checks use the browser clock.\n' + '\n\n'.join(', '.join(names) + '\n' + text for text, names in notices.items())


def encoded(data):
    return base64.b64encode(data).decode('ascii')


def package(rust, pkg):
    web = ROOT / 'web'
    app = (web / 'app.js').read_text()
    worker = (pkg / 'zsign_wasm.js').read_text() + '\n' + (web / 'worker.js').read_text()
    if '</script' in (worker + app).lower():
        raise ValueError('Unexpected script closing tag')
    page = (web / 'index.html').read_text()
    for label, value in {
        'APP_DIGEST': encoded(hashlib.sha256(app.encode()).digest()),
        '/* STYLE */': (web / 'style.css').read_text(),
        'WORKER_SOURCE': worker,
        'APP_SOURCE': app,
        'ENGINE_BYTES': encoded((pkg / 'zsign_wasm_bg.wasm').read_bytes()),
        'LICENSE_BYTES': encoded(licenses(rust).encode()),
    }.items():
        if page.count(label) != 1:
            raise ValueError(label)
        page = page.replace(label, value)
    site = ROOT / 'dist'
    site.mkdir(exist_ok=True)
    (site / 'index.html').write_bytes(page.encode())
    files = {'index.html': page, '_headers': (ROOT / 'pages/_headers').read_text()}
    for filename in ('_worker.js', '_routes.json'):
        files[filename] = (ROOT / 'pages' / filename).read_text()
    dest = ROOT / 'SignerKit-Pages.zip'
    with zipfile.ZipFile(dest, 'w') as z:
        for name, data in files.items():
            z.writestr(zipfile.ZipInfo(name), data.encode(), compress_type=zipfile.ZIP_DEFLATED)
    print(f'{dest.name}: {dest.stat().st_size:,} bytes; index.html: {len(page.encode()):,} bytes')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as directory:
        package(*build_engine(Path(directory)))
