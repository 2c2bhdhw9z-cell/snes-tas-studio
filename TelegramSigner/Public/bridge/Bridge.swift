import Foundation

// One WASM instance per job. Only fixed diagnostics leave the worker on error.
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
    case coverage = "The profile doesn’t cover this app or an extension. Use a matching app ID or wildcard profile."
    case info = "An app or framework is missing a readable Info.plist or executable name."
    case program = "Unsupported executable. Use an unencrypted arm64 iOS developer build."
    case internalError = "SignKit could not finish the signature. Check the selected build and files."
}

private var identity: LocalIdentity?
private var profile: ProvisioningProfile?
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
        let pair = try LocalIdentity(Data(data.dropFirst(number)), passphrase: phrase)
        identity = pair
        return Data(String(pair.expiry.timeIntervalSince1970).utf8)
    case 2:
        guard let identity else { throw Issue.keyMissing }
        profile = try identity.authorize(data)
    case 3: // Parse Info.plist (binary or XML) and locate the executable.
        guard let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String:Any],
              let name = info["CFBundleExecutable"] as? String, !name.isEmpty,
              let id = info["CFBundleIdentifier"] as? String, !id.isEmpty else { throw Issue.info }
        if number == 1 && profile?.allows(bundleID: id) != true { throw Issue.coverage }
        return try JSONEncoder().encode([name, id])
    case 4: // Hash an uncompressed entry in bounded chunks.
        one.update(data); two.update(data)
    case 5:
        digests[String(decoding: data, as: UTF8.self)] = (one.finish(),two.finish())
        one = Hasher(.sha1); two = Hasher(.sha256)
    case 6: // Seal the innermost bundle before its parent.
        guard let identity, let profile else { throw Issue.profile }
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
            guard profile.allows(bundleID: identifier) else { throw Issue.coverage }
            options?.entitlements = profile.entitlements(forBundleID: identifier)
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
    default: throw Issue.internalError
    }
    return Data()
}
