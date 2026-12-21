import Foundation

/// One local profile request. Only the HTTP headers are text: iOS can send
/// the binary envelope and the complete XML plist in the very same read.
enum UDIDRequest: Equatable {
    case incomplete, profileDownload, done, notFound, invalid
    case device(id: String, serial: String?)

    /// iOS UDIDs are 40 hexadecimal digits or 8 and 16 separated by a hyphen.
    /// Check the original count first: never pick one ID out of a larger list.
    static func singleDevice(_ devices: [String]) -> String? {
        guard devices.count == 1, let id = devices.first,
              id.range(of: #"\A(?:[a-fA-F0-9]{40}|[a-fA-F0-9]{8}-[a-fA-F0-9]{16})\z"#,
                       options: .regularExpression) != nil else { return nil }
        return id
    }

    static func parse(_ data: Data, complete: Bool) -> Self {
        let limit = 256 * 1024
        guard data.count <= limit else { return .invalid }
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else {
            return complete || data.count > 16_384 ? .invalid : .incomplete
        }
        guard separator.lowerBound - data.startIndex <= 16_384 else { return .invalid }
        let lines = String(decoding: data[..<separator.lowerBound], as: UTF8.self)
            .components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ")
        guard request.count == 3, request[2] == "HTTP/1.1" || request[2] == "HTTP/1.0" else { return .invalid }
        if request[0] == "GET", request[1] == "/profile" { return .profileDownload }
        if request[0] == "GET", request[1] == "/done" { return .done }
        guard request[0] == "POST", request[1] == "/udid" else { return .notFound }

        let body = data[separator.upperBound...]
        var length: Int?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { return .invalid }
            let name = line[..<colon]
            guard !name.isEmpty, !name.contains(where: { $0.isWhitespace }) else { return .invalid }
            switch name.lowercased() {
            case "transfer-encoding": return .invalid // Never parse framing bytes as CMS.
            case "content-length":
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard length == nil, value.utf8.allSatisfy({ (48...57).contains($0) }),
                      let count = Int(value), count > 0, count <= limit - (separator.upperBound - data.startIndex)
                else { return .invalid }
                length = count
            default: break
            }
        }
        if let length {
            if body.count < length { return complete ? .invalid : .incomplete }
            guard body.count == length else { return .invalid }
        }
        let plist: Data
        if body.starts(with: "bplist00".utf8) {
            guard length != nil || complete else { return .incomplete }
            plist = body
        } else {
            guard let start = body.range(of: Data("<plist".utf8)),
                  let end = body.range(of: Data("</plist>".utf8), in: start.upperBound..<body.endIndex) else {
                return length == nil && !complete ? .incomplete : .invalid
            }
            plist = body[start.lowerBound..<end.upperBound]
        }
        guard let fields = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let id = fields["UDID"] as? String, singleDevice([id]) != nil else { return .invalid }
        return .device(id: id, serial: fields["SERIAL"] as? String)
    }

    /// A 200 after the POST would be interpreted as another configuration profile.
    /// Never construct the redirect from the request's Host header or returned attributes.
    static func redirect(port: UInt16) -> Data {
        Data("HTTP/1.1 301 Moved Permanently\r\nLocation: http://127.0.0.1:\(port)/done\r\nCache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }

    static let completion = response(type: "text/html; charset=utf-8", data: Data("""
        <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
        <title>Signer</title><h1>Device ID received</h1><p>Return to Signer to view and copy your UDID.</p>
        """.utf8))

    static func response(_ status: String = "200 OK", type: String = "text/plain", data: Data = Data()) -> Data {
        var head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nCache-Control: no-store\r\n"
        head += "Content-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + data
    }

    /// The configuration profile that asks iOS for the device ID.
    static func profile(port: UInt16, includeSerial: Bool = false) -> Data {
        let description = includeSerial ? "device ID and serial number" : "device ID"
        let plist: [String: Any] = [
            "PayloadType": "Profile Service",
            "PayloadIdentifier": "com.continuum.signer.udid",
            "PayloadUUID": UUID().uuidString,
            "PayloadVersion": 1,
            "PayloadDisplayName": "Read this phone's ID",
            "PayloadDescription": "Sends your \(description) to Signer on this phone only.",
            "PayloadOrganization": "Signer",
            "PayloadContent": [
                "URL": "http://127.0.0.1:\(port)/udid",
                "DeviceAttributes": includeSerial ? ["UDID", "SERIAL"] : ["UDID"],
            ],
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)) ?? Data()
    }
}
