"""Compile our Swift SignKit sources into a WASI reactor, then package a single offline page."""
import base64
import gzip
import hashlib
import os
from pathlib import Path
import re
import struct
import subprocess
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parent
KIT = ROOT.parents[1] / 'Packages/SignKit/Sources/SignKit'
TARGET = 'wasm32-unknown-wasip1'


def sdk_path():
    if path := os.environ.get('SIGNKIT_SDK'):
        return Path(path).resolve()
    home = Path.home()
    for root in [home/'.swiftpm/swift-sdks', home/'.local/share/swiftpm/swift-sdks', home/'Library/org.swift.swiftpm/swift-sdks']:
        for path in root.glob(f'swift-6.4.2-RELEASE*/*/{TARGET}'):
            return path
    raise RuntimeError('Set SIGNKIT_SDK to the directory containing the Swift 6.4.2 WASI.sdk.')


def locale_data(resources, work):
    # The SDK links 34 MiB of locale tables by default. Keep normalization,
    # UTC and English/POSIX tables needed by Foundation plist and DER dates.
    obj = subprocess.check_output(['llvm-ar', 'p', resources/'wasi/lib_FoundationICU.a', 'icu_packaged_data.cpp.obj'])
    if hashlib.sha256(obj).hexdigest() != '83deb389d03384aa151765a0e35f6bebccde6c2faee42e99b8e89e54331dda81':
        raise ValueError('Use the pinned Swift 6.4.2 WebAssembly SDK (ICU 76)')
    start = obj.index(b'CmnD') - 12
    base = start + struct.unpack_from('<H', obj, start)[0]
    data = obj[base:obj.index(b'\x07linking', base)-6]
    offsets = []
    for i in range(struct.unpack_from('<I', data)[0]):
        a, pos = struct.unpack_from('<II', data, 4 + i*8)
        offsets.append((data[a:data.index(b'\0', a)], pos))
    parts = []
    for (name, pos), (_, end) in zip(offsets, offsets[1:]+[(b'',len(data))]):
        short = name.decode().split('/', 1)[1]
        if short.split('/')[-1] in ('root.res','pool.res','en.res','en_US.res','en_US_POSIX.res') or short in (
                'zoneinfo64.res','dayPeriods.res','keyTypeData.res','likelySubtags.res','metaZones.res',
                'metadata.res','numberingSystems.res','supplementalData.res','timezoneTypes.res',
                'windowsZones.res','plurals.res','cnvalias.icu') or short.endswith('.nrm'):
            parts.append((name, data[pos:end]))
    out = bytearray(struct.pack('<I', len(parts)) + bytes(len(parts)*8))
    names = []
    for name, _ in parts:
        names.append(len(out))
        out += name + b'\0'
    out += b'\xaa' * (-len(out) % 16)
    for i, (_, body) in enumerate(parts):
        struct.pack_into('<II', out, 4 + i*8, names[i], len(out))
        out += body
    (work/'tables.dat').write_bytes(obj[start:base]+out)
    (work/'tables.c').write_text('const unsigned char icudt76_dat[] __attribute__((aligned(16))) = {\n#embed "tables.dat"\n};\n')
    subprocess.run(['clang', '-target', TARGET, '-std=c23', '-c', 'tables.c', '-o', 'tables.o'], cwd=work, check=True)
    return work/'tables.o'


def build_engine(work):
    sdk = sdk_path()
    resources = sdk/'swift.xctoolchain/usr/lib/swift_static'
    sources = [KIT/'ASN1/DER.swift', KIT/'Util/Bytes.swift', *sorted((KIT/'Crypto').glob('*.swift'))]
    for folder, files in [('Certs', 'AppleCertificates AppleChain PKCS12 Profile X509'),
                          ('MachO', 'MachO MachOEdit'),
                          ('Signing', 'Blobs CMS CodeResources Requirements MachOSigner')]:
        sources += [KIT/folder/(name+'.swift') for name in files.split()]
    sources += sorted((ROOT/'bridge').glob('*.swift'))
    exports = [name for path in sources for name in re.findall(r'@_cdecl\("(sk_\w+)"\)',path.read_text())]
    out = work/'SignKit.wasm'
    subprocess.run(['swiftc', '-swift-version', '5', '-target', TARGET, '-sdk', sdk/'WASI.sdk',
                    '-resource-dir', resources, '-static-stdlib', '-module-name', 'SignKit',
                    '-O', '-whole-module-optimization', '-parse-as-library', '-Xclang-linker',
                    '-mexec-model=reactor', '-Xclang-linker', '-resource-dir='+str(resources/'clang'),
                    '-Xlinker','--strip-all','-Xlinker','-z','-Xlinker','stack-size=2097152',
                    *[item for name in exports for item in ('-Xlinker','--export='+name)],
                    *sources, locale_data(resources, work), '-o', out], check=True)
    return out.read_bytes()


