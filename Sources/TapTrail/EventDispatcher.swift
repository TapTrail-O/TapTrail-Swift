import Foundation
import OSLog

struct DispatchPolicy: Sendable {
    var queueLifetime: TimeInterval = 7 * 24 * 60 * 60
    var queueCountLimit = 1_000
    var queueByteLimit = 2 * 1024 * 1024
    var batchCountLimit = 100
    var batchByteLimit = 256 * 1024
    var flushThreshold = 20
    var foregroundInterval: TimeInterval = 15
    var flushTimeout: TimeInterval = 5
    var retryBase: TimeInterval = 1
    var retryMaximum: TimeInterval = 300
}

actor EventDispatcher {
    private struct Attempt {
        let id: UUID
        let generation: UInt64
        let events: ArraySlice<QueuedEvent>
        let task: Task<Void, Never>
    }

    private struct Waiter {
        let continuation: CheckedContinuation<Void, Never>
        let timeout: Task<Void, Never>
    }

    private let store: QueueStore
    private let transport: any BatchTransport
    private let appVersion: String?
    private let platform: String
    private let policy: DispatchPolicy
    private let now: @Sendable () -> Date
    private let lookupCountry: (@Sendable () async -> String?)?
    private let logger = Logger(subsystem: "TapTrail", category: "SDK")

    private var enabled: Bool
    private var needsErasure = false
    private var clientID: UUID?
    private var pendingReinstall: ClientIdentity?
    private var events: [QueuedEvent] = []
    private var generation: UInt64 = 0
    private var requestedCountry = false
    private var countryLookup: Task<Void, Never>?
    private var countryCode: String?

    private var foreground: Bool
    private var foregroundStart: UInt64?
    private var foregroundCycle: UInt64
    private var lifecycleRevision: UInt64 = 0

    private var draining = false
    private var blocked = false
    private var retryCount = 0
    private var retryAt: Date?
    private var batchCountLimit: Int
    private var wake: Task<Void, Never>?
    private var attempt: Attempt?
    private var waiters: [UUID: Waiter] = [:]

    init(
        store: QueueStore, transport: any BatchTransport, appVersion: String?, enabled: Bool, foreground: Bool,
        platform: String = "ios", policy: DispatchPolicy = DispatchPolicy(), now: @escaping @Sendable () -> Date = { .now },
        lookupCountry: (@Sendable () async -> String?)? = nil
    ) {
        self.store = store
        self.transport = transport
        self.appVersion = appVersion
        self.platform = platform
        self.enabled = enabled
        self.foreground = foreground
        foregroundCycle = foreground ? 1 : 0
        self.policy = policy
        self.now = now
        self.lookupCountry = lookupCountry
        batchCountLimit = policy.batchCountLimit
    }

    deinit {
        wake?.cancel()
        countryLookup?.cancel()
        attempt?.task.cancel()
    }

    func start(at date: Date? = nil, uptime: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        do {
            guard enabled else {
                try store.finishPendingErasure()
                return
            }
            try prepare(at: date ?? now(), uptime: uptime)
            schedule(urgent: true)
        } catch {
            logger.error("Unable to open the analytics queue.")
        }
    }

    func setEnabled(_ value: Bool, at date: Date, uptime: UInt64 = DispatchTime.now().uptimeNanoseconds) throws {
        if value {
            if needsErasure {
                try store.clear()
                needsErasure = false
            }
            enabled = true
            blocked = false
            try prepare(at: date, uptime: uptime)
            schedule(urgent: true)
            return
        }

        enabled = false
        pauseDelivery()
        countryCode = nil
        requestedCountry = false
        clientID = nil
        pendingReinstall = nil
        foregroundStart = nil
        events.removeAll()
        blocked = false
        retryCount = 0
        retryAt = nil
        batchCountLimit = policy.batchCountLimit
        needsErasure = true
        try store.clear()
        needsErasure = false
    }

    func setActivity(
        foreground: Bool, cycle: UInt64, revision: UInt64, at date: Date,
        uptime: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        guard revision > lifecycleRevision else { return }
        lifecycleRevision = revision
        if cycle != foregroundCycle { foregroundStart = nil }
        foregroundCycle = cycle
        self.foreground = foreground
        guard foreground else {
            pauseDelivery()
            finishSession(at: date, uptime: uptime)
            return
        }

        guard enabled else { return }
        do {
            try prepare(at: date, uptime: uptime)
            schedule(urgent: true)
        } catch {
            logger.error("Unable to resume the analytics queue.")
        }
    }

    private func pauseDelivery() {
        generation &+= 1
        wake?.cancel()
        wake = nil
        draining = false
        attempt?.task.cancel()
        resumeWaiters()
        if let countryLookup {
            countryLookup.cancel()
            self.countryLookup = nil
            requestedCountry = false
            // A new lookup on resume describes only the next foreground.
            for index in events.indices { events[index].awaitingCountry = false }
        }
    }

    private func finishSession(at date: Date, uptime: UInt64) {
        defer { foregroundStart = nil }
        guard enabled, let start = foregroundStart, uptime > start else { return }
        let milliseconds = min((uptime - start) / 1_000_000, 604_800_000)
        guard milliseconds > 0 else { return }
        do {
            // Persist only. The next foreground resumes delivery of this event.
            try append("usage_session", properties: ["duration_ms": .number(Double(milliseconds))], at: date)
        } catch {
            logger.error("Unable to save the foreground session.")
        }
    }

    func track(_ name: String, properties: [String: TapTrailProperty]) -> Bool {
        guard enabled, Event.isValidName(name), !Event.reservedNames.contains(name),
            properties.count <= 32, properties.allSatisfy({ Event.isValidName($0.key) && $0.value.isValid })
        else {
            return false
        }
        let date = now()
        do {
            try prepare(at: date)
            try append(name, properties: properties, at: date)
            schedule()
            return true
        } catch {
            logger.error("Unable to save an analytics event.")
            return false
        }
    }

    func flush() async {
        guard enabled, foreground, !Task.isCancelled else { return }
        var waitingForCountry = false
        if attempt == nil {
            do {
                try prepare(at: now())
            } catch {
                logger.error("Unable to open the analytics queue.")
                return
            }
            let date = now()
            if !blocked, retryAt.map({ $0 <= date }) != false {
                if countryLookup != nil && !events.isEmpty {
                    draining = true
                    waitingForCountry = true
                } else {
                    startBatch()
                }
            }
        }
        guard attempt != nil || waitingForCountry else { return }

        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                let timeout = policy.flushTimeout
                let timer = Task { [weak self] in
                    do {
                        try await Self.sleep(timeout)
                        await self?.resumeWaiter(waiterID)
                    } catch {}
                }
                waiters[waiterID] = Waiter(continuation: continuation, timeout: timer)
            }
        } onCancel: {
            Task { await self.resumeWaiter(waiterID) }
        }
    }

    private func prepare(at date: Date, uptime: UInt64 = DispatchTime.now().uptimeNanoseconds) throws {
        if clientID == nil {
            try store.finishPendingErasure()
            let saved = try store.load()
            let identity = try store.resolveClient(savedID: saved?.clientID)
            retryAt = try store.retryDeadline(for: identity.id)
            let retained = bounded(saved?.events ?? [], clientID: identity.id, at: now())
            if saved?.clientID != identity.id || saved?.events.count != retained.count {
                try store.save(clientID: identity.id, events: retained[...])
            }
            clientID = identity.id
            pendingReinstall = identity.reinstall
            events = retained
        }
        if foreground && foregroundStart == nil {
            if let reinstall = pendingReinstall {
                // Commit the counter only after enqueue. A restart between these writes reuses the event ID.
                if !events.contains(where: { $0.id == reinstall.installationID }) {
                    try append("app_reinstall", properties: ["reinstall_count": .number(Double(reinstall.reinstallCount))],
                               at: date, eventID: reinstall.installationID)
                }
                try store.confirmReinstall(reinstall)
                pendingReinstall = nil
            }
            try append("app_open", properties: [:], at: date)
            foregroundStart = uptime
        }
    }

    private func append(_ name: String, properties: [String: TapTrailProperty], at date: Date, eventID: UUID = UUID()) throws {
        guard let clientID else { throw TapTrailError.storageUnavailable }
        if foreground, !requestedCountry, let lookupCountry {
            requestedCountry = true
            let currentGeneration = generation
            countryLookup = Task { [weak self] in
                guard !Task.isCancelled else { return }
                let code = await lookupCountry()
                await self?.finishCountryLookup(code, generation: currentGeneration)
            }
        }
        var captured = Event(clientID: clientID, name: name, date: date, appVersion: appVersion,
                             platform: platform, properties: properties, eventID: eventID)
        captured.countryCode = countryCode
        var event = try QueuedEvent(captured)
        event.awaitingCountry = countryLookup != nil
        guard event.body.count + EventBatch.overhead <= policy.batchByteLimit else { throw TapTrailError.eventTooLarge }
        let pending = bounded(events + [event], clientID: clientID, at: now())
        guard pending.contains(where: { $0.id == event.id }) else { throw TapTrailError.eventTooLarge }
        try store.save(clientID: clientID, events: pending[...])
        events = pending
    }

    private func finishCountryLookup(_ code: String?, generation: UInt64) {
        guard enabled, generation == self.generation else { return }
        countryLookup = nil
        countryCode = code
        defer { schedule() }
        guard let code, let clientID, events.contains(where: \.awaitingCountry) else { return }
        do {
            var available = policy.queueByteLimit - queueSize(events, clientID: clientID)
            let updated = try events.map { queued in
                guard queued.awaitingCountry else { return queued }
                var captured = try JSONDecoder().decode(Event.self, from: queued.body)
                captured.countryCode = code
                let enriched = try QueuedEvent(captured)
                let additionalBytes = enriched.body.count - queued.body.count
                guard additionalBytes <= available, enriched.body.count + EventBatch.overhead <= policy.batchByteLimit
                else { return queued }
                available -= additionalBytes
                return enriched
            }
            try store.save(clientID: clientID, events: updated[...])
            events = updated
        } catch {
            logger.error("Unable to save country codes for queued events.")
        }
    }

    private func queueSize(_ events: [QueuedEvent], clientID: UUID) -> Int {
        QueueStore.prefix(clientID).count + EventBatch.suffix.count + max(0, events.count - 1)
            + events.reduce(0) { $0 + $1.body.count }
    }

    private func bounded(_ pending: [QueuedEvent], clientID: UUID, at date: Date) -> [QueuedEvent] {
        let protected = attempt.map { Set($0.events.map(\.id)) } ?? []
        var pending = pending.filter {
            protected.contains($0.id) || date.timeIntervalSince($0.date) <= policy.queueLifetime
        }
        var bytes = queueSize(pending, clientID: clientID)
        while pending.count > policy.queueCountLimit || bytes > policy.queueByteLimit {
            guard let index = pending.firstIndex(where: { !protected.contains($0.id) }) else { break }
            bytes -= pending.remove(at: index).body.count
            if !pending.isEmpty { bytes -= 1 }
        }
        return pending
    }

    private func schedule(urgent: Bool = false) {
        wake?.cancel()
        wake = nil
        guard foreground, enabled, !blocked, let first = events.first else {
            if events.isEmpty { draining = false }
            return
        }
        let date = now()
        if urgent || events.count >= policy.flushThreshold { draining = true }
        guard attempt == nil, countryLookup == nil else { return }

        let automatic = draining ? date : first.date.addingTimeInterval(policy.foregroundInterval)
        let delay = max(automatic, retryAt ?? .distantPast).timeIntervalSince(date)
        if delay <= 0 {
            draining = true
            startBatch()
        } else {
            wake = Task { [weak self] in
                do {
                    try await Self.sleep(delay)
                    guard !Task.isCancelled else { return }
                    await self?.schedule(urgent: true)
                } catch {}
            }
        }
    }

    private func startBatch() {
        guard foreground, attempt == nil, pendingReinstall == nil, let clientID else { return }
        do {
            let pending = bounded(events, clientID: clientID, at: now())
            if pending.count != events.count {
                try store.save(clientID: clientID, events: pending[...])
                events = pending
            }
        } catch {
            scheduleRetry()
            schedule()
            return
        }

        var count = 0
        var bytes = EventBatch.overhead
        for event in events.prefix(batchCountLimit) {
            let addedBytes = event.body.count + (count == 0 ? 0 : 1)
            guard bytes + addedBytes <= policy.batchByteLimit else { break }
            bytes += addedBytes
            count += 1
        }
        guard count > 0 else { return }
        let batch = events.prefix(count)
        let body = EventBatch.body(for: batch)
        let id = UUID()
        let transport = self.transport
        let task = Task { [weak self] in
            let reply = Task.isCancelled ? nil : try? await transport.send(body)
            await self?.finish(id: id, reply: reply, cancelled: Task.isCancelled)
        }
        attempt = Attempt(id: id, generation: generation, events: batch, task: task)
    }

    private func finish(id: UUID, reply: BatchReply?, cancelled: Bool) {
        guard let completed = attempt, completed.id == id else { return }
        attempt = nil
        defer {
            // Finish persisting the acknowledgement or retry deadline before flush returns.
            schedule()
            resumeWaiters()
        }
        guard enabled, completed.generation == generation, !cancelled else { return }

        if let reply {
            switch reply.status {
            case 200:
                if BatchAcknowledgement.confirms(reply.body, count: completed.events.count) {
                    confirm(completed.events)
                    return
                }
            case 413:
                if completed.events.count == 1 {
                    logger.warning("The server rejected a single analytics event as too large.")
                    confirm(completed.events)
                } else {
                    batchCountLimit = max(1, completed.events.count / 2)
                    draining = true
                }
                return
            case 429, 500...599:
                break
            default:
                logger.error(
                    "Analytics delivery paused after HTTP \(reply.status). Check the endpoint, write key and Bundle ID."
                )
                blocked = true
                return
            }
        }
        scheduleRetry(retryAfter: reply?.retryAfter)
    }

    private func confirm(_ batch: ArraySlice<QueuedEvent>) {
        guard let clientID else { return }
        let confirmed = Set(batch.map(\.id))
        let pending = events.filter { !confirmed.contains($0.id) }
        do {
            try store.save(clientID: clientID, events: pending[...])
            events = pending
            if retryAt != nil {
                do {
                    try store.clearRetryDeadline()
                } catch {
                    logger.error("Unable to clear the completed server retry deadline.")
                }
            }
            retryCount = 0
            retryAt = nil
        } catch {
            scheduleRetry()
        }
    }

    private func scheduleRetry(retryAfter: String? = nil) {
        retryCount = min(retryCount + 1, 20)
        let upperBound = min(policy.retryMaximum, policy.retryBase * pow(2, Double(retryCount - 1)))
        let delay = Double.random(in: (upperBound / 2)...upperBound)
        let date = now()
        let serverDeadline = retryAfter.flatMap { Self.retryDate($0, relativeTo: date) }
        retryAt = max(date.addingTimeInterval(delay), serverDeadline ?? date)
        draining = true
        if let serverDeadline, serverDeadline > date, let clientID {
            do {
                try store.saveRetryDeadline(serverDeadline, for: clientID)
            } catch {
                logger.error("Unable to persist the server retry deadline.")
            }
        }
    }

    private static func retryDate(_ header: String, relativeTo date: Date) -> Date? {
        let value = header.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = UInt64(value) {
            return date.addingTimeInterval(TimeInterval(seconds))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: value)
    }

    private func resumeWaiter(_ id: UUID) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timeout.cancel()
        waiter.continuation.resume()
    }

    private func resumeWaiters() {
        for id in Array(waiters.keys) { resumeWaiter(id) }
    }

    private static func sleep(_ duration: TimeInterval) async throws {
        let nanoseconds = UInt64(min(max(duration, 0), 86_400) * 1_000_000_000)
        try await Task.sleep(nanoseconds: nanoseconds)
    }
}
