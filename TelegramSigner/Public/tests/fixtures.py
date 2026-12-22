"""Create one-run, non-Apple fixtures in memory; never load a user's signing files."""
import base64, datetime as dt, json, plistlib, secrets, sys
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization as ser
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.hazmat.primitives.serialization import pkcs7, pkcs12
from cryptography.x509.oid import NameOID, ExtendedKeyUsageOID, ObjectIdentifier

now = dt.datetime.now(dt.timezone.utc)
team = 'TESTTEAM01'
encode = lambda data: base64.b64encode(data).decode()
raw = lambda cert: cert.public_bytes(ser.Encoding.DER)


def make(name, parent=None, ca=False, marker=None, until=30, critical=False):
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    subject = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, name),
                         x509.NameAttribute(NameOID.ORGANIZATIONAL_UNIT_NAME, team)])
    issuer, signing = (parent[0].subject, parent[1]) if parent else (subject, key)
    factory = (x509.CertificateBuilder().subject_name(subject).issuer_name(issuer)
               .public_key(key.public_key()).serial_number(x509.random_serial_number())
               .not_valid_before(now-dt.timedelta(days=5)).not_valid_after(now+dt.timedelta(days=until))
               .add_extension(x509.BasicConstraints(ca=ca, path_length=None), True)
               .add_extension(x509.KeyUsage(True,False,False,False,False,ca,ca,False,False),True))
    if marker:
        factory = factory.add_extension(x509.UnrecognizedExtension(ObjectIdentifier(marker),b'\x05\x00'),critical)
    if not ca and marker:
        factory = factory.add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.CODE_SIGNING]),True)
    return factory.sign(signing, hashes.SHA256()), key


root = make('Offline test root',ca=True)
inter = make('Test developer relations',root,True,'1.2.840.113635.100.6.2.1')
identity = make('Ephemeral developer', inter,False,'1.2.840.113635.100.6.1.2')
# OpenSSL can validate the generic fixture without an Apple-specific policy.
# Separately exercise the iOS critical developer marker in the shipped P12 reader.
marked = make('Test critical developer',inter,False,'1.2.840.113635.100.6.1.2',critical=True)
expired = make('Expired fixture',inter,until=-1)
ca = make('Apple iPhone Certification Authority',root,True)
profile_id = make('Apple iPhone OS Provisioning Profile Signing',ca)
phrase = secrets.token_hex(12)
legacy = (ser.PrivateFormat.PKCS12.encryption_builder().kdf_rounds(2048)
          .key_cert_algorithm(pkcs12.PBES.PBESv1SHA1And3KeyTripleDESCBC)
          .hmac_hash(hashes.SHA1()).build(phrase.encode()))
modern = ser.BestAvailableEncryption(phrase.encode())


def archive(pair, algorithm):
    return encode(pkcs12.serialize_key_and_certificates(None,pair[1],pair[0],None,algorithm))


def profile(bundle_id):
    name = team+'.'+bundle_id
    payload = plistlib.dumps(dict(TeamIdentifier=[team],Platform=['iOS'],CreationDate=(now-dt.timedelta(days=1)).replace(tzinfo=None),
        ExpirationDate=(now+dt.timedelta(days=10)).replace(tzinfo=None),ProvisionedDevices=['offline-test'],
        DeveloperCertificates=[raw(identity[0])],Entitlements={'application-identifier':name,
        'get-task-allow':bundle_id != 'org.test.Test.Widget','com.apple.developer.team-identifier':team}))
    return encode(pkcs7.PKCS7SignatureBuilder().set_data(payload).add_signer(*profile_id,hashes.SHA256())
                  .add_certificate(ca[0]).sign(ser.Encoding.DER,[pkcs7.PKCS7Options.Binary]))


json.dump(dict(root=encode(raw(root[0])),intermediate=encode(raw(inter[0])),phrase=phrase,
               modern=archive(identity,modern),marked=archive(marked,modern),legacy=archive(identity,legacy),expired=archive(expired,modern),
               unencrypted=archive(identity,ser.NoEncryption()),profile=profile('*'),other=profile('org.example.not-this-app'),
               app=profile('org.test.Test'),widget=profile('org.test.Test.Widget'),
               scoped=profile('org.test.*'),unrelated=profile('org.example.*')),
          sys.stdout)
