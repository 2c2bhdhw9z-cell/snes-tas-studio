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
    @Published var udid: String?
    @Published var serial: String?
    @Published var isWaiting = false
    @Published var error: String?

    private var listener: NWListener?
    private var connections: [NWConnection] = []
    private var timeout: Task<Void, Never>?
    private(set) var profileURL: URL?

    func start() async {
        stop()
        error = nil
        udid = nil
        serial = nil
        isWaiting = true
        let server: NWListener
        do {
            // The profile is generated here, so let the OS choose a free loopback port.
            server = try NWListener.loopback()
        } catch {
            fail("Could not start the local reader: \(error.localizedDescription)")
            return
        }
        listener = server
        server.newConnectionHandler = { [weak self, weak server] conn in
            Task { @MainActor in
                guard let self, let server, self.listener === server else { conn.cancel(); return }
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
        timeout = Task { [weak self, weak server] in
            do { try await Task.sleep(nanoseconds: 120_000_000_000) } catch { return }
            guard let self, let server, self.listener === server else { return }
            self.fail("The request expired. Tap Try Again and install the new profile in Settings.")
        }
        #if canImport(UIKit)
        // Safari and Settings are in front while the profile talks back to Signer.
        KeepAwake.shared.begin("reading device ID")
        let opened = await UIApplication.shared.open(url)
        if listener === server && !opened {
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
        isWaiting = false
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self, self.connections.contains(where: { $0 === conn }) else { return }
                guard error == nil, let data, !data.isEmpty else { self.close(conn); return }
                var all = buffer
                all.append(data)
                switch UDIDRequest.parse(all, complete: complete) {
                case .incomplete:
                    self.receive(conn, buffer: all)
                case .profileDownload:
                    guard let port = self.listener?.port?.rawValue, port > 0 else { self.close(conn); return }
                    self.reply(on: conn, data: UDIDRequest.profile(port: port), type: "application/x-apple-aspen-config")
                case .notFound:
                    self.reply(on: conn, status: "404 Not Found")
                case .invalid:
                    self.reply(on: conn, status: "400 Bad Request")
                    if all.starts(with: "POST /udid ".utf8) {
                        self.error = "The profile didn’t return a device ID. Cancel and try again."
                    }
                case .device(let id, let serial):
                    guard self.udid == nil else { self.close(conn); return }
                    self.error = nil
                    self.serial = serial
                    self.udid = id
                    self.reply(on: conn, data: Data("Done. Return to Signer.".utf8), finish: true)
                }
            }
        }
    }

    private func close(_ conn: NWConnection) {
        connections.removeAll { $0 === conn }
        conn.cancel()
    }

    private func reply(on conn: NWConnection, status: String = "200 OK", data: Data = Data(),
                       type: String = "text/plain", finish: Bool = false) {
        var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nCache-Control: no-store\r\n"
        head += "Content-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        conn.send(content: Data(head.utf8) + data, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in
                guard let self, self.connections.contains(where: { $0 === conn }) else { return }
                // Cancelling the connection before this callback can discard the reply to iOS.
                self.close(conn)
                if finish { self.stop() }
            }
        })
    }
}
