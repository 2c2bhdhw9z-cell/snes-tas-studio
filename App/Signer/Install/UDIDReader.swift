import Foundation
import Network
import Combine
#if canImport(UIKit)
import UIKit
#endif

/// Reads this phone's device ID (its "UDID") without a computer.
///
/// iOS posts the requested attributes to a temporary server on 127.0.0.1.
/// The profile and the reply stay on this device.
@MainActor
final class UDIDReader: ObservableObject {
    @Published private(set) var udid: String?
    @Published private(set) var serial: String?
    @Published private(set) var isWaiting = false
    @Published private(set) var profileSent = false
    @Published private(set) var error: String?

    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var timeout: Task<Void, Never>?
    private var includeSerial = false
    private(set) var profileURL: URL?

    func start(includeSerial: Bool = false) async {
        stop()
        self.includeSerial = includeSerial
        error = nil
        udid = nil
        serial = nil
        isWaiting = true
        let server: NWListener
        do {
            // The profile is generated here, so let the OS choose a free loopback port.
            server = try NWListener.loopback()
        } catch {
            fail("Could not start the local reader. Tap Try Again.")
            return
        }
        listener = server
        server.newConnectionHandler = { [weak self, weak server] conn in
            Task { @MainActor in
                guard let self, let server, self.listener === server, self.profileURL != nil,
                      self.connections.count < 12 else { conn.cancel(); return }
                self.connections.append(conn)
                conn.start(queue: .global(qos: .userInitiated))
                self.receive(conn, buffer: Data())
            }
        }
        let port = await server.startAndWaitForPort()
        guard listener === server else { return } // Cancel or a newer attempt won.
        guard !Task.isCancelled else { stop(); return }
        guard let port, let url = URL(string: "http://127.0.0.1:\(port)/profile") else {
            fail("The local reader didn’t start. Tap Try Again to request another port.")
            return
        }
        profileURL = url
        // Keep the reader alive until stop() balances KeepAwake, even if the view goes away.
        timeout = Task {
            do { try await Task.sleep(nanoseconds: 120_000_000_000) } catch { return }
            guard listener === server, udid == nil else { return }
            fail(error ?? (profileSent
                ? "Profile sent, but no device ID came back from Settings. Try again with a new profile."
                : "The browser didn’t download the profile in time. Tap Try Again and allow the download."))
        }
        #if canImport(UIKit)
        // Safari and Settings are in front while the profile talks back to Signer.
        KeepAwake.shared.begin("reading device ID")
        let opened = await UIApplication.shared.open(url)
        if listener === server && !opened && !profileSent && udid == nil {
            fail("iOS couldn’t open the profile. Check your default browser and try again.")
        }
        #endif
    }

    private func fail(_ message: String) {
        stop()
        error = message
    }

    func stop() {
        listener?.cancel()
        listener = nil
        connections.forEach { $0.cancel() }
        connections.removeAll()
        timeout?.cancel()
        timeout = nil
        #if canImport(UIKit)
        if profileURL != nil { KeepAwake.shared.end() }
        #endif
        profileURL = nil
        profileSent = false
        isWaiting = false
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, self.connections.contains(where: { $0 === conn }),
                      let server = self.listener, let port = server.port?.rawValue, port > 0 else { return }
                guard error == nil, data?.isEmpty == false || (complete && !buffer.isEmpty) else {
                    self.close(conn); return
                }
                var all = buffer
                if let data { all.append(data) }
                switch UDIDRequest.parse(all, complete: complete) {
                case .incomplete:
                    self.receive(conn, buffer: all)
                case .profileDownload where self.udid == nil:
                    let profile = UDIDRequest.profile(port: port, includeSerial: self.includeSerial)
                    self.reply(on: conn, UDIDRequest.response(type: "application/x-apple-aspen-config", data: profile)) {
                        self.profileSent = true
                    }
                case .invalid:
                    self.reply(on: conn, UDIDRequest.response("400 Bad Request"))
                    if self.udid == nil && all.starts(with: "POST /udid ".utf8) {
                        self.error = "Settings replied without a readable device ID. Try again with a new profile."
                    }
                case .device(let id, let serial) where self.udid == nil:
                    self.error = nil
                    self.serial = self.includeSerial ? serial : nil
                    self.udid = id
                    // Settings may not follow the redirect. The reading is already usable.
                    self.timeout?.cancel()
                    self.timeout = Task {
                        do { try await Task.sleep(nanoseconds: 5_000_000_000) } catch { return }
                        guard self.listener === server else { return }
                        self.stop()
                    }
                    self.reply(on: conn, UDIDRequest.redirect(port: port))
                case .done where self.udid != nil:
                    self.reply(on: conn, UDIDRequest.completion) { self.stop() }
                default:
                    self.reply(on: conn, UDIDRequest.response("404 Not Found"))
                }
            }
        }
    }

    private func close(_ conn: NWConnection) {
        connections.removeAll { $0 === conn }
        conn.cancel()
    }

    private func reply(on conn: NWConnection, _ response: Data, delivered: (@MainActor @Sendable () -> Void)? = nil) {
        conn.send(content: response, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                guard let self, self.connections.contains(where: { $0 === conn }) else { return }
                // Cancelling the connection before this callback can discard the reply to iOS.
                self.close(conn)
                if error == nil { delivered?() }
            }
        })
    }
}
