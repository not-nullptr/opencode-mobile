import Foundation

/// Byte sizes and durations as the screens show them: one place, so a picker's value and a progress
/// line agree.
nonisolated enum LocalFormat {
    /// A byte count with the same decimal style everywhere — "8 GB", "1.5 GB".
    static func bytes(_ count: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    /// A count in megabytes, spelled out.
    static func megabytes(_ count: Int) -> String {
        count >= 1024 ? String(format: "%.1f GB", Double(count) / 1024) : "\(count) MB"
    }

    /// A count in minutes and seconds, for an estimate that must not flicker between units.
    static func duration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds > 0 else { return "a moment" }
        let total = Int(seconds.rounded(.up))
        if total < 60 { return "\(total) s" }
        let minutes = total / 60
        let rest = total % 60
        return rest == 0 ? "\(minutes) min" : "\(minutes) min \(rest) s"
    }
}
