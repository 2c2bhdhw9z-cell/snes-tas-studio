import SwiftUI
import UIKit
import SignKit

@MainActor
struct SettingsView: View {
    @EnvironmentObject var store: Store
    @StateObject private var udid = UDIDReader()
    @StateObject private var device = DeviceInstaller()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        CertificatesView()
                    } label: {
                        certificateSummary
                    }
                }

                Section("Appearance") { ThemeSelector() }

                Section {
                    NavigationLink {
                        SigningSettings()
                    } label: {
                        ToolLabel(symbol: "signature", title: "Signing")
                    }
                    NavigationLink {
                        InstallingSettings()
                    } label: {
                        ToolLabel(symbol: "arrow.down.app", title: "Installing", color: Ink.good)
                    }
                    NavigationLink {
                        DeviceSettings(udid: udid, device: device)
                    } label: {
                        ToolLabel(symbol: "iphone", title: "Device", detail: "UDID and pairing")
                    }
                    NavigationLink {
                        SourceSettings()
                    } label: {
                        ToolLabel(symbol: "antenna.radiowaves.left.and.right", title: "Sources", color: Ink.good)
                    }
                }

                Section {
                    NavigationLink {
                        DiagnosticSettings()
                    } label: {
                        ToolLabel(symbol: "waveform.path.ecg", title: "Diagnostics", color: Ink.warning)
                    }
                    NavigationLink {
                        StorageSettings()
                    } label: {
                        ToolLabel(symbol: "internaldrive", title: "Storage")
                    }
                } footer: {
                    VStack(spacing: 4) {
                        Text("Signer \(appVersion)").fontWeight(.medium)
                        Text("Apps are signed on this device. No tracking.")
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity).padding(.top, 8)
                }
            }
            .signerList()
            .navigationTitle("Settings")
            .onAppear {
                // Migrate even if the user never opens the Installing page.
                let key = "localHTTPSPassword"
                if SecretStore.get(key) == nil, let old = UserDefaults.standard.string(forKey: key) {
                    SecretStore.set(old, for: key)
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
        }
    }

    private var certificateSummary: some View {
        HStack(spacing: 14) {
            Seal(size: 34)
                .foregroundStyle(.white)
                .frame(width: 54, height: 54)
                .background(Ink.wash, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            VStack(alignment: .leading, spacing: 4) {
                Text("Certificates").font(.headline)
                if let cert = store.selectedCertificate {
                    Text(cert.title).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    CertificateStatus(cert: cert)
                } else {
                    Text("Add a certificate and profile to sign apps.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }
}

private struct ThemeSelector: View {
    @AppStorage(AppTheme.key) private var theme = AppTheme.system.rawValue
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 8))
        let option = stacked ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 8))
        layout {
            ForEach(AppTheme.allCases) { choice in
                let selected = AppTheme.named(theme) == choice
                Button {
                    theme = choice.rawValue
                } label: {
                    option {
                        preview(choice)
                            .overlay {
                                RoundedRectangle(cornerRadius: 13, style: .continuous)
                                    .strokeBorder(selected ? Ink.accent : Color.secondary.opacity(0.35),
                                                  lineWidth: selected ? 2 : 1)
                            }
                        HStack(spacing: 4) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? Ink.accent : Color.secondary)
                                .accessibilityHidden(true)
                            Text(choice.label).fontWeight(selected ? .semibold : .regular)
                        }
                        .font(.footnote)
                    }
                    .frame(maxWidth: .infinity, alignment: stacked ? .leading : .center)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(choice == .system ? "Follow system appearance" : choice.label)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.vertical, 8)
    }

    private func preview(_ choice: AppTheme) -> some View {
        miniature
            .environment(\.colorScheme, choice.colorScheme ?? .light)
            .overlay {
                if choice == .system {
                    miniature.environment(\.colorScheme, .dark)
                        .mask { HStack(spacing: 0) { Color.clear; Color.black } }
                }
            }
            .frame(maxWidth: 92).frame(height: 66)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .accessibilityHidden(true)
    }

    private var miniature: some View {
        VStack(alignment: .leading, spacing: 5) {
            Capsule().fill(.primary).frame(width: 24, height: 4)
            RoundedRectangle(cornerRadius: 5).fill(Ink.wash).frame(height: 18)
            ForEach(0..<2, id: \.self) { _ in
                HStack(spacing: 4) {
                    Circle().fill(Ink.accent).frame(width: 6, height: 6)
                    Capsule().fill(.secondary).frame(height: 3)
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Ink.canvas)
    }
}

@MainActor
private struct SigningSettings: View {
    @AppStorage("compressOutput") private var compressOutput = false
    @AppStorage("keepLongJobsRunning") private var keepLongJobsRunning = true
    @AppStorage("installAfterSigning") private var installAfterSigning = true
    @AppStorage(SigningIsland.settingKey) private var showIsland = true

    var body: some View {
        List {
            Section {
                Toggle("Install after signing", isOn: $installAfterSigning)
                Toggle("Compress output", isOn: $compressOutput)
            } header: {
                Text("Output")
            } footer: {
                Text("Turn off automatic installation to install later from My Apps. Compression makes smaller files but takes longer.")
            }
            Section {
                Toggle("Keep long jobs running", isOn: $keepLongJobsRunning)
            } footer: {
                Text("Helps signing and installation continue when you switch apps or lock the screen.")
            }
            Section {
                Toggle("Live Activities", isOn: $showIsland)
            } footer: {
                Text("Show progress on the Lock Screen and in the Dynamic Island on supported devices with iOS 16.1 or later.")
            }
        }
        .signerList()
        .navigationTitle("Signing").navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
private struct InstallingSettings: View {
    @EnvironmentObject var store: Store
    @AppStorage("installHelperURL") private var helperURL = InstallServer.defaultHelper
    @AppStorage("installLocalHTTPS") private var useLocalHTTPS = false
    @AppStorage("localHTTPSHost") private var webCertHost = "127.0.0.1"
    @State private var webCertPassword = ""
    @State private var hasWebCertificate = false
    @State private var banner: String?
    @State private var isError = false

    var body: some View {
        List {
            Section {
                Toggle("Use local HTTPS", isOn: $useLocalHTTPS)
            } footer: {
                Text(useLocalHTTPS
                     ? "Serve the app and its installation details from this device. The web certificate must match a host that points to this device."
                     : "The helper receives the app name, ID and a link to this device. The app itself stays on this device.")
            }
            if useLocalHTTPS {
                Section("Local HTTPS") {
                    Button(action: chooseCertificate) {
                        LabeledContent("Web certificate (.p12)", value: hasWebCertificate ? "Replace" : "Choose")
                    }
                    SecureField("Web certificate password", text: $webCertPassword)
                        .textContentType(.password)
                        .onChange(of: webCertPassword) { new in
                            SecretStore.set(new, for: "localHTTPSPassword")
                        }
                    LabeledContent("Host") {
                        TextField("127.0.0.1", text: $webCertHost)
                            .keyboardType(.URL).multilineTextAlignment(.trailing)
                    }
                }
            } else {
                Section("Helper address") {
                    TextField("https://…", text: $helperURL)
                        .keyboardType(.URL).accessibilityLabel("Helper address")
                    Button("Restore default address") { helperURL = InstallServer.defaultHelper }
                }
            }
        }
        .signerList()
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle("Installing").navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) { Notice(text: $banner, isError: isError) }
        .onAppear {
            webCertPassword = SecretStore.get("localHTTPSPassword") ?? ""
            hasWebCertificate = FileManager.default.fileExists(atPath: certificateURL.path)
        }
    }

    private var certificateURL: URL { store.root.appendingPathComponent("local-https.p12") }

    private func chooseCertificate() {
        DocumentPicker.present(multiple: false) { urls in
            guard let url = urls.first else { return }
            do {
                try Data(contentsOf: url).write(to: certificateURL, options: .atomic)
                hasWebCertificate = true
                isError = false
                banner = "Web certificate added"
            } catch {
                isError = true
                banner = error.localizedDescription
            }
        }
    }
}

@MainActor
private struct DeviceSettings: View {
    @ObservedObject var udid: UDIDReader
    @ObservedObject var device: DeviceInstaller
    @AppStorage(DeviceInstaller.hostKey) private var pairingHost = "127.0.0.1"
    @AppStorage(DeviceInstaller.portKey) private var pairingPort = 62078
    @AppStorage(DeviceInstaller.fileKey) private var pairingFile = "kept"

    var body: some View {
        List {
            Section {
                NavigationLink {
                    UDIDView(udid: udid)
                } label: {
                    ToolLabel(symbol: "number", title: "Device UDID")
                }
            }
            Section {
                LabeledContent("Pairing file", value: DeviceInstaller.hasPairingFile ? pairingFile : "None")
                LabeledContent("Address") {
                    TextField("127.0.0.1", text: $pairingHost)
                        .multilineTextAlignment(.trailing)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                }
                LabeledContent("Port") {
                    TextField("62078", value: $pairingPort, format: .number.grouping(.never))
                        .multilineTextAlignment(.trailing).keyboardType(.numberPad)
                }
            } header: {
                Text("Pairing")
            } footer: {
                Text("To install through the iOS device service, select a pairing file in Files and start a tunnel app such as StosVPN.")
            }
            Section {
                Button {
                    Task { await device.check() }
                } label: {
                    if device.busy {
                        HStack { ProgressView(); Text("Checking…") }
                    } else {
                        Label("Check install service", systemImage: "network")
                    }
                }
                .disabled(device.busy)
                if let saw = device.sawService {
                    Label("Connected: \(saw)", systemImage: "checkmark.circle")
                        .font(.subheadline).foregroundStyle(Ink.good)
                }
                if let problem = device.problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .font(.subheadline).foregroundStyle(Ink.warning)
                }
            }
        }
        .signerList()
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle("Device").navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
struct UDIDView: View {
    @ObservedObject var udid: UDIDReader
    @EnvironmentObject private var store: Store
    @State private var notice: String?
    @State private var includeSerial = false
    @State private var listed: [ListedID] = []

    private struct ListedID: Sendable {
        let source: String
        let value: String
    }

    var body: some View {
        let imported = store.profiles.map { store.profileURL(for: $0) }
        List {
            if let id = udid.udid {
                Section {
                    copyableID(id)
                } header: {
                    Text("UDID received from Settings")
                } footer: {
                    Text("Signer received the ID even if Settings couldn’t finish installing the profile.")
                }
                if let serial = udid.serial {
                    Section("Serial number") { Text(serial).font(.footnote.monospaced()).textSelection(.enabled) }
                }
            } else {
                Section {
                    if udid.isWaiting && udid.error == nil {
                        HStack {
                            ProgressView()
                            Text(udid.profileSent ? "Profile sent. Waiting for Settings…" : "Waiting for profile download…")
                        }
                    } else {
                        Button {
                            Task { await udid.start(includeSerial: includeSerial) }
                        } label: {
                            Label(udid.error == nil ? "Read device ID" : "Try Again", systemImage: "iphone")
                        }
                        Toggle("Also request serial number", isOn: $includeSerial)
                    }
                    if udid.isWaiting {
                        Button("Cancel", role: .cancel) { udid.stop() }
                    }
                } header: {
                    Text("Read through iOS Settings")
                } footer: {
                    if let error = udid.error {
                        Label(error, systemImage: "exclamationmark.circle").foregroundStyle(Ink.danger)
                    } else if udid.profileSent {
                        Text("Open Settings → Profile Downloaded. Review and install “Read this phone’s ID” within two minutes. Return here even if Settings reports an error.")
                    } else if udid.isWaiting {
                        Text("Allow the download in your browser, then open Settings → Profile Downloaded.")
                    } else {
                        Text("The profile sends the requested details to Signer on this phone only.")
                    }
                }
            }
            if !listed.isEmpty {
                Section("Profile-listed UDIDs · No install needed") {
                    ForEach(listed, id: \.source) { entry in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(entry.source).font(.headline)
                            Text("Profile-listed UDID, not a verified reading of this phone.")
                                .font(.footnote).foregroundStyle(.secondary)
                            copyableID(entry.value, fromProfile: true)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
        .signerList()
        .navigationTitle("Device UDID").navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) { Notice(text: $notice) }
        .task(id: imported) {
            listed = []
            let scan = Task.detached(priority: .utility) {
                let embedded = Bundle.main.bundleURL.appendingPathComponent("embedded.mobileprovision")
                var results: [ListedID] = []
                for (index, url) in ([embedded] + imported).enumerated() {
                    if Task.isCancelled { break }
                    guard url.isFileURL, let profile = try? ProvisioningProfile(url: url),
                          !profile.isEnterprise, let id = UDIDRequest.singleDevice(profile.devices) else { continue }
                    let source = index == 0 ? "Signer’s embedded profile" : "Imported profile \(index)"
                    results.append(ListedID(source: source, value: id))
                }
                return results
            }
            let results = await withTaskCancellationHandler(operation: { await scan.value }, onCancel: { scan.cancel() })
            guard !Task.isCancelled else { return }
            listed = results
        }
    }

    private func copyableID(_ id: String, fromProfile: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(id).font(.footnote.monospaced()).textSelection(.enabled)
            Button {
                UIPasteboard.general.setItems([["public.utf8-plain-text": id]], options: [.localOnly: true])
                notice = fromProfile ? "Profile-listed UDID copied" : "UDID copied"
            } label: {
                Label(fromProfile ? "Copy profile-listed UDID" : "Copy UDID", systemImage: "doc.on.doc")
            }
        }
    }
}

private struct SourceSettings: View {
    @AppStorage(BackgroundRefresh.settingKey) private var checkInBackground = false

    var body: some View {
        List {
            Section {
                Toggle("Background updates", isOn: $checkInBackground)
            } footer: {
                Text("Switching tabs never refreshes sources. Pull down in Sources or My Apps to check for updates. Turn this on to also let iOS check in the background and notify you.")
            }
            Section("Siri and Shortcuts") {
                ToolLabel(symbol: "square.stack.3d.up", title: "Available in Shortcuts",
                          detail: "Check my sources, Updates waiting, Sign an app and Install an app.")
            }
        }
        .signerList()
        .navigationTitle("Sources").navigationBarTitleDisplayMode(.inline)
        .onChange(of: checkInBackground) { on in
            Task {
                if on { await BackgroundRefresh.askAboutNotifications() }
                else { await SourceLoader.shared.cancelBackgroundChecks() }
                BackgroundRefresh.schedule()
            }
        }
    }
}

@MainActor
private struct DiagnosticSettings: View {
    @AppStorage(SigningRunner.traceKey) private var writeTrace = true

    var body: some View {
        let summary = Trace.summary(of: Paths.trace) ?? Trace.summary(of: Paths.tracePrevious) ?? "No trace yet"
        let failed = summary.hasPrefix("closed unexpectedly") || summary.hasPrefix("stopped: ")
        List {
            Section {
                Toggle("Record signing trace", isOn: $writeTrace)
            } footer: {
                Text("Save each step on this device so you can see where signing stopped if the app closes unexpectedly.")
            }
            Section {
                NavigationLink {
                    TraceView()
                } label: {
                    ToolLabel(symbol: failed ? "exclamationmark.triangle" : "doc.text", title: "Last run",
                              detail: summary, color: failed ? Ink.danger : Ink.accent)
                }
            }
        }
        .signerList()
        .navigationTitle("Diagnostics").navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor
private struct StorageSettings: View {
    @EnvironmentObject var store: Store
    @State private var confirmingClear = false

    var body: some View {
        List {
            Section("My Apps") {
                LabeledContent("Apps", value: String(store.library.count))
                LabeledContent("Total size", value: storageText)
                if store.leftoversFreed > 0 {
                    let freed = ByteCountFormatter.string(fromByteCount: store.leftoversFreed, countStyle: .file)
                    Label("Recovered \(freed) from an interrupted signing job.", systemImage: "checkmark.circle")
                        .font(.subheadline).foregroundStyle(Ink.good)
                }
            }
            Section {
                Button(role: .destructive) {
                    confirmingClear = true
                } label: {
                    Label("Clear library", systemImage: "trash")
                }
                .disabled(store.library.isEmpty)
                .confirmationDialog("Clear My Apps?", isPresented: $confirmingClear, titleVisibility: .visible) {
                    Button("Clear library", role: .destructive) { store.library.forEach(store.deleteApp) }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This removes all entries and deletes copies stored only in My Apps. Files and installed apps are not affected. This can’t be undone.")
                }
            }
        }
        .signerList()
        .navigationTitle("Storage").navigationBarTitleDisplayMode(.inline)
    }

    private var storageText: String {
        let total = store.library.reduce(0) { $0 + $1.bytes }
        return ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
    }
}
