import SwiftUI
import UIKit
import SignKit

struct SourcesView: View {
    @EnvironmentObject private var store: Store
    @ObservedObject private var loader = SourceLoader.shared
    @ObservedObject private var updates = Updates.shared
    @State private var adding = false
    @State private var selecting = false
    @State private var picked: Set<UUID> = []
    @State private var pendingRemoval: SourceRemoval?
    @State private var removalError: String?
    @State private var banner: String?
    @State private var downloadError: String?
    @State private var downloadedID: UUID?

    private var allPicked: Bool {
        !store.sources.isEmpty && store.sources.allSatisfy { picked.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            List {
                if store.sources.isEmpty {
                    StartPanel(symbol: "square.stack.3d.up.fill", title: "Browse apps from a source",
                               detail: "Add a trusted address or share code. You can preview apps and download them to My Apps before signing.",
                               actionTitle: "Add Source", actionSymbol: "plus", action: { adding = true })
                        .bareRow()
                } else {
                    if !selecting && loader.feeds.isEmpty && loader.loading.isEmpty {
                        Button {
                            Task { await loader.refreshAll(store.sources) }
                        } label: {
                            Label("Refresh All Sources", systemImage: "arrow.clockwise")
                        }
                    }
                    let failed = store.sources.filter { source in
                        !loader.loading.contains(source.id) && loader.failures[source.id] != nil
                    }
                    if !selecting && failed.count > 1 {
                        Button("Remove Failed Sources (\(failed.count))", role: .destructive) {
                            pendingRemoval = SourceRemoval(sources: failed)
                        }
                    }
                    Section {
                        ForEach(store.sources) { source in sourceRow(source) }
                    } footer: {
                        Text("Pull down to refresh all sources. Switching tabs keeps your saved lists.")
                    }
                }
            }
            .signerList()
            .navigationTitle("Sources")
            .navigationDestination(for: Source.self) { source in
                SourceAppsView(source: source, loader: loader, get: get, remove: remove)
            }
            .refreshable { await loader.refreshAll(store.sources) }
            .toolbar {
                if !store.sources.isEmpty {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button(selecting ? "Done" : "Select") {
                            picked.removeAll()
                            selecting.toggle()
                        }
                    }
                }
                if !selecting {
                    ToolbarItemGroup(placement: .navigationBarTrailing) {
                        if !store.sources.isEmpty {
                            Menu {
                                ForEach(ShareCode.Format.allCases, id: \.self) { format in
                                    Button(format.displayName) {
                                        UIPasteboard.general.string = ShareCode.encode(store.sources.map(\.url), as: format)
                                        banner = "Copied \(sourceCount(store.sources.count)) · \(format.displayName)"
                                    }
                                }
                            } label: {
                                Label("Copy All Sources", systemImage: "square.and.arrow.up")
                            }
                        }
                        Button { adding = true } label: { Label("Add Source", systemImage: "plus.circle.fill").font(.title2) }
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if selecting {
                    SelectionBar(count: store.sources.picked(picked).count, unit: "source", allOn: allPicked,
                                 selectAll: { picked = allPicked ? [] : Set(store.sources.map(\.id)) },
                                 delete: { pendingRemoval = SourceRemoval(sources: store.sources.picked(picked)) })
                }
            }
            .alert(item: $pendingRemoval) { request in
                request.alert { ids in _ = remove(ids) }
            }
            .sheet(isPresented: $adding) { AddSourcesView(add: add) }
        }
        // Keep transfers and their results visible when moving between a feed and app details.
        .safeAreaInset(edge: .bottom, spacing: 0) { feedback }
    }

    @ViewBuilder private func sourceRow(_ source: Source) -> some View {
        if selecting {
            let checked = picked.contains(source.id)
            Button {
                if checked { picked.remove(source.id) } else { picked.insert(source.id) }
            } label: {
                HStack {
                    SelectionCheck(isOn: checked)
                    sourceLabel(source)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(checked ? .isSelected : [])
        } else {
            NavigationLink(value: source) { sourceLabel(source) }
                .swipeActions(allowsFullSwipe: false) { removeButton(source) }
                .contextMenu { removeButton(source) }
            if loader.failures[source.id] != nil || loader.feeds[source.id]?.hasDownloads == false {
                // A separate List row keeps the button out of the navigation link's tap target.
                removeButton(source)
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove Source, \(source.url.absoluteString)")
            }
        }
    }

    private func sourceLabel(_ source: Source) -> some View {
        let feed = loader.feeds[source.id]
        let host = source.url.host ?? source.name
        return HStack(spacing: 12) {
            RemoteIcon(url: feed?.iconURL ?? source.iconURL, fallback: "square.stack.3d.up.fill")
            VStack(alignment: .leading, spacing: 4) {
                Text(feed?.name ?? source.name).font(.headline).foregroundStyle(.primary)
                if loader.loading.contains(source.id) {
                    HStack {
                        ProgressView().controlSize(.small)
                        if let feed { Text("\(feed.apps.count) apps · Refreshing…") }
                        else { Text("Loading apps…") }
                    }
                } else if let failure = loader.failures[source.id] {
                    Label(failure, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(Ink.danger).lineLimit(2)
                } else if let feed {
                    if feed.hasDownloads {
                        Text("\(feed.apps.count) \(feed.apps.count == 1 ? "app" : "apps") · \(host)")
                    } else {
                        Text(feed.apps.isEmpty ? "No apps yet" : "No downloads available")
                    }
                }
                if loader.failures[source.id] != nil || feed?.hasDownloads != true {
                    Text(source.url.absoluteString).font(.caption).lineLimit(3).truncationMode(.middle)
                }
            }
            .font(.subheadline).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }

    private func removeButton(_ source: Source) -> some View {
        Button(role: .destructive) { pendingRemoval = SourceRemoval(sources: [source]) } label: {
            Label("Remove Source", systemImage: "trash")
        }
    }

    private func remove(_ ids: Set<UUID>) -> Bool {
        removalError = nil
        do {
            let count = try store.removeSources(ids)
            picked.removeAll()
            selecting = false
            if count > 0 { banner = "Removed \(sourceCount(count))" }
            return true
        } catch {
            banner = nil
            removalError = "Couldn’t remove \(sourceCount(ids.count)). \(error.localizedDescription)"
            return false
        }
    }

    private func add(_ urls: [URL]) {
        var known = Set(store.sources.map { $0.url.absoluteString })
        let added = urls.filter { known.insert($0.absoluteString).inserted }.map {
            Source(id: UUID(), url: $0, name: $0.host ?? $0.absoluteString)
        }
        guard !added.isEmpty else { banner = "Already added"; return }
        store.sources.append(contentsOf: added)
        store.save()
        let skipped = urls.count - added.count
        banner = "Added \(sourceCount(added.count))" + (skipped > 0 ? " · \(skipped) already added" : "")
        Task { await loader.refreshAll(added) }
    }

    private func get(_ app: SourceApp) {
        Task { @MainActor in
            guard app.downloadURL != nil, loader.downloadProgress == nil, !updates.isBusy else { return }
            downloadedID = nil
            downloadError = nil
            do {
                let added = try await loader.download(app)
                downloadedID = added.id
            } catch {
                downloadError = (error as? SignKitError)?.description ?? error.localizedDescription
            }
        }
    }

    @ViewBuilder private var feedback: some View {
        VStack(spacing: 0) {
            if let name = loader.downloadName {
                HStack { ProgressView(); Text("Downloading \(name)…").font(.subheadline) }.actionDock()
            } else if updates.runner.isRunning, let stage = updates.stage {
                ProgressView(value: updates.runner.fraction) { Text(stage) }.font(.subheadline).actionDock()
            } else if let stage = updates.stage {
                HStack { ProgressView(); Text(stage).font(.subheadline) }.actionDock()
            } else if let app = store.library.first(where: { $0.id == downloadedID }), !selecting {
                HStack {
                    Text("Added \(app.name) to My Apps").font(.subheadline)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Sign") {
                        downloadedID = nil
                        NotificationCenter.default.post(name: .signThisApp, object: app.id)
                    }
                    .buttonStyle(RowActionStyle())
                    .accessibilityLabel("Sign \(app.name)")
                    Button { downloadedID = nil } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                    }.accessibilityLabel("Dismiss download")
                }.actionDock()
            }
            Notice(text: $updates.error, isError: true)
            Notice(text: $downloadError, isError: true)
            Notice(text: $removalError, isError: true)
            Notice(text: $banner)
        }
    }
}

/// Keep the exact addresses and IDs the user chose, even if a refresh finishes during confirmation.
private struct SourceRemoval: Identifiable {
    let id = UUID()
    let sources: [Source]

    func alert(confirm: @escaping (Set<UUID>) -> Void) -> Alert {
        let single = sources.count == 1
        let address = single ? sources[0].url.absoluteString + "\n\n" : ""
        return Alert(title: Text(single ? "Remove Source?" : "Remove \(sourceCount(sources.count))?"),
                     message: Text(address + "Downloads stay in My Apps and Files. You can add the addresses again later."),
                     primaryButton: .destructive(Text("Remove")) { confirm(Set(sources.map(\.id))) },
                     secondaryButton: .cancel())
    }
}

private func sourceCount(_ count: Int) -> String {
    "\(count) source" + (count == 1 ? "" : "s")
}

private extension ShareCode.Format {
    var displayName: String {
        switch self {
        case .base64: return "Base64 List"
        case .plain: return "Plain Text"
        default: return label
        }
    }
}

private struct AddSourcesView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: Store
    let add: ([URL]) -> Void
    @State private var text = ""

    var body: some View {
        let found = ShareCode.decode(text)
        let known = Set(store.sources.map { $0.url.absoluteString })
        let newCount = found?.urls.filter { !known.contains($0.absoluteString) }.count ?? 0
        NavigationStack {
            List {
                Section {
                    TextEditor(text: $text)
                        .frame(minHeight: 108)
                        .font(.footnote.monospaced())
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .accessibilityLabel("Source addresses or share code")
                    HStack {
                        PasteButton(payloadType: String.self) { text = $0.joined(separator: "\n") }
                        Spacer()
                        if !text.isEmpty { Button("Clear") { text = "" }.buttonStyle(.borderless) }
                    }
                } header: {
                    Text("Addresses or share code")
                } footer: {
                    Text("Enter one or more URLs, a Base64 list, or a code from ESign, KravaSign, MapleSign or FlareStore. Only add sources you trust.")
                }
                if let found {
                    Section {
                        ForEach(found.urls, id: \.absoluteString) { url in
                            let exists = known.contains(url.absoluteString)
                            HStack(spacing: 12) {
                                SymbolTile(symbol: exists ? "checkmark" : "plus", color: exists ? Ink.good : Ink.accent)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(url.absoluteString).font(.footnote)
                                    if exists { Text("Already added").font(.caption).foregroundStyle(Ink.good) }
                                }
                            }
                        }
                    } header: { Text("\(found.format.displayName) · \(newCount) new") }
                } else if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Label("No addresses found. Check the URL or paste the entire share code.",
                          systemImage: "exclamationmark.triangle").foregroundStyle(Ink.warning)
                }
            }
            .signerList()
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("Add Sources")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(newCount > 0 ? "Add \(newCount)" : "Add") {
                        if let found { add(found.urls); dismiss() }
                    }.disabled(newCount == 0)
                }
            }
        }
    }
}

