import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A single request per ephemeral session. URLSession's serial delegate queue owns
/// all mutable response state. Don't use data(for:) and check size after buffering.
private final class Transfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let limit: Int
    private var data = Data()
    private var completion: CheckedContinuation<(Int, Data), Error>?

    init(limit: Int) { self.limit = limit }

    func fetch(_ request: URLRequest) async throws -> (Int, Data) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 120
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await withCheckedThrowingContinuation { continuation in
            completion = continuation
            session.dataTask(with: request).resume()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let encoding = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Encoding")
        completionHandler(response.expectedContentLength <= limit && (encoding ?? "identity") == "identity" ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        guard chunk.count <= limit - data.count else { dataTask.cancel(); return }
        data.append(chunk)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { completion = nil }
        guard error == nil, let status = (task.response as? HTTPURLResponse)?.statusCode else {
            completion?.resume(throwing: Failure.telegram)
            return
        }
        completion?.resume(returning: (status, data))
    }
}

struct Telegram: Messaging {
    let owner: Int64
    let token: String

    private struct Response<T: Decodable>: Decodable {
        struct Parameters: Decodable { let retry_after: Int? }
        let ok: Bool
        let result: T?
        let parameters: Parameters?
    }

    private enum Method: String { case getUpdates, getFile, sendMessage, sendDocument }

    private func call<T: Decodable>(_ method: Method, fields: [String: Any] = [:],
                                    attachment: Data? = nil) async throws -> T {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/\(method.rawValue)") else {
            throw Failure.configuration
        }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let attachment {
            guard (1...Limits.output).contains(attachment.count) else { throw Failure.tooLarge }
            let boundary = UUID().uuidString
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            // The owner must be able to save the returned document to Files.
            var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"chat_id\"\r\n\r\n\(owner)\r\n".utf8)
            body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"document\"; filename=\"signed.ipa\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
            body.append(attachment)
            body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
            request.httpBody = body
        } else {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        }
        let (status, bytes) = try await Transfer(limit: 1 << 20).fetch(request)
        let response = try? JSONDecoder().decode(Response<T>.self, from: bytes)
        if status == 429 { throw Failure.retry(response?.parameters?.retry_after ?? 60) }
        guard status == 200, response?.ok == true, let result = response?.result else { throw Failure.telegram }
        return result
    }

    func poll(offset: Int64) async throws -> [Update] {
        try await call(.getUpdates, fields: ["allowed_updates": ["message"], "limit": 1,
                                             "timeout": offset == -1 ? 0 : 30, "offset": offset])
    }

    func reply(_ text: String) async throws -> Receipt {
        let keyboard = [["Sign IPA", "My Certificate"], ["Check P12", "Settings"]]
        return try await call(.sendMessage, fields: ["chat_id": owner, "text": text,
            "reply_markup": ["keyboard": keyboard, "resize_keyboard": true] as [String: Any]])
    }

    private struct Remote: Decodable {
        let file_unique_id: String
        let file_size: Int
        let file_path: String
    }

    static func allowedPath(_ path: String) -> Bool {
        path.utf8.count <= 200 && path.wholeMatch(of: #/documents/[A-Za-z0-9_-]+(?:\.[A-Za-z0-9_-]+)?/#) != nil
    }

    func download(_ doc: Document) async throws -> Data {
        guard doc.accepted else { throw Failure.rejected }
        let file: Remote = try await call(.getFile, fields: ["file_id": doc.file_id])
        guard file.file_unique_id == doc.file_unique_id, file.file_size == doc.file_size, Self.allowedPath(file.file_path),
              let url = URL(string: "https://api.telegram.org/file/bot\(token)/\(file.file_path)") else {
            throw Failure.rejected
        }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (status, bytes) = try await Transfer(limit: file.file_size).fetch(request)
        guard status == 200, bytes.count == file.file_size else { throw Failure.telegram }
        return bytes
    }

    func deliver(_ data: Data) async throws {
        let _: Receipt = try await call(.sendDocument, attachment: data)
    }
}
