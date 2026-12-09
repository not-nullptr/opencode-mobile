import Foundation
import os

/// A log the app can show on screen, not just in Console.
///
/// When a launch shows nothing, the only useful question is what the app did last, and a screen that
/// cannot tell you is not much use. Everything here is a few lines in the app's own Documents
/// directory, trimmed to the most recent entries so it stays a log rather than a file that grows.
nonisolated enum LocalLog {
    /// The last lines the app kept, newest last, for the screen that shows them.
    nonisolated(unsafe) private(set) static var recent: [String] = []

    private static let fileName = "local-launch.log"
    private static let maximumLines = 400
    nonisolated(unsafe) private static let lock = NSLock()

    static var fileURL: URL {
        URL.documentsDirectory.appending(path: fileName)
    }

/// Appends one line, stamped, to memory, to the file and to `os.Logger`.
    static func write(_ message: String) {
        let line = Self.stamp() + " " + message
        lock.lock()
        recent.append(line)
        if recent.count > Self.maximumLines {
            recent.removeFirst(recent.count - Self.maximumLines)
        }
        let snapshot = recent
        lock.unlock()

        Logger.local.info("\(message, privacy: .public)")
        // Rewritten whole: a few hundred short lines is nothing, and an append that half-writes is a
        // log nobody can read.
        let text = snapshot.joined(separator: "\n") + "\n"
        try? text.write(to: Self.fileURL, atomically: true, encoding: .utf8)
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter.string(from: Date())
    }
}

/// The app's own `os.Logger`, under one subsystem so a stream can be filtered to it.
///
/// `nonisolated` because the engine's callbacks and the keep-alives log from outside the main actor.
extension Logger {
    nonisolated static let local = Logger(subsystem: "dev.opencode.mobile.local", category: "local")
}
