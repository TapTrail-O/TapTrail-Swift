import Foundation
import Testing

@testable import TapTrail

#if os(iOS) || os(tvOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#endif

struct TapTrailTests {
    @MainActor @Test func selectsConfiguredDevice() throws {
        #if os(macOS) || targetEnvironment(macCatalyst)
            #expect(TapTrailDevice.current == .mac)
        #elseif os(tvOS)
            #expect(TapTrailDevice.current == .appletv)
        #elseif os(iOS)
            if ProcessInfo.processInfo.isiOSAppOnMac {
                #expect(TapTrailDevice.current == .mac)
            } else {
                #expect(TapTrailDevice.current == (UIDevice.current.userInterfaceIdiom == .pad ? .ipad : .iphone))
            }
        #endif
        let url = try #require(URL(string: "https://collector.example.test"))
        #expect(throws: TapTrailError.missingApplication) {
            _ = try TapTrail(endpoint: url, applications: [:])
        }
    }

    @Test(arguments: TapTrailDevice.allCases)
    func deviceIsPreservedForAppOpenAndCustomEvents(_ device: TapTrailDevice) async throws {
        let fixture = try Fixture(enabled: true, foreground: true, platform: device.rawValue)
        defer { fixture.cleanup() }
        await fixture.dispatcher.start()
        // flush waits for one batch. The initial app_open may already be in flight.
        await fixture.dispatcher.flush()
        let afterOpen = try #require(try fixture.store.load())
        #expect(afterOpen.events.isEmpty)
        #expect(await fixture.dispatcher.track("view_item", properties: [:]))
        await fixture.dispatcher.flush()
        let sent = try await fixture.transport.events().flatMap { $0 }
        #expect(sent.map(\.platform) == [device.rawValue, device.rawValue])
        #expect(sent.map(\.name) == ["app_open", "view_item"])
        #expect(sent.allSatisfy { $0.clientID == afterOpen.clientID })
        #expect(try fixture.store.load()?.events.isEmpty == true)
    }

    @Test func destinationSharesBatchURLAndPreservesAppNamespaces() throws {
        let app = try #require(UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF"))
        let first = try Destination(
            endpoint: #require(URL(string: "HTTPS://INGEST.EXAMPLE.COM:443/base///")), appID: app)
        let same = try Destination(endpoint: #require(URL(string: "https://ingest.example.com/base")), appID: app)
        let other = try Destination(endpoint: same.endpoint, appID: UUID())
        let differentBase = try Destination(endpoint: #require(URL(string: "https://ingest.example.com")), appID: app)
        #expect(first.endpoint == same.endpoint)
        #expect(first.batchURL.absoluteString == "https://ingest.example.com/base/v1/events/batch")
        #expect(first.batchURL == other.batchURL)
        // This is the 0.4.0 queue directory and Keychain account for this endpoint and App ID.
        #expect(first.namespace == "bb2bc05a80d6517645cb6342fb48f3a31adfa44984d267a09ffea5f5b2696598")
        #expect(first.namespace == same.namespace)
        #expect(first.namespace != other.namespace)
        #expect(first.namespace != differentBase.namespace)
        #expect(throws: TapTrailError.invalidEndpoint) {
            try Destination(endpoint: #require(URL(string: "http://ingest.example.com")), appID: app)
        }
        #expect(throws: TapTrailError.invalidEndpoint) {
            try Destination(endpoint: #require(URL(string: "https://ingest.example.com?x=1")), appID: app)
        }
    }

    @Test func urlSessionSendsTheExpectedHeadersAndPayload() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RequestProbe.self]
        let endpoint = try #require(URL(string: "https://collect.example.com"))
        let url = try Destination(endpoint: endpoint, appID: UUID()).batchURL
        let transport = HTTPTransport(url: url, writeKey: "test-ios-write-key", configuration: configuration)
        let body = Data("{\"events\":[]}".utf8)
        let reply = try await transport.send(body)
        #expect(reply.status == 200)
        #expect(reply.retryAfter == "2")
        #expect(reply.body == Data((Bundle.main.bundleIdentifier ?? "").utf8))

        for bundleID: String? in ["com.example.Mobile", nil] {
            let client = HTTPTransport(url: url, writeKey: "test-ios-write-key", bundleID: bundleID,
                                       configuration: configuration)
            let sent = try await client.send(body)
            #expect(sent.status == 200)
            #expect(sent.body == Data((bundleID ?? "").utf8))
        }
    }

    @Test func ipinfoLooksUpTheDeviceCountryAnonymously() async {
        for (probe, expected) in [
            (IPinfoProbe.self, "SG" as String?), (IPinfoRateLimit.self, nil), (IPinfoInvalidCountry.self, nil),
        ] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [probe]
            #expect(await IPinfoCountry.lookup(configuration: config) == expected)
            #expect(config.timeoutIntervalForRequest == 10)
            #expect(config.timeoutIntervalForResource == 10)
        }
    }

    @Test(arguments: [true, false])
    func countryLookupEnrichesOnlyThisSessionsEvents(lookupSucceeds: Bool) async throws {
        let lookup = HeldCountryLookup()
        let fixture = try Fixture(enabled: false, foreground: true, lookupCountry: { await lookup.call() })
        defer { fixture.cleanup() }
        let clientID = UUID()
        let original = try QueuedEvent(Event(clientID: clientID, name: "old", date: .now, appVersion: nil, properties: [:]))
        try fixture.store.save(clientID: clientID, events: [original][...])
        await fixture.dispatcher.start()
        #expect(await lookup.calls == 0)

        try await fixture.dispatcher.setEnabled(true, at: .now)
        #expect(await fixture.dispatcher.track("before_lookup", properties: [:]))
        #expect(try fixture.store.load()?.events.count == 3)
        #expect(await fixture.transport.bodies.isEmpty)
        let country = lookupSucceeds ? "SG" : nil
        try await lookup.finish(call: 1, country: country)
        await fixture.dispatcher.flush()
        #expect(await fixture.dispatcher.track("after_lookup", properties: [:]))
        await fixture.dispatcher.flush()

        let sent = try await fixture.transport.events().flatMap { $0 }
        #expect(sent.map(\.name) == ["old", "app_open", "before_lookup", "after_lookup"])
        #expect(sent.map(\.countryCode) == [nil, country, country, country])
        #expect(try QueuedEvent(#require(sent.first)).body == original.body)
        #expect(await lookup.calls == 1)
    }

    @Test func revokedCountryLookupCannotEnrichNewSession() async throws {
        let lookup = HeldCountryLookup()
        let fixture = try Fixture(enabled: true, foreground: true, lookupCountry: { await lookup.call() })
        defer { fixture.cleanup() }
        await fixture.dispatcher.start()
        try await lookup.waitForCall(1)
        try await fixture.dispatcher.setEnabled(false, at: .now)
        try await fixture.dispatcher.setEnabled(true, at: .now)
        try await lookup.waitForCall(2)
        try await lookup.finish(call: 2, country: "FR")
        await fixture.dispatcher.flush()
        try await lookup.finish(call: 1, country: "SG")
        #expect(await fixture.dispatcher.track("after_consent", properties: [:]))
        await fixture.dispatcher.flush()
        let sent = try await fixture.transport.events().flatMap { $0 }
        #expect(sent.map(\.name) == ["app_open", "after_consent"])
        #expect(sent.map(\.countryCode) == ["FR", "FR"])
    }

    @Test func countryMetadataKeepsEventsWhenTheQueueIsFull() async throws {
        let date = Date.now
        let clientID = UUID()
        let names = ["app_open", "purchase"]
        let events = try names.map {
            try QueuedEvent(Event(clientID: clientID, name: $0, date: date, appVersion: "1.0", properties: [:]))
        }
        var policy = DispatchPolicy()
        policy.queueByteLimit = QueueStore.prefix(clientID).count + EventBatch.suffix.count + 1
            + events.reduce(0) { $0 + $1.body.count }
        let lookup = HeldCountryLookup()
        let fixture = try Fixture(enabled: true, foreground: true, policy: policy, now: { date }, lookupCountry: {
            await lookup.call()
        })
        defer { fixture.cleanup() }
        await fixture.dispatcher.start()
        #expect(await fixture.dispatcher.track("purchase", properties: [:]))
        try await lookup.finish(call: 1, country: "SG")
        await fixture.dispatcher.flush()
        #expect(try await fixture.transport.events().flatMap { $0.map(\.name) } == names)
    }

    @Test func waitingPreservesPersistedIdentityUntilExplicitRevocation() async throws {
        let fixture = try Fixture(enabled: false, foreground: false)
        defer { fixture.cleanup() }
        let clientID = UUID()
        let event = try QueuedEvent(
            Event(clientID: clientID, name: "existing", date: .now, appVersion: "1", properties: [:]))
        try fixture.store.save(clientID: clientID, events: [event][...])
        #expect(throws: TapTrailError.storageInUse) {
            try QueueStore(root: fixture.root, namespace: "test")
        }

        await fixture.dispatcher.start()
        #expect(!(await fixture.dispatcher.track("blocked", properties: [:])))
        #expect(try fixture.store.load()?.clientID == clientID)
        #expect(try fixture.store.load()?.events.map(\.id) == [event.id])
        #expect(await fixture.transport.bodies.isEmpty)

        try await fixture.dispatcher.setEnabled(false, at: .now)
        #expect(try fixture.store.load() == nil)
        try await fixture.dispatcher.setEnabled(true, at: .now)
        #expect(try fixture.store.load()?.clientID != clientID)
    }

    @Test(arguments: [true, false])
    func interruptedRevocationErasesOldQueueBeforeReopening(enabledAtRestart: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = TestIdentityStore(root: root)
        let transport = ScriptedTransport(script: [])

        func interruptRevocation() async throws -> UUID {
            let store = try QueueStore(root: root, namespace: "app", identityStore: identity)
            let dispatcher = EventDispatcher(
                store: store, transport: transport, appVersion: "1", enabled: true, foreground: false)
            try #require(await dispatcher.track("before_revocation", properties: [:]))
            let original = try #require(try identity.read())
            try store.saveRetryDeadline(Date.now.addingTimeInterval(-60), for: original.clientID)
            // Fail immediately after removing the keychain item, while the old queue is still readable.
            try Data().write(to: identity.interruptClear)
            await #expect(throws: TapTrailError.storageUnavailable) {
                try await dispatcher.setEnabled(false, at: .now)
            }
            #expect(try identity.read() == nil)
            #expect(try store.load()?.clientID == original.clientID)
            return original.clientID
        }

        let oldID = try await interruptRevocation()
        let store = try QueueStore(root: root, namespace: "app", identityStore: identity)
        let reopened = EventDispatcher(
            store: store, transport: transport, appVersion: "2", enabled: enabledAtRestart, foreground: true)
        await reopened.start()
        #expect(!(await reopened.track("while_unavailable", properties: [:])))
        #expect(try identity.read() == nil)
        #expect(await transport.bodies.isEmpty)

        try FileManager.default.removeItem(at: identity.interruptClear)
        if !enabledAtRestart { try await reopened.setEnabled(true, at: .now) }
        await reopened.flush()
        let sent = try await transport.events().flatMap { $0 }
        let replacement = try #require(try identity.read())
        #expect(replacement.clientID != oldID)
        #expect(replacement.reinstallCount == 0)
        #expect(sent.map(\.name) == ["app_open"])
        #expect(sent.first?.clientID == replacement.clientID)
        #expect(try store.retryDeadline(for: oldID) == nil)
    }

    @Test func reinstallKeepsClientAndCountsOnlyFirstForegroundOfEachInstallation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sandbox = root.appendingPathComponent("app")
        let identity = TestIdentityStore(root: root)
        let transport = ScriptedTransport(script: [])

        func launch(version: String, foreground: Bool = true) async throws {
            let store = try QueueStore(root: sandbox, namespace: "test", identityStore: identity)
            let dispatcher = EventDispatcher(
                store: store, transport: transport, appVersion: version, enabled: true, foreground: foreground)
            await dispatcher.start()
            await dispatcher.flush()
        }

        try await launch(version: "1")
        let original = try #require(try identity.read())
        #expect(original.reinstallCount == 0)
        try await launch(version: "2")
        try FileManager.default.removeItem(at: sandbox.appendingPathComponent("test/queue.json"))
        try await launch(version: "2")
        #expect(try identity.read() == original)
        try FileManager.default.removeItem(at: sandbox)
        try await launch(version: "2", foreground: false)
        #expect(try identity.read() == original)
        try await launch(version: "2")
        try await launch(version: "2")
        try FileManager.default.removeItem(at: sandbox)
        try await launch(version: "3")

        let events = try await transport.events().flatMap { $0 }
        #expect(Set(events.map(\.clientID)) == [original.clientID])
        #expect(events.filter { $0.name == "app_open" }.count == 6)
        let reinstalls = events.filter { $0.name == "app_reinstall" }
        #expect(reinstalls.map(\.reinstallCount) == [1, 2])
        #expect(Set(reinstalls.map(\.eventID)).count == 2)
        #expect(try identity.read()?.reinstallCount == 2)
    }

    @Test func upgradesMigrateLegacyClientAndExplicitResetClearsIdentity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = TestIdentityStore(root: root)
        let store = try QueueStore(root: root, namespace: "legacy", identityStore: identity)
        let id = UUID()
        try store.save(clientID: id, events: [])
        let transport = ScriptedTransport(script: [])
        let dispatcher = EventDispatcher(
            store: store, transport: transport, appVersion: "2", enabled: false, foreground: true)
        await dispatcher.start()
        #expect(try identity.read() == nil)
        try await dispatcher.setEnabled(true, at: .now)
        await dispatcher.flush()
        #expect(try identity.read()?.clientID == id)
        #expect(try identity.read()?.reinstallCount == 0)
        try await dispatcher.setEnabled(false, at: .now)
        #expect(try identity.read() == nil)
        try await dispatcher.setEnabled(true, at: .now)
        await dispatcher.flush()
        #expect(try identity.read()?.clientID != id)
        #expect(try await transport.events().flatMap { $0.map(\.name) } == ["app_open", "app_open"])
    }

    @Test func inaccessibleIdentityAndInterruptedReinstallDoNotProduceNewOrDuplicateClients() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let identity = TestIdentityStore(root: root)
        let original = ClientIdentity(clientID: UUID(), installationID: UUID(), reinstallCount: 2)
        let transport = ScriptedTransport(script: [])
        func interruptedLaunch() async throws -> UUID {
            let store = try QueueStore(root: root, namespace: "app", identityStore: identity)
            try identity.save(original)
            let dispatcher = EventDispatcher(
                store: store, transport: transport, appVersion: nil, enabled: true, foreground: true)
            try Data().write(to: identity.blockRead)
            await dispatcher.start()
            #expect(try store.load() == nil)
            try FileManager.default.removeItem(at: identity.blockRead)
            try Data().write(to: identity.blockWrite)
            await dispatcher.flush()
            #expect(await transport.bodies.isEmpty)
            #expect(try identity.read() == original)
            return try #require(try store.load()?.events.first?.id)
        }
        let queuedID = try await interruptedLaunch()
        try FileManager.default.removeItem(at: identity.blockWrite)
        let reopened = try QueueStore(root: root, namespace: "app", identityStore: identity)
        let dispatcher = EventDispatcher(
            store: reopened, transport: transport, appVersion: nil, enabled: true, foreground: true)
        await dispatcher.start()
        await dispatcher.flush()
        let sent = try await transport.events().flatMap { $0 }
        #expect(sent.map(\.name) == ["app_reinstall", "app_open"])
        #expect(sent.first?.eventID == queuedID)
        #expect(sent.first?.reinstallCount == 3)
        #expect(try identity.read()?.reinstallCount == 3)
        #expect(Set(sent.map(\.clientID)) == [original.clientID])
    }

    @Test(arguments: [false, true])
    func reopeningWithDifferentVersionRetainsTheOriginalWireEvent(session: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }

        func writeOffline() async throws -> QueuedEvent {
            let store = try QueueStore(root: root, namespace: "app")
            let actor = EventDispatcher(
                store: store, transport: ScriptedTransport(script: []), appVersion: "1.0",
                enabled: true, foreground: session
            )
            if session {
                await actor.start(uptime: 0)
                await actor.flush()
                await actor.setActivity(foreground: false, cycle: 1, revision: 1, at: .now, uptime: 1_000_000_000)
            } else {
                #expect(await actor.track("old_version", properties: ["text": .string("中文")]))
            }
            return try #require(try store.load()?.events.first)
        }

        let original = try await writeOffline()
        let store = try QueueStore(root: root, namespace: "app")
        let transport = ScriptedTransport(script: [])
        let reopened = EventDispatcher(
            store: store, transport: transport, appVersion: "2.0", enabled: true, foreground: false
        )
        await reopened.start()
        let restored = try #require(try store.load()?.events.first)
        #expect(restored.body == original.body)
        await reopened.setActivity(foreground: true, cycle: 1, revision: 1, at: .now)
        try await transport.waitForCount(1)
        await reopened.flush()
        let sent = try #require(await transport.events().first)
        #expect(sent.map(\.name) == [session ? "usage_session" : "old_version", "app_open"])
        #expect(sent.map(\.appVersion) == ["1.0", "2.0"])
        #expect(sent.first?.eventID == original.id)
        #expect(Set(sent.map(\.clientID)).count == 1)
    }

    @Test func enableWhileForegroundRecordsExactlyOneOpenAndSendsLowVolume() async throws {
        var policy = DispatchPolicy()
        policy.foregroundInterval = 0.07
        let fixture = try Fixture(enabled: false, foreground: true, policy: policy)
        defer { fixture.cleanup() }

        try await fixture.dispatcher.setEnabled(true, at: .now)
        try await fixture.transport.waitForCount(1)
        await fixture.dispatcher.setActivity(foreground: true, cycle: 1, revision: 1, at: .now)
        try await fixture.dispatcher.setEnabled(true, at: .now)
        #expect(await fixture.dispatcher.track("export_completed", properties: ["count": .number(1)]))
        try await fixture.transport.waitForCount(2)
        #expect(try await fixture.transport.events()[1].map(\.name) == ["export_completed"])

        // A foreground notification can reach the dispatcher before an older background notification.
        await fixture.dispatcher.setActivity(foreground: true, cycle: 2, revision: 3, at: .now)
        await fixture.dispatcher.setActivity(
            foreground: false, cycle: 1, revision: 2, at: .now)
        try await fixture.transport.waitForCount(3)
        let events = try await fixture.transport.events().flatMap { $0 }
        #expect(events.map(\.name) == ["app_open", "export_completed", "app_open"])
        #expect(Set(events.map(\.clientID)).count == 1)
    }

    @Test func malformedAckKeepsSnapshotAndTerminalRejectionsAreConfirmed() async throws {
        var policy = DispatchPolicy()
        policy.retryBase = 0.02
        let fixture = try Fixture(
            enabled: true, foreground: false, policy: policy,
            script: [
                .custom(200, "{\"results\":[{\"index\":0,\"status\":\"accepted\"}]}", nil),
                .custom(
                    200, "{\"results\":[{\"index\":0,\"status\":\"accepted\"},{\"index\":0,\"status\":\"duplicate\"}]}",
                    nil),
                .custom(
                    200,
                    "{\"results\":[{\"index\":0,\"status\":\"rejected\",\"code\":\"invalid_event\"},{\"index\":1,\"status\":\"duplicate\"}]}",
                    nil),
            ])
        defer { fixture.cleanup() }

        #expect(await fixture.dispatcher.track("custom", properties: ["ok": .boolean(true), "nil": .null]))
        await fixture.dispatcher.setActivity(foreground: true, cycle: 1, revision: 1, at: .now)
        try await fixture.transport.waitForCount(3)
        await fixture.dispatcher.flush()
        let bodies = await fixture.transport.bodies
        #expect(bodies.allSatisfy { $0 == bodies.first })
        #expect(try fixture.store.load()?.events.isEmpty == true)
    }

    @Test func retryAfterBlocksManualFlushAnd413ShrinksBatches() async throws {
        let fixture = try Fixture(
            enabled: true, foreground: false,
            script: [
                .custom(429, "", "1"), .custom(413, "", nil), .accept, .accept, .accept,
            ])
        defer { fixture.cleanup() }

        #expect(await fixture.dispatcher.track("one", properties: [:]))
        #expect(await fixture.dispatcher.track("two", properties: [:]))
        await fixture.dispatcher.setActivity(foreground: true, cycle: 1, revision: 1, at: .now)
        try await fixture.transport.waitForCount(1)
        await fixture.dispatcher.flush()
        let clientID = try #require(try fixture.store.load()?.clientID)
        #expect(try fixture.store.retryDeadline(for: clientID) != nil)
        await fixture.dispatcher.flush()
        #expect(await fixture.transport.bodies.count == 1)
        #expect(try fixture.store.load()?.events.count == 3)
        try await fixture.transport.waitForCount(5)
        await fixture.dispatcher.flush()
        let batches = try await fixture.transport.events()
        #expect(batches.map(\.count) == [3, 3, 1, 1, 1])
        #expect(batches[0].map(\.eventID) == batches[1].map(\.eventID))
        #expect(batches[0].map(\.eventID) == batches.dropFirst(2).flatMap { $0.map(\.eventID) })
        #expect(try fixture.store.load()?.events.isEmpty == true)
        #expect(try fixture.store.retryDeadline(for: clientID) == nil)
    }

    @Test(arguments: [false, true])
    func reopeningHonorsRetryAfterUntilExpiryOrWithdrawal(withdraw: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let transport = ScriptedTransport(script: [.custom(429, "", "120"), .accept])
        func open(after seconds: TimeInterval) async throws -> EventDispatcher {
            let store = try QueueStore(root: root, namespace: "app")
            let dispatcher = EventDispatcher(
                store: store, transport: transport, appVersion: "1", enabled: true, foreground: true,
                now: { start.addingTimeInterval(seconds) })
            await dispatcher.start()
            return dispatcher
        }

        try await open(after: 0).flush()
        let original = try #require(await transport.events().first?.first)
        do {
            let reopened = try await open(after: 1)
            #expect(await reopened.track("queued_during_backoff", properties: [:]))
            await reopened.flush()
            #expect(await transport.bodies.count == 1)
        }
        do {
            let reopened = try await open(after: 119)
            await reopened.flush()
            #expect(await transport.bodies.count == 1)
            if withdraw { try await reopened.setEnabled(false, at: start.addingTimeInterval(119)) }
        }

        try await open(after: withdraw ? 119 : 120).flush()
        let batches = try await transport.events()
        try #require(batches.count == 2)
        let sent = batches[1]
        if withdraw {
            #expect(sent.map(\.name) == ["app_open"])
            #expect(sent.first?.clientID != original.clientID)
        } else {
            #expect(sent.map(\.name) == ["app_open", "app_open", "queued_during_backoff", "app_open", "app_open"])
            #expect(sent.first?.eventID == original.eventID)
            #expect(sent.allSatisfy { $0.clientID == original.clientID })
        }
        let store = try QueueStore(root: root, namespace: "app")
        #expect(try store.retryDeadline(for: original.clientID) == nil)
    }

    @Test func expiryAndEncodedSizeLimitApplyBeforeNetworkSend() async throws {
        var policy = DispatchPolicy()
        policy.batchByteLimit = 512
        policy.queueCountLimit = 3
        let now = Date.now
        let fixture = try Fixture(enabled: true, foreground: false, policy: policy, now: { now })
        defer { fixture.cleanup() }
        let clientID = UUID()
        let old = try QueuedEvent(
            Event(
                clientID: clientID, name: "expired", date: now.addingTimeInterval(-8 * 86_400), appVersion: nil,
                properties: [:]
            ))
        try fixture.store.save(clientID: clientID, events: [old][...])
        #expect(await fixture.dispatcher.track("evicted_first", properties: [:]))
        for index in 1...3 {
            #expect(
                await fixture.dispatcher.track(
                    "kept_\(index)", properties: ["text": .string(String(repeating: "中文", count: 30))]))
        }
        await fixture.dispatcher.setActivity(foreground: true, cycle: 1, revision: 1, at: now)
        try await fixture.transport.waitForCount(3)
        await fixture.dispatcher.flush()

        #expect((await fixture.transport.bodies).allSatisfy { $0.count <= 512 })
        let sent = try await fixture.transport.events().flatMap { $0 }
        #expect(sent.map(\.name) == ["kept_2", "kept_3", "app_open"])
        #expect(sent.allSatisfy { $0.clientID == clientID })
    }

    @Test func backlogOverOneHundredEventsUsesMultipleBatches() async throws {
        let fixture = try Fixture(enabled: true, foreground: false)
        defer { fixture.cleanup() }
        for _ in 0..<101 {
            #expect(await fixture.dispatcher.track("queued", properties: [:]))
        }
        await fixture.dispatcher.setActivity(foreground: true, cycle: 1, revision: 1, at: .now)
        try await fixture.transport.waitForCount(2)
        await fixture.dispatcher.flush()
        let batches = try await fixture.transport.events()
        #expect(batches.map(\.count) == [100, 2])
        #expect(Set(batches.flatMap { $0.map(\.eventID) }).count == 102)
    }

    @Test func lateOldAckAfterWithdrawalCannotRemoveNewEvents() async throws {
        var policy = DispatchPolicy()
        policy.flushTimeout = 0.05
        policy.foregroundInterval = 0.05
        let fixture = try Fixture(enabled: true, foreground: true, policy: policy, script: [.hold, .accept])
        defer { fixture.cleanup() }

        await fixture.dispatcher.start()
        try await fixture.transport.waitForCount(1)
        await fixture.dispatcher.flush()
        #expect(await fixture.transport.bodies.count == 1)
        let original = try #require(try fixture.store.load()?.clientID)

        try await fixture.dispatcher.setEnabled(false, at: .now)
        #expect(try fixture.store.load() == nil)
        try await fixture.dispatcher.setEnabled(true, at: .now)
        await fixture.dispatcher.setActivity(foreground: true, cycle: 1, revision: 1, at: .now)
        try await fixture.dispatcher.setEnabled(true, at: .now)
        #expect(await fixture.dispatcher.track("after_consent", properties: [:]))
        let replacement = try #require(try fixture.store.load()?.clientID)
        #expect(replacement != original)
        #expect(await fixture.transport.bodies.count == 1)

        await fixture.transport.finishHeld()
        try await fixture.transport.waitForCount(2)
        await fixture.dispatcher.flush()
        let batches = try await fixture.transport.events()
        #expect(batches[0].map(\.name) == ["app_open"])
        #expect(batches[0].first?.clientID == original)
        #expect(batches[1].map(\.name) == ["app_open", "after_consent"])
        #expect(batches[1].allSatisfy { $0.clientID == replacement })
        #expect(try fixture.store.load()?.events.isEmpty == true)
    }

    @Test func terminalAckAndPropertyValidation() async throws {
        let fixture = try Fixture(enabled: true, foreground: false)
        defer { fixture.cleanup() }

        #expect(!(await fixture.dispatcher.track("app_open", properties: [:])))
        #expect(!(await fixture.dispatcher.track("usage_session", properties: ["duration_ms": .number(30_000)])))
        #expect(!(await fixture.dispatcher.track("app_reinstall", properties: [:])))
        #expect(!(await fixture.dispatcher.track("signup", properties: [:])))
        #expect(!(await fixture.dispatcher.track("Uppercase", properties: [:])))
        #expect(!(await fixture.dispatcher.track("ok", properties: ["invalid": .string("a\u{0}b")])))
        #expect(!(await fixture.dispatcher.track("ok", properties: ["invalid": .number(.infinity)])))
        #expect(!(await fixture.dispatcher.track("ok", properties: ["invalid": .number(9_007_199_254_740_992)])))
        #expect(await fixture.dispatcher.track("ok", properties: ["limit": .number(9_007_199_254_740_991)]))
        #expect(try fixture.store.load()?.events.count == 1)

        #expect(
            !BatchAcknowledgement.confirms(
                Data("{\"results\":[{\"index\":0,\"status\":\"accepted\",\"code\":null}]}".utf8), count: 1))
        #expect(
            !BatchAcknowledgement.confirms(Data("{\"results\":[{\"index\":0,\"status\":\"rejected\"}]}".utf8), count: 1)
        )
        #expect(
            !BatchAcknowledgement.confirms(Data("{\"results\":[{\"index\":1,\"status\":\"accepted\"}]}".utf8), count: 1)
        )
    }

    @Test(arguments: TapTrailDevice.allCases)
    func foregroundDurationUsesUptimeAndWaitsForTheNextForeground(_ device: TapTrailDevice) async throws {
        let fixture = try Fixture(enabled: true, foreground: true, platform: device.rawValue)
        defer { fixture.cleanup() }
        let dispatcher = fixture.dispatcher
        let date = Date.now
        await dispatcher.start(at: date, uptime: 1_000_000_000)
        await dispatcher.flush()
        await dispatcher.setActivity(foreground: true, cycle: 1, revision: 1, at: date, uptime: 2_000_000_000)

        // A wall-clock adjustment must not produce a negative interval.
        let end = date.addingTimeInterval(-60)
        await dispatcher.setActivity(foreground: false, cycle: 1, revision: 2, at: end, uptime: 34_222_999_999)
        await dispatcher.setActivity(foreground: false, cycle: 1, revision: 3, at: end, uptime: 35_000_000_000)
        await dispatcher.flush()
        #expect(await fixture.transport.bodies.count == 1)
        let snapshot = try #require(try fixture.store.load())
        #expect(snapshot.events.count == 1)
        let saved = try #require(snapshot.events.first)
        let session = try JSONDecoder().decode(Event.self, from: saved.body)
        #expect(session.name == "usage_session")
        #expect(session.platform == device.rawValue)
        #expect(session.occurredAt == Event.dateFormat.format(end))
        #expect(session.properties?.keys.sorted() == ["duration_ms"])
        guard case .number(33_222)? = session.properties?["duration_ms"] else {
            Issue.record("Expected the measured whole milliseconds")
            return
        }

        await dispatcher.setActivity(foreground: true, cycle: 2, revision: 4, at: date, uptime: 100_000_000_000)
        await dispatcher.flush()
        let sent = try await fixture.transport.events().flatMap { $0 }
        #expect(sent.map(\.name) == ["app_open", "usage_session", "app_open"])
        #expect(sent[1].eventID == saved.id)
        #expect(sent.allSatisfy { $0.clientID == snapshot.clientID })
        #expect(try fixture.store.load()?.events.isEmpty == true)

        await dispatcher.setActivity(foreground: false, cycle: 2, revision: 5, at: date, uptime: 100_001_000_000)
        let next = try #require(try fixture.store.load()?.events.first)
        let second = try JSONDecoder().decode(Event.self, from: next.body)
        guard case .number(1)? = second.properties?["duration_ms"] else {
            Issue.record("Time in the background must not be counted")
            return
        }
    }

    @Test func sessionLimitsAndRevocationKeepOnlyEnabledForegroundTime() async throws {
        let fixture = try Fixture(enabled: false, foreground: true)
        defer { fixture.cleanup() }
        let dispatcher = fixture.dispatcher
        try await dispatcher.setEnabled(true, at: .now, uptime: 3_000_000)
        await dispatcher.flush()
        try await dispatcher.setEnabled(false, at: .now)
        await dispatcher.setActivity(foreground: false, cycle: 1, revision: 1, at: .now, uptime: 8_000_000)
        #expect(try fixture.store.load() == nil)

        try await dispatcher.setEnabled(true, at: .now)
        for (i, end) in [UInt64(0), 1_000_000, 1_999_999, UInt64.max].enumerated() {
            let cycle = UInt64(i + 2)
            await dispatcher.setActivity(foreground: true, cycle: cycle, revision: cycle * 2, at: .now, uptime: 1_000_000)
            await dispatcher.flush()
            await dispatcher.setActivity(foreground: false, cycle: cycle, revision: cycle * 2 + 1, at: .now, uptime: end)
            if end != UInt64.max { #expect(try fixture.store.load()?.events.isEmpty == true) }
        }
        let record = try #require(try fixture.store.load()?.events.first)
        let event = try JSONDecoder().decode(Event.self, from: record.body)
        guard case .number(604_800_000)? = event.properties?["duration_ms"] else {
            Issue.record("A session may not exceed seven days")
            return
        }
        try await dispatcher.setEnabled(false, at: .now)
        #expect(try fixture.store.load() == nil)
    }

    @Test func backgroundCancelsTheAttemptAndRetryPreservesTheIDs() async throws {
        let fixture = try Fixture(enabled: true, foreground: false, script: [.hold, .accept])
        defer { fixture.cleanup() }
        #expect(await fixture.dispatcher.track("queued", properties: [:]))
        await fixture.dispatcher.flush()
        #expect(await fixture.transport.bodies.isEmpty)

        await fixture.dispatcher.setActivity(foreground: true, cycle: 1, revision: 1, at: .now, uptime: 0)
        try await fixture.transport.waitForCount(1)
        await fixture.dispatcher.setActivity(foreground: false, cycle: 1, revision: 2, at: .now, uptime: 50_000_000)
        await fixture.transport.finishHeld()
        await fixture.dispatcher.flush()
        #expect(try fixture.store.load()?.events.count == 3)
        #expect(await fixture.transport.bodies.count == 1)
        await fixture.dispatcher.setActivity(foreground: true, cycle: 2, revision: 3, at: .now)
        try await fixture.transport.waitForCount(2)
        await fixture.dispatcher.flush()
        let batches = try await fixture.transport.events()
        #expect(batches[0].map(\.eventID) == batches[1].prefix(2).map(\.eventID))
        #expect(batches[1].map(\.name) == ["queued", "app_open", "usage_session", "app_open"])
    }

    @Test func backgroundBlocksCountryLookupAndDiscardsLateResponses() async throws {
        let lookup = HeldCountryLookup()
        let fixture = try Fixture(enabled: true, foreground: false, lookupCountry: { await lookup.call() })
        defer { fixture.cleanup() }
        let dispatcher = fixture.dispatcher
        #expect(await dispatcher.track("queued", properties: [:]))
        await dispatcher.flush()
        #expect(await lookup.calls == 0)
        await dispatcher.setActivity(foreground: true, cycle: 1, revision: 1, at: .now, uptime: 0)
        try await lookup.waitForCall(1)
        await dispatcher.setActivity(foreground: false, cycle: 1, revision: 2, at: .now, uptime: 1_000_000_000)
        try await lookup.finish(call: 1, country: "FR")
        await dispatcher.flush()
        #expect(await fixture.transport.bodies.isEmpty)
        await dispatcher.setActivity(foreground: true, cycle: 2, revision: 3, at: .now)
        try await lookup.finish(call: 2, country: "SG")
        await dispatcher.flush()
        let sent = try await fixture.transport.events().flatMap { $0 }
        #expect(sent.map(\.name) == ["queued", "app_open", "usage_session", "app_open"])
        #expect(sent.map(\.countryCode) == [nil, nil, nil, "SG"])
    }

    @Test @MainActor func applicationNotificationsSerializeQuickTransitions() async throws {
        let fixture = try Fixture(enabled: true, foreground: false)
        defer { fixture.cleanup() }
        let lifecycle = AppLifecycle(dispatcher: fixture.dispatcher, foreground: false)
        let center = NotificationCenter.default
        #if os(iOS) || os(tvOS)
            let foreground = [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification]
            let background = UIApplication.didEnterBackgroundNotification
        #elseif os(macOS)
            let foreground = [NSApplication.didBecomeActiveNotification, NSApplication.didBecomeActiveNotification]
            let background = NSApplication.didResignActiveNotification
        #endif

        for name in foreground { center.post(name: name, object: nil) }
        await lifecycle.synchronize()
        await fixture.dispatcher.flush()
        try await Task.sleep(nanoseconds: 5_000_000)
        center.post(name: background, object: nil)
        center.post(name: background, object: nil)
        for name in foreground { center.post(name: name, object: nil) }
        await lifecycle.synchronize()
        await fixture.dispatcher.flush()
        let sent = try await fixture.transport.events().flatMap { $0 }
        #expect(sent.map(\.name) == ["app_open", "usage_session", "app_open"])
    }
}

