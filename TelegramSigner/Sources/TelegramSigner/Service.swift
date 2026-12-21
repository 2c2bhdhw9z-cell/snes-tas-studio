import Foundation
import SignKit

@main
struct Service {
    static func main() async {
        // SignKit also creates a separate temporary extraction directory.
        _ = umask(0o077)
        do {
            let env = ProcessInfo.processInfo.environment
            let api = try configuredAPI(env)
            let signer = try LocalSigner(env)
            await Bot(owner: api.owner, api: api, signer: signer).run()
        } catch {
            print("Startup refused. Check host configuration and signing identity.")
            exit(1)
        }
    }

    static func configuredAPI(_ env: [String: String]) throws -> Telegram {
        guard let raw = env["TELEGRAM_OWNER_ID"], let owner = Int64(raw),
              String(owner) == raw, owner > 0, owner < 1 << 52,
              let token = env["TELEGRAM_BOT_TOKEN"], token.utf8.count <= 150,
              token.wholeMatch(of: #/[1-9][0-9]{0,15}:[A-Za-z0-9_-]{30,128}/#) != nil else {
            throw Failure.configuration
        }
        return Telegram(owner: owner, token: token)
    }
}

struct LocalSigner: Signing {
    private let identity: IPASigner.Identity
    private let profile: ProvisioningProfile
    private let expires: Date

    init(_ env: [String: String]) throws {
        func secret(_ name: String) throws -> Data {
            guard let encoded = env[name], (1...1_000_000).contains(encoded.utf8.count),
                  let bytes = Data(base64Encoded: encoded) else { throw Failure.configuration }
            return bytes
        }
        guard let password = env["SIGNER_P12_PASSWORD"], !password.isEmpty else { throw Failure.configuration }
        let store = try PKCS12(data: secret("SIGNER_P12_BASE64"), password: password)
        let raw = try secret("SIGNER_PROFILE_BASE64")
        let cms = try DERNode.parse(raw)
        guard cms.raw == raw, cms.child(0)?.oid == OID.pkcs7SignedData,
              let signed = cms.child(1)?.child(0), signed.child(2)?.child(0)?.oid == OID.pkcs7Data,
              signed.children.last?.tag == 0x31, signed.children.last?.child(0) != nil,
              store.isUsableForSigning, let key = store.privateKey, (256...512).contains(key.modulusBytes),
              let cert = store.identity else { throw Failure.configuration }
        profile = try ProvisioningProfile(data: raw)
        let parents = AppleChain.parents(of: cert, extra: store.certificates)
        guard let root = parents.last, root.isSelfIssued, AppleChain.known.contains(where: { $0.der == root.der }),
              profile.matches(certificate: cert), let team = cert.teamID, !team.isEmpty,
              profile.teamID == team, profile.entitlements["com.apple.developer.team-identifier"] as? String == team,
              profile.applicationIdentifier?.hasPrefix(team + ".") == true,
              let pattern = profile.bundleIDPattern,
              pattern.wholeMatch(of: #/(?:[a-zA-Z0-9-]+\.)*(?:[a-zA-Z0-9-]+|\*)/#) != nil,
              profile.platforms.contains("iOS"), !profile.devices.isEmpty || profile.isEnterprise,
              let created = profile.creation, created <= Date(), let until = profile.expiry else {
            throw Failure.configuration
        }
        let chain = [cert] + parents
        var expiration = until
        for (index, member) in chain.enumerated() {
            guard let start = member.notBefore, start <= Date(), let end = member.notAfter,
                  index == parents.count || member.isSigned(by: parents[index]) == true else {
                throw Failure.configuration
            }
            expiration = min(expiration, end)
        }
        expires = expiration
        identity = IPASigner.Identity(key: key, chain: chain, profile: profile)
        _ = try status(check: true)
    }

    func status(check: Bool) throws -> String {
        guard expires > Date(), let leaf = identity.chain.first else { throw Failure.configuration }
        if check {
            let test = Data(UUID().uuidString.utf8)
            let signature = try identity.key.sign(test, .sha256)
            guard RSAPrivateKey.verify(signature: signature, message: test, .sha256, spki: leaf.publicKeyDER) else {
                throw Failure.configuration
            }
            return "Loaded RSA key passed local sign/verify. Profile matches. No online revocation check."
        }
        return "RSA certificate and matching iOS profile loaded. Earliest expiry: \(ISO8601DateFormatter().string(from: expires))."
    }

    static var options: SigningOptions {
        var value = SigningOptions()
        value.removeDeviceRestrictions = false
        return value
    }

    func sign(_ input: Data) throws -> Data {
        guard expires > Date() else { throw Failure.configuration }
        return try withWorkspace { folder in
            let ipa = try Archive.prepare(input, in: folder, allows: profile.allows)
            let output = folder.appendingPathComponent("signed.ipa")
            let result = try IPASigner().sign(ipa: ipa, to: output, identity: identity, options: Self.options)
            guard result.warnings.isEmpty, !result.cdhash.isEmpty, profile.allows(bundleID: result.bundleID),
                  expires > Date() else { throw Failure.rejected }
            guard (1...Limits.output).contains(fileSize(of: output)) else { throw Failure.tooLarge }
            return try Data(contentsOf: output)
        }
    }
}

func withWorkspace<T>(_ body: (URL) throws -> T) throws -> T {
    let fm = FileManager.default
    let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: folder) }
    return try body(folder)
}