private struct SourceAppsView: View {
    let source: Source
    @ObservedObject var loader: SourceLoader
    let get: (SourceApp) -> Void
    let remove: (Set<UUID>) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var pendingRemoval: SourceRemoval?
    @State private var search = ""

    private struct SearchKey: Equatable {
        let revision: UUID?
        let query: String
    }

    @State private var matches: [SourceApp] = []
    @State private var completedSearch: SearchKey?
    @State private var limit = 100

    var body: some View {
        let feed = loader.feeds[source.id]
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = SearchKey(revision: feed?.revision, query: query)
        List {
            if loader.failures[source.id] != nil || feed?.hasDownloads != true {
                Section {
                    Text(source.url.absoluteString).font(.footnote).foregroundStyle(.secondary)
                    if loader.loading.contains(source.id) {
                        HStack { ProgressView(); Text("Loading apps…") }
                    } else if let failure = loader.failures[source.id] {
                        Label(failure, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Ink.danger)
                        Button("Try Again") { Task { await loader.refresh(source) } }
                    } else if feed == nil {
                        Button {
                            Task { await loader.refresh(source) }
                        } label: { Label("Load Apps", systemImage: "arrow.clockwise") }
                    } else if let feed, !feed.apps.isEmpty {
                        Text("This source has no usable download links.").foregroundStyle(.secondary)
                    }
                    removeButton
                }
            }
            if let feed {
                if !query.isEmpty && completedSearch != key {
                    ProgressView("Searching…").bareRow()
                } else {
                    results(query.isEmpty ? feed.apps : matches, isEmptyFeed: feed.apps.isEmpty)
                }
            }
        }
        .signerList()
        .navigationTitle(feed?.name ?? source.name)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) { removeButton }
        }
        .searchable(text: $search, prompt: "App, developer or bundle ID")
        .refreshable { await loader.refresh(source) }
        .task(id: key) {
            // One debounced search per list, not a filter for each row or refresh event.
            guard completedSearch != key else { return }
            limit = 100
            if let feed, !query.isEmpty {
                do {
                    try await Task.sleep(nanoseconds: 180_000_000)
                    let results = try await feed.matches(query)
                    try Task.checkCancellation()
                    matches = results
                } catch { return }
            } else { matches = [] }
            completedSearch = key
        }
        .alert(item: $pendingRemoval) { request in
            request.alert { ids in if remove(ids) { dismiss() } }
        }
        .navigationDestination(for: SourceApp.self) { app in
            List {
                Section { CatalogEntry(app: app, get: get, isDetail: true) }
                if let notes = app.whatsNew, !notes.isEmpty {
                    Section("What’s New") { Text(notes) }
                }
                if !app.screenshots.isEmpty {
                    Section("Screenshots") { screenshots(app.screenshots).bareRow() }
                }
                if let description = app.fullDescription ?? app.summary, !description.isEmpty {
                    Section("About") { Text(description) }
                }
                Section("Information") {
                    if let developer = app.developer { LabeledContent("Developer", value: developer) }
                    if let date = app.versionDate { LabeledContent("Released", value: date.formatted(date: .abbreviated, time: .omitted)) }
                    LabeledContent("Bundle ID", value: app.bundleID).textSelection(.enabled)
                    LabeledContent("Source", value: source.url.host ?? source.name)
                }
            }
            .signerList()
            .navigationTitle("App Details")
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    /// Only present the first page to SwiftUI, even if a source has 11,000 apps.
    /// Subsequent pages are local, and searching always covers the entire feed.
    @ViewBuilder private func results(_ apps: [SourceApp], isEmptyFeed: Bool) -> some View {
        if apps.isEmpty {
            EmptyMessage(symbol: "magnifyingglass", title: isEmptyFeed ? "No apps yet" : "No matches",
                         detail: isEmptyFeed ? "Pull down to refresh this source." : "Try another name, developer or bundle ID.")
                .bareRow()
        } else {
            let pageEnd = limit
            ForEach(apps.prefix(pageEnd)) { app in CatalogEntry(app: app, get: get) }
            if apps.count > pageEnd {
                Button("Show More Apps") { limit = pageEnd + 100 }
                    .id(pageEnd)
                    .onAppear { if limit == pageEnd { limit += 100 } }
            }
        }
    }

    private var removeButton: some View {
        Button(role: .destructive) { pendingRemoval = SourceRemoval(sources: [source]) } label: {
            Label("Remove Source", systemImage: "trash")
        }
    }

    private func screenshots(_ urls: [URL]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 12) {
                ForEach(urls.indices, id: \.self) { index in
                    AsyncImage(url: urls[index]) { phase in
                        if let image = phase.image {
                            image.resizable().scaledToFit().accessibilityLabel("Screenshot \(index + 1)")
                        } else if phase.error != nil {
                            Label("Unavailable", systemImage: "photo").foregroundStyle(.secondary)
                        } else { ProgressView() }
                    }
                    .frame(width: 174, height: 350)
                    .background(.regularMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
            }
        }
    }
}

