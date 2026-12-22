"""Test a separate WASM build with a throwaway PKI; never package that test build."""
import base64, hashlib, json, plistlib, shutil, ssl, struct, subprocess, sys, tempfile, zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
import build


def program(size, kind):
    header = struct.pack('<8I',0xfeedfacf,0x100000c,0,kind,2,144,0,0)
    for name, start, length in [(b'__TEXT',0,8192),(b'__LINKEDIT',8192,size-8192)]:
        header += struct.pack('<II16sQQQQIIII',25,72,name,start,length,start,length,7,5,0,0)
    return header.ljust(size,b'\x00')


WIDGET = 'PlugIns/Widget.appex/'


def ipa(path, large=False, widget=False):
    def app(z,root,name,kind):
        prefix = f'Payload/Test.app/{root}'
        identifier = 'org.test.Test.Widget' if root == WIDGET else 'org.test.'+name
        z.writestr(prefix+'Info.plist',plistlib.dumps(dict(CFBundleExecutable=name,
            CFBundleIdentifier=identifier,CFBundleVersion='17'),
            fmt=plistlib.FMT_XML if widget and not root else plistlib.FMT_BINARY))
        z.writestr(prefix+name,program(3*1024*1024+13,kind))
    with zipfile.ZipFile(path,'w',zipfile.ZIP_DEFLATED) as z:
        app(z,'','Test',2)
        app(z,'Frameworks/Example.framework/','Example',6)
        if widget:
            app(z,WIDGET,'Widget',2)
            z.writestr('Payload/Test.app/'+WIDGET+'embedded.mobileprovision',b'old profile')
            z.writestr('Payload/Test.app/'+WIDGET+'widget.dat',b'widget resource')
        z.writestr('Payload/Test.app/Frameworks/helper.dylib',program(16384,6))
        z.writestr('Payload/Test.app/en.lproj/label.txt',b'SignKit')
    if large:
        name='Payload/Test.app/video.dat'
        left=500*1024*1024-path.stat().st_size-76-2*len(name)
        block=bytes(1024*1024)
        with zipfile.ZipFile(path,'a') as z, z.open(name,'w') as f:
            while left:
                size=min(left,len(block)); f.write(block[:size]); left-=size
        assert path.stat().st_size == 500*1024*1024


def check_result(path, work, fixture, main, widget=None, xml=False):
    with zipfile.ZipFile(path) as z:
        assert z.testzip() is None
        assert any(n.startswith('Payload/Test.app/'+WIDGET) for n in z.namelist()) == bool(widget)
        locations = ['Test','Frameworks/Example.framework/Example','Frameworks/helper.dylib']
        if widget: locations.append(WIDGET+'Widget')
        for loc in locations:
            executable='Payload/Test.app/'+loc
            assert z.getinfo(executable).external_attr >> 16 & 0o111 == 0o111
            raw=z.read(executable)
            at,size=struct.unpack_from('<II',raw,184)
            assert at+size==len(raw) and at%16==0
            sig=raw[at:]
            magic,_,count=struct.unpack_from('>III',sig)
            assert magic==0xfade0cc0
            blobs={}
            for i in range(count):
                slot,start=struct.unpack_from('>II',sig,12+i*8)
                blobs[slot]=sig[start:start+int.from_bytes(sig[start+4:start+8],'big')]
            cd=blobs[0]; off=int.from_bytes(cd[16:20],'big')
            for i,pos in enumerate(range(0,at,4096)):
                assert cd[off+i*32:off+(i+1)*32]==hashlib.sha256(raw[pos:min(at,pos+4096)]).digest()
            if not loc.endswith('.dylib'):
                base=executable.rsplit('/',1)[0]+'/'
                resources=z.read(base+'_CodeSignature/CodeResources')
                assert cd[off-96:off-64]==hashlib.sha256(resources).digest()
                metadata=z.read(base+'Info.plist')
                assert cd[off-32:off]==hashlib.sha256(metadata).digest()
                info=plistlib.loads(metadata)
                assert info['CFBundleVersion']=='17'
                identifier=info['CFBundleIdentifier']
                start=int.from_bytes(cd[20:24],'big')
                assert cd[start:].split(b'\0',1)[0].decode()==identifier
                if loc.startswith('Frameworks/'):
                    assert identifier=='org.test.Example' and 5 not in blobs
                    assert base+'embedded.mobileprovision' not in z.namelist()
                else:
                    selected=main if loc=='Test' else widget
                    assert z.read(base+'embedded.mobileprovision')==base64.b64decode(fixture[selected])
                    entitlements=plistlib.loads(blobs[5][8:])
                    assert entitlements['application-identifier']=='TESTTEAM01.'+identifier
                    assert entitlements['get-task-allow'] == (selected!='widget')
                    if loc=='Test':
                        assert identifier==('org.example.not-this-app' if main=='other' else 'org.test.Test')
                        assert metadata.startswith(b'<?xml')==xml
                    else: assert identifier=='org.test.Test.Widget'
                for rel, entry in plistlib.loads(resources)['files2'].items():
                    h=hashlib.sha256()
                    with z.open(base+rel) as item:
                        while chunk:=item.read(1024*1024): h.update(chunk)
                    assert h.digest()==entry['hash2']
            (work/'cd').write_bytes(cd)
            subprocess.run(['openssl','cms','-verify','-inform','DER','-binary','-content',str(work/'cd'),
                            '-CAfile',str(work/'anchors.crt'),'-purpose','any'],input=blobs[65536][8:],
                           check=True,stdout=subprocess.DEVNULL)


def test(large):
    with tempfile.TemporaryDirectory() as folder:
        work=Path(folder)
        fixture=json.loads(subprocess.check_output([sys.executable,ROOT/'tests/fixtures.py']))
        # Replace the public CA table in an isolated source copy, not the release binary.
        copy=work/'SignKit'
        shutil.copytree(build.KIT,copy)
        (copy/'Certs/AppleCertificates.swift').write_text('enum AppleCertificateData { static let all = ['+
            ','.join('("test", "'+fixture[k]+'")' for k in ('root','intermediate'))+'] }')
        (work/'anchors.crt').write_text(ssl.DER_cert_to_PEM_cert(base64.b64decode(fixture['root'])))
        build.KIT=copy
        build.build_engine(work)
        ipa(work/'fixture.ipa',large)
        ipa(work/'widget.ipa',widget=True)
        ipa(work/'small.ipa')
        print('Input bytes:',(work/'fixture.ipa').stat().st_size,flush=True)
        subprocess.run(['node',ROOT/'tests/sign-fixture.js',work],input=json.dumps(fixture),text=True,check=True)
        check_result(work/'output.ipa', work, fixture, 'profile')
        check_result(work/'exact.ipa', work, fixture, 'app', 'widget', xml=True)
        check_result(work/'wildcard.ipa', work, fixture, 'scoped', 'scoped', xml=True)
        check_result(work/'omit.ipa', work, fixture, 'app', xml=True)
        check_result(work/'rename.ipa', work, fixture, 'other', xml=True)
        check_result(work/'binary.ipa', work, fixture, 'other')
        print('Swift WASM: identity, profile, app, framework, library, page hashes, resources and CMS passed')


if __name__ == '__main__':
    test('--large' in sys.argv)
