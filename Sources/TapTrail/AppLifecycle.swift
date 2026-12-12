#if os(iOS) || os(tvOS)
    import UIKit

    @MainActor
    final class AppLifecycle: NSObject {
        private let dispatcher: EventDispatcher
        private var foreground: Bool
        private var enabled: Bool
        private var cycle: UInt64
        private var revision: UInt64 = 0
        private var backgroundTask = UIBackgroundTaskIdentifier.invalid
        private var timeout: Task<Void, Never>?

        init(dispatcher: EventDispatcher, foreground: Bool, enabled: Bool) {
            self.dispatcher = dispatcher
            self.foreground = foreground
            self.enabled = enabled
            cycle = foreground ? 1 : 0
            super.init()
            let center = NotificationCenter.default
            center.addObserver(
                self, selector: #selector(enterForeground), name: UIApplication.willEnterForegroundNotification,
                object: nil)
            center.addObserver(
                self, selector: #selector(enterForeground), name: UIApplication.didBecomeActiveNotification, object: nil
            )
            center.addObserver(
                self, selector: #selector(enterBackground), name: UIApplication.didEnterBackgroundNotification,
                object: nil)
        }

        deinit {
            timeout?.cancel()
            let task = backgroundTask
            if task != .invalid {
                Task { @MainActor in UIApplication.shared.endBackgroundTask(task) }
            }
        }

        func setEnabled(_ value: Bool) {
            enabled = value
            if !value { finishBackground() }
        }

        @objc private func enterForeground() {
            guard !foreground else { return }
            foreground = true
            cycle &+= 1
            endBackgroundTask()
            publish(deadline: nil)
        }

        @objc private func enterBackground() {
            guard foreground else { return }
            foreground = false
            let backgroundRevision = revision &+ 1
            if enabled {
                backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "TapTrail") { [weak self] in
                    MainActor.assumeIsolated { self?.finishBackground(revision: backgroundRevision) }
                }
            }

            guard backgroundTask != .invalid else {
                publish(deadline: nil)
                return
            }
            publish(deadline: Date.now.addingTimeInterval(5))
            timeout = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled else { return }
                    self?.finishBackground(revision: backgroundRevision)
                } catch {}
            }
        }

        private func finishBackground(revision expectedRevision: UInt64? = nil) {
            guard backgroundTask != .invalid else { return }
            if let expectedRevision, revision != expectedRevision { return }
            endBackgroundTask()
            publish(deadline: nil)
        }

        private func endBackgroundTask() {
            timeout?.cancel()
            timeout = nil
            guard backgroundTask != .invalid else { return }
            UIApplication.shared.endBackgroundTask(backgroundTask)
            backgroundTask = .invalid
        }

        private func publish(deadline: Date?) {
            revision &+= 1
            let revision = self.revision
            let foreground = self.foreground
            let cycle = self.cycle
            let dispatcher = self.dispatcher
            let date = Date.now
            Task {
                await dispatcher.setActivity(
                    foreground: foreground, cycle: cycle, backgroundDeadline: deadline, revision: revision, at: date)
            }
        }
    }
#elseif os(macOS)
    import AppKit

    @MainActor
    final class AppLifecycle: NSObject {
        private let dispatcher: EventDispatcher
        private var active: Bool
        private var cycle: UInt64
        private var revision: UInt64 = 0

        init(dispatcher: EventDispatcher, foreground: Bool, enabled: Bool) {
            self.dispatcher = dispatcher
            active = foreground
            cycle = foreground ? 1 : 0
            super.init()
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(changed(_:)), name: NSApplication.didBecomeActiveNotification, object: nil)
            center.addObserver(self, selector: #selector(changed(_:)), name: NSApplication.didResignActiveNotification, object: nil)
        }

        // On macOS the dispatcher handles consent. No UIKit background assertion is needed.
        func setEnabled(_ value: Bool) {}

        @objc private func changed(_ note: Notification) {
            let foreground = note.name == NSApplication.didBecomeActiveNotification
            guard foreground != active else { return }
            active = foreground
            if foreground { cycle &+= 1 }
            revision &+= 1
            let date = Date.now
            Task { [dispatcher, cycle, revision] in
                await dispatcher.setActivity(
                    foreground: foreground, cycle: cycle,
                    backgroundDeadline: foreground ? nil : date.addingTimeInterval(5),
                    revision: revision, at: date)
            }
        }
    }
#endif
