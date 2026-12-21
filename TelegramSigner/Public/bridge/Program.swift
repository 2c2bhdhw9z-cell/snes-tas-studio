import Foundation

// The source is a Blob, not a file path. Use the same code directory, requirements,
// CMS and entitlements as the file signer, without putting the program in linear memory.
final class Program {
    let header: Data
    private let directory: CodeDirectory
    private let signer: MachOSigner
    private let options: MachOSigner.Options
    private let reserve: Int
    private var hashes = [Data]()
    private var remaining: Int

    init(header input: Data, size: Int, identity: LocalIdentity, options: MachOSigner.Options) throws {
        guard input.count >= 32, input.count <= size, input.u32le(16) <= 4096,
              input.u32le(20) <= input.count - 32 else { throw Issue.program }
        var slice = try MachOSlice(input)
        guard slice.is64, slice.cpuType == 0x0100000c, [2,6,8].contains(slice.fileType),
              slice.isExecutable == (options.entitlements != nil) else { throw Issue.program }
        let end = slice.headerSize + slice.sizeofcmds
        var start = 32
        for _ in 0..<slice.ncmds {
            guard start + 8 <= end, input.u32le(start + 4) <= end - start,
                  input.u32le(start + 4) >= 8 else { throw Issue.program }
            start += Int(input.u32le(start + 4))
        }
        guard start == end else { throw Issue.program }
        for cmd in slice.loadCommands {
            switch cmd.cmd {
            case LC.segment64:
                guard cmd.size >= 72, cmd.size % 80 == 72,
                      input.u32le(cmd.offset+64) == (cmd.size-72)/80 else { throw Issue.program }
            case LC.segment, LC.encryptionInfo: throw Issue.program
            case LC.encryptionInfo64: guard cmd.size == 24 else { throw Issue.program }
            case LC.codeSignature: guard cmd.size == 16 else { throw Issue.program }
            default: break
            }
        }
        guard !slice.isEncrypted, slice.segments.allSatisfy({ $0.fileoff <= size && $0.filesize <= size - Int($0.fileoff) }),
              let text = slice.segments.first(where: { $0.name == "__TEXT" }),
              let link = slice.segments.first(where: { $0.name == "__LINKEDIT" }),
              link.fileoff >= end, link.fileoff + link.filesize == UInt64(size) else { throw Issue.program }
        var body = size
        if let old = slice.codeSignatureCommand {
            let offset = input.u32le(old.offset+8)
            guard offset >= link.fileoff, offset <= size, input.u32le(old.offset+12) == size - Int(offset) else { throw Issue.program }
            body = Int(offset)
            slice.removeLoadCommand(old)
            guard slice.codeSignatureCommand == nil else { throw Issue.program }
        }
        let limit = align(body,16)
        let signer = MachOSigner(key: identity.key, chain: [identity.leaf]+identity.parents)
        let room = signer.estimateSize(codeLimit: limit, options: options) + (try options.entitlements.map {
            try Entitlements.xmlBlob($0).encoded.count + Entitlements.derBlob($0).encoded.count
        } ?? 0)
        reserve = align(room,16)
        var cmd = Data()
        cmd.put32le(LC.codeSignature); cmd.put32le(16); cmd.put32le(UInt32(limit)); cmd.put32le(UInt32(reserve))
        try slice.appendLoadCommand(cmd)
        slice.setSegmentSize(link,fileSize: UInt64(limit + reserve) - link.fileoff)
        var cd = CodeDirectory(identifier: options.identifier, teamID: options.teamID, hashKind: .sha256, codeLimit: limit)
        cd.execSegBase = text.fileoff; cd.execSegLimit = text.filesize
        cd.execSegFlags = MachOSigner.execSegFlags(isExecutable: slice.isExecutable, entitlements: options.entitlements)
        self.directory = cd; self.options = options; self.signer = signer
        remaining = limit
        var prefix = Data(); prefix.put32le(UInt32(body))
        prefix.append(slice.data.prefix(slice.headerSize + slice.sizeofcmds))
        header = prefix
    }

    func update(_ block: Data) throws {
        guard block.count <= remaining, block.count == remaining || block.count % directory.pageSize == 0 else {
            throw Issue.program
        }
        for pos in stride(from: 0, to: block.count, by: directory.pageSize) {
            hashes.append(sha256(block.sub(pos, min(directory.pageSize,block.count-pos))))
        }
        remaining -= block.count
    }

    func finish() throws -> Data {
        guard remaining == 0 else { throw Issue.program }
        var cd = directory; cd.codeHashes = hashes
        var signature = try signer.seal(cd,options: options)
        guard signature.count <= reserve else { throw Issue.program }
        signature.append(Data(count: reserve - signature.count))
        return signature
    }
}
