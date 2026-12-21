import Foundation
import XCTest
import SignKit
@testable import TelegramSigner

private final class Fake: Messaging, Signing {
    var responses = [Update]()
    var offsets = [Int64]()
    var replies = [String]()
    var delivered = [Data]()
    var downloads = 0, jobs = 0, checks = 0
    var input = Data([1])
    var limited = false

    func poll(offset: Int64) async throws -> [Update] {
        offsets.append(offset)
        defer { responses = [] }
        return responses
    }
    func reply(_ text: String) async throws -> Receipt {
        replies.append(text)
        return Receipt(message_id: 10, date: 100)
    }
    func download(_ doc: Document) async throws -> Data { downloads += 1; return input }
    func deliver(_ data: Data) async throws {
        if limited { throw Failure.retry(10) }
        delivered.append(data)
    }
    func status(check: Bool) throws -> String { checks += 1; return "checked" }
    func sign(_ input: Data) throws -> Data { jobs += 1; return Data([2]) }
}

final class BotTests: XCTestCase {
    private let fake = Fake()
    private lazy var bot = Bot(owner: 1, api: fake, signer: fake)

    private func event(_ id: Int, _ action: String? = nil, fields: [String: Any] = [:]) throws -> Update {
        var message: [String: Any] = ["chat": ["id": 1, "type": "private"] as [String: Any],
            "from": ["id": 1, "is_bot": false] as [String: Any], "date": 100, "message_id": 11]
        if let action { message["text"] = action }
        else {
            message["document"] = ["file_id": "item", "file_unique_id": "stable", "file_name": "app.ipa", "file_size": 1] as [String: Any]
            message["caption"] = "I own this IPA"
        }
        message.merge(fields) { _, new in new }
        let json = try JSONSerialization.data(withJSONObject: ["update_id": id, "message": message] as [String: Any])
        return try JSONDecoder().decode(Update.self, from: json)
    }

    private func send(_ updates: [Update], at time: Int64 = 100) async throws {
        fake.responses = updates
        try await bot.next { time }
    }

    func testBothIdentitiesAndPrivateChatRequired() async throws {
        try await send([])
        let invalid: [[String: Any]] = [
            ["chat": ["id": 2, "type": "private"]], ["chat": ["id": 1, "type": "group"]],
            ["from": ["id": 2, "is_bot": false]], ["from": ["id": 1, "is_bot": true]],
            ["from": NSNull()], ["sender_chat": [:] as [String: Any]]
        ]
        for (i, fields) in invalid.enumerated() {
            try await send([event(i * 3, "Sign IPA", fields: fields), event(i * 3 + 1, "Check P12", fields: fields),
                            event(i * 3 + 2, fields: fields)])
        }
        XCTAssertEqual(fake.checks + fake.downloads + fake.replies.count, 0)
    }

    func testStartupAndExactlyOnePerPrompt() async throws {
        try await send([event(1, "Sign IPA")])
        try await send([event(2)])
        XCTAssertEqual(fake.downloads, 0)
        try await send([event(3, "Sign IPA")])
        XCTAssertTrue(fake.replies.last?.contains("device IDs") == true)
        try await send([event(4), event(4), event(5), event(3, "Sign IPA"), event(6)])
        XCTAssertEqual(fake.offsets, [-1, 2, 3, 4])
        XCTAssertEqual(fake.downloads, 1)
        XCTAssertEqual(fake.jobs, 1)
        XCTAssertEqual(fake.delivered, [Data([2])])
    }

    func testForwardCaptionOrderExpiryAndCancellation() async throws {
        try await send([])
        try await send([event(1, "Sign IPA", fields: ["forward_origin": [:] as [String: Any]]), event(2),
                        event(3, "Sign IPA"), event(4, fields: ["forward_date": 1]), event(5),
                        event(6, "Sign IPA"), event(7, fields: ["caption": ""]),
                        event(8, "Sign IPA"), event(9, fields: ["message_id": 9]),
                        event(10, "Sign IPA"), event(11, "/cancel"), event(12), event(13, "Sign IPA")])
        try await send([event(14, fields: ["date": 221])], at: 221)
        XCTAssertEqual(fake.downloads, 0)
    }

    func testIdleBotAcceptsLowerUpdateIDWithoutReplayingConsent() async throws {
        try await send([])
        try await send([event(9876, "Sign IPA")])
        let later = 100 + 8 * 86_400
        try await send([event(15, fields: ["date": later]), event(16, "Check P12", fields: ["date": later])], at: Int64(later))
        XCTAssertEqual(fake.offsets.last, 0)
        XCTAssertEqual(fake.downloads, 0)
        XCTAssertEqual(fake.checks, 1)
    }

