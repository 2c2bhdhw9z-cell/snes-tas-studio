import SwiftUI
import Combine
import UIKit

/// The first tab is the library. Signing starts from a specific copy, never a second picker.
struct LibraryView: View {
    @EnvironmentObject var store: Store
    @ObservedObject private var loader = SourceLoader.shared
    @ObservedObject private var updates = Updates.shared
    @State private var path: [Route] = []
    @State private var banner: String?
    @State private var search = ""
    @State private var filter = Filter.all
    @State private var sort = Sort.recent
    @State private var selecting = false
    @State private var picked = Set<UUID>()
    @State private var deletion: [LibraryApp] = []
    let openSources: () -> Void

    enum Route: Hashable {
        case sign(LibraryApp?)
        case certificates
    }

    enum Filter: String, CaseIterable {
        case all = "All", imported = "Imported", signed = "Signed", updates = "Updates"
    }

    enum Sort: String, CaseIterable {
        case recent = "Recent", name = "Name", size = "Size"
    }

    var visible: [LibraryApp] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = store.library.filter { app in
            guard query.isEmpty || [app.name, app.bundleID, app.sourceName ?? ""].contains(where: {
                $0.localizedStandardContains(query)
            }) else { return false }
            switch filter {
            case .all: return true
            case .imported: return !app.isSigned
            case .signed: return app.isSigned
            case .updates: return loader.update(for: app) != nil
            }
        }
        switch sort {
        case .recent: return matches
        case .name: return matches.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .size: return matches.sorted { $0.bytes > $1.bytes }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if store.library.isEmpty {
                    welcome
                } else {
                    library(visible)
                }
            }
            .navigationTitle("My Apps")
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .sign(let app): SignView(preselected: app)
                case .certificates: CertificatesView()
                }
            }
            .toolbar { toolbar }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Notice(text: $updates.error, isError: true)
                    Notice(text: $banner)
                    if selecting { selectionBar }
                }
            }
            .alert(deletion.count == 1 ? "Remove \(deletion.first?.name ?? "app")?" : "Remove \(deletion.count) apps?",
                   isPresented: Binding(get: { !deletion.isEmpty }, set: { if !$0 { deletion = [] } }),
                   presenting: deletion) { apps in
                Button("Remove", role: .destructive) { remove(apps) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This deletes private copies from My Apps. Originals in Files and apps installed on your device stay in place.")
            }
            .onChange(of: store.library.isEmpty) { empty in
                if empty { resetFilters(); stopSelecting() }
            }
        }
        // Observe on the stack, not its root list, which may be offscreen on a pushed route.
        .onAppear { openSignScreen() }
        .onChange(of: store.pendingSign) { _ in openSignScreen() }
    }

    // A file, a source or a Shortcut can ask before the library is visible.
    private func openSignScreen() {
        guard let wanted = store.pendingSign else { return }
        store.pendingSign = nil
        stopSelecting()
        path = [.sign(store.library.first { $0.id == wanted })]
    }

    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            if !store.library.isEmpty {
                Button(selecting ? "Done" : "Select") {
                    if selecting { stopSelecting() } else { selecting = true }
                }
            }
            if !selecting {
                Menu {
                    Button(action: importFiles) { Label("Import Files", systemImage: "tray.and.arrow.down") }
                    Button { path.append(.sign(nil)) } label: { Label("Sign a File", systemImage: "signature") }
                    Button(action: openSources) { Label("Browse Sources", systemImage: "globe") }
                    Button { path.append(.certificates) } label: { Label("Certificates", systemImage: "checkmark.seal") }
                } label: {
                    Label("Add to My Apps", systemImage: "plus.circle.fill").font(.title2)
                }
            }
        }
    }

    private func importFiles() {
        DocumentPicker.present { urls in
            guard !urls.isEmpty else { return }
            resetFilters()
            ImportCoordinator.shared.take(urls)
        }
    }

    private func resetFilters() {
        filter = .all
        search = ""
    }

    private var welcome: some View {
        List {
            Section {
                StartPanel(symbol: "seal", title: "Add your first app",
                           detail: "Choose an IPA from Files to customize, sign and install it on this device.",
                           actionTitle: "Import IPA", actionSymbol: "tray.and.arrow.down.fill", action: importFiles)
                    .bareRow()
            }
            Section {
                NavigationLink(value: Route.certificates) {
                    ToolLabel(symbol: "checkmark.seal.fill",
                              title: store.selectedCertificate == nil ? "Set up signing" : "Certificates",
                              detail: store.selectedCertificate?.title ?? "Import a .p12 and provisioning profile.",
                              color: Ink.good)
                }
                Button(action: openSources) {
                    HStack {
                        ToolLabel(symbol: "globe", title: "Browse Sources", detail: "Find apps in a repository.")
                        Spacer()
                        Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .signerList()
    }

    private func library(_ apps: [LibraryApp]) -> some View {
        List {
            if !selecting && search.isEmpty {
                Section {
                    Button { path.append(.certificates) } label: {
                        IdentityStrip(cert: store.selectedCertificate)
                    }.buttonStyle(.plain).bareRow()
                }
            }
            Section {
                if apps.isEmpty {
                    VStack(spacing: 0) {
                        EmptyMessage(symbol: search.isEmpty ? "square.stack" : "magnifyingglass",
                                     title: search.isEmpty ? emptyTitle : "No matching apps",
                                     detail: search.isEmpty && filter == .updates ? "Pull down to check your sources." : "Try a different search or filter.")
                        Button("Show All Apps", action: resetFilters).buttonStyle(RowActionStyle())
                    }.padding(.bottom, 16)
                } else {
                    ForEach(apps) { app in row(app) }
                }
            } header: {
                filters(count: apps.count)
            }
        }
        .signerList()
        .searchable(text: $search, prompt: "App, bundle ID or source")
        .refreshable { await loader.refreshAll(store.sources) }
        .onChange(of: search) { _ in picked.removeAll() }
        .onChange(of: filter) { _ in picked.removeAll() }
    }

    private var emptyTitle: String {
        switch filter {
        case .all: return "No apps"
        case .imported: return "No imported apps"
        case .signed: return "No signed copies"
        case .updates:
            if store.sources.isEmpty { return "No sources added" }
            if !loader.loading.isEmpty { return "Checking for updates…" }
            if !loader.failures.isEmpty { return "Some sources couldn’t be checked" }
            if store.sources.contains(where: { loader.feeds[$0.id] == nil }) { return "Check your sources" }
            return "No updates in saved lists"
        }
    }

    @Environment(\.dynamicTypeSize) private var textSize

    private func filters(count: Int) -> some View {
        VStack(spacing: 10) {
            if textSize.isAccessibilitySize {
                filterPicker.pickerStyle(.menu)
            } else {
                filterPicker.pickerStyle(.segmented)
            }
            HStack {
                Text(count == 1 ? "1 app" : "\(count) apps").font(.subheadline.weight(.medium))
                Spacer()
                Menu {
                    Picker("Sort by", selection: $sort) {
                        ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    Label(sort.rawValue, systemImage: "arrow.up.arrow.down")
                        .font(.subheadline.weight(.medium))
                }
                .accessibilityLabel("Sort by \(sort.rawValue)")
            }
            .padding(.horizontal, 4)
        }
        .textCase(nil)
        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 9, trailing: 0))
    }

    private var filterPicker: some View {
        Picker("Filter apps", selection: $filter) {
            ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }

    @ViewBuilder
    private func row(_ app: LibraryApp) -> some View {
        let busy = updates.isBusy(with: app.bundleID)
        let offer = loader.update(for: app)
        let info = LibraryLabel(app: app, offer: offer, stage: busy ? updates.stage : nil,
                                fraction: busy && updates.runner.isRunning ? updates.runner.fraction : nil)
        if selecting {
            Button {
                if !picked.insert(app.id).inserted { picked.remove(app.id) }
            } label: {
                HStack(spacing: 10) {
                    SelectionCheck(isOn: picked.contains(app.id))
                    info
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(picked.contains(app.id) ? .isSelected : [])
        } else {
            let layout = textSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                                                     : AnyLayout(HStackLayout(spacing: 8))
            layout {
                Button { path.append(.sign(app)) } label: { info }
                    .buttonStyle(.plain)
                    .accessibilityHint("Open signing options")
                HStack(spacing: 0) {
                    if busy {
                        if updates.runner.isRunning {
                            Text(updates.runner.fraction, format: .percent.precision(.fractionLength(0)))
                                .font(.subheadline.monospacedDigit()).foregroundStyle(Ink.accent)
                        } else { ProgressView().accessibilityLabel(updates.stage ?? "Updating") }
                    } else if let offer {
                        Button("Update") { update(app, offer: offer) }
                            .buttonStyle(RowActionStyle()).disabled(updates.isBusy || loader.downloadProgress != nil)
                    } else if app.isSigned {
                        Button("Install") { store.pendingInstall = app }.buttonStyle(RowActionStyle())
                    } else {
                        Button("Sign") { path.append(.sign(app)) }.buttonStyle(RowActionStyle())
                    }
                    Menu { actions(app, offer: offer) } label: {
                        Image(systemName: "ellipsis").font(.headline)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("More actions for \(app.name)")
                }.layoutPriority(1)
            }
            .padding(.vertical, 4)
            .listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 0))
            .contextMenu { actions(app, offer: offer) }
            .swipeActions(allowsFullSwipe: false) {
                Button(role: .destructive) { deletion = [app] } label: { Label("Remove", systemImage: "trash") }
            }
        }
    }

    private func update(_ app: LibraryApp, offer: SourceApp) {
        Task {
            guard loader.downloadProgress == nil, !updates.isBusy else { return }
            await updates.run(offer, replacing: app)
        }
    }

    @ViewBuilder
    private func actions(_ app: LibraryApp, offer: SourceApp?) -> some View {
        if let offer {
            Button { update(app, offer: offer) } label: {
                Label("Update to \(offer.version)", systemImage: "arrow.down.circle")
            }.disabled(updates.isBusy || loader.downloadProgress != nil)
        }
        Button { path.append(.sign(app)) } label: {
            Label(app.isSigned ? "Sign Again" : "Sign", systemImage: "signature")
        }
        if app.isSigned {
            Button { store.pendingInstall = app } label: { Label("Install", systemImage: "arrow.down.app") }
        }
        Button { UIPasteboard.general.string = app.bundleID; banner = "Bundle ID copied" } label: {
            Label("Copy Bundle ID", systemImage: "doc.on.doc")
        }
        ShareLink(item: app.fileURL) { Label("Share IPA", systemImage: "square.and.arrow.up") }
        Button(role: .destructive) { deletion = [app] } label: { Label("Remove", systemImage: "trash") }
    }

    private var selectionBar: some View {
        let shown = visible
        let chosen = shown.picked(picked)
        let all = !shown.isEmpty && chosen.count == shown.count
        return SelectionBar(count: chosen.count, unit: "app", allOn: all,
                            selectAll: { picked = all ? [] : Set(shown.map(\.id)) },
                            delete: { deletion = chosen })
    }

    private func stopSelecting() {
        selecting = false
        picked.removeAll()
    }

    private func remove(_ apps: [LibraryApp]) {
        let confirmed = store.library.picked(Set(apps.map(\.id)))
        confirmed.forEach(store.deleteApp)
        stopSelecting()
        banner = confirmed.count == 1 ? "Removed 1 app" : "Removed \(confirmed.count) apps"
    }
}

private struct IdentityStrip: View {
    @EnvironmentObject private var store: Store
    let cert: StoredCertificate?

    private var status: String {
        guard let cert else { return "Add a certificate and profile" }
        guard cert.isUsable else { return cert.statusWord }
        guard let profile = store.profile(for: cert) else { return "Missing provisioning profile" }
        if let end = profile.expires, end < Date() { return "Profile expired" }
        let expiry = cert.expires.map { " · Expires " + $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
        return cert.statusWord + expiry
    }

    var body: some View {
        HStack(spacing: 14) {
            Seal(size: 42)
            VStack(alignment: .leading, spacing: 4) {
                Text(cert?.title ?? "Set up signing").font(.headline).lineLimit(2)
                Text(status).font(.subheadline).foregroundStyle(.white.opacity(0.92))
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.subheadline.bold()).accessibilityHidden(true)
        }
        .multilineTextAlignment(.leading)
        .padding(18)
        .foregroundStyle(.white)
        .background(Ink.wash)
        .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
        .accessibilityHint("Manage certificates")
    }
}

private struct LibraryLabel: View {
    let app: LibraryApp
    let offer: SourceApp?
    let stage: String?
    let fraction: Double?

    var body: some View {
        HStack(spacing: 12) {
            AppIcon(url: app.iconURL)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).font(.headline).lineLimit(2)
                Text(app.sourceName ?? app.bundleID).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                Text([app.version, app.sizeText].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.subheadline).foregroundStyle(.secondary)
                if let stage {
                    Text(stage).font(.caption).foregroundStyle(Ink.accent)
                    if let fraction { ProgressView(value: fraction) }
                } else {
                    Label(app.isSigned ? "Signed" : "Imported", systemImage: app.isSigned ? "checkmark.seal.fill" : "tray.fill")
                        .font(.caption.weight(.medium)).foregroundStyle(app.isSigned ? Ink.good : Color.secondary)
                    if let offer {
                        Text("Version \(offer.version) available").font(.caption).foregroundStyle(Ink.accent)
                    }
                }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(app.bundleID)
    }
}

/// Cached images are decoded off the main thread. Keep the placeholder the same size.
struct AppIcon: View {
    let url: URL?
    var size: CGFloat = 52
    @State private var image: UIImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                SymbolTile(symbol: "square.stack.3d.up.fill", size: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
        .accessibilityHidden(true)
        .task(id: url) {
            guard let url else { image = nil; return }
            image = IconCache.shared.cached(url)
            if image == nil {
                let loaded = await IconCache.shared.load(url)
                if !Task.isCancelled { image = loaded }
            }
        }
    }
}
