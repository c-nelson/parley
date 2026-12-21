import Foundation

/// Notices when the main thread stops answering. Everything Parley reacts to
/// runs there (the talk key's event tap, timers, the UI), so a stuck main
/// thread looks like "the key does nothing, restart the app". On a stall it
/// logs once and saves a few seconds of `/usr/bin/sample` output beside
/// parley.log, which shows the stuck call.
final class MainWatchdog: @unchecked Sendable {
    static let shared = MainWatchdog()

    private let queue = DispatchQueue(label: "parley.main-watchdog")
    private var timer: DispatchSourceTimer?
    private let lock = NSLock()
    private var lastPong = Date()
    private var stalledSince: Date?

    /// Seconds without an answer before a stall is logged and sampled.
    private let stallAfter: TimeInterval = 5

    func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    private func tick() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.lastPong = Date()
            let stalled = self.stalledSince
            self.stalledSince = nil
            self.lock.unlock()
            if let stalled {
                AppLog.log("main thread answered again after \(Int(Date().timeIntervalSince(stalled))) s")
            }
        }
        lock.lock()
        let silent = Date().timeIntervalSince(lastPong)
        let alreadyReported = stalledSince != nil
        if silent >= stallAfter, !alreadyReported { stalledSince = lastPong }
        lock.unlock()
        guard silent >= stallAfter, !alreadyReported else { return }
        AppLog.log("main thread stuck for \(Int(silent)) s; sampling it")
        sample()
    }

    private func sample() {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd-HHmmss"
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Parley", isDirectory: true)
        let file = dir.appendingPathComponent("hang-\(fmt.string(from: Date())).txt")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        process.arguments = [String(ProcessInfo.processInfo.processIdentifier), "3", "-file", file.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            AppLog.log("hang sample: \(file.path)")
        } catch {
            AppLog.log("hang sample failed: \(error)")
        }
    }
}
