import Foundation

enum Failure: Error {
    case configuration, telegram, rejected, tooLarge
    case retry(Int)
}

enum Limits {
    static let input = 20_000_000
    static let output = 50_000_000
    static let window: Int64 = 120
}

struct Update: Decodable {
    let update_id: Int64
    let message: Message?

    struct Message: Decodable {
        struct Chat: Decodable { let id: Int64; let type: String }
        struct User: Decodable { let id: Int64; let is_bot: Bool }
        let message_id: Int64
        let date: Int64
        let chat: Chat
        let from: User?
        let text: String?
        let document: Document?
        let caption: String?
        // Presence, not the contents, is all that matters for these fields.
        struct Marker: Decodable {}
        let forward_origin, forward_from, forward_from_chat, forward_date: Marker?
        let forward_sender_name, sender_chat, via_bot, media_group_id: Marker?
        let business_connection_id, sender_business_bot, is_automatic_forward: Marker?

        var isDirect: Bool {
            forward_origin == nil && forward_from == nil && forward_from_chat == nil &&
            forward_date == nil && forward_sender_name == nil && sender_chat == nil &&
            via_bot == nil && media_group_id == nil && business_connection_id == nil &&
            sender_business_bot == nil && is_automatic_forward == nil
        }
    }
}

struct Document: Decodable {
    let file_id: String
    let file_unique_id: String
    let file_name: String?
    let file_size: Int?

    var accepted: Bool {
        guard let size = file_size, (1...Limits.input).contains(size), let name = file_name,
              (5...255).contains(name.utf8.count), name.lowercased().hasSuffix(".ipa"),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              !name.contains("/"), !name.contains("\\"), !name.contains("..") else { return false }
        return (1...512).contains(file_unique_id.utf8.count) && file_id.wholeMatch(of: #/[A-Za-z0-9_-]{1,512}/#) != nil
    }
}

struct Receipt: Decodable {
    let message_id: Int64
    let date: Int64
}

protocol Messaging {
    func poll(offset: Int64) async throws -> [Update]
    @discardableResult func reply(_ text: String) async throws -> Receipt
    func download(_ doc: Document) async throws -> Data
    func deliver(_ data: Data) async throws
}

protocol Signing {
    func status(check: Bool) throws -> String
    func sign(_ input: Data) throws -> Data
}

/// One loop, one pending consent prompt. No detached jobs or persistent chat history.
final class Bot {
    private let owner: Int64
    private let api: Messaging
    private let signer: Signing
    private var pending: Receipt?
    private var offset: Int64 = -1
    private var lastUpdate: Int64?
    private var reportRateLimit = false

    init(owner: Int64, api: Messaging, signer: Signing) {
        self.owner = owner
        self.api = api
        self.signer = signer
    }

    func next(now: () -> Int64 = { Int64(Date().timeIntervalSince1970) }) async throws {
        if reportRateLimit {
            try await api.reply("Telegram limited the previous signing request. Check for delivery before starting a new request.")
            reportRateLimit = false
        }
        // Telegram may randomize the next update ID after a quiet week. Drop
        // the high-water mark well after queued updates expire (24 hours).
        if let lastUpdate, now() - lastUpdate >= 6 * 86_400 {
            offset = 0
            self.lastUpdate = nil
            pending = nil
        }
        let updates = try await api.poll(offset: offset)
        // A negative offset fetches the last queued update, forgetting earlier ones.
        // Discard that last update too: never replay queued consent after a restart.
        let starting = offset == -1
        if starting { offset = 0 }
        for update in updates {
            guard update.update_id >= offset, update.update_id < Int64.max else { continue }
            offset = update.update_id + 1
            lastUpdate = now()
            guard !starting, let m = update.message, m.chat.type == "private",
                  m.chat.id == owner, m.from?.id == owner, m.from?.is_bot == false,
                  m.message_id > 0 else { continue }
            let intent = pending
            pending = nil
            let time = now()
            guard m.isDirect, m.date >= time - Limits.window, m.date <= time + 5 else { continue }
            if let doc = m.document {
                guard let prompt = intent, m.message_id > prompt.message_id,
                      m.date >= prompt.date, prompt.date >= time - Limits.window,
                      m.date - prompt.date <= Limits.window, doc.accepted,
                      m.caption == "I own this IPA" else {
                    try await api.reply("Not signed. Choose Sign IPA first, then follow the prompt.")
                    continue
                }
                try await process(doc)
                continue
            }
            switch m.text {
            case "Sign IPA":
                pending = try await api.reply("Telegram receives both files. The signed IPA embeds your provisioning profile (possibly device IDs) and public certificates. To consent, send one trusted .ipa you own (≤20 MB) within 2 minutes, captioned exactly: I own this IPA\nOr /cancel. Never send signing credentials.")
            case "My Certificate", "Check P12":
                let result = (try? signer.status(check: m.text == "Check P12")) ?? "Host identity unavailable or no longer valid."
                try await api.reply(result)
            case "Settings":
                try await api.reply("Owner only · 20 MB in / 50 MB out · original bundle ID and device restrictions · host-managed settings only. /cancel clears a pending prompt.")
            case "/cancel": try await api.reply("Pending request cleared.")
            default: try await api.reply("Private IPA signer. Choose an action. Never send keys, passwords, certificates or profiles here.")
            }
        }
    }

    private func process(_ doc: Document) async throws {
        do {
            let input = try await api.download(doc)
            guard input.count == doc.file_size else { throw Failure.rejected }
            let output = try signer.sign(input)
            guard (1...Limits.output).contains(output.count) else { throw Failure.tooLarge }
            try await api.deliver(output)
        } catch Failure.retry(let seconds) {
            // run() waits before the next poll. Never retry the signing job itself.
            reportRateLimit = true
            throw Failure.retry(seconds)
        } catch Failure.tooLarge {
            try await api.reply("File exceeds the supported size. No file returned.")
        } catch {
            try await api.reply("Could not complete the request. Check file, profile compatibility and host status. Start again to retry.")
        }
    }

    func run() async {
        var delay = 1
        while !Task.isCancelled {
            do {
                try await next()
                delay = 1
            } catch {
                pending = nil
                var wait = delay
                if case Failure.retry(let seconds) = error { wait = max(wait, min(seconds, 86400)) }
                try? await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000_000)
                delay = min(60, delay * 2)
            }
        }
    }
}
