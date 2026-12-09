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
    /// CPU counts offered. A headless guest needs few, and each one costs a slice of the region.
    static let cpuChoices = [1, 2, 3, 4, 6, 8]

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

    /// What a new machine gets: the device's cores less one for the app, between one and four.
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

/// How much executable memory the translator gets, the app's own executable-memory budget once the
/// JIT has been enabled for the process.
///
/// The region is the cache the translator writes guest code into, and the engine divides it equally
/// between the CPUs: `crate_jit`'s `MAX_REGION` caps each CPU's slice at 128 MiB, because a
/// translated block's branches only reach that far, and whatever is left over is mapped, resident
/// and unused. So the CPU count and the region size are separate choices — as they are in the crate
/// reference app — and a region larger than `cpus × 128 MiB` only costs memory.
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

    /// The CPUs a machine needs before it can use the whole region: a CPU's slice is at most
    /// `LocalEngineLimits.maximumCPURegionBytes`, and the rest of the region would go unused.
    var cpuCountToUseAll: Int { rawValue / 128 }

    /// The bytes of the region the engine will actually use with `cpus` of them.
    static func usableBytes(region: ExecutableRegionSize, cpus: Int) -> UInt64 {
        let each = min(region.bytes / UInt64(max(1, cpus)), LocalEngineLimits.maximumCPURegionBytes)
        return each * UInt64(max(1, cpus))
    }

    /// The bytes mapped, resident and never used, for the note that says so.
    static func unusedBytes(region: ExecutableRegionSize, cpus: Int) -> UInt64 {
        region.bytes - usableBytes(region: region, cpus: cpus)
    }

    /// Whether the engine can split the region at all: every CPU needs at least a megabyte.
    static func fits(region: ExecutableRegionSize, cpus: Int) -> Bool {
        region.bytes / UInt64(max(1, cpus)) >= LocalEngineLimits.minimumCPURegionBytes
    }

    /// What a picker or a list shows.
    var label: String { "\(megabytes) MB" }

    static let `default` = ExecutableRegionSize.mb256
}
