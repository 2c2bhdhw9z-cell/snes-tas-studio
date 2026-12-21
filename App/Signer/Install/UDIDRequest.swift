import Foundation

/// One local profile request. Only the HTTP headers are text: iOS can send
/// the binary envelope and the complete XML plist in the very same read.
enum UDIDRequest: Equatable {
    case incomplete, profileDownload, notFound, invalid
    case device(id: String, serial: String?)

    static func parse(_ data: Data, complete: Bool) -> Self {
        guard data.count <= 256 * 1024 else { return .invalid }
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else {
            return complete || data.count > 16_384 ? .invalid : .incomplete
        }
        let lines = String(decoding: data[..<separator.lowerBound], as: UTF8.self)
            .components(separatedBy: "\r\n")
        let request = lines[0].split(separator: " ")
        guard request.count == 3 else { return .invalid }
        if request[0] == "GET", request[1] == "/profile" { return .profileDownload }
        guard request[0] == "POST", request[1] == "/udid" else { return .notFound }

        let body = data[separator.upperBound...]
        let length = lines.first { $0.lowercased().hasPrefix("content-length:") }
        if let length {
            let value = length.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
            guard let count = Int(value), count > 0, count <= 256 * 1024 else { return .invalid }
            if body.count < count { return complete ? .invalid : .incomplete }
            guard body.count == count else { return .invalid }
        }
        guard let start = body.range(of: Data("<plist".utf8)),
              let end = body.range(of: Data("</plist>".utf8), in: start.upperBound..<body.endIndex) else {
            return length == nil && !complete ? .incomplete : .invalid
        }
        let xml = body[start.lowerBound..<end.upperBound]
        guard let fields = try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any],
              let id = (fields["UDID"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !id.isEmpty else { return .invalid }
        return .device(id: id, serial: fields["SERIAL"] as? String)
    }

    /// The configuration profile that asks iOS for the device ID.
    static func profile(port: UInt16) -> Data {
        let plist: [String: Any] = [
            "PayloadType": "Profile Service",
            "PayloadIdentifier": "com.continuum.signer.udid",
            "PayloadUUID": UUID().uuidString,
            "PayloadVersion": 1,
            "PayloadDisplayName": "Read this phone's ID",
            "PayloadDescription": "Sends this device’s ID and serial number back to the Signer app on this phone. Nothing leaves the device.",
            "PayloadOrganization": "Signer",
            "PayloadContent": [
                "URL": "http://127.0.0.1:\(port)/udid",
                "DeviceAttributes": ["UDID", "SERIAL"],
            ],
        ]
        return (try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)) ?? Data()
    }
}