    func testLimitedDeliveryReportsButNeverRepeats() async throws {
        try await send([])
        fake.limited = true
        do {
            try await send([event(1, "Sign IPA"), event(2)])
            XCTFail("Expected backoff")
        } catch Failure.retry(10) {}
        fake.limited = false
        try await send([event(2)])
        XCTAssertTrue(fake.replies.last?.contains("limited") == true)
        XCTAssertEqual(fake.jobs, 1)
        XCTAssertTrue(fake.delivered.isEmpty)
    }

    func testMismatchedBytesAndLimits() async throws {
        try await send([])
        fake.input = Data([1, 2])
        try await send([event(1, "Sign IPA"), event(2)])
        XCTAssertEqual(fake.downloads, 1)
        XCTAssertEqual(fake.jobs, 0)
        for size: Int? in [nil, 0, -1, Limits.input + 1] {
            XCTAssertFalse(Document(file_id: "item", file_unique_id: "stable", file_name: "app.ipa", file_size: size).accepted)
        }
        XCTAssertFalse(Document(file_id: "item", file_unique_id: "stable", file_name: "../app.ipa", file_size: 1).accepted)
        XCTAssertTrue(Telegram.allowedPath("documents/file_1.ipa"))
        for path in ["../file", "documents/../file", "documents/%2f", "documents/name?url", "https://example.invalid"] {
            XCTAssertFalse(Telegram.allowedPath(path))
        }
        XCTAssertThrowsError(try Service.configuredAPI([:]))
        XCTAssertThrowsError(try LocalSigner([:]))
    }
}

final class ArchiveTests: XCTestCase {
    // Synthetic thin arm64 executable: just enough structure for an offline
    // ad-hoc SignKit round trip. No key, profile, device or install involved.
    private func binary() -> Data {
        var data = Data(count: 8192)
        func word(_ pos: Int, _ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { data.replaceSubrange(pos..<pos+4, with: $0) }
        }
        word(0, 0xfeedfacf); word(4, 0x0100000c); word(12, 2); word(16, 2); word(20, 144)
        for (i, name) in ["__TEXT", "__LINKEDIT"].enumerated() {
            let start = 32 + 72 * i
            word(start, 0x19); word(start + 4, 72)
            data.replaceSubrange(start+8..<start+8+name.count, with: name.utf8)
            word(start + 40, UInt32(i * 4096)); word(start + 48, 4096)
        }
        return data
    }

    private func fixture(_ folder: URL, exec: String = "App", extra: String? = nil,
                         symlink: Bool = false) throws -> Data {
        let url = folder.appendingPathComponent(UUID().uuidString)
        let zip = try ZipWriter(url: url)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.app",
            "CFBundleExecutable": exec, "UIRequiredDeviceCapabilities": ["arm64"]] as [String: Any], format: .xml, options: 0)
        try zip.add(name: "Payload/App.app/Info.plist", data: plist)
        try zip.add(name: "Payload/App.app/App", data: binary())
        if let extra { try zip.add(name: extra, data: Data([1]), isSymlink: symlink) }
        try zip.finish()
        return try Data(contentsOf: url)
    }

    func testSignKitAndCleanup() throws {
        let folder = try withWorkspace { folder in
            let input = try Archive.prepare(fixture(folder), in: folder) { $0 == "test.app" }
            let output = folder.appendingPathComponent("result.ipa")
            let result = try IPASigner().sign(ipa: input, to: output, identity: nil, options: LocalSigner.options)
            XCTAssertFalse(result.cdhash.isEmpty)
            XCTAssertTrue(result.warnings.isEmpty)
            let archive = try ZipReader(url: output)
            let entry = try XCTUnwrap(archive.entries.first { $0.name.hasSuffix("Info.plist") })
            let info = try PropertyListSerialization.propertyList(from: archive.data(for: entry), format: nil) as? [String: Any]
            XCTAssertEqual(info?["UIRequiredDeviceCapabilities"] as? [String], ["arm64"])
            return folder
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testRefusesUnsafeInputs() throws {
        try withWorkspace { folder in
            func reject(_ input: Data) {
                XCTAssertThrowsError(try Archive.prepare(input, in: folder) { _ in true })
            }
            reject(Data(count: 22))
            reject(try fixture(folder, exec: "../App"))
            reject(try fixture(folder, extra: "Payload/App.app/../other"))
            reject(try fixture(folder, extra: "Payload/App.app/link", symlink: true))
            reject(try fixture(folder, extra: "Payload/App.app/app"))
            var bytes = try fixture(folder)
            XCTAssertThrowsError(try Archive.prepare(bytes, in: folder) { _ in false })
            let directory = Int(bytes.u32le(bytes.count - 6))
            let size = directory + 24
            bytes.replaceSubrange(size..<size+4, with: [0, 0, 0, 4])
            reject(bytes)
            bytes.replaceSubrange(size..<size+4, with: [1, 0, 0, 0])
            reject(bytes)
        }
    }
}
