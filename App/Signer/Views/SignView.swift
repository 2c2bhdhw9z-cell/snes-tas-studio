import SwiftUI
import Combine
import PhotosUI
import UIKit
import UniformTypeIdentifiers
import SignKit

/// Pick an app, choose what to change, sign it.
struct SignView: View {
    @EnvironmentObject var store: Store
    @StateObject private var runner = SigningRunner()
    @AppStorage("compressOutput") private var compressOutput = false

    @State private var app: LibraryApp?
    @State private var info: IPAInfo?
    /// True while a picked file is being read off the main thread.
    @State private var reading = false

    // What the user can change
    @State private var name = ""
    @State private var bundleID = ""
    @State private var version = ""
    @State private var fileSharing = false
    @State private var proMotion = false
    @State private var removeExtensions = false
    @State private var separateCopy = false
    @State private var removeWatch = false
    @State private var tweaks: [URL] = []
    @State private var extras: [ExtraEntitlement] = []
    @State private var removeLibraries: [String] = []
    @State private var replaceFiles: [String: Data] = [:]
    @State private var removeFiles: [String] = []
    @State private var newIcon: Data?
    @State private var photo: PhotosPickerItem?
    /// A complaint about an add-on that could not be read, shown at the bottom of the screen.
    @State private var banner: String?
    @State private var bannerIsError = false
    /// True when the certificate's password has to be typed in again — because it was lost, or
    /// because a sign just failed with "Wrong certificate password".
    @State private var needsPassword = false
    @State private var passwordEntry = ""
    @State private var readError: String?
    @State private var addingTweaks = false
    @State private var choosingIcon = false

    init(preselected: LibraryApp? = nil) {
        _app = State(initialValue: preselected)
    }

