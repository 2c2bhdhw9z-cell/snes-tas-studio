import SwiftUI
import SignKit

/// Installs a signed app, serving it to iOS from this phone.
struct InstallView: View {
    @EnvironmentObject var store: Store
    @Environment(\.dismiss) var dismiss
    @StateObject private var server = InstallServer()
    @StateObject private var device = DeviceInstaller()
    @AppStorage("installHelperURL") private var helperURL = InstallServer.defaultHelper
    @AppStorage("installLocalHTTPS") private var useLocalHTTPS = false

    let app: LibraryApp

    @State private var preparation: Task<Void, Never>?
    private var preparing: Bool { preparation != nil }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 16) {
                        AppIcon(url: app.iconURL, size: 68)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(app.name).font(.title3.bold())
                            Text(app.bundleID).font(.subheadline).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Text([app.version, app.sizeText].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 10)
                }
                status
                Section("Install Method") {
                    ToolLabel(symbol: useLocalHTTPS ? "lock.shield.fill" : "network",
                              title: useLocalHTTPS ? "Local HTTPS" : "HTTPS Helper",
                              detail: explanation)
                }
                if DeviceInstaller.hasPairingFile { pairing }
                if !server.log.isEmpty {
                    Section {
                        DisclosureGroup("Activity Log") {
                            ForEach(server.log.indices.reversed(), id: \.self) { index in
                                Text(server.log[index]).font(.footnote.monospaced()).textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            .signerList()
            .navigationTitle("Install App")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { action.actionDock() }
            .onChange(of: server.stage) { stage in
                if case .handedOff = stage { store.installFinished(app) }
            }
            .onChange(of: device.done) { done in
                if done { store.installFinished(app) }
            }
            .onDisappear { stop() }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch server.stage {
        case .failed(let message):
            Section {
                ToolLabel(symbol: "exclamationmark.triangle.fill", title: "Couldn’t install", detail: message,
                          color: Ink.danger)
                Text("Check Settings → Installing and make sure your network allows local connections.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        case .handedOff:
            Section {
                ToolLabel(symbol: "checkmark.circle.fill", title: "Sent to iOS",
                          detail: "Check your Home Screen for progress. If the icon stays on Waiting, close Signer and check again.",
                          color: Ink.good)
            }
        default: EmptyView()
        }
    }

    @ViewBuilder
    private var action: some View {
        if preparing || busy {
            HStack(spacing: 16) {
                if case .downloading(let fraction) = server.stage {
                    ProgressView(value: fraction) {
                        Text("Copying to iOS").font(.headline)
                    } currentValueLabel: {
                        Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                    }
                } else {
                    ProgressView()
                    Text(server.stage == .askedIOS ? "Waiting for iOS…" : "Preparing…")
                        .font(.headline)
                    Spacer(minLength: 0)
                }
                Button(role: .destructive, action: stop) {
                    Image(systemName: "stop.circle.fill").font(.title).frame(width: 44, height: 44)
                }.accessibilityLabel("Stop installing")
            }
        } else {
            Button {
                preparation = Task {
                    await start()
                    if !Task.isCancelled { preparation = nil }
                }
            } label: {
                Label(buttonTitle, systemImage: "arrow.down.app")
            }
            .buttonStyle(PrimaryActionStyle())
            .disabled(device.busy)
        }
    }

    private var pairing: some View {
        Section {
            Button {
                Task { await device.install(ipa: app.fileURL, bundleID: app.bundleID) }
            } label: {
                Label(device.busy ? "Installing…" : "Use Pairing File", systemImage: "iphone")
            }
            .disabled(device.busy || busy || preparing)
            if device.busy || device.fraction > 0 { ProgressView(value: device.fraction) }
            if !device.step.isEmpty { Text(device.step).font(.footnote).foregroundStyle(.secondary) }
            if device.done {
                Label("Sent to iOS", systemImage: "checkmark.circle.fill").foregroundStyle(Ink.good)
            }
            if let problem = device.problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline).foregroundStyle(Ink.warning)
            }
        } header: { Text("Alternative") } footer: {
            Text("Connects directly to the iOS install service. Start your tunnel app and check the address in Settings → Device.")
        }
    }

    private var busy: Bool {
        switch server.stage {
        case .idle, .failed, .handedOff: return false
        default: return true
        }
    }

    private var buttonTitle: String {
        switch server.stage {
        case .handedOff: return "Install Again"
        case .failed: return "Try Again"
        default: return "Install App"
        }
    }

    private var explanation: String {
        if useLocalHTTPS {
            return "The app and its installation details are served from this device. Nothing is uploaded."
        }
        if helperURL.isEmpty {
            return "No helper configured. Add an address or enable local HTTPS in Settings → Installing."
        }
        let host = URL(string: helperURL)?.host ?? "The helper"
        return "\(host) receives the app name, bundle ID and a link back to this device. The IPA stays on this device."
    }

    private func stop() {
        preparation?.cancel()
        preparation = nil
        server.stop()
        if busy {
            server.stage = .idle
            store.installCancelled()
        }
    }

    func start() async {
        guard !Task.isCancelled else { return }
        let route: InstallServer.Route
        if useLocalHTTPS {
            // The on-phone route was switched on, so it is not silently swapped for the helper
            // while the screen still says nothing is uploaded.
            guard let p12 = localWebCertificate() else {
                server.stage = .failed("Local HTTPS requires a web certificate. Add a .p12 in Settings → Installing or turn off local HTTPS.")
                return
            }
            route = .localHTTPS(p12: p12.data, password: p12.password, host: p12.host)
        } else if let url = URL(string: helperURL), !helperURL.isEmpty {
            route = .helper(url)
        } else {
            server.stage = .failed("No install method is set up yet. Open Settings → Installing.")
            return
        }
        // Reading the app for its icon took long enough to freeze the screen on a big one.
        // The library already has the icon, so only read the file when it does not.
        var iconPNG: Data?
        if app.iconURL == nil || !FileManager.default.fileExists(atPath: app.iconURL?.path ?? "") {
            let url = app.fileURL
            iconPNG = await Task.detached(priority: .userInitiated) {
                (try? IPAInfo.read(url))?.iconPNG
            }.value
        }
        guard !Task.isCancelled else { return }
        await server.start(ipa: app.fileURL, bundleID: app.bundleID,
                           version: app.version.isEmpty ? "1.0" : app.version,
                           title: app.name, iconPNG: iconPNG, route: route)
    }

    /// The web certificate used when everything is done on the phone.
    func localWebCertificate() -> (data: Data, password: String, host: String)? {
        let url = store.root.appendingPathComponent("local-https.p12")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let password = SecretStore.get("localHTTPSPassword")
            ?? UserDefaults.standard.string(forKey: "localHTTPSPassword") ?? ""
        let host = UserDefaults.standard.string(forKey: "localHTTPSHost") ?? "127.0.0.1"
        return (data, password, host)
    }
}
