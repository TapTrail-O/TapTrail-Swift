import Foundation

#if os(iOS) || os(tvOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#endif

public enum TapTrailDevice: String, Sendable, CaseIterable {
    case iphone, ipad, mac, appletv

    @MainActor public static var current: Self {
        #if os(macOS) || targetEnvironment(macCatalyst)
            return .mac
        #elseif os(tvOS)
            return .appletv
        #else
            if ProcessInfo.processInfo.isiOSAppOnMac { return .mac }
            return UIDevice.current.userInterfaceIdiom == .pad ? .ipad : .iphone
        #endif
    }
}

public struct TapTrailApplication: Sendable {
    public let appID: UUID
    public let writeKey: String

    public init(appID: UUID, writeKey: String) {
        self.appID = appID
        self.writeKey = writeKey
    }
}

public enum TapTrailError: LocalizedError, Sendable {
    case missingApplication
    case invalidEndpoint
    case invalidWriteKey
    case invalidAppVersion
    case storageInUse
    case storageUnavailable
    case eventTooLarge

    public var errorDescription: String? {
        switch self {
        case .missingApplication: "No TapTrail application is configured for this device."
        case .invalidEndpoint:
            "TapTrail requires an HTTPS collection endpoint without credentials, a query, or a fragment."
        case .invalidWriteKey: "The TapTrail write key is missing or invalid."
        case .invalidAppVersion: "The App version must match the TapTrail version format."
        case .storageInUse: "Another TapTrail instance already owns the queue for this endpoint and App."
        case .storageUnavailable: "TapTrail could not open the local queue."
        case .eventTooLarge: "The analytics event does not fit in the queue or an upload batch."
        }
    }
}

/// Collection starts by default. Retain one instance per App and endpoint for the lifetime of the host app.
@MainActor
public final class TapTrail {
    private let dispatcher: EventDispatcher
    private var collectionAllowed: Bool
    private var consentUpdate: Task<Void, any Error>?
    private var consentRevision: UInt64 = 0
    private let lifecycle: AppLifecycle

    public convenience init(
        endpoint: URL, applications: [TapTrailDevice: TapTrailApplication],
        appVersion: String? = nil, enabled: Bool = true
    ) throws {
        guard let app = applications[.current] else { throw TapTrailError.missingApplication }
        try self.init(endpoint: endpoint, appID: app.appID, writeKey: app.writeKey, appVersion: appVersion, enabled: enabled)
    }

    public init(
        endpoint: URL, appID: UUID, writeKey: String, appVersion: String? = nil, enabled: Bool = true
    ) throws {
        guard !writeKey.isEmpty, writeKey.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw TapTrailError.invalidWriteKey
        }
        if let appVersion, !Event.isValidVersion(appVersion) { throw TapTrailError.invalidAppVersion }
        let destination = try Destination(endpoint: endpoint, appID: appID)
        #if os(iOS) && !targetEnvironment(macCatalyst)
            let identityStore: (any ClientIdentityStore)? = KeychainIdentityStore(namespace: destination.namespace)
        #else
            let identityStore: (any ClientIdentityStore)? = nil
        #endif
        let store = try QueueStore(
            root: QueueStore.defaultRoot(), namespace: destination.namespace, identityStore: identityStore)
        #if os(iOS) || os(tvOS)
            let foreground = UIApplication.shared.applicationState == .active
        #else
            let foreground = NSApp?.isActive ?? true
        #endif
        let dispatcher = EventDispatcher(
            store: store, transport: HTTPTransport(url: destination.batchURL, writeKey: writeKey),
            appVersion: appVersion, enabled: enabled, foreground: foreground,
            platform: writeKey.hasPrefix("tt_ios_") ? "ios" : TapTrailDevice.current.rawValue,
            lookupCountry: { await IPinfoCountry.lookup() }
        )
        self.dispatcher = dispatcher
        collectionAllowed = enabled
        lifecycle = AppLifecycle(dispatcher: dispatcher, foreground: foreground, enabled: enabled)
        Task { await dispatcher.start() }
    }

    /// Compatibility for hosts that explicitly manage collection. Disabling erases the local queue and ID.
    public func setEnabled(_ enabled: Bool) async throws {
        collectionAllowed = enabled
        consentRevision &+= 1
        let revision = consentRevision
        lifecycle.setEnabled(enabled)
        let previous = consentUpdate
        let dispatcher = self.dispatcher
        let date = Date.now
        let update = Task {
            _ = try? await previous?.value
            try await dispatcher.setEnabled(enabled, at: date)
        }
        consentUpdate = update
        defer {
            if consentRevision == revision { consentUpdate = nil }
        }
        try await update.value
    }

    /// Returns true when the event has been saved locally.
    @discardableResult
    public func track(_ name: String, properties: [String: TapTrailProperty] = [:]) async -> Bool {
        guard collectionAllowed else { return false }
        _ = try? await consentUpdate?.value
        guard collectionAllowed else { return false }
        return await dispatcher.track(name, properties: properties)
    }

    /// Waits at most five seconds for one delivery attempt and respects an existing backoff.
    public func flush() async {
        guard collectionAllowed, consentUpdate == nil else { return }
        await dispatcher.flush()
    }
}
