import Foundation

/// What the guest says on its serial console while it boots, turned into the machine's state.
///
/// The guest's first-boot script is the only party that knows how far the server install got, and
/// the serial console is the channel it has: it writes one marker line per step, and this reads
/// them out of the console bytes as they arrive.
nonisolated enum GuestBootMarker: Equatable, Sendable {
    /// The kernel is up and the guest's init is running; nothing else is known yet.
    case booted
    /// The first-boot script reached a named step, for the progress line in the UI.
    case step(String)
    /// The server is installed and running, on the guest port given.
    case serverReady(flavour: String, port: Int)
    /// The first-boot script gave up, with the reason to show.
    case failed(String)
    /// The guest reached a serial login prompt: its boot work is done and the console is idle.
    ///
    /// A machine whose install script never ran looks exactly like this, and nothing in the prompt
    /// says so — which is why it is a marker of its own.
    case loginPrompt
    /// cloud-init finished its final stage, which is the stage `runcmd` runs in.
    case bootFinished
    /// The guest's copy of `opencode.jsonc`, so the editor reads the file that is actually there
    /// rather than a blank page. The script echoes it on every boot, cap permitting.
    case config(String)
}

/// Parses the guest console into markers, keeping the partial line across reads because the console
/// callback hands over whatever bytes the guest wrote, not whole lines.
nonisolated final class GuestConsoleDecoder {
    /// Markers the guest writes. Checked in this order, since READY is the one that matters most.
    static let readyPrefix = "OPENCODE-LOCAL-READY"
    static let failedPrefix = "OPENCODE-LOCAL-FAILED"
    static let stepPrefix = "OPENCODE-LOCAL-STEP"
    static let configPrefix = "OPENCODE-LOCAL-CONFIG"
    /// The line the kernel prints once its init is running, on the serial console it was given.
    static let bootedNeedle = "Freeing unused kernel memory"
    /// cloud-init's own line at the end of the stage that runs `runcmd`, before the login prompt.
    static let bootFinishedNeedle = "Completed socket interaction for boot stage final"

    private var partial = Data()
    /// A console line longer than this is dropped rather than grown without bound: no marker is
    /// anywhere near it, and a guest that never sends a newline must not cost the app memory.
    static let maximumLineBytes = 64 * 1024

    /// Feeds the bytes just read and returns the markers they completed, in order.
    func feed(_ bytes: UnsafeRawBufferPointer) -> [GuestBootMarker] {
        guard let base = bytes.baseAddress, bytes.count > 0 else { return [] }
        partial.append(base.assumingMemoryBound(to: UInt8.self), count: bytes.count)

        var markers: [GuestBootMarker] = []
        while let newline = partial.firstIndex(of: 0x0A) {
            let line = partial[partial.startIndex..<newline]
            partial.removeSubrange(partial.startIndex...newline)
            if let marker = Self.marker(in: String(decoding: line, as: UTF8.self)) {
                markers.append(marker)
            }
        }
        if partial.count > Self.maximumLineBytes {
            partial.removeAll(keepingCapacity: true)
        }
        return markers
    }

    /// Feeds text, for a test or for a console that is replayed from a log.
    func feed(_ text: String) -> [GuestBootMarker] {
        let bytes = Array(text.utf8)
        return bytes.withUnsafeBytes { feed($0) }
    }

    /// The marker one console line carries, if it carries one.
    static func marker(in line: String) -> GuestBootMarker? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(bootedNeedle) { return .booted }
        if trimmed.contains(bootFinishedNeedle) { return .bootFinished }
        // The distro banner ends with the console it is on, and the prompt itself is a word no
        // service prints: either means the getty is up.
        if trimmed.hasSuffix("ttyAMA0") || trimmed.hasSuffix("login:") { return .loginPrompt }
        // The markers may be printed with the login prompt's or a service's own prefix in front of
        // them, so look for them anywhere in the line rather than only at its start.
        // The config line carries the whole document, so it is checked before the other markers and
        // decoded here: nothing else in the app should have to know it is base64.
        if let range = trimmed.range(of: configPrefix) {
            let encoded = trimmed[range.upperBound...].trimmingCharacters(in: .whitespaces)
            guard let data = Data(base64Encoded: encoded) else { return nil }
            return .config(String(decoding: data, as: UTF8.self))
        }
        if let range = trimmed.range(of: readyPrefix) ?? trimmed.range(of: failedPrefix) ?? trimmed.range(of: stepPrefix) {
            let rest = String(trimmed[range.upperBound...]).trimmingCharacters(in: .whitespaces)
            if trimmed[range].hasPrefix(readyPrefix) {
                let fields = fields(in: rest)
                guard let port = fields.serverPort else { return .step("server ready") }
                return .serverReady(flavour: fields.flavour ?? "official", port: port)
            }
            if trimmed[range].hasPrefix(failedPrefix) {
                return .failed(rest.isEmpty ? "the guest's first-boot script failed" : rest)
            }
            return .step(rest.isEmpty ? "working" : rest)
        }
        return nil
    }

    /// `key=value` fields after a marker, in any order, values unquoted but not split on spaces.
    struct Fields: Equatable, Sendable {
        var values: [String: String] = [:]

        var flavour: String? { values["flavour"] }
        var serverPort: Int? { values["port"].flatMap { Int($0) } }

        subscript(key: String) -> String? { values[key] }
    }

    static func fields(in text: String) -> Fields {
        var fields = Fields()
        for token in text.split(separator: " ") where token.contains("=") {
            let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            fields.values[String(parts[0])] = String(parts[1])
        }
        return fields
    }
}