    // Opened from My apps, so it is pushed into that screen's stack — no stack of its own,
    // and installing is the root screen's single sheet (`Store.pendingInstall`).
    var body: some View {
        ScrollViewReader { proxy in
            List {
                appSection
                resultSection
                if info != nil {
                    certificateSection
                    customizeSection
                    insideSection
                }
            }
            .signerList()
            .scrollDismissesKeyboard(.interactively)
            .disabled(runner.isRunning || reading)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Notice(text: $banner, isError: bannerIsError)
                    if info != nil { actionBar.actionDock() }
                }
            }
            .onChange(of: runner.isRunning) { running in
                if running { proxy.scrollTo("input", anchor: .top) }
            }
            .onChange(of: runner.errorMessage) { message in
                if message != nil { proxy.scrollTo("failure", anchor: .top) }
            }
        }
        .navigationTitle("Sign App")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if app != nil {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Change", action: pickApp)
                        .disabled(runner.isRunning || reading || addingTweaks || choosingIcon)
                        .accessibilityLabel("Choose a different app")
                }
            }
        }
        .onAppear { if let app, info == nil, readError == nil, !reading { select(app) } }
        .onChange(of: photo) { item in
            guard let item else { return }
            choosingIcon = true
            Task {
                defer { choosingIcon = false; photo = nil }
                if let data = try? await item.loadTransferable(type: Data.self), let png = SignView.asPNG(data) {
                    newIcon = png
                } else { show("Couldn’t open this image.", error: true) }
            }
        }
        .alert("Certificate Password", isPresented: $needsPassword) {
            SecureField("Certificate password", text: $passwordEntry)
                .textContentType(.password)
            Button("Cancel", role: .cancel) { passwordEntry = "" }
            Button("Save", action: savePassword).disabled(passwordEntry.isEmpty)
        } message: {
            Text("Enter the password for \(store.selectedCertificate?.title ?? "your certificate"). It’s saved in the Keychain on this device.")
        }
    }

    @ViewBuilder
    private var appSection: some View {
        Section {
            if reading {
                HStack(spacing: 14) {
                    ProgressView()
                    Text("Reading app…").foregroundStyle(.secondary)
                }.padding(.vertical, 12)
            } else if let app, let info {
                HStack(spacing: 16) {
                    if let newIcon, let image = UIImage(data: newIcon) {
                        Image(uiImage: image).resizable().frame(width: 68, height: 68)
                            .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                    } else {
                        AppIcon(url: app.iconURL, size: 68)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(name.isEmpty ? app.name : name).font(.title3.bold())
                        Text(bundleID).font(.subheadline).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text([version, app.sizeText, app.sourceName].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 10).id("input")
                ForEach(info.warnings, id: \.self) { warning in
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline).foregroundStyle(Ink.warning)
                }
            } else if let app, let readError {
                Label(readError, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Ink.danger)
                Button("Try Again") { select(app) }
            } else {
                StartPanel(symbol: "signature", title: "Choose an app",
                           detail: "Review the app, choose your certificate and make any changes before signing.",
                           actionTitle: "Choose IPA", actionSymbol: "folder", action: pickApp)
                    .bareRow()
            }
        }
        if app == nil && !reading && !store.library.isEmpty {
            Section("My Apps") {
                ForEach(store.library) { item in
                    Button { select(item) } label: {
                        HStack(spacing: 12) {
                            AppIcon(url: item.iconURL, size: 44)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).font(.headline)
                                Text("\(item.version) · \(item.isSigned ? "Signed" : "Imported")")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private var customizeSection: some View {
        Section("Customize") {
            DisclosureGroup {
                detailsSection
            } label: {
                ToolLabel(symbol: "textformat", title: "App Details", detail: "Name, bundle ID and version")
            }
            DisclosureGroup {
                iconSection
            } label: {
                ToolLabel(symbol: "photo", title: "App Icon", detail: newIcon == nil ? nil : "Custom icon", color: .purple)
            }
            DisclosureGroup {
                switchesSection
            } label: {
                ToolLabel(symbol: "slider.horizontal.3", title: "Options", detail: optionsSummary, color: Ink.good)
            }
            DisclosureGroup {
                tweaksSection
            } label: {
                ToolLabel(symbol: "puzzlepiece.extension.fill", title: "Add-ons",
                          detail: tweaks.isEmpty ? nil : "\(tweaks.count) selected", color: Ink.warning)
            }
        }
    }

    private var optionsSummary: String? {
        let enabled = [fileSharing, proMotion, removeExtensions, removeWatch].filter { $0 }.count
        if separateCopy { return enabled == 0 ? "Separate copy" : "Separate copy · \(enabled) more" }
        return enabled == 0 ? nil : "\(enabled) enabled"
    }

    var detailsSection: some View {
        Group {
            LabeledContent("Name") {
                TextField("App name", text: $name).multilineTextAlignment(.trailing)
            }
            LabeledContent("Bundle ID") {
                TextField("com.example.app", text: $bundleID)
                    .multilineTextAlignment(.trailing)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }
            LabeledContent("Version") {
                TextField("1.0", text: $version).multilineTextAlignment(.trailing)
            }
            if let pattern = pairedPattern, !pattern.hasSuffix("*") {
                Button("Use Profile Bundle ID") { bundleID = pattern }
                    .font(.caption)
                Text("Your certificate allows one app ID (\(pattern)). The app keeps its own ID above "
                     + "and uses that one for its permissions, so it installs beside your other apps. "
                     + "Only change the ID above if you want a second copy of the same app.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    var switchesSection: some View {
        Group {
            Toggle("File sharing", isOn: $fileSharing)
            Toggle("Allow 120 Hz refresh", isOn: $proMotion)
            Toggle("Install as a separate copy", isOn: $separateCopy)
            Text(separateCopy
                 ? "Gives the app a new ID, so it installs beside the original instead of over it. "
                 + "Its saves and logins start fresh."
                 : "Signs the app with its own ID, so it replaces that same app if you have it.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Remove app extensions", isOn: $removeExtensions)
            if info?.hasWatchApp == true {
                Toggle("Remove Watch app", isOn: $removeWatch)
            }
        }
    }

    var tweaksSection: some View {
        Group {
            ForEach(tweaks, id: \.self) { url in
                HStack {
                    Text(url.lastPathComponent).font(.callout)
                    Spacer()
                    Button(role: .destructive) { tweaks.removeAll { $0 == url } } label: {
                        Image(systemName: "minus.circle.fill").frame(width: 44, height: 44)
                    }.buttonStyle(.borderless).accessibilityLabel("Remove \(url.lastPathComponent)")
                }
            }
            Button {
                pickTweaks()
            } label: {
                Label("Add Library or Package", systemImage: "plus")
            }
            .disabled(addingTweaks)
            Text("Choose .dylib files or .deb packages. Packages compressed with xz or zstd aren’t supported.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The icon: keep the app's own, use one of the app's other icons, or put in a picture.
    /// The engine has written every icon size an app needs since the start (Modifier.writeIcon);
    /// this is the screen for it.
    var iconSection: some View {
        Group {
            HStack(spacing: 12) {
                if let newIcon, let image = UIImage(data: newIcon) {
                    Image(uiImage: image).resizable()
                        .frame(width: 60, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                } else if let data = info?.iconPNG, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable()
                        .frame(width: 60, height: 60)
                        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
                } else {
                    Image(systemName: "app.dashed").resizable()
                        .frame(width: 60, height: 60)
                        .foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(newIcon == nil ? "The app's own icon" : "Your picture")
                        .font(.callout)
                    Text("Every size iPhone asks for is written from this one picture.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            PhotosPicker(selection: $photo, matching: .images) {
                Label("Choose from Photos", systemImage: "photo")
            }
            Button {
                DocumentPicker.present(multiple: false) { urls in
                    if let url = urls.first, let data = try? Data(contentsOf: url) {
                        newIcon = SignView.asPNG(data)
                    }
                }
            } label: {
                Label("Choose from Files", systemImage: "doc")
            }
            if let alternates = info?.alternateIcons, !alternates.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(alternates) { alt in
                            Button {
                                newIcon = alt.png
                            } label: {
                                VStack(spacing: 4) {
                                    if let image = UIImage(data: alt.png) {
                                        Image(uiImage: image).resizable()
                                            .frame(width: 48, height: 48)
                                            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                                    }
                                    Text(alt.name).font(.caption2).lineLimit(1).frame(maxWidth: 60)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Text("Icons this app already carries for itself. Tap one to make it the icon you see.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if newIcon != nil {
                Button("Restore Original Icon", role: .destructive) { newIcon = nil }
            }
        }
        .disabled(choosingIcon)
    }

    /// A photo is usually a JPEG and iPhone icons have to be PNG, so whatever is picked is
    /// turned into one. Also squares it off at 1024, the size Apple asks for.
    static func asPNG(_ data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let side: CGFloat = 1024
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let square = UIGraphicsImageRenderer(size: CGSize(width: side, height: side),
                                             format: format).image { _ in
            // Fill the square with the picture, cropping the long side rather than squashing it.
            let scale = max(side / image.size.width, side / image.size.height)
            let width = image.size.width * scale
            let height = image.size.height * scale
            image.draw(in: CGRect(x: (side - width) / 2, y: (side - height) / 2,
                                  width: width, height: height))
        }
        return square.pngData() ?? image.pngData()
    }

    private var insideSection: some View {
        Section("Advanced") {
            NavigationLink {
                if let app {
                    // The inspector follows the output after signing. File edits always target the input.
                    InsideAppView(ipa: runner.finished?.outputURL ?? app.fileURL,
                                  removeLibraries: $removeLibraries)
                }
            } label: {
                ToolLabel(symbol: "shippingbox.fill", title: "Linked Libraries",
                          detail: removeLibraries.isEmpty ? (runner.finished == nil ? nil : "Signed output")
                              : "\(removeLibraries.count) to remove")
            }
            NavigationLink {
                if let app {
                    AppFilesView(ipa: app.fileURL, replace: $replaceFiles, remove: $removeFiles)
                }
            } label: {
                ToolLabel(symbol: "folder.fill", title: "App Files",
                          detail: changeCount == 0 ? nil : "\(changeCount) edited", color: Ink.warning)
            }
            NavigationLink {
                EntitlementsView(extras: $extras)
            } label: {
                ToolLabel(symbol: "lock.shield.fill", title: "Entitlements",
                          detail: extras.isEmpty ? "App permissions" : "\(extras.count) added", color: .purple)
            }
        }
    }

    var changeCount: Int { replaceFiles.count + removeFiles.count }

    private var certificateSection: some View {
        Section("Signing Identity") {
            if let cert = store.selectedCertificate {
                Menu {
                    Picker("Certificate", selection: Binding(
                        get: { store.selectedCertificate?.id },
                        set: { store.selectedCertificateID = $0; store.save() })) {
                        ForEach(store.certificates) { item in
                            Text("\(item.title) · \(item.statusWord)").tag(Optional(item.id))
                        }
                    }
                    Button(action: requestPassword) { Label("Edit Password", systemImage: "key") }
                } label: {
                    HStack {
                        ToolLabel(symbol: "checkmark.seal.fill", title: cert.title, detail: cert.statusWord,
                                  color: cert.isUsable ? Ink.accent : Ink.danger)
                        Spacer()
                        Image(systemName: "chevron.up.chevron.down").font(.caption.bold())
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if !cert.isUsable {
                    warning("This certificate is expired or revoked. Choose another to install the app.")
                }
                if let profile = store.profile(for: cert) {
                    if let expiry = profile.expires, expiry < Date() {
                        warning("The provisioning profile has expired. Import a new one before installing.")
                    }
                } else {
                    warning("Import a matching .mobileprovision to install this app.")
                }
            } else {
                ToolLabel(symbol: "signature", title: "Ad hoc",
                          detail: "No certificate selected. Standard iOS installs require a certificate and profile.",
                          color: Ink.warning)
            }
            NavigationLink {
                CertificatesView()
            } label: {
                Text(store.certificates.isEmpty ? "Import Certificate & Profile" : "Manage Certificates")
                    .font(.subheadline.weight(.medium)).foregroundStyle(Ink.accent)
            }
        }
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline).foregroundStyle(Ink.warning)
    }

    private func requestPassword() {
        passwordEntry = ""
        needsPassword = true
    }

    @ViewBuilder
    private var resultSection: some View {
        if let message = runner.errorMessage {
            Section("Signing failed") {
                Label(message, systemImage: "exclamationmark.circle.fill").foregroundStyle(Ink.danger).id("failure")
                if message.localizedCaseInsensitiveContains("password") {
                    Button("Edit Certificate Password", action: requestPassword)
                }
            }
        } else if let result = runner.finished {
            Section {
                Label("Signed in \(String(format: "%.1f", result.duration)) s · Saved to My Apps",
                      systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.medium)).foregroundStyle(Ink.good)
                ForEach(result.warnings, id: \.self) { warning($0) }
            }
        } else if !runner.isRunning && runner.message == "Stopped" {
            Section { Label("Signing stopped", systemImage: "stop.circle").foregroundStyle(.secondary) }
        }
    }

    private var signedCopy: LibraryApp? {
        guard let result = runner.finished else { return nil }
        return store.library.first { $0.fileURL.standardizedFileURL == result.outputURL.standardizedFileURL }
    }

    private var signTitle: String {
        if reading { return "Reading…" }
        if addingTweaks { return "Adding libraries…" }
        if choosingIcon { return "Preparing icon…" }
        if runner.finished != nil { return "Sign Again" }
        return store.selectedCertificate == nil ? "Sign Ad Hoc" : "Sign App"
    }

    @ViewBuilder
    private var actionBar: some View {
        if runner.isRunning {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(runner.stopping ? "Stopping…" : runner.message).lineLimit(2)
                        Spacer()
                        Text(runner.fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                    }.font(.subheadline.weight(.semibold))
                    ProgressView(value: runner.fraction)
                }
                Button(role: .destructive) { runner.cancel() } label: {
                    Image(systemName: "stop.circle.fill").font(.title).frame(width: 44, height: 44)
                }
                .accessibilityLabel("Stop signing").disabled(runner.stopping)
            }
        } else if let signed = signedCopy {
            VStack(spacing: 4) {
                Button { store.pendingInstall = signed } label: {
                    Label("Install Signed Copy", systemImage: "arrow.down.app")
                }.buttonStyle(PrimaryActionStyle())
                Button(signTitle) { Task { await sign() } }.frame(minHeight: 44)
                    .disabled(reading || addingTweaks || choosingIcon)
            }
        } else {
            Button { Task { await sign() } } label: {
                Label(signTitle, systemImage: "signature")
            }
            .buttonStyle(PrimaryActionStyle())
            .disabled(app == nil || reading || addingTweaks || choosingIcon)
        }
    }

    var pairedPattern: String? {
        guard let cert = store.selectedCertificate else { return nil }
        return store.profile(for: cert)?.bundleIDPattern
    }

    // MARK: actions

    func pickApp() {
        DocumentPicker.present(multiple: false) { urls in
            guard let url = urls.first else { return }
            // Copying and reading a multi-gigabyte app took seconds and froze the screen.
            // Off the main thread, with "Reading…" shown instead.
            reading = true
            Task.detached(priority: .userInitiated) {
                let local = try? Intake.keep(url)
                let info = local.flatMap { try? SigningRunner.readApp($0) }
                await MainActor.run {
                    reading = false
                    if let local, let info {
                        let imported = SigningRunner.addToLibrary(local, info: info)
                        select(imported, metadata: info)
                    } else {
                        ImportCoordinator.shared.take([url])
                    }
                }
            }
        }
    }

    func pickTweaks() {
        DocumentPicker.present { urls in
            guard !urls.isEmpty else { return }
            addingTweaks = true
            Task.detached(priority: .userInitiated) {
                var kept = [URL]()
                var problems = [String]()
                for url in urls {
                    if url.pathExtension.lowercased() == "deb" {
                        // A .deb holds one or more .dylibs; take each out as an add-on.
                        do {
                            let members = try Deb.dylibs(in: url)
                            guard !members.isEmpty else {
                                problems.append("· \(url.lastPathComponent) has no .dylib inside.")
                                continue
                            }
                            for member in members {
                                let name = (member.path as NSString).lastPathComponent
                                let dest = Paths.tweaks.appendingPathComponent(name)
                                try? FileManager.default.createDirectory(at: Paths.tweaks,
                                                                        withIntermediateDirectories: true)
                                try? member.data.write(to: dest)
                                kept.append(dest)
                            }
                        } catch {
                            problems.append("· \(url.lastPathComponent): "
                                            + ((error as? Deb.DebError)?.description ?? error.localizedDescription))
                        }
                    } else if let local = try? Intake.keep(url) {
                        kept.append(local)
                    }
                }
                await MainActor.run {
                    addingTweaks = false
                    for url in kept where !tweaks.contains(url) { tweaks.append(url) }
                    if !problems.isEmpty {
                        banner = problems.joined(separator: " ")
                        bannerIsError = true
                    } else if !kept.isEmpty {
                        banner = "Added \(kept.count) add-on" + (kept.count == 1 ? "" : "s")
                        bannerIsError = false
                    }
                }
            }
        }
    }

    func select(_ app: LibraryApp, metadata: IPAInfo? = nil) {
        // A new input must never inherit the last IPA’s edits or its Install button.
        if self.app?.id != app.id {
            newIcon = nil
            photo = nil
            fileSharing = false
            proMotion = false
            removeExtensions = false
            separateCopy = false
            removeWatch = false
            tweaks = []
            extras = []
            removeLibraries = []
            replaceFiles = [:]
            removeFiles = []
            runner.finished = nil
            runner.errorMessage = nil
            runner.message = ""
            banner = nil
        }
        self.app = app
        readError = nil
        if let metadata { apply(metadata); return }
        info = nil
        reading = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try IPAInfo.read(app.fileURL) }
            }.value
            guard self.app?.id == app.id else { return }
            reading = false
            switch result {
            case .success(let data): apply(data)
            case .failure(let error):
                readError = (error as? SignKitError)?.description ?? error.localizedDescription
            }
        }
    }

    private func apply(_ data: IPAInfo) {
        info = data
        name = data.name
        bundleID = data.bundleID
        version = data.version
    }

    func savePassword() {
        guard let cert = store.selectedCertificate else { return }
        do {
            try store.setPassword(passwordEntry, for: cert)
            passwordEntry = ""
            needsPassword = false
            runner.errorMessage = nil
            show("Password saved", error: false)
        } catch let e as SignKitError {
            show(e.description, error: true)
        } catch {
            show(error.localizedDescription, error: true)
        }
    }

    func show(_ text: String, error: Bool) {
        banner = text
        bannerIsError = error
    }

    func sign() async {
        guard let app, info != nil, !reading, !addingTweaks, !choosingIcon, !runner.isRunning else { return }
        banner = nil
        runner.errorMessage = nil
        // Never start a sign that is certain to fail. If the certificate's password is not on
        // this phone, put the password box up first and let Sign this app work once it is in.
        if let cert = store.selectedCertificate, SecretStore.get(for: cert.id) == nil, cert.password == nil {
            requestPassword()
            return
        }
        var options = SigningOptions()
        if name != info?.name { options.displayName = name }
        if bundleID != info?.bundleID { options.bundleID = bundleID }
        if version != info?.version { options.version = version }
        options.fileSharing = fileSharing
        options.proMotion = proMotion
        options.removeExtensions = removeExtensions
        options.separateCopy = separateCopy
        options.removeWatchApp = removeWatch
        options.icon = newIcon
        options.injectLibraries = tweaks
        options.removeLibraries = removeLibraries
        options.replaceFiles = replaceFiles
        options.removeFiles = removeFiles
        options.extraEntitlements = Dictionary(extras.map { ($0.key, $0.plistValue) },
                                               uniquingKeysWith: { _, last in last })
        options.compressOutput = compressOutput
        options.adhoc = store.selectedCertificate == nil
        await runner.run(ipa: app.fileURL, options: options, certificate: store.selectedCertificate)
        if let error = runner.errorMessage { show(error, error: true) }
        // Installing is started by the job itself and shown by the root screen (SignerApp), so it
        // happens even if this screen is gone by then.
    }
}
