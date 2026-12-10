import Foundation

/// The budgets a local machine is built from: the memory limit it boots with, the disk it gets at
/// install, and the executable memory its translator runs in.
///
/// The guest is headless, so the choices start below the desktop images the crate reference app
/// offers: an opencode server needs a gigabyte or two, not six. Every number here is checked
/// against the engine's own limits in `LocalEngineLimits`.
nonisolated enum LocalVMOptions {
    /// Memory limits offered at install and in the machine's settings, in GiB.
    static let memoryChoicesGB = [1, 2, 3, 4, 6, 8]
    /// Disk sizes offered at install, in GiB, before the image's own size is taken into account.
    static let diskChoicesGB = [8, 12, 16, 24, 32, 48, 64]

    static let defaultMemoryGB = 2
    static let defaultDiskGB = 16
    /// The CPU counts a machine may have: one up to this device's own cores. Each CPU costs a slice
    /// of the executable region, so more is not free.
    static func cpuRange(cores: Int = ProcessInfo.processInfo.activeProcessorCount) -> ClosedRange<Int> {
        1...max(1, min(max(1, cores), LocalEngineLimits.maximumCPUs))
    }

    /// Room left for the app, SwiftUI and the engine's own allocations on top of the guest's RAM.
    static let hostReserveBytes: UInt64 = 768 << 20

    /// The smallest disk an installed image can live on, added to the image's own size: a distro
    /// needs room for packages, its server and the agent's work.
    static let installHeadroomGB = 8

    /// The disk sizes offered for an image that occupies `imageGB` on disk, on a device with
    /// `deviceFreeGB` to spare. Falls back to the smallest choice that fits when nothing in the
    /// list does, so a large image can still be installed.
    static func diskChoices(forImageGB imageGB: Double, deviceFreeGB: Double) -> [Int] {
        let minimum = Int((imageGB + Double(installHeadroomGB)).rounded(.up))
        let allowed = diskChoicesGB.filter { $0 >= minimum && Double($0) <= deviceFreeGB }
        return allowed.isEmpty ? [minimum] : allowed
    }

    /// The memory the guest is told to use: what was asked for, capped to half of what the device
    /// has left to give once the app's own share is set aside, and rounded down to the 2 MiB the
    /// engine requires. A limit the machine cannot back would be killed by the system instead.
    static func memoryBytes(forGB gb: Int, available: UInt64) -> UInt64 {
        let requested = UInt64(max(0, gb)) << 30
        let spare = available > hostReserveBytes ? available - hostReserveBytes : available / 2
        let cap = max(LocalEngineLimits.minimumMemoryBytes, spare / 2)
        let bytes = min(requested, cap)
        let aligned = bytes / LocalEngineLimits.memoryAlignmentBytes * LocalEngineLimits.memoryAlignmentBytes
        return max(LocalEngineLimits.minimumMemoryBytes, aligned)
    }

    /// What a new machine gets: the device's cores less one left for the app, between one and four.
    static func defaultCPUCount(cores: Int) -> Int {
        min(4, max(1, cores - 1))
    }
}

/// The engine's own limits, as `crate.h` documents them for the `virt` board. Kept together so the
/// arithmetic above and the configuration code cannot drift apart.
nonisolated enum LocalEngineLimits {
    static let minimumMemoryBytes: UInt64 = 64 << 20
    static let maximumMemoryBytes: UInt64 = (64 << 30) - 0x4000_0000
    /// `crate_config_set_memory` takes a multiple of 2 MiB.
    static let memoryAlignmentBytes: UInt64 = 2 << 20
    static let maximumCPUs = 32
    /// A CPU's slice of the executable region must be at least this large to be usable at all.
    static let minimumCPURegionBytes: UInt64 = 1 << 20
    /// A branch reaches 128 MiB, so a CPU's slice is never larger than that.
    static let maximumCPURegionBytes: UInt64 = 128 << 20
}

/// How much executable memory one CPU's slice of the translator's cache gets.
///
/// The engine divides the region it is given equally between the CPUs and caps each slice at 128 MiB
/// — the reach of a translated block's branch — so the honest settings are these two: how many CPUs,
/// and how much each one's cache may grow to. The machine is given `cpus × perCore`, which is exactly
/// what the engine can use; nothing is mapped and left unused.
nonisolated enum PerCoreRegionSize: Int, CaseIterable, Identifiable, Codable, Sendable {
    case mb32 = 32
    case mb64 = 64
    case mb96 = 96
    case mb128 = 128

    var id: Int { rawValue }

    /// The slice's size in megabytes.
    var megabytes: Int { rawValue }

    var bytes: UInt64 { UInt64(rawValue) << 20 }

    var label: String { "\(megabytes) MB" }

    static let `default` = PerCoreRegionSize.mb64

    /// The whole region for a machine of `cpus`.
    static func totalBytes(perCore: PerCoreRegionSize, cpus: Int) -> UInt64 {
        perCore.bytes * UInt64(max(1, cpus))
    }
}
