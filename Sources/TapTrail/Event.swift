import Foundation

/// Scalar values supported by the TapTrail events API.
public enum TapTrailProperty: Sendable, Codable {
    case string(String)
    case number(Double)
    case boolean(Bool)
    case null

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .null
        } else if let boolean = try? value.decode(Bool.self) {
            self = .boolean(boolean)
        } else if let number = try? value.decode(Double.self) {
            self = .number(number)
        } else {
            self = .string(try value.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .string(let string): try value.encode(string)
        case .number(let number): try value.encode(number == 0 ? 0 : number)
        case .boolean(let boolean): try value.encode(boolean)
        case .null: try value.encodeNil()
        }
    }

    var isValid: Bool {
        switch self {
        case .string(let string):
            string.unicodeScalars.count <= 512 && !string.unicodeScalars.contains { $0.value == 0 }
        case .number(let number):
            number.isFinite && abs(number) <= 9_007_199_254_740_991
        case .boolean, .null:
            true
        }
    }
}

struct Event: Codable, Sendable {
    let eventID: UUID
    let clientID: UUID
    let name: String
    let platform: String
    let occurredAt: String
    let appVersion: String?
    var countryCode: String?
    let properties: [String: TapTrailProperty]?

    enum CodingKeys: String, CodingKey {
        case eventID = "event_id"
        case clientID = "client_id"
        case name, platform
        case occurredAt = "occurred_at"
        case appVersion = "app_version"
        case countryCode = "country_code"
        case properties
    }

    static let dateFormat = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    static let reservedNames: Set<String> = ["app_open", "app_reinstall", "usage_session", "signup"]

    init(clientID: UUID, name: String, date: Date, appVersion: String?, platform: String = "ios",
         properties: [String: TapTrailProperty], eventID: UUID = UUID()) {
        self.eventID = eventID
        self.clientID = clientID
        self.name = name
        self.platform = platform
        occurredAt = Self.dateFormat.format(date)
        self.appVersion = appVersion
        self.properties = properties.isEmpty ? nil : properties
    }

    static func isValidName(_ name: String) -> Bool {
        let bytes = name.utf8
        return bytes.count <= 64 && bytes.first.map { (97...122).contains($0) } == true
            && bytes.dropFirst().allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }
    }

    static func isValidVersion(_ version: String) -> Bool {
        let bytes = version.utf8
        return bytes.count <= 64 && bytes.first.map(isASCIIAlphanumeric) == true
            && bytes.dropFirst().allSatisfy { isASCIIAlphanumeric($0) || [46, 95, 43, 45].contains($0) }
    }

    private static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}

struct QueuedEvent: Sendable {
    let id: UUID
    let date: Date
    let body: Data
    // Only newly captured events can be enriched before their first delivery attempt.
    var awaitingCountry = false

    init(_ event: Event) throws {
        id = event.eventID
        date = try Date(event.occurredAt, strategy: Event.dateFormat)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        body = try encoder.encode(event)
    }
}

enum EventBatch {
    static let prefix = Data("{\"events\":[".utf8)
    static let suffix = Data("]}".utf8)
    static let overhead = prefix.count + suffix.count

    static func body(for events: ArraySlice<QueuedEvent>) -> Data {
        var body = prefix
        append(events, to: &body)
        body.append(suffix)
        return body
    }

    static func append(_ events: ArraySlice<QueuedEvent>, to data: inout Data) {
        for (offset, event) in events.enumerated() {
            if offset > 0 { data.append(44) }
            data.append(event.body)
        }
    }
}
