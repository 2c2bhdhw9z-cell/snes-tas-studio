import Foundation
import SignKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Combine)
import Combine
#endif

/// Keep only the most recent successful response per subscription. Cache files are
/// disposable, outside state.json and addressed by subscription UUID, not a feed URL.
actor SourceCache {
    private let directory: URL

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SourceCatalogs", isDirectory: true)) {
        self.directory = directory
    }

    func data(for id: UUID) -> Data? {
        try? Data(contentsOf: directory.appendingPathComponent(id.uuidString), options: .mappedIfSafe)
    }

    func store(_ data: Data, for id: UUID) {
        guard !Task.isCancelled else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(to: directory.appendingPathComponent(id.uuidString), options: .atomic)
    }

    func remove(_ ids: Set<UUID>) {
        for id in ids { try? FileManager.default.removeItem(at: directory.appendingPathComponent(id.uuidString)) }
    }
}

/// Only job bookkeeping and publication belong on the main actor. No view owns a
/// network request, so switching tabs neither starts a refresh nor restarts one.
@MainActor
final class SourceLoader: ObservableObject {
    @Published private(set) var feeds: [UUID: SourceFeed] = [:]
    @Published private(set) var loading: Set<UUID> = []
    @Published private(set) var failures: [UUID: String] = [:]
    @Published var downloadProgress: Double?
    @Published var downloadName: String?

    typealias Fetch = @Sendable (URL) async throws -> Data
    private let fetch: Fetch
    private let isSaved: @MainActor (Source) -> Bool
    private let cache: SourceCache
    private var jobs: [UUID: Task<Void, Never>] = [:]
    private var restoreTask: Task<Void, Never>?
    private var backgroundOnly: Set<UUID> = []

    init(cache: SourceCache = SourceCache(), isSaved: @escaping @MainActor (Source) -> Bool,
         fetch: @escaping Fetch = { url in
             var request = URLRequest(url: url, timeoutInterval: 30)
             request.setValue("Signer", forHTTPHeaderField: "User-Agent")
             let (data, response) = try await URLSession.shared.data(for: request)
             if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                 throw SignKitError.io("the source answered with code \(http.statusCode)")
             }
             return data
         }) {
        self.cache = cache
        self.isSaved = isSaved
        self.fetch = fetch
    }

    /// One lookup per feed, never a scan of all the apps. Removing a source also
    /// removes its offers immediately and exposes the next best version.
    func update(for app: LibraryApp) -> SourceApp? {
        var best: SourceApp?
        for feed in feeds.values {
            guard let offer = feed.offer(for: app.bundleID),
                  Version.isNewer(offer.version, than: best?.version ?? app.version) else { continue }
            best = offer
        }
        return best
    }

    func evict(_ ids: Set<UUID>) {
        for id in ids {
            jobs.removeValue(forKey: id)?.cancel()
            feeds[id] = nil
            failures[id] = nil
        }
        backgroundOnly.subtract(ids)
        loading.subtract(ids)
        Task { await cache.remove(ids) }
    }

    /// Launch is disk-only. Skip missing/purged entries; never turn a cache miss
    /// into a network request. A manual refresh that finishes first always wins.
    func restore(_ sources: [Source]) async {
        if let restoreTask { return await restoreTask.value }
        let work = Task(priority: .utility) {
            for source in sources where feeds[source.id] == nil && isSaved(source) {
                guard let data = await cache.data(for: source.id),
                      let feed = try? await Self.parse(data, url: source.url),
                      feeds[source.id] == nil, isSaved(source) else { continue }
                feeds[source.id] = feed
            }
        }
        restoreTask = work
        await work.value
    }

    private nonisolated static func parse(_ data: Data, url: URL) async throws -> SourceFeed {
        try SourceFeed.parse(data, from: url)
    }

    func refresh(_ source: Source) async { await refreshAll([source]) }

    /// Reserve the entire batch before suspending, including sources waiting for
    /// a slot. Overlapping pulls/Shortcuts join the same work rather than fetching
    /// the tail of a large list twice. Limit each batch to three concurrent feeds.
    func refreshAll(_ sources: [Source], inBackground: Bool = false) async {
        guard !Task.isCancelled else { return }
        var waiting: [Task<Void, Never>] = []
        var started: [Task<Void, Never>] = []
        for source in sources where isSaved(source) {
            if let active = jobs[source.id] {
                if !inBackground { backgroundOnly.remove(source.id) }
                waiting.append(active)
                continue
            }
            let previous = started.count >= 3 ? started[started.count - 3] : nil
            let task = Task(priority: .utility) {
                await previous?.value
                defer {
                    self.backgroundOnly.remove(source.id)
                    self.jobs[source.id] = nil
                    if self.loading.contains(source.id) { self.loading.remove(source.id) }
                }
                guard !Task.isCancelled, self.isSaved(source) else { return }
                do {
                    let data = try await self.fetch(source.url)
                    let feed = try await Self.parse(data, url: source.url)
                    try Task.checkCancellation()
                    guard self.isSaved(source) else { return }
                    if self.failures[source.id] != nil { self.failures[source.id] = nil }
                    self.feeds[source.id] = feed
                    await self.cache.store(data, for: source.id)
                } catch {
                    guard !Task.isCancelled, self.isSaved(source) else { return }
                    self.failures[source.id] = (error as? SignKitError)?.description ?? error.localizedDescription
                }
            }
            if inBackground { backgroundOnly.insert(source.id) }
            jobs[source.id] = task
            started.append(task)
            waiting.append(task)
        }
        if !started.isEmpty { loading.formUnion(jobs.keys) }
        // Foreground jobs belong to the loader, not the lifetime of a tab.
        for job in waiting { await job.value }
    }

    /// A foreground pull may have joined a background check. Don't cancel it
    /// just because iOS ended the background task or the setting changed.
    func cancelBackgroundChecks() {
        for id in backgroundOnly { jobs[id]?.cancel() }
    }
}
