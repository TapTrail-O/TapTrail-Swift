import CryptoKit
import Darwin
import Foundation

struct Destination: Sendable {
    let endpoint: URL
    let batchURL: URL
    let namespace: String

    init(endpoint: URL, appID: UUID) throws {
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
            components.scheme?.lowercased() == "https",
            let host = components.host?.lowercased(), !host.isEmpty,
            components.user == nil, components.password == nil,
            components.query == nil, components.fragment == nil,
            components.port.map({ (1...65_535).contains($0) }) != false
        else {
            throw TapTrailError.invalidEndpoint
        }
        components.scheme = "https"
        components.host = host
        if components.port == 443 { components.port = nil }
        while components.percentEncodedPath.last == "/" {
            components.percentEncodedPath.removeLast()
        }
        guard let normalized = components.url else { throw TapTrailError.invalidEndpoint }
        self.endpoint = normalized

        let appID = appID.uuidString.lowercased()
        batchURL = normalized.appendingPathComponent("v1/apps/\(appID)/events/batch")
        namespace = SHA256.hash(data: Data("\(normalized.absoluteString)\n\(appID)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}

/// The advisory lock is held for the entire lifetime of the store. The dispatcher is
/// the only caller that reads or changes the state file.
final class QueueStore: Sendable {
    let file: URL
    private let retryFile: URL
    private let installationFile: URL
    private let erasureFallback: URL
    private let identityStore: (any ClientIdentityStore)?
    private let lock: Int32

    init(root: URL, namespace: String, identityStore: (any ClientIdentityStore)? = nil) throws {
        var directory = root.appendingPathComponent(namespace, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
        #endif
        file = directory.appendingPathComponent("queue.json")
        retryFile = directory.appendingPathComponent("retry.json")
        installationFile = directory.appendingPathComponent("installation.json")
        erasureFallback = directory.appendingPathComponent("erasure.pending")
        self.identityStore = identityStore
        let lockPath = directory.appendingPathComponent("writer.lock").path
        let descriptor = Darwin.open(lockPath, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw TapTrailError.storageUnavailable }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let lockError = errno
            Darwin.close(descriptor)
            throw lockError == EWOULDBLOCK ? TapTrailError.storageInUse : TapTrailError.storageUnavailable
        }
        lock = descriptor
    }

    deinit {
        Darwin.close(lock)
    }

    static func defaultRoot() throws -> URL {
        #if os(tvOS)
            let directory = FileManager.SearchPathDirectory.cachesDirectory
        #else
            let directory = FileManager.SearchPathDirectory.applicationSupportDirectory
        #endif
        return try FileManager.default.url(
            for: directory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("TapTrail", isDirectory: true)
    }

    /// A sandbox marker survives upgrades and queue maintenance, but not deleting the app.
    func resolveClient(savedID: UUID?) throws -> (id: UUID, reinstall: ClientIdentity?) {
        guard let identityStore else { return (savedID ?? UUID(), nil) }
        let previous = try identityStore.read()
        let marker: UUID
        do {
            marker = try JSONDecoder().decode(UUID.self, from: Data(contentsOf: installationFile))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            // An existing queue is evidence of an upgrade, even if no marker has been written yet.
            marker = savedID != nil ? (previous?.installationID ?? UUID()) : UUID()
            try write(JSONEncoder().encode(marker), to: installationFile)
        }
        guard let previous else {
            let id = savedID ?? UUID()
            try identityStore.save(ClientIdentity(clientID: id, installationID: marker, reinstallCount: 0))
            return (id, nil)
        }
        guard previous.installationID != marker else { return (previous.clientID, nil) }
        let reinstall = ClientIdentity(
            clientID: previous.clientID, installationID: marker, reinstallCount: previous.reinstallCount + 1)
        return (previous.clientID, reinstall)
    }

    func confirmReinstall(_ identity: ClientIdentity) throws {
        try identityStore?.save(identity)
    }

    private struct DiskState: Decodable {
        let clientID: UUID
        let events: [Event]

        enum CodingKeys: String, CodingKey {
            case clientID = "client_id"
            case events
        }
    }

    func load() throws -> (clientID: UUID, events: [QueuedEvent])? {
        do {
            let state = try JSONDecoder().decode(DiskState.self, from: Data(contentsOf: file))
            return (state.clientID, try state.events.map(QueuedEvent.init))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    func save(clientID: UUID, events: ArraySlice<QueuedEvent>) throws {
        var data = Self.prefix(clientID)
        EventBatch.append(events, to: &data)
        data.append(EventBatch.suffix)
        try write(data, to: file)
    }

    // Storing the deadline separately leaves the full queue capacity available to pending events.
    private struct RetryDeadline: Codable {
        let clientID: UUID
        let date: Date
    }

    func retryDeadline(for clientID: UUID) throws -> Date? {
        do {
            let saved = try JSONDecoder().decode(RetryDeadline.self, from: Data(contentsOf: retryFile))
            return saved.clientID == clientID ? saved.date : nil
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    func saveRetryDeadline(_ date: Date, for clientID: UUID) throws {
        try write(JSONEncoder().encode(RetryDeadline(clientID: clientID, date: date)), to: retryFile)
    }

    func clearRetryDeadline() throws {
        try removeIfPresent(retryFile)
    }

    private func write(_ data: Data, to url: URL) throws {
        #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
            try data.write(to: url, options: .atomic)
        #endif
    }

    static func prefix(_ clientID: UUID) -> Data {
        Data("{\"client_id\":\"\(clientID.uuidString)\",\"events\":[".utf8)
    }

    func clear() throws {
        // Existing locks are empty. A nonempty lock records a withdrawal without allocating a new file.
        do {
            try setErasureFlag(size: 1)
        } catch {
            // The lock itself may be unwritable even when the directory still accepts an atomic write.
            try write(Data(), to: erasureFallback)
        }
        try finishErasure()
    }

    func finishPendingErasure() throws {
        if try !hasErasureFlag() {
            do {
                _ = try Data(contentsOf: erasureFallback)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return
            }
        }
        try finishErasure()
    }

    private func hasErasureFlag() throws -> Bool {
        var info = stat()
        guard fstat(lock, &info) == 0 else { throw TapTrailError.storageUnavailable }
        return info.st_size != 0
    }

    private func setErasureFlag(size: off_t) throws {
        guard ftruncate(lock, size) == 0, fsync(lock) == 0 else { throw TapTrailError.storageUnavailable }
    }

    private func finishErasure() throws {
        try identityStore?.clear()
        try removeIfPresent(installationFile)
        try removeIfPresent(file)
        try clearRetryDeadline()
        try removeIfPresent(erasureFallback)
        if try hasErasureFlag() { try setErasureFlag(size: 0) }
    }

    private func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        }
    }
}
