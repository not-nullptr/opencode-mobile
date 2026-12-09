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

    /// How many CPUs the machine gets: the device's cores less one for the app, between two and
    /// four, but never fewer than the executable region needs (see `ExecutableRegionSize`).
    static func cpuCount(cores: Int, region: ExecutableRegionSize) -> Int {
        let wanted = min(4, max(2, cores - 1))
        return max(wanted, region.minimumCPUs)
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

/// How much executable memory the translator gets, the app's own executable-memory budget once the
/// JIT has been enabled for the process.
///
/// The engine splits the region between the CPUs and a CPU's slice is at most 128 MiB, so a larger
/// region needs more CPUs: choosing 1024 MB means eight of them. `minimumCPUs` says so, and the
/// machine view explains it where the choice is made.
nonisolated enum ExecutableRegionSize: Int, CaseIterable, Identifiable, Codable, Sendable {
    case mb128 = 128
    case mb256 = 256
    case mb384 = 384
    case mb512 = 512
    case mb768 = 768
    case mb1024 = 1024

    var id: Int { rawValue }

    var megabytes: Int { rawValue }

    var bytes: UInt64 { UInt64(rawValue) << 20 }

    /// The CPUs needed for every slice to stay within a branch's 128 MiB reach.
    var minimumCPUs: Int { rawValue / 128 }

    /// What a picker or a list shows.
    var label: String { "\(megabytes) MB" }

    static let `default` = ExecutableRegionSize.mb256
}