private class IPinfoProbe: URLProtocol {
    class var status: Int { 200 }
    class var responseBody: String { #"{"ip":"192.0.2.1","country":"SG","city":"Singapore"}"# }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.absoluteString == "https://ipinfo.io/json", request.httpMethod == "GET",
            request.value(forHTTPHeaderField: "X-TapTrail-Key") == nil,
            request.value(forHTTPHeaderField: "X-TapTrail-Bundle-ID") == nil,
            request.value(forHTTPHeaderField: "Authorization") == nil,
            let response = HTTPURLResponse(url: url, statusCode: Self.status, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.responseBody.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class IPinfoRateLimit: IPinfoProbe {
    override class var status: Int { 429 }
}

private final class IPinfoInvalidCountry: IPinfoProbe {
    override class var responseBody: String { #"{"country":"Singapore"}"# }
}

private actor HeldCountryLookup {
    private(set) var calls = 0
    private var pending: [Int: CheckedContinuation<String?, Never>] = [:]

    func call() async -> String? {
        calls += 1
        return await withCheckedContinuation { pending[calls] = $0 }
    }

    func waitForCall(_ number: Int) async throws {
        for _ in 0..<400 {
            if pending[number] != nil { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw URLError(.timedOut)
    }

    func finish(call number: Int, country: String?) async throws {
        try await waitForCall(number)
        pending.removeValue(forKey: number)?.resume(returning: country)
    }
}

private final class RequestProbe: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let valid =
            url.absoluteString == "https://collect.example.com/v1/events/batch"
            && request.httpMethod == "POST"
            && request.value(forHTTPHeaderField: "X-TapTrail-Key") == "test-ios-write-key"
            && request.value(forHTTPHeaderField: "Content-Type") == "application/json"
            && request.value(forHTTPHeaderField: "Accept") == "application/json"
            && body() == Data("{\"events\":[]}".utf8)
        guard
            let response = HTTPURLResponse(
                url: url, statusCode: valid ? 200 : 400, httpVersion: nil, headerFields: ["Retry-After": "2"])
        else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let bundleID = request.value(forHTTPHeaderField: "X-TapTrail-Bundle-ID")
        client?.urlProtocol(self, didLoad: Data((bundleID ?? "").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func body() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 256)
        while true {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read == 0 { return result }
            if read < 0 { return nil }
            result.append(contentsOf: buffer.prefix(read))
        }
    }
}

private extension Event {
    var reinstallCount: Double? {
        guard case .number(let count) = properties?["reinstall_count"] else { return nil }
        return count
    }
}

// Outside the simulated sandbox, just like a device-local Keychain item.
private struct TestIdentityStore: ClientIdentityStore {
    let root: URL
    var interruptClear: URL { root.appendingPathComponent("interrupt-clear") }
    var blockRead: URL { root.appendingPathComponent("block-read") }
    var blockWrite: URL { root.appendingPathComponent("block-write") }
    private var file: URL { root.appendingPathComponent("identity.json") }

    func read() throws -> ClientIdentity? {
        if FileManager.default.fileExists(atPath: blockRead.path) { throw TapTrailError.storageUnavailable }
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(ClientIdentity.self, from: Data(contentsOf: file))
    }

    func save(_ identity: ClientIdentity) throws {
        if FileManager.default.fileExists(atPath: blockWrite.path) { throw TapTrailError.storageUnavailable }
        try JSONEncoder().encode(identity).write(to: file, options: .atomic)
    }

    func clear() throws {
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        if FileManager.default.fileExists(atPath: interruptClear.path) { throw TapTrailError.storageUnavailable }
    }
}

private struct Fixture {
    let root: URL
    let store: QueueStore
    let transport: ScriptedTransport
    let dispatcher: EventDispatcher

    init(
        enabled: Bool, foreground: Bool, platform: String = "ios", policy: DispatchPolicy = DispatchPolicy(),
        script: [ScriptedTransport.Action] = [], now: @escaping @Sendable () -> Date = { .now },
        lookupCountry: (@Sendable () async -> String?)? = nil
    ) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = try QueueStore(root: root, namespace: "test")
        transport = ScriptedTransport(script: script)
        dispatcher = EventDispatcher(
            store: store, transport: transport, appVersion: "1.0", enabled: enabled, foreground: foreground,
            platform: platform, policy: policy, now: now, lookupCountry: lookupCountry
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}

private actor ScriptedTransport: BatchTransport {
    enum Action {
        case accept
        case custom(Int, String, String?)
        case hold
    }

    private struct Batch: Decodable {
        let events: [Event]
    }

    private var script: [Action]
    private var held: (CheckedContinuation<BatchReply, Never>, BatchReply)?
    private(set) var bodies: [Data] = []

    init(script: [Action]) {
        self.script = script
    }

    func send(_ body: Data) async throws -> BatchReply {
        bodies.append(body)
        let count = try JSONDecoder().decode(Batch.self, from: body).events.count
        let accept = Self.accept(count)
        switch script.isEmpty ? .accept : script.removeFirst() {
        case .accept: return accept
        case .custom(let status, let body, let retryAfter):
            return BatchReply(status: status, retryAfter: retryAfter, body: Data(body.utf8))
        case .hold:
            return await withCheckedContinuation { held = ($0, accept) }
        }
    }

    func finishHeld() {
        if let held { held.0.resume(returning: held.1) }
        held = nil
    }

    func events() throws -> [[Event]] {
        try bodies.map { try JSONDecoder().decode(Batch.self, from: $0).events }
    }

    func waitForCount(_ count: Int) async throws {
        for _ in 0..<400 {
            if bodies.count >= count { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw TestError.missingBatch
    }

    private static func accept(_ count: Int) -> BatchReply {
        let items = (0..<count).map { "{\"index\":\($0),\"status\":\"accepted\"}" }.joined(separator: ",")
        return BatchReply(status: 200, retryAfter: nil, body: Data("{\"results\":[\(items)]}".utf8))
    }

    enum TestError: Error { case missingBatch }
}
