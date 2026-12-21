import Foundation
import SignKit

extension SourceLoader {
    static let shared = SourceLoader(isSaved: { source in
        Store.shared.sources.contains { $0.id == source.id && $0.url == source.url }
    })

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
        NotificationCenter.default.post(name: .filesChanged, object: nil)
        let info = try await Task.detached(priority: .userInitiated) {
            try SigningRunner.readApp(named)
        }.value
        return SigningRunner.addToLibrary(named, info: info, source: app)
    }
}
