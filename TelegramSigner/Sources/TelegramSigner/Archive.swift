import Foundation
import SignKit

/// Restrict this service to ordinary, single-app ZIP32 archives. Never ask the
/// signer to extract the original upload. Rebuild it from bounded, checked bytes.
enum Archive {
    static let maxEntries = 4096
    static let maxExpanded = 96 << 20
    static let maxEntry = 48 << 20

    static func prepare(_ bytes: Data, in folder: URL, allows: (String) -> Bool) throws -> URL {
        guard (22...Limits.input).contains(bytes.count) else { throw Failure.rejected }
        try checkDirectory(bytes)
        let source = folder.appendingPathComponent("upload.ipa")
        try bytes.write(to: source)
        let reader = try ZipReader(url: source)
        let clean = folder.appendingPathComponent("input.ipa")
        let writer = try ZipWriter(url: clean)
        var expanded = 0, compressed = 0
        var names = Set<String>(), programs = [String: UInt32]()
        var root: String?, main: String?
        var frameworks = Set<String>(), executables = [String: String]()
        for entry in reader.entries {
            let name = entry.name
            let kind = entry.unixMode & 0xf000
            let path = entry.isDirectory ? String(name.dropLast()) : name
            let parts = path.components(separatedBy: "/")
            guard kind == 0 || kind == (entry.isDirectory ? 0x4000 : 0x8000),
                  parts.first == "Payload", parts.count <= 24, parts.allSatisfy(component),
                  names.insert(path.lowercased()).inserted else { throw Failure.rejected }
            if parts.count == 1 {
                guard entry.isDirectory else { throw Failure.rejected }
                continue
            }
            let app = parts[1]
            guard app.hasSuffix(".app"), app.count > 4, root == nil || root == app,
                  parts.count > 2 || entry.isDirectory else { throw Failure.rejected }
            root = app
            for i in parts.indices.dropFirst(2) {
                let ext = (parts[i] as NSString).pathExtension.lowercased()
                guard !["app", "appex", "xpc", "systemextension", "xctest", "p12", "pfx", "key", "pem"].contains(ext),
                      ext != "mobileprovision" || parts[i] == "embedded.mobileprovision" else { throw Failure.rejected }
                if ext == "framework" {
                    guard parts[i].hasSuffix(".framework") else { throw Failure.rejected }
                    frameworks.insert(parts[...i].joined(separator: "/"))
                }
            }
            if entry.isDirectory {
                guard entry.uncompressedSize == 0 else { throw Failure.rejected }
                continue
            }
            expanded += entry.uncompressedSize
            compressed += entry.compressedSize
            guard entry.uncompressedSize <= maxEntry, expanded <= maxExpanded,
                  compressed <= bytes.count, entry.method == 0 || entry.method == 8,
                  entry.method != 0 || entry.compressedSize == entry.uncompressedSize else { throw Failure.rejected }
            // head stops after at most this many output bytes, even if the ZIP
            // lies about expansion. Repacking avoids a second unbounded inflate.
            let data = try reader.head(of: entry, limit: entry.uncompressedSize + 1)
            guard data.count == entry.uncompressedSize, Zip.crc32(data) == entry.crc32 else { throw Failure.rejected }
            if parts.last?.lowercased() == "info.plist" {
                guard parts.last == "Info.plist", data.count <= 512 << 10,
                      let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else { throw Failure.rejected }
                let parent = parts.dropLast().joined(separator: "/")
                if let exec = info["CFBundleExecutable"] as? String {
                    guard component(exec) else { throw Failure.rejected }
                    executables[parent] = parent + "/" + exec
                }
                if parts.count == 3 {
                    guard let id = info["CFBundleIdentifier"] as? String, id.utf8.count <= 255,
                          id.wholeMatch(of: #/[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*/#) != nil,
                          allows(id), let exec = executables[parent] else { throw Failure.rejected }
                    main = exec
                }
            }
            if MachOFile.isMachO(data) {
                guard programs.count < 32 else { throw Failure.rejected }
                programs[path] = try programType(data)
            }
            try writer.add(name: path, data: data, mode: programs[path] == nil ? 0o644 : 0o755, compress: false)
        }
        guard let main, programs[main] == 2,
              frameworks.allSatisfy({ executables[$0].flatMap { programs[$0] } == 6 }) else { throw Failure.rejected }
        try writer.finish()
        return clean
    }

    private static func component(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && name != "." && !name.contains("..") &&
        name.rangeOfCharacter(from: .controlCharacters) == nil &&
        name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:\u{fffd}")) == nil
    }

    // Check counts and offsets before ZipReader can reserve memory or attempt
    // ZIP64 conversions. Only accept a single disk and no archive comment.
    private static func checkDirectory(_ d: Data) throws {
        let end = d.count - 22
        let count = Int(d.u16le(end + 10))
        var index = Int(d.u32le(end + 16))
        guard d.range(of: Data([0x50, 0x4b, 5, 6]), options: .backwards)?.lowerBound == end,
              d.u32le(end + 4) == 0, d.u16le(end + 20) == 0, (1...maxEntries).contains(count),
              d.u16le(end + 8) == count, index + Int(d.u32le(end + 12)) == end else { throw Failure.rejected }
        for _ in 0..<count {
            let local = Int(d.u32le(index + 42))
            let length = Int(d.u16le(index + 28))
            let flags = d.u16le(index + 8)
            guard index + 46 <= end, d.u32le(index) == 0x02014b50,
                  flags & ~0x080e == 0, local < end, d.u32le(local) == 0x04034b50,
                  d.u16le(local + 6) == flags, d.u16le(local + 8) == d.u16le(index + 10),
                  d.u32le(index + 20) <= d.count, d.u32le(index + 24) <= maxEntry,
                  (1...512).contains(length), d.u16le(local + 26) == length,
                  d.sub(local + 30, length) == d.sub(index + 46, length) else { throw Failure.rejected }
            index += 46 + length + Int(d.u16le(index + 30)) + Int(d.u16le(index + 32))
        }
        guard index == end else { throw Failure.rejected }
    }

    // Stay on SignKit's small thin-slice path; validate the ranges the signer
    // will edit, including section counts and the old signature truncation point.
    private static func programType(_ d: Data) throws -> UInt32 {
        let slice = try MachOSlice(d)
        let end = slice.headerSize + slice.sizeofcmds
        guard slice.is64, slice.cpuType == 0x0100000c, [2, 6, 8].contains(slice.fileType),
              slice.ncmds <= 1024, end <= d.count else { throw Failure.rejected }
        let commands = slice.loadCommands
        guard commands.count == slice.ncmds, commands.reduce(32, { $0 + $1.size }) == end,
              !slice.isEncrypted else { throw Failure.rejected }
        var body = d.count
        for cmd in commands {
            switch cmd.cmd {
            case 0x19:
                guard cmd.size == 72 + 80 * Int(d.u32le(cmd.offset + 64)) else { throw Failure.rejected }
            case 0x1, 0x21: throw Failure.rejected
            case 0x2c: guard cmd.size == 24 else { throw Failure.rejected }
            case 0x1d:
                let offset = Int(d.u32le(cmd.offset + 8))
                guard cmd.size == 16, body == d.count, offset >= end, offset < body,
                      offset + Int(d.u32le(cmd.offset + 12)) == body else { throw Failure.rejected }
                body = offset
            case 0x32: guard d.u32le(cmd.offset + 8) == 2 else { throw Failure.rejected }
            default: break
            }
        }
        let segments = slice.segments
        guard segments.allSatisfy({ $0.fileoff <= d.count && $0.filesize <= d.count - Int($0.fileoff) }),
              let link = segments.first(where: { $0.name == "__LINKEDIT" }), link.fileoff >= end,
              link.fileoff <= body, link.fileoff + link.filesize == d.count,
              body < d.count || slice.headerPadding >= 16 else { throw Failure.rejected }
        return slice.fileType
    }
}
