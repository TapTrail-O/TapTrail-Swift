import Foundation

struct BatchReply: Sendable {
    let status: Int
    let retryAfter: String?
    let body: Data
}

protocol BatchTransport: Sendable {
    func send(_ body: Data) async throws -> BatchReply
}

final class HTTPTransport: BatchTransport {
    private let url: URL
    private let writeKey: String
    private let bundleID: String?
    private let session: URLSession

    init(url: URL, writeKey: String, bundleID: String? = Bundle.main.bundleIdentifier,
         configuration: URLSessionConfiguration = .ephemeral) {
        self.url = url
        self.writeKey = writeKey
        self.bundleID = bundleID
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    func send(_ body: Data) async throws -> BatchReply {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue(writeKey, forHTTPHeaderField: "X-TapTrail-Key")
        request.setValue(bundleID, forHTTPHeaderField: "X-TapTrail-Bundle-ID")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return BatchReply(
            status: response.statusCode, retryAfter: response.value(forHTTPHeaderField: "Retry-After"), body: data
        )
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct IPinfoCountry: Decodable {
    private static let lookupTimeout: TimeInterval = 10
    let country: String

    static func lookup(configuration: URLSessionConfiguration = .ephemeral) async -> String? {
        guard let url = URL(string: "https://ipinfo.io/json") else { return nil }
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        configuration.timeoutIntervalForRequest = lookupTimeout
        configuration.timeoutIntervalForResource = lookupTimeout
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let code = try? JSONDecoder().decode(Self.self, from: data).country,
            code.utf8.count == 2, code.utf8.allSatisfy({ (65...90).contains($0) })
        else { return nil }
        return code
    }
}

struct BatchAcknowledgement: Decodable {
    let results: [Item]

    struct Item: Decodable {
        let index: Int
        let status: Status
        let code: RejectionCode?

        enum Status: String, Decodable { case accepted, duplicate, rejected }
        enum RejectionCode: String, Decodable {
            case invalidEvent = "invalid_event"
            case timestampOutOfRange = "timestamp_out_of_range"
            case eventIDConflict = "event_id_conflict"
        }

        init(from decoder: any Decoder) throws {
            enum Fields: String, CodingKey { case index, status, code }
            let fields = try decoder.container(keyedBy: Fields.self)
            index = try fields.decode(Int.self, forKey: .index)
            status = try fields.decode(Status.self, forKey: .status)
            code = status == .rejected ? try fields.decode(RejectionCode.self, forKey: .code) : nil
            if status != .rejected && fields.contains(.code) {
                throw DecodingError.dataCorruptedError(
                    forKey: .code, in: fields, debugDescription: "Unexpected rejection code")
            }
        }
    }

    static func confirms(_ data: Data, count: Int) -> Bool {
        guard let result = try? JSONDecoder().decode(Self.self, from: data),
            result.results.count == count
        else { return false }
        return Set(result.results.map(\.index)) == Set(0..<count)
    }
}
