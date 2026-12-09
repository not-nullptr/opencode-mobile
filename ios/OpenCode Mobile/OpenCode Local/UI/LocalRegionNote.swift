import Foundation

/// What a per-CPU region size adds up to, in the words the pickers show.
///
/// The engine gives each CPU an equal slice of the region and stops it growing at 128 MiB, so the
/// total is the product of the two settings: nothing is mapped that the CPUs cannot use, and a CPU
/// with a small slice re-translates code it could have kept.
nonisolated enum LocalRegionNote {
    /// The footer under the two pickers.
    static func text(perCore: PerCoreRegionSize, cpus: Int) -> String {
        let total = ByteCountFormatter.string(
            fromByteCount: Int64(PerCoreRegionSize.totalBytes(perCore: perCore, cpus: cpus)),
            countStyle: .memory
        )
        return "\(cpus) CPUs × \(perCore.label) = \(total), mapped and resident while the machine "
            + "runs. It is the translator's cache for guest code: a bigger slice re-translates less "
            + "and costs memory, and each CPU's slice stops at 128 MB because that is how far a "
            + "translated branch reaches."
    }

    /// The same sum in a few words, for a picker's right-hand value.
    static func total(perCore: PerCoreRegionSize, cpus: Int) -> String {
        let megabytes = perCore.megabytes * cpus
        return megabytes >= 1024
            ? String(format: "%.1f GB", Double(megabytes) / 1024)
            : "\(megabytes) MB"
    }
}
