import Foundation
import SignKit

/// One app offered by a source.
struct SourceApp: Identifiable, Hashable {
    var id: String { bundleID + version }
    var name: String
    var bundleID: String
    var version: String
    var versionDate: Date?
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
struct SourceFeed {
    var name: String
    var identifier: String?
    var iconURL: URL?
    var apps: [SourceApp]
    var newsCount: Int = 0
    var hasDownloads: Bool { apps.contains { $0.downloadURL != nil } }

    /// Reads the shapes real sources come in: the AltStore/SideStore/Feather layout,
    /// a plain `apps` list, and the older flat array.
    static func parse(_ data: Data, from url: URL) throws -> SourceFeed {
        let object = try JSONSerialization.jsonObject(with: data)

        // A bare array of apps.
        if let array = object as? [[String: Any]] {
            return SourceFeed(name: url.host ?? "Source", identifier: nil, iconURL: nil,
                              apps: array.compactMap(app(from:)))
        }
        guard let root = object as? [String: Any] else {
            throw SignKitError.malformed("that source did not send a list we can read")
        }
        let appsRaw = (root["apps"] as? [[String: Any]])
            ?? (root["data"] as? [[String: Any]])
            ?? (root["packages"] as? [[String: Any]])
            ?? []
        let name = (root["name"] as? String) ?? (root["title"] as? String) ?? url.host ?? "Source"
        let icon = (root["iconURL"] as? String) ?? (root["icon"] as? String)
        let news = (root["news"] as? [[String: Any]])?.count ?? 0
        let apps = appsRaw.compactMap(app(from:))
        guard !apps.isEmpty else {
            throw SignKitError.malformed("that source has no apps in it")
        }
        return SourceFeed(name: name,
                          identifier: root["identifier"] as? String,
                          iconURL: icon.flatMap(URL.init(string:)),
                          apps: apps,
                          newsCount: news)
    }

    static func app(from dict: [String: Any]) -> SourceApp? {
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
            name: name,
            bundleID: bundleID,
            version: version,
            versionDate: dateText.flatMap(SourceFeed.date(from:)),
            developer: (dict["developerName"] as? String) ?? (dict["developer"] as? String),
            summary: (dict["subtitle"] as? String) ?? (dict["localizedDescription"] as? String)?
                .split(separator: "\n").first.map(String.init),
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

/// Fetches sources and downloads apps from them.
///
/// One shared instance, because My apps needs to know what the sources offer in order to say
/// an app has an update waiting, not just the Sources screen.
@MainActor
final class SourceLoader: ObservableObject {
    static let shared = SourceLoader()

    @Published var feeds: [UUID: SourceFeed] = [:]
    @Published var loading: Set<UUID> = []
    @Published var failures: [UUID: String] = [:]
    @Published var downloadProgress: Double?
    @Published var downloadName: String?
    /// The newest copy of each app ID across every source, ready to compare against My apps.
    @Published private(set) var offers: [String: SourceApp] = [:]

    /// The update waiting for an app, or nil when there is none. Matching is by app ID, which
    /// signing keeps as the app's own (26 October), so this lines up with what is installed.
    func update(for app: LibraryApp) -> SourceApp? {
        guard let offer = offers[app.bundleID], offer.downloadURL != nil else { return nil }
        return Version.isNewer(offer.version, than: app.version) ? offer : nil
    }

    /// The newest copy of this app already in My apps, if any.
    func installed(_ offer: SourceApp, in library: [LibraryApp]) -> LibraryApp? {
        library.filter { $0.bundleID == offer.bundleID }
            .max { Version.compare($0.version, $1.version) == .orderedAscending }
    }

    private func rebuildOffers() {
        var best: [String: SourceApp] = [:]
        for feed in feeds.values {
            for app in feed.apps where app.downloadURL != nil {
                if let have = best[app.bundleID],
                   !Version.isNewer(app.version, than: have.version) { continue }
                best[app.bundleID] = app
            }
        }
        offers = best
    }

    private var refreshTasks: [UUID: Task<(Data, URLResponse), Error>] = [:]

    func evict(_ ids: Set<UUID>) {
        for id in ids {
            refreshTasks.removeValue(forKey: id)?.cancel()
            feeds[id] = nil
            failures[id] = nil
        }
        loading.subtract(ids)
        rebuildOffers()
    }

    private func isSaved(_ source: Source) -> Bool {
        Store.shared.sources.contains { $0.id == source.id && $0.url == source.url }
    }

    func refresh(_ source: Source) async {
        // A refreshAll snapshot may still have removed sources waiting in line.
        guard !Task.isCancelled, isSaved(source), !loading.contains(source.id) else { return }
        var request = URLRequest(url: source.url)
        request.timeoutInterval = 30
        request.setValue("Signer", forHTTPHeaderField: "User-Agent")
        let task = Task { [request] in
            try Task.checkCancellation()
            return try await URLSession.shared.data(for: request)
        }
        refreshTasks[source.id] = task
        loading.insert(source.id)
        defer {
            refreshTasks[source.id] = nil
            loading.remove(source.id)
        }
        do {
            let (data, response) = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard !Task.isCancelled, isSaved(source) else { return }
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw SignKitError.io("the source answered with code \(http.statusCode)")
            }
            var feed = try SourceFeed.parse(data, from: source.url)
            // Stamp every app with where it came from, so My apps can say so later.
            let name = feed.name
            feed.apps = feed.apps.map { app in
                var stamped = app
                stamped.sourceName = name
                stamped.sourceURL = source.url
                return stamped
            }
            failures[source.id] = nil
            feeds[source.id] = feed
            rebuildOffers()
        } catch {
            guard isSaved(source), !Task.isCancelled else { return }
            failures[source.id] = (error as? SignKitError)?.description ?? error.localizedDescription
        }
    }

    func refreshAll(_ sources: [Source]) async {
        for source in sources {
            guard !Task.isCancelled else { return }
            await refresh(source)
        }
    }

    /// Downloads one app from a source straight into the library.
    func download(_ app: SourceApp) async throws -> LibraryApp {
        guard let url = app.downloadURL else {
            throw SignKitError.io("that app has no download link")
        }
        downloadName = app.name
        downloadProgress = 0
        defer { downloadProgress = nil; downloadName = nil }

        // Foundation streams this straight to a temporary file. Do not turn it into
        // Data — source apps can be several gigabytes.
        downloadProgress = 0.05
        let (temp, response) = try await URLSession.shared.download(from: url)
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw SignKitError.io("the download failed with code \(http.statusCode)")
        }
        downloadProgress = 0.9
        let clean = app.name.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let named = Paths.files.appendingPathComponent("\(clean)-\(UUID().uuidString.prefix(6)).ipa")
        try? FileManager.default.removeItem(at: named)
        // The system already downloaded to a file in our sandbox; moving it into the
        // File tab is instant and never creates a second multi-gigabyte copy.
        try FileManager.default.moveItem(at: temp, to: named)
        downloadProgress = 1
        var imported = try SigningRunner.importIPA(named)
        // Remember which repository it came from (shown in My apps).
        imported.sourceName = app.sourceName
        imported.sourceURL = app.sourceURL
        Store.shared.addToLibrary(imported)
        return imported
    }
}
