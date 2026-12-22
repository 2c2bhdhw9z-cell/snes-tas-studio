import Foundation

// One WASM instance per job. Bridge errors never include raw input or underlying system errors.
enum Issue: String, Error {
    case unlock = "The P12 did not unlock. Check its password, including spaces."
    case container = "SignKit could not read this P12. Choose the original P12 or PFX export."
    case format = "Unsupported key or encryption. Use a 2048–4096 bit RSA signing identity."
    case keyMissing = "The certificate opened but there is no RSA private key. Export the identity, not just the certificate."
    case mismatch = "The private key does not match the certificate."
    case expired = "This certificate has expired."
    case future = "This certificate is not valid yet. Check the device clock."
    case dates = "The certificate’s validity dates could not be read."
    case purpose = "This certificate does not permit code signing."
    case chain = "The key matched, but SignKit could not verify its Apple developer certificate chain."
    case profile = "SignKit could not authenticate the provisioning profile. Use the original Apple export."
    case profileDates = "The provisioning profile is expired or not yet valid."
    case pair = "Choose an iOS device or enterprise profile that lists this signing identity and team."
    case coverage = "The final bundle ID is not permitted by the selected profiles."
    case info = "An app or framework is missing a readable Info.plist or executable name."
    case program = "Unsupported executable. Use an unencrypted arm64 iOS developer build."
    case internalError = "SignKit could not finish the signature. Check the selected build and files."
}

private var identity: LocalIdentity?
private var profiles = [ProvisioningProfile]()

// Use the same decision for the embedded profile and the final entitlements.
// Prefer an exact grant, then the longest matching wildcard prefix.
private func profileIndex(for id: String) -> Int? {
    var best: Int?
    var length = -1
    for (index, profile) in profiles.enumerated() where profile.allows(bundleID: id) {
        if !profile.isWildcard { return index }
        let count = profile.bundleIDPattern?.utf8.count ?? 0
        if count > length { best = index; length = count }
    }
    return best
}

private struct BundleInfo: Encodable {
    let name: String
    let id: String
    let profileIndex: Int?
}

private var digests = [String: (Data, Data)]()
private var one = Hasher(.sha1), two = Hasher(.sha256)
private var stream: Program?
private var options: MachOSigner.Options?
private var input = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 8)
private var capacity = 1
private var result = NSData()

// JS acquires a fresh view after every call that can grow WASM memory.
@_cdecl("sk_buffer") public func buffer(_ size: Int) -> UnsafeMutableRawPointer {
    if size > capacity {
        input.deallocate()
        capacity = size
        input = .allocate(byteCount: capacity, alignment: 8)
    }
    return input
}
@_cdecl("sk_result") public func resultPointer() -> UnsafeRawPointer { result.bytes }

// Positive length = success; negative length = fixed UTF-8 explanation.
@_cdecl("sk_call") public func call(_ op: Int, _ size: Int, _ number: Int) -> Int {
    guard size >= 0 && size <= capacity else { return 0 }
    let bytes = Data(bytes: input, count: size)
    input.initializeMemory(as: UInt8.self, repeating: 0, count: size)
    result = NSData()
    do {
        result = try perform(op, bytes, number) as NSData
        return result.length
    } catch {
        let issue = (error as? Issue) ?? .internalError
        result = NSData(data: Data(issue.rawValue.utf8))
        return -result.length
    }
}

private func perform(_ op: Int, _ data: Data, _ number: Int) throws -> Data {
    switch op {
    case 1: // Length-prefixed by the browser, no delimiter or normalization.
        guard number >= 0 && number < data.count,
              let phrase = String(data: data.prefix(number), encoding: .utf8) else { throw Issue.container }
        profiles.removeAll()
        let pair = try LocalIdentity(Data(data.dropFirst(number)), passphrase: phrase)
        identity = pair
        return Data(String(pair.expiry.timeIntervalSince1970).utf8)
    case 2:
        guard let identity else { throw Issue.keyMissing }
        if number == 0 { profiles.removeAll() }
        guard number == profiles.count, number < 16 else { throw Issue.profile }
        let profile = try identity.authorize(data)
        guard let pattern = profile.bundleIDPattern, !pattern.isEmpty else { throw Issue.profile }
        profiles.append(profile)
        return Data(pattern.utf8)
    case 3: // Parse Info.plist (binary or XML) and locate the executable.
        guard let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String:Any],
              let name = info["CFBundleExecutable"] as? String, !name.isEmpty,
              let id = info["CFBundleIdentifier"] as? String, !id.isEmpty else { throw Issue.info }
        // Preflight may ask the user to resolve an uncovered ID before any signing.
        return try JSONEncoder().encode(BundleInfo(name: name, id: id, profileIndex: profileIndex(for: id)))
    case 4: // Hash an uncompressed entry in bounded chunks.
        one.update(data); two.update(data)
    case 5:
        digests[String(decoding: data, as: UTF8.self)] = (one.finish(),two.finish())
        one = Hasher(.sha1); two = Hasher(.sha256)
    case 6: // Seal the innermost bundle before its parent.
        guard let identity, !profiles.isEmpty else { throw Issue.profile }
        let spec = try JSONDecoder().decode([String].self, from: data)
        guard spec.count == 3 else { throw Issue.info }
        let (path, executable, identifier) = (spec[0],spec[1],spec[2])
        options = MachOSigner.Options(identifier: identifier, teamID: identity.leaf.teamID)
        if path.isEmpty { return Data() } // Loose dylib.
        guard let info = digests[path + "Info.plist"] else { throw Issue.info }
        var names = [String](), hashes = [(Data, Data)]()
        for (file, value) in digests where file.hasPrefix(path) {
            let rel = String(file.dropFirst(path.count))
            if CodeResources.includes(rel, executable: executable) {
                names.append(rel); hashes.append(value)
            }
        }
        let resources = try CodeResources.encode(paths: names, hashes: hashes)
        options?.resourcesHash = sha256(resources); options?.infoPlistHash = info.1
        if !path.hasSuffix(".framework/") {
            guard let index = profileIndex(for: identifier) else { throw Issue.coverage }
            options?.entitlements = profiles[index].entitlements(forBundleID: identifier)
        }
        return resources
    case 7:
        guard let identity, let options else { throw Issue.keyMissing }
        let program = try Program(header: data, size: number, identity: identity, options: options)
        stream = program
        return program.header
    case 8:
        guard let stream else { throw Issue.program }
        try stream.update(data)
    case 9:
        guard let program = stream else { throw Issue.program }
        defer { stream = nil; options = nil }
        return try program.finish()
    case 10: // Only the single authenticated, explicit App ID can be used for a confirmed change.
        guard profiles.count == 1, let profile = profiles.first, !profile.isWildcard,
              let id = profile.bundleIDPattern, profile.allows(bundleID: id) else { throw Issue.coverage }
        var format = PropertyListSerialization.PropertyListFormat.binary
        guard var info = try? PropertyListSerialization.propertyList(from: data, format: &format) as? [String: Any],
              format == .binary || format == .xml else { throw Issue.info }
        info["CFBundleIdentifier"] = id
        return try PropertyListSerialization.data(fromPropertyList: info, format: format, options: 0)
    default: throw Issue.internalError
    }
    return Data()
}
