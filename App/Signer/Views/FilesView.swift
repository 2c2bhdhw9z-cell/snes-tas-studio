import SwiftUI
import UniformTypeIdentifiers
import SignKit

/// The File list: everything sitting in Signer's own folder, with search.
/// Tap a file and import it right there — no forms, no pickers.
///
/// Files get here from the iPhone Files app (Signer shows up as a folder there),
/// from Safari with "Open in Signer", or from the share sheet.
struct FilesView: View {
    @EnvironmentObject var store: Store
    @State private var directory: URL = Paths.files
    @State private var entries: [FileEntry] = []
    @State private var search = ""
    @State private var chosen: FileEntry?
    @State private var viewing: FileEntry?
    @State private var hexing: FileEntry?
    @State private var banner: String?
    @State private var bannerIsError = false
    // Choosing several files at once. Picking is kept by path rather than by position, so a
    // folder list that changes under it (a delete, a reload, the search box) never picks the
    // wrong file.
    @State private var selecting = false
    @State private var picked: Set<String> = []
    @State private var confirmingDelete = false
    @State private var sort = Sort.name
    @State private var loading = true
    @State private var reading: String?
    @State private var reloadID = UUID()

    enum Sort: String, CaseIterable {
        case name = "Name", date = "Date Modified", size = "Size"
    }

