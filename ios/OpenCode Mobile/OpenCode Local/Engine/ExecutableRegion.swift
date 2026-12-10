import Foundation
import os

/// The executable memory the translator writes its code into and runs it from.
///
/// iOS only lets a debugger-attached process make memory executable, so this app never turns JIT on
/// itself: it is started by a JIT provider (LiveContainer through StikDebug, or any tool that
/// attaches a debugger), and the region is then claimed the way those providers expect — mapped
/// read-execute below the 64 GiB their scripts can address, handed to the debugger to authorize,
/// and aliased read-write for the translator. Skipping any of those steps does not fail politely:
/// iOS kills the process with `CODESIGNING / Invalid Page` the moment a page runs.
///
/// `JITRegion.c` holds the C for the parts Swift cannot express: `brk #0x69`, `vm_remap` and the
/// code-signing flags.
final class ExecutableRegion {
    /// What this process can do about JIT, read from the code-signing flags before anything is
    /// mapped. There is no safe self-test that runs an instruction before a debugger has authorized
    /// the page: when it is not allowed, the process dies rather than the call failing.
    nonisolated enum JITState: Equatable, Sendable {
        /// A debugger is attached and can authorize pages.
        case ready
        /// The build may be debugged (`get-task-allow`) but nothing is attached.
        case noDebugger
        /// This build can never be debugged, so JIT is impossible: a signed distribution.
        case notEligible
        /// iOS 26 and later need the debugger still attached at claim time, and it is gone.
        case debuggerLeft
        /// The flags could not be read at all.
        case unknown

        var isReady: Bool { self == .ready }

        /// A sentence for the screen.
        var explanation: String {
            switch self {
            case .ready:
                "JIT is enabled for this process."
            case .noDebugger:
                "No debugger is attached, so the guest's code could not run. Start the app from "
                    + "LiveContainer with JIT enabled."
            case .notEligible:
                "This build cannot be debugged, so it can never run generated code. It needs to be "
                    + "signed with a development profile (or by LiveContainer)."
            case .debuggerLeft:
                "The debugger that was enabling JIT has detatched. Start the app again from "
                    + "LiveContainer with JIT enabled."
            case .unknown:
                "Whether this process may run generated code could not be read."
            }
        }
    }

    /// The size the engine was given, which is the size actually mapped: a request that did not fit
    /// below the debugger's reach is shrunk rather than refused.
    private(set) var bytes: Int
    /// Where generated code runs.
    private(set) var executable: UnsafeMutableRawPointer
    /// The same pages, writable, where the translator writes.
    private(set) var writable: UnsafeMutableRawPointer

    private var region: local_region
    private var isMapped = true

    /// Claims a region of `bytes`, asking the debugger to authorize it when one is ready.
    init(bytes requested: Int) throws {
        var mapped = local_region()
        let minimum = Int(LocalEngineLimits.maximumCPURegionBytes)
        switch local_region_map(requested, minimum, &mapped) {
        case LOCAL_REGION_OK:
            break
        case LOCAL_REGION_TOO_SMALL:
            throw ExecutableRegionError.tooSmall(UInt64(requested))
        default:
            throw ExecutableRegionError.noRoom(requested)
        }

        let state = Self.state()
        let finished = local_region_finish(&mapped, state.isReady)
        switch finished {
        case LOCAL_REGION_OK:
            break
        case LOCAL_REGION_REFUSED:
            throw ExecutableRegionError.notAuthorized
        case LOCAL_REGION_REMAP_FAILED:
            throw ExecutableRegionError.couldNotAlias
        default:
            throw ExecutableRegionError.couldNotProtect(errno: errno)
        }

        region = mapped
        bytes = Int(mapped.size)
        executable = UnsafeMutableRawPointer(mapped.executable)
        writable = UnsafeMutableRawPointer(mapped.writable)

        // Only after the debugger authorized the pages: running code from them is what kills a
        // process that could not be authorized, so this is never a first test.
        if state.isReady {
            guard local_region_test(&region) else {
                local_region_free(&region)
                isMapped = false
                throw ExecutableRegionError.doesNotRun
            }
            // An instruction ran from the region. The flags predicted this; the instruction proves
            // it, and from here on they are only needed to authorize another region.
            Self.didRunCode = true
        }
        LocalLog.write("executable region: \(bytes >> 20) MB at \(UInt(bitPattern: executable)), "
            + "writable at \(UInt(bitPattern: writable))")
    }

    deinit {
        guard isMapped else { return }
        local_region_free(&region)
    }

    /// Set when a region claimed in this process ran an instruction, so the process has JIT whatever
    /// the flags say next. Written once per claim, read by the screens; a new claim still asks the
    /// flags, because a region can only be authorized while a debugger is attached.
    nonisolated(unsafe) private(set) static var didRunCode = false

    /// What this process can do, from the code-signing flags and whether a debugger is tracing it.
    nonisolated static func state() -> JITState {
        var flags: UInt32 = 0
        guard local_jit_cs_flags(&flags) else { return .unknown }
        let debugged = flags & csDebugged != 0
        let eligible = flags & csGetTaskAllow != 0
        let traced = local_jit_traced()
        LocalLog.write("jit: flags=\(String(flags, radix: 16)) debugged=\(debugged) "
            + "eligible=\(eligible) traced=\(traced)")

        guard debugged else { return eligible ? .noDebugger : .notEligible }
        if #available(iOS 26, *) {
            // From iOS 26 the pages are authorized by the debugger while it is attached, so a
            // debugger that has gone leaves the region unusable even though the flag is set.
            return traced ? .ready : .debuggerLeft
        }
        return .ready
    }

    /// `CS_DEBUGGED`: set when this process was launched under a debugger.
    nonisolated private static let csDebugged: UInt32 = 0x1000_0000
    /// `CS_GET_TASK_ALLOW`: the build may be attached to at all.
    nonisolated private static let csGetTaskAllow: UInt32 = 0x0000_0004
}

/// The process cannot run generated code at all, so there is nothing to try: the state says why.
nonisolated enum LocalJITError: Error, Equatable, LocalizedError {
    case notReady(ExecutableRegion.JITState)

    var errorDescription: String? {
        switch self {
        case let .notReady(state): state.explanation
        }
    }
}

nonisolated enum ExecutableRegionError: Error, Equatable, LocalizedError {
    case tooSmall(UInt64)
    case noRoom(Int)
    case notAuthorized
    case couldNotAlias
    case couldNotProtect(errno: Int32)
    case doesNotRun

    var errorDescription: String? {
        switch self {
        case let .tooSmall(bytes):
            "An executable region of \(bytes) bytes is too small to be useful."
        case let .noRoom(bytes):
            "There was no room for \(bytes >> 20) MB of executable memory below the 64 GB a "
                + "debugger can authorize. Close other apps and try again."
        case .notAuthorized:
            "The debugger would not authorize the executable memory. Enable JIT for this app in "
                + "LiveContainer, then start it again."
        case .couldNotAlias:
            "The executable memory could not be aliased for writing."
        case let .couldNotProtect(code):
            "The executable memory could not be made writable (errno \(code))."
        case .doesNotRun:
            "The authorized memory did not run a test instruction, so the translator cannot use it."
        }
    }
}
