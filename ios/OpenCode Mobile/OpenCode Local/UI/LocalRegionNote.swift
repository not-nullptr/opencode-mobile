import Foundation

/// What the JIT code region and the CPU count mean for each other, in the words the pickers show.
///
/// The honest version matters here: the engine divides the region between the CPUs and caps each
/// CPU's slice at 128 MiB, so a region larger than `cpus × 128 MB` is not an error and not more
/// cache — it is memory mapped, resident and unused. People should see that instead of the app
/// quietly changing their CPU count.
nonisolated enum LocalRegionNote {
    static func text(region: ExecutableRegionSize, cpus: Int) -> String {
        let unusable = ExecutableRegionSize.unusedBytes(region: region, cpus: cpus)
        guard unusable > 0 else {
            return "The translator's cache for guest code, divided between \(cpus) CPUs. "
                + "Applies when the machine starts."
        }
        let unused = ByteCountFormatter.string(fromByteCount: Int64(unusable), countStyle: .memory)
        return "Each CPU's slice is at most 128 MB — that is how far a translated branch reaches — so "
            + "\(unused) of this region would be mapped and never used. "
            + "\(region.label) needs \(region.cpuCountToUseAll) CPUs to be used whole."
    }

    /// Whether the pair is one the engine can even start: every CPU needs a megabyte of region.
    static func isUsable(region: ExecutableRegionSize, cpus: Int) -> Bool {
        ExecutableRegionSize.fits(region: region, cpus: cpus)
    }
}
