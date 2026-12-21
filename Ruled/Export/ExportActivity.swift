import UIKit

/// Keeps the screen from locking while anything holds it. Counted, so two
/// holders (an export and something else) can end in any order. Main thread only.
enum ScreenAwake {
    private static var holders = 0

    static func hold() {
        holders += 1
        UIApplication.shared.isIdleTimerDisabled = true
    }

    static func release() {
        holders = max(0, holders - 1)
        if holders == 0 { UIApplication.shared.isIdleTimerDisabled = false }
    }
}

/// Lets an export carry on for as long as iOS allows: the screen stays awake
/// while it runs, and if the user leaves the app it takes background time.
///
/// Ink is the exception. PencilKit draws it with the GPU, which iOS refuses to
/// apps in the background, so a page drawn then could come out without its
/// ink. `drawInForeground` waits for the app to come back instead (letting iOS
/// suspend it meanwhile), and the export goes on from there.
final class ExportActivity: @unchecked Sendable {
    static let shared = ExportActivity()

    private let state = NSCondition()
    private var inBackground = false
    /// How many times the app has gone to the background.
    private var departures = 0

    // Main thread only.
    private var running = 0
    private var task = UIBackgroundTaskIdentifier.invalid

    private init() {
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(willEnterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    /// Runs one export (call it off the main thread).
    func run<T>(_ work: () throws -> T) rethrows -> T {
        DispatchQueue.main.async { [self] in
            running += 1
            ScreenAwake.hold()
        }
        defer {
            DispatchQueue.main.async { [self] in
                running -= 1
                ScreenAwake.release()
                if running == 0 { endTask() }
            }
        }
        return try work()
    }

    /// Runs `draw` while the app is in the foreground, and again if the app
    /// left it meanwhile. Throws `CancellationError` if cancelled while waiting.
    func drawInForeground<T>(_ cancellation: ExportCancellation?, _ draw: () -> T) throws -> T {
        while true {
            let before = try waitForForeground(cancellation)
            let result = draw()
            state.lock()
            let stayed = departures == before
            state.unlock()
            if stayed { return result }
        }
    }

    private func waitForForeground(_ cancellation: ExportCancellation?) throws -> Int {
        state.lock()
        defer { state.unlock() }
        if inBackground { DispatchQueue.main.async { [self] in endTask() } } // nothing to do until then
        while inBackground {
            try cancellation?.check()
            state.wait(until: Date().addingTimeInterval(0.5))
        }
        return departures
    }

    @objc private func didEnterBackground() {
        state.lock()
        inBackground = true
        departures += 1
        state.unlock()
        guard running > 0, task == .invalid else { return }
        task = UIApplication.shared.beginBackgroundTask(withName: "Ruled export") { [weak self] in
            // Out of time: the export is suspended with the app and goes on
            // when the user comes back.
            self?.endTask()
        }
    }

    @objc private func willEnterForeground() {
        state.lock()
        inBackground = false
        state.broadcast()
        state.unlock()
        endTask()
    }

    private func endTask() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}