def notices():
    licenses = [
        ('swiftlang/swift/swift-6.4.2-RELEASE/LICENSE.txt','770af8291f708538d8ff885a0bbc4e045cd700531741c4f99528d435c14d7f55'),
        ('swiftlang/swift-corelibs-foundation/swift-6.4.2-RELEASE/LICENSE','0ca84095d1de77cad1a866ebbad28f8db98a0826c6055d92b0608c5baa1643e2'),
        ('unicode-org/icu/release-76-1/LICENSE','01edac20612b1e590c1c1cfb02b7218c6adc7b0a944eda7a1e03aeee10725aed'),
        ('llvm/llvm-project/llvmorg-21.1.8/llvm/LICENSE.TXT','8d85c1057d742e597985c7d4e6320b015a9139385cff4cbae06ffc0ebe89afee'),
        ('WebAssembly/wasi-libc/wasi-sdk-29/LICENSE','2711a8b5a5cdfef0e639f96c1aca12ae23d7d64a02d0507f1bdf14d2b27bbc3a'),
        ('WebAssembly/wasi-libc/wasi-sdk-29/LICENSE-MIT','23f18e03dc49df91622fe2a76176497404e46ced8a715d9d2b67a7446571cca3'),
        ('WebAssembly/wasi-libc/wasi-sdk-29/libc-top-half/musl/COPYRIGHT','f9bc4423732350eb0b3f7ed7e91d530298476f8fec0c6c427a1c04ade22655af'),
        ('WebAssembly/wasi-libc/wasi-sdk-29/libc-bottom-half/cloudlibc/LICENSE','c8b789cf5a746611e6300a0cc7750dbf92b61912a709d04e639245f7290656d0'),
        ('WebAssembly/wasi-libc/wasi-sdk-29/fts/musl-fts/COPYING','55af87e4017668f54467a3380e7ebbac5e672d8c763bfe95e6fc882a6fdc4046')]
    text = 'SignKit · Swift 6.4.2 WebAssembly runtime · ICU data subset for English and UTC.\n'
    for path, digest in licenses:
        with urllib.request.urlopen('https://raw.githubusercontent.com/'+path, timeout=30) as response:
            data = response.read()
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError('Unexpected license: '+path)
        text += '\n'+path+'\n'+data.decode()+'\n'
    return text.encode()


def encoded(data):
    return base64.b64encode(data).decode('ascii')


def package(engine, credits):
    web = ROOT/'web'
    limit = '500'
    app = (web/'app.js').read_text().replace('IPA_LIMIT_MIB',limit)
    worker = '\n'.join((web/name).read_text() for name in ['runtime.js','archive.js','worker.js'])
    page = (web/'index.html').read_text()
    if '</script' in (app+worker).lower():
        raise ValueError('Unexpected script closing tag')
    for label, value in {'APP_DIGEST':encoded(hashlib.sha256(app.encode()).digest()),
                         '/* STYLE */':(web/'style.css').read_text(), 'APP_SOURCE':app,
                         'ENGINE_BYTES':encoded(gzip.compress(engine, compresslevel=9, mtime=0)),
                         'WORKER_SOURCE':worker,'LICENSE_BYTES':encoded(credits)}.items():
        if page.count(label) != 1:
            raise ValueError(label)
        page = page.replace(label, value)
    page = page.replace('IPA_LIMIT_MIB',limit)
    site = ROOT/'dist'
    site.mkdir(exist_ok=True)
    (site/'index.html').write_bytes(page.encode())
    files = {'index.html':page.encode(),'_headers':(ROOT/'pages/_headers').read_bytes()}
    for kind in ('Workers','Pages'):
        if kind == 'Pages':
            for name in ('_worker.js','_routes.json'):
                files[name] = (ROOT/'pages'/name).read_bytes()
        dest = ROOT/f'SignerKit-{kind}.zip'
        with zipfile.ZipFile(dest,'w') as archive:
            for name, content in files.items():
                archive.writestr(zipfile.ZipInfo(name),content,compress_type=zipfile.ZIP_DEFLATED)
        print(f'{dest.name}: {dest.stat().st_size:,} bytes; HTML: {len(page.encode()):,} bytes')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as directory:
        package(build_engine(Path(directory)), notices())
