import Foundation

// Check P12 proves a local key pair, not online revocation or Apple approval.
// Signing separately requires Apple trust, profile authentication and app coverage.
struct LocalIdentity {
    let key: RSAPrivateKey
    let leaf: Certificate
    let parents: [Certificate]
    let expiry: Date

    init(_ bytes: Data, passphrase: String) throws {
        let bag: PKCS12
        do { bag = try PKCS12(data: bytes, password: passphrase) }
        catch SignKitError.badPassword { throw Issue.unlock }
        catch SignKitError.unsupported { throw Issue.format }
        catch { throw Issue.container }
        guard let privateKey = bag.privateKey else { throw Issue.keyMissing }
        guard (256...512).contains(privateKey.modulusBytes) else { throw Issue.format }
        let matching = bag.certificates.first { privateKey.matches(publicKey: $0.publicKeyDER) }
        guard let cert = bag.isUsableForSigning ? bag.identity : matching else { throw Issue.mismatch }
        expiry = try checkDates(cert)
        if let usage = cert.extensions["2.5.29.37"] {
            guard let list = try? DERNode.parse(usage),
                  list.children.contains(where: { $0.oid == "1.3.6.1.5.5.7.3.3" }) else { throw Issue.purpose }
        }
        if let usage = cert.extensions["2.5.29.15"] {
            guard let bits = try? DERNode.parse(usage), bits.bitString.u8(0) & 0x80 != 0 else { throw Issue.purpose }
        }
        let probe = Data("SignerKit local identity check".utf8)
        let signed = try privateKey.sign(probe, .sha256)
        guard RSAPrivateKey.verify(signature: signed, message: probe, .sha256, spki: cert.publicKeyDER) else {
            throw Issue.mismatch
        }
        key = privateKey
        leaf = cert
        parents = AppleChain.parents(of: cert, extra: bag.certificates)
    }

    func authorize(_ bytes: Data) throws -> ProvisioningProfile {
        guard let issuer = parents.first, issuer.extensions["1.2.840.113635.100.6.2.1"] != nil,
              leaf.extensions["2.5.29.37"] != nil else { throw Issue.chain }
        try validatePath(leaf, parents)
        let profile = try signedProfile(bytes)
        guard profile.matches(certificate: leaf), let team = leaf.teamID, !team.isEmpty,
              team == profile.teamID, profile.applicationIdentifier?.hasPrefix(team + ".") == true,
              (profile.entitlements["com.apple.developer.team-identifier"] as? String ?? team) == team,
              profile.platforms.contains("iOS"), !profile.devices.isEmpty || profile.isEnterprise else {
            throw Issue.pair
        }
        guard let start = profile.creation, start <= Date(), let end = profile.expiry, end > Date() else {
            throw Issue.profileDates
        }
        return profile
    }
}

private func checkDates(_ cert: Certificate) throws -> Date {
    guard let start = cert.notBefore, let end = cert.notAfter else { throw Issue.dates }
    guard start <= Date() else { throw Issue.future }
    guard end > Date() else { throw Issue.expired }
    return end
}

private func validatePath(_ leaf: Certificate, _ parents: [Certificate]) throws {
    guard parents.count == 2, let root = parents.last, root.isSelfIssued,
          AppleChain.known.contains(where: { $0.der == root.der }) else { throw Issue.chain }
    var child = leaf
    for issuer in parents {
        guard (try? checkDates(issuer)) != nil, let bc = issuer.extensions["2.5.29.19"],
              let flag = (try? DERNode.parse(bc))?.child(0), flag.tag == 1, flag.content == Data([255]),
              child.isSigned(by: issuer) == true else { throw Issue.chain }
        child = issuer
    }
}

// Authenticate exactly the plist in the CMS eContent before using its entitlements.
private func signedProfile(_ data: Data) throws -> ProvisioningProfile {
    guard let top = try? DERNode.parse(data), top.raw == data, top.child(0)?.oid == OID.pkcs7SignedData,
          let body = top.child(1)?.child(0), let content = body.child(2), content.child(0)?.oid == OID.pkcs7Data,
          let octets = content.child(1)?.child(0), octets.tagNumber == 4,
          let certs = body.child(3), certs.tag == 0xa0,
          let signers = body.children.last, signers.tag == 0x31, signers.children.count == 1,
          let info = signers.child(0), let sid = info.child(1), let hash = info.child(2)?.child(0)?.oid,
          hash == OID.sha256 || hash == OID.sha1 else { throw Issue.profile }
    let pool = certs.children.compactMap { try? Certificate(der: $0.raw) }
    guard let signer = pool.first(where: { $0.issuerDER == sid.child(0)?.raw && $0.serial == sid.child(1)?.unsignedInteger }),
          signer.commonName == "Apple iPhone OS Provisioning Profile Signing",
          signer.issuer[OID.commonName] == "Apple iPhone Certification Authority" else { throw Issue.profile }
    do { _ = try checkDates(signer); try validatePath(signer, AppleChain.parents(of: signer, extra: pool)) }
    catch { throw Issue.profile }
    let payload = octets.octets
    let kind: HashKind = hash == OID.sha256 ? .sha256 : .sha1
    var message = payload
    var algorithm = 3
    if let attrs = info.child(3), attrs.tag == 0xa0 {
        let digests = attrs.children.filter { $0.child(0)?.oid == OID.messageDigest }
        let types = attrs.children.filter { $0.child(0)?.oid == OID.contentType }
        guard digests.count == 1, types.count == 1, types[0].child(1)?.child(0)?.oid == OID.pkcs7Data,
              digests[0].child(1)?.child(0)?.content == Hasher.hash(kind, payload) else { throw Issue.profile }
        message = DER.tlv(0x31, attrs.content)
        algorithm += 1
    }
    guard let alg = info.child(algorithm)?.child(0)?.oid,
          alg == OID.rsaEncryption || alg == (kind == .sha256 ? OID.sha256WithRSA : OID.sha1WithRSA),
          let signature = info.child(algorithm + 1), signature.tag == 4,
          RSAPrivateKey.verify(signature: signature.content, message: message, kind, spki: signer.publicKeyDER),
          let profile = try? ProvisioningProfile(envelope: data, payload: payload) else { throw Issue.profile }
    return profile
}
