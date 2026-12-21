// Offline integration check using the real loader, cache, parser and version comparison.
import Foundation
#if !canImport(Combine)
// The command-line Linux build only needs value storage, not SwiftUI observations.
protocol ObservableObject: AnyObject {}
@propertyWrapper struct Published<Value> { var wrappedValue: Value }
#endif

private actor Fixture {
    let large: Data
    var hits: [URL: Int] = [:]
    var broken = false
    var held = false

    init(large: Data) { self.large = large }
    func setBroken(_ value: Bool) { broken = value }
    func hold(_ value: Bool) { held = value }
    func fetch(_ url: URL) async throws -> Data {
        hits[url, default: 0] += 1
        while held { try await Task.sleep(nanoseconds: 2_000_000) }
        if broken { return Data(#"[{"not":"an app"}]"#.utf8) }
        if url.lastPathComponent == "big" { return large }
        return Data(#"[{"name":"Other","bundleID":"test.0","version":"1.9","url":"https://example.invalid/app"}]"#.utf8)
    }
}

@main struct CheckSources {
    static func source(_ name: String) -> Source {
        Source(id: UUID(), url: URL(string: "https://example.invalid/\(name)")!, name: name)
    }

    @MainActor static func main() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let cache = SourceCache(directory: folder)
        let big = source("big")
        let other = source("other")
        var saved = [big, other]
        let rows = (0..<10_995).map { index -> [String: Any] in
            ["name": "App \(index)", "bundleIdentifier": "test.\(index)", "developerName": "Studio \(index)",
             "versions": [["version": "1.10", "date": "2026-07-20T15:32:45Z", "downloadURL": "https://example.invalid/\(index).ipa"]]]
        }
        let data = try JSONSerialization.data(withJSONObject: ["apps": rows, "name": "Large"] as [String: Any])
        let network = Fixture(large: data)
        func newLoader() -> SourceLoader {
            SourceLoader(cache: cache, isSaved: { saved.contains($0) }, fetch: { try await network.fetch($0) })
        }
        let loader = newLoader()
        // A missing cache and repeated appearances are not permission to use the network.
        for _ in 0..<5 { await loader.restore(saved) }
        let coldHits = await network.hits
        precondition(coldHits.isEmpty && loader.feeds.isEmpty)
        await network.hold(true)
        let first = Task { await loader.refreshAll(saved) }
        while loader.loading.isEmpty { await Task.yield() }
        let joined = Task { await loader.refreshAll(saved) }
        first.cancel() // a disappearing tab must not cancel shared work
        await Task.yield()
        await network.hold(false)
        var ticks = 0
        let start = Date()
        while loader.feeds[big.id] == nil && loader.loading.contains(big.id) {
            try await Task.sleep(nanoseconds: 2_000_000)
            ticks += 1
        }
        await first.value
        await joined.value
        let hits = await network.hits
        precondition(hits == [big.url: 1, other.url: 1] && loader.loading.isEmpty)
        let catalog = loader.feeds[big.id]!
        precondition(ticks > 1 && catalog.apps.count == 10_995 && catalog.hasDownloads)
        print("10,995 apps: \(ticks) main-actor wakeups over \(Int(Date().timeIntervalSince(start) * 1000)) ms; one fetch per source")
        let results = try await catalog.matches("studio 10994")
        precondition(results.count == 1 && results.first?.name == "App 10994")
        precondition(results.first?.versionDate != nil && results.first?.sourceURL == big.url)
        let local = LibraryApp(id: UUID(), name: "Installed", bundleID: "test.0", version: "1.0", fileName: "test.ipa",
                               isSigned: false, added: Date(), bytes: 0)
        precondition(loader.update(for: local)?.version == "1.10")
        let duplicates = Data(#"[{"name":"a","bundleID":"x","version":"2","url":"https://example.invalid/a"},{"name":"b","bundleID":"x","version":"9"},{"name":"c","bundleID":"x","version":"2","url":"https://example.invalid/b"}]"#.utf8)
        let parsed = try SourceFeed.parse(duplicates, from: other.url)
        precondition(parsed.offer(for: "x")?.version == "2" && Set(parsed.apps.map(\.id)).count == 3)
        await network.setBroken(true)
        await loader.refresh(big)
        precondition(loader.failures[big.id] != nil && loader.feeds[big.id]?.revision == catalog.revision)
        let restored = newLoader()
        await restored.restore(saved)
        let afterRestore = await network.hits
        precondition(afterRestore[big.url] == 2 && afterRestore[other.url] == 1)
        precondition(restored.feeds[big.id]?.apps.count == 10_995)
        await network.setBroken(false)
        await network.hold(true)
        let pending = Task { await loader.refresh(big) }
        while loader.loading.isEmpty { await Task.yield() }
        saved.removeAll { $0 == big }
        loader.evict([big.id])
        await network.hold(false)
        await pending.value
        await loader.refresh(big)
        precondition(loader.feeds[big.id] == nil && loader.failures[big.id] == nil)
        precondition(loader.update(for: local)?.version == "1.9")
        await network.hold(true)
        let background = Task { await loader.refreshAll(saved, inBackground: true) }
        while loader.loading.isEmpty { await Task.yield() }
        loader.cancelBackgroundChecks()
        await background.value
        precondition(loader.loading.isEmpty && loader.failures.isEmpty)
        print("Search, versions, cancellation, offline restore, stale responses, eviction and fallback passed")
    }
}
