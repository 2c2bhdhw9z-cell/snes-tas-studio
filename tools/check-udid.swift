// swiftc App/Signer/Install/UDIDRequest.swift tools/check-udid.swift -o /tmp/check-udid
// On macOS include LoopbackListener.swift and UDIDReader.swift to run the live local exchange too.
import Foundation
#if canImport(Network)
import Network
#endif

@main
struct CheckUDID {
    static func callback(in profile: Data, port: Int) throws -> URL {
        let plist = try PropertyListSerialization.propertyList(from: profile, format: nil) as! [String: Any]
        precondition(plist["PayloadType"] as? String == "Profile Service")
        let content = plist["PayloadContent"] as! [String: Any]
        precondition(content["DeviceAttributes"] as? [String] == ["UDID", "SERIAL"])
        let url = URL(string: content["URL"] as! String)!
        precondition(port > 0 && url.absoluteString == "http://127.0.0.1:\(port)/udid")
        return url
    }

    @MainActor static func main() async throws {
        _ = try callback(in: UDIDRequest.profile(port: 51_234), port: 51_234)
        let fields = ["UDID": "TEST-DEVICE", "SERIAL": "TEST-SERIAL"]
        let xml = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
        // Binary bytes on both sides of the plist. Never use a real device identifier in CI.
        let body = Data([0xff, 0x80, 0x00]) + xml + Data([0xaa, 0xfe])
        let header = Data("POST /udid HTTP/1.1\r\ncOnTeNt-LeNgTh: \(body.count)\r\n\r\n".utf8)
        let request = header + body
        for split in 0..<request.count {
            precondition(UDIDRequest.parse(request.prefix(split), complete: false) == .incomplete)
        }
        precondition(UDIDRequest.parse(request, complete: false) == .device(id: "TEST-DEVICE", serial: "TEST-SERIAL"))
        precondition(UDIDRequest.parse(request.dropLast(), complete: true) == .invalid)
        precondition(UDIDRequest.parse(Data("GET /profile HTTP/1.1\r\n\r\n".utf8), complete: false) == .profileDownload)
        precondition(UDIDRequest.parse(Data("POST /other HTTP/1.1\r\n\r\n".utf8) + body, complete: true) == .notFound)
        let bad = Data("POST /udid HTTP/1.1\r\n\r\n<plist><dict/></plist>".utf8)
        precondition(UDIDRequest.parse(bad, complete: true) == .invalid)
        precondition(UDIDRequest.parse(Data(count: 256 * 1024 + 1), complete: false) == .invalid)
        print("Profile, fragmented binary response, wrong path and invalid input passed")

        #if os(macOS)
        // A fixed endpoint is used by the installer. The reader needs an automatically assigned port.
        let fixed = try NWListener.loopback(port: 14302)
        fixed.newConnectionHandler = { $0.cancel() }
        let port = await fixed.startAndWaitForPort()
        precondition(port == 14302)
        defer { fixed.cancel() }

        let reader = UDIDReader()
        await reader.start()
        defer { reader.stop() }
        guard let url = reader.profileURL, let bound = url.port else { fatalError(reader.error ?? "No profile URL") }
        precondition(reader.isWaiting && url.host == "127.0.0.1" && bound != 14302)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (profile, response) = try await session.data(from: url)
        precondition(response.mimeType == "application/x-apple-aspen-config")
        var post = URLRequest(url: try callback(in: profile, port: bound))
        post.httpMethod = "POST"
        post.httpBody = body
        post.setValue("application/pkcs7-signature", forHTTPHeaderField: "Content-Type")
        let (reply, status) = try await session.data(for: post)
        precondition((status as? HTTPURLResponse)?.statusCode == 200 && !reply.isEmpty)
        for _ in 0..<50 where reader.isWaiting { try await Task.sleep(nanoseconds: 10_000_000) }
        precondition(!reader.isWaiting && reader.error == nil && reader.udid == "TEST-DEVICE" && reader.serial == "TEST-SERIAL")
        await reader.start()
        precondition(reader.isWaiting && reader.udid == nil)
        reader.stop()
        precondition(reader.profileURL == nil && !reader.isWaiting)
        print("Fixed and dynamic loopback, local GET/POST, reply delivery, retry and cancel passed")
        #endif
    }
}