    var shown: [FileEntry] {
        let result = search.isEmpty ? entries : entries.filter { $0.name.localizedStandardContains(search) }
        guard sort != .name else { return result }
        return result.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            if sort == .date { return (a.modified ?? .distantPast) > (b.modified ?? .distantPast) }
            return a.bytes > b.bytes
        }
    }

    /// The files that are picked right now, in the order they appear.
    var chosenFiles: [FileEntry] {
        shown.picked(picked)
    }

    var pickedFolders: Int {
        chosenFiles.filter(\.isDirectory).count
    }

    var body: some View {
        NavigationStack {
            browser(shown)
                .signerList()
                .searchable(text: $search, prompt: "Search this folder")
                .navigationTitle(directory == Paths.files ? "Files" : directory.lastPathComponent)
                .toolbar { toolbar }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    VStack(spacing: 0) {
                        if let reading {
                            HStack(spacing: 12) {
                                ProgressView()
                                Text("Reading \(reading)…").font(.subheadline).lineLimit(2)
                            }.actionDock()
                        }
                        Notice(text: $banner, isError: bannerIsError)
                        if selecting {
                            SelectionBar(count: chosenFiles.count, unit: "file",
                                         allOn: !shown.isEmpty && shown.allSatisfy { picked.contains($0.id) },
                                         selectAll: selectAll, delete: { confirmDelete() })
                        }
                    }
                }
                .alert(deleteTitle, isPresented: $confirmingDelete) {
                    Button("Delete", role: .destructive) { delete(chosenFiles) }
                    Button("Cancel", role: .cancel) { if !selecting { picked.removeAll() } }
                } message: {
                    Text(deleteMessage)
                }
                .refreshable { reload() }
                .onAppear { reload() }
                .onReceive(NotificationCenter.default.publisher(for: .filesChanged)) { _ in reload() }
                .onChange(of: search) { _ in picked.removeAll() }
                // Tapping a file: the same short menu ESign shows.
                .confirmationDialog(chosen?.name ?? "", isPresented: Binding(
                    get: { chosen != nil }, set: { if !$0 { chosen = nil } }), titleVisibility: .visible) {
                    if let entry = chosen {
                        switch entry.kind {
                        case .p12:
                            Button("Import Certificate") {
                                ImportCoordinator.shared.password = ""
                                ImportCoordinator.shared.pendingCertificate = entry.url
                            }
                        case .profile:
                            Button("Import Profile") { ImportCoordinator.shared.take([entry.url]) }
                        case .ipa:
                            Button("Sign App") { addToLibrary(entry, thenSign: true) }
                            Button("Add to My Apps") { addToLibrary(entry, thenSign: false) }
                        case .pairing:
                            Button("Use as Pairing File") { takePairingFile(entry) }
                        case .other:
                            EmptyView()
                        }
                        Button("View") { viewing = entry }
                        Button("View Hex") { hexing = entry }
                        Button("Delete", role: .destructive) {
                            askToDelete(entry)
                        }
                        Button("Cancel", role: .cancel) {}
                    }
                }
                .sheet(item: $viewing) { (entry: FileEntry) in
                    FileViewer(entry: entry, hex: false)
                }
                .sheet(item: $hexing) { (entry: FileEntry) in
                    FileViewer(entry: entry, hex: true)
                }
        }
    }

    private func browser(_ files: [FileEntry]) -> some View {
        List {
            if entries.isEmpty && loading {
                ProgressView().frame(maxWidth: .infinity).padding().bareRow()
            } else if entries.isEmpty && directory == Paths.files {
                StartPanel(symbol: "folder.fill", title: "Bring files into Signer",
                           detail: "Import apps, certificates and profiles, or save them to the Signer folder in the Files app.",
                           actionTitle: "Import Files", actionSymbol: "tray.and.arrow.down.fill", action: importFiles)
                    .bareRow()
            } else if entries.isEmpty {
                EmptyMessage(symbol: "folder", title: "Empty folder",
                             detail: "Use the back arrow to return to the parent folder.")
            } else if files.isEmpty {
                EmptyMessage(symbol: "magnifyingglass", title: "No matching files",
                             detail: "Try another name or file extension.")
            } else {
                Section {
                    ForEach(files) { entry in
                        Button {
                            if selecting { toggle(entry) }
                            else if entry.isDirectory { open(entry.url) }
                            else { chosen = entry }
                        } label: {
                            HStack(spacing: 10) {
                                if selecting { SelectionCheck(isOn: picked.contains(entry.id)) }
                                FileRow(entry: entry, selecting: selecting)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(reading != nil)
                        .accessibilityAddTraits(selecting && picked.contains(entry.id) ? .isSelected : [])
                        .swipeActions(allowsFullSwipe: false) {
                            if !selecting && reading == nil {
                                Button(role: .destructive) { askToDelete(entry) } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text(files.count == 1 ? "1 item" : "\(files.count) items")
                        Spacer()
                        Menu {
                            Picker("Sort by", selection: $sort) {
                                ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                            }
                        } label: { Label(sort.rawValue, systemImage: "arrow.up.arrow.down") }
                        .accessibilityLabel("Sort by \(sort.rawValue)")
                    }
                    .font(.subheadline.weight(.medium)).textCase(nil)
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if directory != Paths.files && !selecting {
            ToolbarItem(placement: .navigationBarLeading) {
                Button { open(directory.deletingLastPathComponent()) } label: {
                    Label("Up one folder", systemImage: "chevron.backward")
                }
            }
        }
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            if !entries.isEmpty || selecting {
                Button(selecting ? "Done" : "Select") {
                    if selecting { stopSelecting() } else { selecting = true }
                }.disabled(reading != nil)
            }
            if !selecting {
                Button(action: importFiles) {
                    Label("Import files", systemImage: "plus.circle.fill").font(.title2)
                }
            }
        }
    }

    private func importFiles() {
        DocumentPicker.present { urls in
            guard !urls.isEmpty else { return }
            // Imports land in Documents, not the subfolder we might be browsing.
            open(Paths.files)
            ImportCoordinator.shared.take(urls)
        }
    }

    private func open(_ folder: URL) {
        search = ""
        directory = folder
        entries = []
        reload()
    }

    private func askToDelete(_ entry: FileEntry) {
        picked = [entry.id]
        confirmingDelete = true
    }

    // MARK: - choosing several

    func toggle(_ entry: FileEntry) {
        if picked.contains(entry.id) { picked.remove(entry.id) } else { picked.insert(entry.id) }
    }

    func stopSelecting() {
        selecting = false
        picked = []
    }

    /// Picks every row on screen. Folders are included: a folder is one thing on this list, and
    /// deleting it takes what is inside with it, which the confirm says out loud.
    func selectAll() {
        if !shown.isEmpty, shown.allSatisfy({ picked.contains($0.id) }) {
            picked = []
            return
        }
        picked = Set(shown.map(\.id))
    }

    var deleteTitle: String {
        if chosenFiles.isEmpty { return "Delete?" }
        if chosenFiles.count == 1 {
            return "Delete \(chosenFiles[0].name)?"
        }
        return "Delete \(chosenFiles.count) items?"
    }

    var deleteMessage: String {
        let message = pickedFolders > 0
            ? "This permanently deletes the selected items and everything inside the selected folders."
            : "This permanently deletes the selected files from this device."
        return message + " Any references to them in My Apps will also be removed."
    }

    func confirmDelete() {
        guard !chosenFiles.isEmpty else { return }
        confirmingDelete = true
    }

    /// Deletes the rows given, folders and everything inside them included. Anything the
    /// library points at loses its entry as well, so My Apps never ends up listing an app
    /// whose file has gone.
    func delete(_ list: [FileEntry]) {
        let fm = FileManager.default
        var removed = 0
        for entry in list {
            let inside = fm.enumerator(at: entry.url, includingPropertiesForKeys: nil)?
                .allObjects as? [URL] ?? []
            let paths = Set([entry.url] + inside)
            // A library entry can point at a file inside a folder as well as at the folder.
            if (try? fm.removeItem(at: entry.url)) != nil {
                store.library.removeAll { paths.contains($0.fileURL.standardizedFileURL) }
                removed += 1
            }
        }
        if removed > 0 {
            store.save()
            stopSelecting()
            show("Deleted \(removed) item" + (removed == 1 ? "" : "s"))
        }
        if removed < list.count { show("Some files couldn’t be deleted.", error: true) }
        reload()
    }

    // MARK: - doing things

    /// Listing a folder means asking iOS about every file in it, and counting what is inside
    /// every folder in it. Off the main thread, so a folder with hundreds of files does not
    /// freeze the screen while it is read.
    func reload() {
        let folder = directory
        let token = UUID()
        reloadID = token
        loading = true
        Task { @MainActor in
            let found = await Task.detached(priority: .userInitiated) {
                FileEntry.list(in: folder)
            }.value
            guard reloadID == token else { return }
            loading = false
            entries = found
            if found.isEmpty { stopSelecting() }
            // A file deleted elsewhere (or by another app through the Files app) should not
            // stay picked and quietly fail later.
            picked.formIntersection(found.map(\.id))
        }
    }

    func show(_ text: String, error: Bool = false) {
        banner = text
        bannerIsError = error
    }

    /// Keeps a pairing file for installing the way SideStore does (Settings, Pairing file).
    func takePairingFile(_ entry: FileEntry) {
        do {
            let data = try Data(contentsOf: entry.url)
            let pairing = try PairingFile(data: data)
            try FileManager.default.createDirectory(at: Paths.root, withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: DeviceInstaller.pairingURL)
            try data.write(to: DeviceInstaller.pairingURL)
            UserDefaults.standard.set(entry.name, forKey: DeviceInstaller.fileKey)
            show(pairing.udid == nil ? "Pairing file kept" : "Pairing file kept for \(pairing.udid ?? "")")
        } catch let e as SignKitError {
            show(e.description, error: true)
        } catch {
            show(error.localizedDescription, error: true)
        }
    }

    func addToLibrary(_ entry: FileEntry, thenSign: Bool) {
        // Reading the app (and its icon catalogue) blocked the list for seconds on a big one.
        guard reading == nil else { return }
        reading = entry.name
        Task { @MainActor in
            defer { reading = nil }
            // `importIPA` touches the store, so it runs here, but the heavy read inside it is
            // what took the time; the work is handed to a background task for that part.
            let result = await Task.detached(priority: .userInitiated) {
                Result { try SigningRunner.readApp(entry.url) }
            }.value
            switch result {
            case .success(let info):
                let app = SigningRunner.addToLibrary(entry.url, info: info)
                if thenSign { NotificationCenter.default.post(name: .signThisApp, object: app.id) }
                else { show("Added to My Apps") }
            case .failure(let error):
                show((error as? SignKitError)?.description ?? error.localizedDescription, error: true)
            }
        }
    }
}

extension Notification.Name {
    static let signThisApp = Notification.Name("signThisApp")
    static let filesChanged = Notification.Name("filesChanged")
}

/// One row in the file list.
struct FileEntry: Identifiable, Hashable {
    enum Kind { case p12, profile, ipa, pairing, other }

    var id: String { url.path }
    let url: URL
    let isDirectory: Bool
    let bytes: Int
    let modified: Date?
    let childCount: Int

    var name: String { url.lastPathComponent }

    var kind: Kind {
        switch url.pathExtension.lowercased() {
        case "p12", "pfx": return .p12
        case "mobileprovision", "provisionprofile": return .profile
        case "ipa": return .ipa
        // A pairing file: what a computer keeps after this phone has trusted it.
        case "plist", "mobiledevicepairing", "pairing": return .pairing
        default: return .other
        }
    }

    var detail: String {
        if isDirectory { return "\(childCount) Item" + (childCount == 1 ? "" : "s") }
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        guard let modified else { return size }
        return "\(size) · \(modified.formatted(date: .abbreviated, time: .shortened))"
    }

    static func list(in directory: URL) -> [FileEntry] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(at: directory,
                                                      includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey,
                                                                                   .contentModificationDateKey],
                                                      options: [.skipsHiddenFiles]) else { return [] }
        let entries = names.map { url -> FileEntry in
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey,
                                                           .contentModificationDateKey])
            let isDir = values?.isDirectory ?? false
            let count = isDir
                ? ((try? fm.contentsOfDirectory(atPath: url.path))?.count ?? 0)
                : 0
            return FileEntry(url: url, isDirectory: isDir,
                             bytes: values?.fileSize ?? 0,
                             modified: values?.contentModificationDate,
                             childCount: count)
        }
        return entries.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
    }
}

struct FileRow: View {
    let entry: FileEntry

    let selecting: Bool

    var body: some View {
        HStack(spacing: 12) {
            SymbolTile(symbol: icon, color: color, size: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.name).font(.body.weight(.medium)).lineLimit(2).truncationMode(.middle)
                Text(entry.detail).font(.caption).foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            if !selecting {
                Image(systemName: entry.isDirectory ? "chevron.right" : "ellipsis.circle")
                    .foregroundStyle(.secondary).accessibilityHidden(true)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    var color: Color {
        if entry.isDirectory { return Ink.accent }
        switch entry.kind {
        case .p12: return Ink.warning
        case .profile: return Ink.good
        case .ipa: return .purple
        case .pairing: return .teal
        case .other: return .secondary
        }
    }

    var icon: String {
        if entry.isDirectory { return "folder.fill" }
        switch entry.kind {
        case .p12: return "key.fill"
        case .profile: return "doc.badge.gearshape"
        case .ipa: return "square.grid.2x2.fill"
        case .pairing: return "iphone"
        case .other: return "doc"
        }
    }
}

/// Looks inside a file: the useful details, the text, or the raw bytes.
///
/// Reading happens once, off the main thread. It used to happen inside `body`, which SwiftUI
/// runs again at will: opening a 4 GB app meant unpacking its Info.plist on the main thread
/// every redraw, and the hex view re-read 64 KB off disk each time.
struct FileViewer: View {
    @Environment(\.dismiss) var dismiss
    let entry: FileEntry
    let hex: Bool
    @State private var shown: Shown?

    struct Shown: Sendable {
        let text: String
        let monospaced: Bool
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let shown {
                        Text(shown.text)
                            .font(shown.monospaced ? .footnote.monospaced() : .callout)
                            .textSelection(.enabled)
                    } else {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Reading…").foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .task {
            let url = entry.url
            let kind = entry.kind
            let bytes = entry.bytes
            let raw = hex
            let result = await Task.detached(priority: .userInitiated) { () -> Shown in
                if !raw, let summary = FileViewer.details(url: url, kind: kind, bytes: bytes) {
                    return Shown(text: summary, monospaced: false)
                }
                return Shown(text: FileViewer.body(of: url, hex: raw), monospaced: true)
            }.value
            await MainActor.run { shown = result }
        }
    }

    /// For a certificate or profile, show what is actually in it.
    ///
    /// Deliberately not tied to the main thread: a SwiftUI view's own members are, and this is
    /// called from a background job on purpose - unpacking a 4 GB app's settings file must not
    /// happen on the main thread.
    nonisolated static func details(url: URL, kind: FileEntry.Kind, bytes: Int) -> String? {
        switch kind {
        case .profile:
            guard let p = try? ProvisioningProfile(url: url) else { return nil }
            var lines = ["Profile: \(p.name ?? "-")"]
            if let team = p.teamName { lines.append("Team: \(team) (\(p.teamID ?? "-"))") }
            if let pattern = p.bundleIDPattern { lines.append("Apps allowed: \(pattern)") }
            lines.append(p.isEnterprise ? "Devices: any" : "Devices: \(p.devices.count)")
            if let e = p.expiry { lines.append("Ends: \(e.formatted(date: .abbreviated, time: .omitted))") }
            lines.append("Certificates inside: \(p.certificates.count)")
            for c in p.certificates { lines.append("  • \(c.commonName)") }
            if !p.entitlements.isEmpty {
                lines.append("")
                lines.append("Permissions: \(p.entitlements.keys.sorted().joined(separator: ", "))")
            }
            return lines.joined(separator: "\n")
        case .ipa:
            guard let info = try? IPAInfo.read(url) else { return nil }
            var lines = ["App: \(info.name)", "ID: \(info.bundleID)",
                         "Version: \(info.version) (\(info.build))"]
            if let min = info.minimumOS { lines.append("Needs iOS: \(min)") }
            lines.append("Built for: \(info.architectures.joined(separator: ", "))")
            lines.append(info.isEncrypted ? "Locked by the App Store: yes" : "Locked by the App Store: no")
            if !info.linkedTweaks.isEmpty {
                lines.append("Add-ons inside: \(info.linkedTweaks.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))")
            }
            return lines.joined(separator: "\n")
        case .pairing:
            guard let pairing = try? PairingFile(data: try Data(contentsOf: url)) else {
                return "A settings file. If it is a pairing file, Signer could not read it."
            }
            return (["Pairing file"] + pairing.summary).joined(separator: "\n")
        case .p12:
            return "A certificate file. Tap Import on it to use it for signing.\n"
                + "Size: \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
        case .other:
            return nil
        }
    }

    /// Looks at no more than the first 64 KB — opening a two-gigabyte file must
    /// never pull the whole thing into memory.
    nonisolated static func body(of url: URL, hex: Bool) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "Could not read this file." }
        let slice = autoreleasepool { handle.readData(ofLength: 64 * 1024) }
        try? handle.close()
        let total = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? slice.count
        if !hex, let text = String(data: slice, encoding: .utf8), !text.isEmpty {
            return text + (total > slice.count ? "\n\n… \(ByteCountFormatter.string(fromByteCount: Int64(total - slice.count), countStyle: .file)) more" : "")
        }
        var out = ""
        var offset = 0
        let bytes = [UInt8](slice)
        while offset < bytes.count {
            let row = bytes[offset..<min(offset + 16, bytes.count)]
            var hexPart = row.map { String(format: "%02x", $0) }.joined(separator: " ")
            while hexPart.count < 47 { hexPart += " " }
            let textPart = row.map { $0 >= 32 && $0 < 127 ? String(UnicodeScalar($0)) : "." }.joined()
            out += String(format: "%08x  ", offset) + hexPart + "  " + textPart + "\n"
            offset += 16
        }
        if total > slice.count {
            out += "\n… \(ByteCountFormatter.string(fromByteCount: Int64(total - slice.count), countStyle: .file)) more"
        }
        return out
    }
}
