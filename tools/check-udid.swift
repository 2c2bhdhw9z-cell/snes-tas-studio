// swiftc App/Signer/Install/UDIDRequest.swift tools/check-udid.swift -o /tmp/check-udid
// On macOS include LoopbackListener.swift and UDIDReader.swift to run the live local exchange too.
import Foundation
#if os(macOS)
import Network

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
#endif

@main
struct CheckUDID {
    static func callback(in profile: Data, port: Int, serial: Bool = false) throws -> URL {
        let plist = try PropertyListSerialization.propertyList(from: profile, format: nil) as! [String: Any]
        precondition(plist["PayloadType"] as? String == "Profile Service")
        let content = plist["PayloadContent"] as! [String: Any]
        precondition(content["DeviceAttributes"] as? [String] == (serial ? ["UDID", "SERIAL"] : ["UDID"]))
        let url = URL(string: content["URL"] as! String)!
        precondition(port > 0 && url.absoluteString == "http://127.0.0.1:\(port)/udid")
        return url
    }

    @MainActor static func main() async throws {
        _ = try callback(in: UDIDRequest.profile(port: 51_234), port: 51_234)
        _ = try callback(in: UDIDRequest.profile(port: 51_234, includeSerial: true), port: 51_234, serial: true)
        // Never use real device identifiers in CI.
        let id = "ABCDEF01-0123456789ABCDEF"
        let legacy = String(repeating: "ab", count: 20)
        precondition(UDIDRequest.singleDevice([legacy]) == legacy)
        precondition(UDIDRequest.singleDevice([id]) == id)
        for list in [[], [id, id], [legacy, id], [id, ""], [""], [id + "\n"], [legacy + "1"],
                     ["ABCDEF01-0123456789ABCDEG"], ["ABCDEF010123456789ABCDEF"], ["not-an-id"]] {
            precondition(UDIDRequest.singleDevice(list) == nil)
        }
        let serial = "TEST-SERIAL"
        let xml = try PropertyListSerialization.data(fromPropertyList: ["UDID": id, "SERIAL": serial], format: .xml, options: 0)
        let body = Data([0xff, 0x80, 0x00]) + xml + Data([0xaa, 0xfe])
        let binary = try PropertyListSerialization.data(fromPropertyList: ["UDID": legacy], format: .binary, options: 0)
        for (payload, expected) in [(body, UDIDRequest.device(id: id, serial: serial)), (binary, .device(id: legacy, serial: nil))] {
            let header = Data("POST /udid HTTP/1.1\r\ncOnTeNt-LeNgTh: \(payload.count)\r\n\r\n".utf8)
            let request = header + payload
            for split in 0..<request.count {
                precondition(UDIDRequest.parse(request.prefix(split), complete: false) == .incomplete)
            }
            precondition(UDIDRequest.parse(request, complete: false) == expected)
            precondition(UDIDRequest.parse(request.dropLast(), complete: true) == .invalid)
            precondition(UDIDRequest.parse(request + Data([0]), complete: true) == .invalid)
        }
        precondition(UDIDRequest.parse(Data("GET /profile HTTP/1.1\r\n\r\n".utf8), complete: false) == .profileDownload)
        precondition(UDIDRequest.parse(Data("GET /done HTTP/1.1\r\n\r\n".utf8), complete: false) == .done)
        for route in ["POST /other", "POST /done", "GET /done?query", "GET /udid"] {
            precondition(UDIDRequest.parse(Data("\(route) HTTP/1.1\r\n\r\n".utf8) + body, complete: true) == .notFound)
        }
        for field in ["Content-Length: -1", "Content-Length: 999999", "Content-Length: 1\r\nContent-Length: 2", "Transfer-Encoding: chunked"] {
            let request = Data("POST /udid HTTP/1.1\r\n\(field)\r\n\r\n".utf8) + body
            precondition(UDIDRequest.parse(request, complete: true) == .invalid)
        }
        let bad = Data("POST /udid HTTP/1.1\r\n\r\n<plist><dict/></plist>".utf8)
        precondition(UDIDRequest.parse(bad, complete: true) == .invalid)
        precondition(UDIDRequest.parse(Data(count: 256 * 1024 + 1), complete: false) == .invalid)
        let redirect = String(decoding: UDIDRequest.redirect(port: 51_234), as: UTF8.self)
        precondition(redirect.hasPrefix("HTTP/1.1 301 Moved Permanently\r\nLocation: http://127.0.0.1:51234/done\r\n"))
        precondition(redirect.contains("Content-Length: 0\r\n") && redirect.hasSuffix("\r\n\r\n"))
        let completion = String(decoding: UDIDRequest.completion, as: UTF8.self)
        precondition(completion.contains("Return to Signer") && !completion.contains("://"))
        for response in [redirect, completion] {
            precondition(response.contains("Cache-Control: no-store\r\n") && !response.contains(id) && !response.contains(serial))
        }
        print("Single-device selection, profile, fragmented callbacks, invalid input and private responses passed")

        #if os(macOS)
        // A fixed endpoint is used by the installer. The reader needs an automatically assigned port.
        let fixed = try NWListener.loopback(port: 14302)
        fixed.newConnectionHandler = { $0.cancel() }
        let port = await fixed.startAndWaitForPort()
        precondition(port == 14302)
        defer { fixed.cancel() }

        let reader = UDIDReader()
        defer { reader.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        for follow in [true, false] {
            await reader.start(includeSerial: follow)
            guard let url = reader.profileURL, let bound = url.port else { fatalError(reader.error ?? "No profile URL") }
            precondition(reader.isWaiting && reader.udid == nil && !reader.profileSent && url.host == "127.0.0.1" && bound != 14302)
            let done = URL(string: "http://127.0.0.1:\(bound)/done")!
            let (_, early) = try await session.data(from: done)
            precondition((early as? HTTPURLResponse)?.statusCode == 404 && reader.isWaiting)
            let (profile, response) = try await session.data(from: url)
            precondition(response.mimeType == "application/x-apple-aspen-config")
            for _ in 0..<50 where !reader.profileSent { try await Task.sleep(nanoseconds: 10_000_000) }
            precondition(reader.profileSent && reader.udid == nil)
            var post = URLRequest(url: try callback(in: profile, port: bound, serial: follow))
            post.httpMethod = "POST"
            post.setValue("application/pkcs7-signature", forHTTPHeaderField: "Content-Type")
            post.httpBody = Data("<plist><dict/></plist>".utf8)
            let (_, rejected) = try await session.data(for: post)
            precondition((rejected as? HTTPURLResponse)?.statusCode == 400 && reader.error != nil && reader.udid == nil)
            post.httpBody = body
            let (reply, status) = try await session.data(for: post)
            let moved = status as! HTTPURLResponse
            precondition(moved.statusCode == 301 && reply.isEmpty && moved.value(forHTTPHeaderField: "Location") == done.absoluteString)
            precondition(moved.value(forHTTPHeaderField: "Cache-Control") == "no-store")
            precondition(reader.udid == id && reader.error == nil && reader.isWaiting)
            if follow {
                let (page, result) = try await session.data(from: done)
                precondition((result as? HTTPURLResponse)?.statusCode == 200 && result.mimeType == "text/html")
                precondition((result as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control") == "no-store")
                let text = String(decoding: page, as: UTF8.self)
                precondition(text.contains("Return to Signer") && !text.contains(id) && !text.contains(serial))
            }
            for _ in 0..<(follow ? 100 : 700) where reader.isWaiting { try await Task.sleep(nanoseconds: 10_000_000) }
            precondition(!reader.isWaiting && reader.profileURL == nil && reader.error == nil)
            precondition(reader.udid == id && reader.serial == (follow ? serial : nil))
        }
        await reader.start()
        reader.stop()
        precondition(reader.profileURL == nil && !reader.isWaiting && reader.udid == nil)
        await reader.start()
        precondition(reader.isWaiting && !reader.profileSent && reader.error == nil)
        print("Local redirect, completion delivery, no-follow cleanup, retry and cancel passed")
        #endif
    }
}