/// The catalog and detail screen always offer the same action for a library entry.
private struct CatalogEntry: View {
    let app: SourceApp
    let get: (SourceApp) -> Void
    var isDetail = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @EnvironmentObject private var store: Store
    @ObservedObject private var loader = SourceLoader.shared
    @ObservedObject private var updates = Updates.shared

    var body: some View {
        let have = store.newestByBundle[app.bundleID]
        let newer = have.map { Version.isNewer(app.version, than: $0.version) } ?? false
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 10))
        layout {
            if isDetail {
                label(newer: newer)
            } else {
                NavigationLink(value: app) { label(newer: newer) }
            }
            if updates.isBusy(with: app.bundleID) || loader.downloadName == app.name {
                ProgressView().accessibilityLabel("Working on \(app.name)")
            } else if have != nil && !newer {
                Text("In My Apps").font(.caption.weight(.medium)).foregroundStyle(Ink.good)
            } else if app.downloadURL == nil {
                Text("Unavailable").font(.caption).foregroundStyle(.secondary)
            } else {
                Button(newer ? "Update" : "Get") {
                    if let have, newer {
                        Task { @MainActor in
                            guard loader.downloadProgress == nil, !updates.isBusy else { return }
                            await updates.run(app, replacing: have)
                        }
                    } else { get(app) }
                }
                .buttonStyle(RowActionStyle())
                .disabled(loader.downloadProgress != nil || updates.isBusy)
                .accessibilityLabel(newer ? "Update \(app.name)" : "Get \(app.name)")
                .accessibilityHint(newer ? "Downloads, signs and starts installation." : "Downloads to My Apps without signing.")
            }
        }
        .padding(.vertical, 5)
    }

    private func label(newer: Bool) -> some View {
        let metadata = [app.version, app.sizeText ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        return HStack(spacing: 12) {
            RemoteIcon(url: app.iconURL, size: isDetail ? 68 : 50)
            VStack(alignment: .leading, spacing: 3) {
                Text(app.name).font(.headline).foregroundStyle(.primary)
                if !metadata.isEmpty { Text(metadata).font(.subheadline).foregroundStyle(.secondary) }
                if !isDetail {
                    if let summary = app.summary { Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                    if newer, let notes = app.whatsNew {
                        Text("New: \(notes)").font(.caption).foregroundStyle(Ink.accent).lineLimit(2)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct RemoteIcon: View {
    let url: URL?
    var fallback = "app.fill"
    var size: CGFloat = 44

    var body: some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image { image.resizable().scaledToFill() }
            else { SymbolTile(symbol: fallback, size: size) }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
        .accessibilityHidden(true)
    }
}
