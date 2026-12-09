import Darwin
import Foundation
import os

/// The executable memory the translator writes its code into and runs it from.
///
/// iOS only lets a debugger-attached process make memory executable, so the app does not enable JIT
/// itself: it is started by a JIT provider (LiveContainer through StikDebug's `legacy.js`, an
/// attached debugger, or a sideload tool that signs it with `get-task-allow`). What that gives us is
/// permission to map memory both writable and executable, and this asks for it once per machine,
/// before the engine is created: `crate.h` wants the region prepared and handed over, and it wants
/// it to stay valid for as long as the machine exists.
///
/// When the mapping is refused the process has no JIT, and the machine cannot be created at all:
/// `ExecutableRegionError.noExecutableMemory` says so and the UI explains what to do. That check is
/// also the app's JIT detection, since the only reliable test of "may this process run generated
/// code" is trying it.
final class ExecutableRegion {
    let bytes: UInt64
    /// Where generated code runs. Also where it is written when the host allows both on one mapping.
    let executable: UnsafeMutableRawPointer
    /// The alias the engine may write through. The same address as `executable` here.
    let writable: UnsafeMutableRawPointer

    private var isMapped = false

    /// Claims `bytes` of memory that can be written to and run from.
    ///
    /// The engine splits this between the CPUs, which need between 1 MiB and 128 MiB each, so the
    /// sizes offered in `ExecutableRegionSize` are the ones that leave every CPU a usable slice.
    init(bytes: UInt64) throws {
        guard bytes >= LocalEngineLimits.minimumCPURegionBytes else {
            throw ExecutableRegionError.tooSmall(bytes)
        }
        self.bytes = bytes

        // One mapping for both jobs. A JIT-enabled process allows this; a plain one is refused with
        // EPERM here rather than at the first write the engine makes.
        let flags = MAP_PRIVATE | MAP_ANONYMOUS
        guard let mapping = mmap(nil, Int(bytes), PROT_READ | PROT_WRITE | PROT_EXEC, flags, -1, 0),
              mapping != MAP_FAILED
        else {
            Logger.local.error("executable memory refused for \(bytes) bytes: errno \(errno)")
            throw ExecutableRegionError.noExecutableMemory(errno: errno)
        }

        executable = mapping
        writable = mapping
        isMapped = true
        Logger.local.info("executable region: \(bytes >> 20) MiB at \(UInt(bitPattern: mapping), privacy: .public)")
    }

    deinit {
        guard isMapped else { return }
        munmap(executable, Int(bytes))
    }

    /// Proves the region really runs: writes the arm64 for `mov w0, #42; ret`, calls it, and checks
    /// what comes back. A mapping that cannot run code fails here instead of inside the engine.
    @discardableResult
    func verifyExecution() -> Bool {
        let code: [UInt32] = [
            0x5280_0540, // mov w0, #42
            0xD65F_03C0, // ret
        ]
        let target = executable.assumingMemoryBound(to: UInt32.self)
        for (index, instruction) in code.enumerated() {
            target[index] = instruction
        }
        // The icache does not see the stores above until it is told to; without this the call runs
        // whatever was in the fresh page.
        sys_icache_invalidate(executable, code.count * MemoryLayout<UInt32>.size)
        let run = unsafeBitCast(executable, to: (@convention(c) () -> Int32).self)
        return run() == 42
    }
}

nonisolated enum ExecutableRegionError: Error, Equatable, LocalizedError {
    case tooSmall(UInt64)
    case noExecutableMemory(errno: Int32)

    var errorDescription: String? {
        switch self {
        case let .tooSmall(bytes):
            "An executable region of \(bytes) bytes is too small for a CPU."
        case let .noExecutableMemory(errno):
            errno == EPERM
                ? "This app was started without JIT, so it cannot make memory executable. Start it from LiveContainer with JIT enabled, or from a debugger."
                : "The app could not reserve its executable memory (errno \(errno))."
        }
    }
}

/// `sys_icache_invalidate` from libkern's `OSCacheControl.h`, which Swift does not import on iOS: the
/// instruction cache has to be told about code written through a data pointer before it runs.
@_silgen_name("sys_icache_invalidate")
private func sys_icache_invalidate(_ start: UnsafeMutableRawPointer?, _ length: Int)

extension Logger {
    /// The subsystem the local machine logs under, beside the app's other loggers.
    static let local = Logger(subsystem: "dev.opencode.mobile.local", category: "machine")
}
