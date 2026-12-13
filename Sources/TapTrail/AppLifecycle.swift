import Foundation

#if os(iOS) || os(tvOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#endif

@MainActor
final class AppLifecycle: NSObject {
    private let dispatcher: EventDispatcher
    private var foreground: Bool
    private var cycle: UInt64
    private var revision: UInt64 = 0
    private var pending: Task<Void, any Error>?

    init(dispatcher: EventDispatcher, foreground: Bool) {
        self.dispatcher = dispatcher
        self.foreground = foreground
        cycle = foreground ? 1 : 0
        super.init()

        // Observe the whole application. A window closing while another remains
        // in the foreground must not finish the session.
        let center = NotificationCenter.default
        #if os(iOS) || os(tvOS)
            center.addObserver(
                self, selector: #selector(enterForeground), name: UIApplication.willEnterForegroundNotification,
                object: nil)
            center.addObserver(
                self, selector: #selector(enterForeground), name: UIApplication.didBecomeActiveNotification,
                object: nil)
            center.addObserver(
                self, selector: #selector(enterBackground), name: UIApplication.didEnterBackgroundNotification,
                object: nil)
        #elseif os(macOS)
            center.addObserver(
                self, selector: #selector(enterForeground), name: NSApplication.didBecomeActiveNotification,
                object: nil)
            center.addObserver(
                self, selector: #selector(enterBackground), name: NSApplication.didResignActiveNotification,
                object: nil)
        #endif
        enqueue { dispatcher, date, uptime in
            await dispatcher.start(at: date, uptime: uptime)
        }
    }

    func setEnabled(_ value: Bool) async throws {
        let change = enqueue { dispatcher, date, uptime in
            try await dispatcher.setEnabled(value, at: date, uptime: uptime)
        }
        try await change.value
    }

    func synchronize() async {
        _ = try? await pending?.value
    }

    @objc private func enterForeground() {
        guard !foreground else { return }
        foreground = true
        cycle &+= 1
        publish()
    }

    @objc private func enterBackground() {
        guard foreground else { return }
        foreground = false
        publish()
    }

    private func publish() {
        revision &+= 1
        enqueue { [foreground, cycle, revision] dispatcher, date, uptime in
            await dispatcher.setActivity(
                foreground: foreground, cycle: cycle, revision: revision, at: date, uptime: uptime)
        }
    }

    // Sample at notification time, ahead of any queue I/O. Keep lifecycle and
    // consent changes ordered even when the user switches apps very quickly.
    @discardableResult
    private func enqueue(
        _ change: @escaping @Sendable (EventDispatcher, Date, UInt64) async throws -> Void
    ) -> Task<Void, any Error> {
        let date = Date.now
        let uptime = DispatchTime.now().uptimeNanoseconds
        let task = Task { [dispatcher, pending] in
            _ = try? await pending?.value
            try await change(dispatcher, date, uptime)
        }
        pending = task
        return task
    }
}
