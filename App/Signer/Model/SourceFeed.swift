import Foundation
import SignKit

/// One app offered by a source.
struct SourceApp: Identifiable, Hashable, Sendable {
    // Unique even for multiple releases of the same bundle in one catalog.
    let id: Int
    var name: String
    var bundleID: String
    var version: String
    // Only App Details needs a date. Don't construct thousands of formatters on refresh.
    var dateText: String?
    var versionDate: Date? { dateText.flatMap(SourceFeed.date(from:)) }
    var developer: String?
    /// Which repository offered it, filled in when a source is read.
    var sourceName: String? = nil
    var sourceURL: URL? = nil
    var summary: String?
    var fullDescription: String?
    var iconURL: URL?
    var downloadURL: URL?
    var size: Int?
    var screenshots: [URL] = []
    /// What changed in this version. AltStore puts it in the version entry, ESign sources in
    /// `versionDescription` at the top of the app.
    var whatsNew: String?

    var sizeText: String? {
        size.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) }
    }
}

/// A source's contents, once read.
struct SourceFeed: Sendable {
    var name: String
    var identifier: String?
    var iconURL: URL?
    let apps: [SourceApp]
    let newsCount: Int
    let revision = UUID()
    // Index a feed once, not every time another source finishes or is removed.
    // Store offsets instead of a second copy of each large app record.
    private let newest: [String: Int]
    var hasDownloads: Bool { !newest.isEmpty }

    func offer(for bundleID: String) -> SourceApp? {
        newest[bundleID].map { apps[$0] }
    }

    /// Called on the catalog worker. Both the older bare array and the
    /// AltStore-style object share the same conversion and indexing pass.
    static func parse(_ data: Data, from url: URL) throws -> SourceFeed {
        try Task.checkCancellation()
        let object = try JSONSerialization.jsonObject(with: data)
        let root = object as? [String: Any]
        let rows: [[String: Any]]
        if let root {
            rows = (root["apps"] as? [[String: Any]])
                ?? (root["data"] as? [[String: Any]])
                ?? (root["packages"] as? [[String: Any]]) ?? []
        } else if let array = object as? [[String: Any]] {
            rows = array
        } else {
            throw SignKitError.malformed("that source did not send a list we can read")
        }
        let name = (root?["name"] as? String) ?? (root?["title"] as? String) ?? url.host ?? "Source"
        let icon = (root?["iconURL"] as? String) ?? (root?["icon"] as? String)
        var apps: [SourceApp] = []
        var index: [String: Int] = [:]
        apps.reserveCapacity(rows.count)
        for (offset, row) in rows.enumerated() {
            if offset.isMultiple(of: 128) { try Task.checkCancellation() }
            guard var app = app(from: row, id: offset) else { continue }
            app.sourceName = name
            app.sourceURL = url
            apps.append(app)
            guard app.downloadURL != nil else { continue }
            if let i = index[app.bundleID], !Version.isNewer(app.version, than: apps[i].version) { continue }
            index[app.bundleID] = apps.count - 1
        }
        guard !apps.isEmpty || (root == nil && rows.isEmpty) else {
            throw SignKitError.malformed("that source has no apps in it")
        }
        return SourceFeed(name: name, identifier: root?["identifier"] as? String,
                          iconURL: icon.flatMap(URL.init(string:)), apps: apps,
                          newsCount: (root?["news"] as? [Any])?.count ?? 0, newest: index)
    }

    /// Nonisolated async work stays off the UI executor. Empty searches share the array.
    func matches(_ query: String) async throws -> [SourceApp] {
        guard !query.isEmpty else { return apps }
        return try apps.filter { app in
            try Task.checkCancellation()
            return app.name.localizedCaseInsensitiveContains(query)
                || app.bundleID.localizedCaseInsensitiveContains(query)
                || app.developer?.localizedCaseInsensitiveContains(query) == true
        }
    }

    private static func app(from dict: [String: Any], id: Int) -> SourceApp? {
        // Newer sources put the download details in a "versions" list, newest first.
        let versions = dict["versions"] as? [[String: Any]] ?? []
        let newest = versions.first

        let name = (dict["name"] as? String) ?? (dict["displayName"] as? String)
        let bundleID = (dict["bundleIdentifier"] as? String) ?? (dict["bundleID"] as? String)
            ?? (dict["identifier"] as? String)
        guard let name, let bundleID else { return nil }

        let download = (newest?["downloadURL"] as? String) ?? (dict["downloadURL"] as? String)
            ?? (dict["url"] as? String)
        // Most feeds send a number; some send it as text.
        let size = (newest?["size"] as? Int) ?? (dict["size"] as? Int)
            ?? (newest?["size"] as? String).flatMap(Int.init)
            ?? (dict["size"] as? String).flatMap(Int.init)
        let version = (newest?["version"] as? String) ?? (dict["version"] as? String) ?? ""
        let dateText = (newest?["date"] as? String) ?? (dict["versionDate"] as? String)
        let whatsNew = (newest?["localizedDescription"] as? String)
            ?? (dict["versionDescription"] as? String)

        return SourceApp(
            id: id,
            name: name,
            bundleID: bundleID,
            version: version,
            dateText: dateText,
            developer: (dict["developerName"] as? String) ?? (dict["developer"] as? String),
            summary: (dict["subtitle"] as? String) ?? (dict["localizedDescription"] as? String)?
                .split(separator: "\n", maxSplits: 1).first.map(String.init),
            fullDescription: (dict["localizedDescription"] as? String) ?? (dict["description"] as? String),
            iconURL: ((dict["iconURL"] as? String) ?? (dict["icon"] as? String)).flatMap(URL.init(string:)),
            downloadURL: download.flatMap { address in
                guard let url = URL(string: address), let scheme = url.scheme?.lowercased(),
                      scheme == "https" || scheme == "http", url.host?.isEmpty == false else { return nil }
                return url
            },
            size: size,
            screenshots: screenshots(dict),
            whatsNew: whatsNew
        )
    }

    static func screenshots(_ dict: [String: Any]) -> [URL] {
        if let list = dict["screenshotURLs"] as? [String] {
            return list.compactMap(URL.init(string:))
        }
        if let list = dict["screenshots"] as? [String] {
            return list.compactMap(URL.init(string:))
        }
        if let list = dict["screenshots"] as? [[String: Any]] {
            return list.compactMap { ($0["imageURL"] as? String).flatMap(URL.init(string:)) }
        }
        if let byDevice = dict["screenshots"] as? [String: Any],
           let iphone = byDevice["iphone"] as? [[String: Any]] {
            return iphone.compactMap { ($0["imageURL"] as? String).flatMap(URL.init(string:)) }
        }
        return []
    }

    static func date(from text: String) -> Date? {
        let iso = ISO8601DateFormatter()
        if let d = iso.date(from: text) { return d }
        iso.formatOptions = [.withFullDate]
        if let d = iso.date(from: text) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd", "yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd HH:mm:ss"] {
            f.dateFormat = format
            if let d = f.date(from: text) { return d }
        }
        return nil
    }
}
