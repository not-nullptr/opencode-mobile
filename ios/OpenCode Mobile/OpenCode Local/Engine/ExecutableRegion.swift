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

    /// Whether this process may run code it writes.
    ///
    /// `nil` means the question could not be answered. There is deliberately no self-test that writes
    /// an instruction and calls it: when the process is not really JIT-enabled, iOS does not fail the
    /// call, it kills the process with `CODESIGNING / Invalid Page`, which is exactly what a launch
    /// crash loop looked like. The code-signing flag is the only safe signal.
    ///
    /// A debugger attached to this process (LiveContainer through StikDebug's `legacy.js`, or any
    /// sideload tool that attaches one) sets `CS_DEBUGGED`, and that is what makes generated pages
    /// executable. `get-task-allow` in the signature is the same permission, granted from the other
    /// direction.
    static func isJITEnabled() -> Bool? {
        var flags: UInt32 = 0
        let read = csops(getpid(), 0 /* CS_OPS_STATUS */, &flags, MemoryLayout<UInt32>.size)
        guard read == 0 else { return nil }
        let debugged: UInt32 = 0x0100_0000 // CS_DEBUGGED
        let getTaskAllow: UInt32 = 0x0000_0002 // CS_GET_TASK_ALLOW
        return flags & (debugged | getTaskAllow) != 0
    }
}

/// `csops` from libkern, which Swift does not surface: it reports this process's code-signing flags.
@_silgen_name("csops")
private func csops(_ pid: Int32, _ operations: UInt32, _ buffer: UnsafeMutableRawPointer?, _ size: Int) -> Int32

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

extension Logger {
    /// The subsystem the local machine logs under, beside the app's other loggers.
    static let local = Logger(subsystem: "dev.opencode.mobile.local", category: "machine")
}
