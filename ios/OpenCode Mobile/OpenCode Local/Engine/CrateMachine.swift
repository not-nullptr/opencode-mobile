import CrateEngine
import Foundation
import os

/// Everything the engine needs to bring one machine up, in the app's own terms.
nonisolated struct CrateMachineConfiguration: Sendable {
    /// The raw Linux `Image` the guest boots.
    var kernelPath: String
    var initrdPath: String
    var cmdline: String
    /// The distro's disk, read and written.
    var rootDiskPath: String
    /// The cloud-init seed disk, mounted read-only by the guest.
    var seedDiskPath: String
    var memoryBytes: UInt64
    var cpuCount: Int
    /// The executable memory the translator runs in; see `ExecutableRegion`.
    var executableRegionBytes: UInt64
    /// Where on the host the guest's server becomes reachable.
    var hostPort: UInt16
    /// The port the guest's server listens on.
    var guestPort: UInt16
}

/// The disk and console flags `crate.h` defines as plain `#define`s, which Swift does not import.
/// The values are the header's: `1u << 0` and so on.
nonisolated enum CrateDiskFlags {
    static let readOnly: UInt32 = 1 << 0
    /// `fsync` becomes `F_FULLFSYNC`, which survives a power loss on Apple's file systems.
    static let fullFlush: UInt32 = 1 << 1
}

nonisolated enum CrateMachineError: Error, Equatable, LocalizedError {
    case engine(status: String, message: String)
    case alreadyRunning

    var errorDescription: String? {
        switch self {
        case let .engine(status, message):
            "The machine engine failed (\(status)): \(message)"
        case .alreadyRunning:
            "A machine is already running in this process, and the engine allows one at a time."
        }
    }
}

/// One running machine: the app's whole conversation with the crate engine.
///
/// The engine owns its own threads and reports console output and state changes through C function
/// pointers, so the two callbacks here take an unmanaged pointer back to this object and hop to the
/// main actor before anything touches the app. Call this class from the main actor only; it does its
/// blocking work through the engine's own calls, which return at once.
final class CrateMachine {
    typealias MarkerHandler = @MainActor (GuestBootMarker) -> Void
    typealias LogHandler = @MainActor (String) -> Void

    /// The engine allows one machine per process, so a second attempt fails before it starts.
    private static var isLive = false

    /// `crate_machine` is an opaque C struct, so Swift sees the engine's handle, not its fields.
    private var machine: OpaquePointer?
    private var region: ExecutableRegion?
    /// Written from the engine's own threads, so it is reached under `consoleLock` rather than
    /// through the main actor.
    nonisolated(unsafe) private let decoder = GuestConsoleDecoder()
    /// Console output arrives on the guest CPU threads, which may be several at once.
    nonisolated private let consoleLock = NSLock()
    private let onMarker: MarkerHandler
    private let onLog: LogHandler
    /// Console text kept for the machine view, bounded: the kernel's boot log alone is far more
    /// than a screen holds.
    private var consoleLines: [String] = []
    private var consolePartial = Data()

    private static let maximumConsoleLines = 400

    init(onMarker: @escaping MarkerHandler, onLog: @escaping LogHandler) {
        self.onMarker = onMarker
        self.onLog = onLog
    }

    /// Describes the machine, claims its executable memory, creates it and starts it.
    func start(_ configuration: CrateMachineConfiguration) throws {
        guard !Self.isLive else { throw CrateMachineError.alreadyRunning }

        // Asked before anything is mapped or run: a process without JIT does not fail politely, it
        // is killed for executing an unsigned page.
        let jit = ExecutableRegion.state()
        guard jit.isReady else {
            LocalLog.write("start refused: \(jit)")
            throw LocalJITError.notReady(jit)
        }
        let region = try ExecutableRegion(bytes: Int(configuration.executableRegionBytes))
        self.region = region

        guard let config = crate_config_new("virt") else {
            throw CrateMachineError.engine(status: "config", message: "the virt board is unknown to this engine build")
        }
        defer { crate_config_free(config) }

        try check(crate_config_set_cpu_backend(config, CRATE_CPU_JIT), "cpu backend")
        try check(crate_config_set_cpus(config, UInt32(configuration.cpuCount)), "cpus")
        try check(crate_config_set_memory(config, configuration.memoryBytes), "memory")
        try check(crate_config_set_kernel(config, configuration.kernelPath), "kernel")
        try check(crate_config_set_initrd(config, configuration.initrdPath), "initrd")
        try check(crate_config_set_cmdline(config, configuration.cmdline), "cmdline")

        // The executable region is the app's to prepare on iOS; the engine cannot map its own.
        // Two addresses: code runs from one, the translator writes through the alias. The engine
        // was given a region that may have been shrunk to fit below the debugger's reach.
        try check(
            crate_config_set_jit_region(config, region.executable, region.writable, region.bytes),
            "executable region"
        )

        // The distro's disk first, so it is /dev/vda as the image's own command line expects, then
        // the seed cloud-init reads from.
        try check(
            crate_config_add_disk(config, configuration.rootDiskPath, CrateDiskFlags.fullFlush),
            "root disk"
        )
        try check(
            crate_config_add_disk(config, configuration.seedDiskPath, CrateDiskFlags.readOnly),
            "seed disk"
        )

        var network: UInt32 = 0
        try check(crate_config_add_network(config, &network), "network")
        try check(
            crate_config_add_port_forward(
                config, network, CRATE_TCP, "127.0.0.1",
                configuration.hostPort, configuration.guestPort
            ),
            "port forward"
        )

        try check(addConsole(to: config), "console")
        try check(addStateCallback(to: config), "state callback")

        var machine: OpaquePointer?
        try check(crate_machine_create(config, &machine), "machine")
        guard let machine else {
            throw CrateMachineError.engine(status: "machine", message: "the engine returned no machine")
        }
        self.machine = machine
        Self.isLive = true

        try check(crate_machine_start(machine), "start")
        Logger.local.info("machine started: \(configuration.cpuCount) cpus, \(configuration.memoryBytes >> 20) MiB guest RAM")
    }

    /// Stops the machine and frees it. Safe to call when nothing is running.
    func stop() {
        guard let machine else { return }
        // Kills the guest first, so freeing waits only for the engine to unwind, not for a guest
        // that is still running.
        crate_machine_kill(machine)
        crate_machine_free(machine)
        self.machine = nil
        Self.isLive = false
        region = nil
    }

    // MARK: - Configuration helpers

    private func addConsole(to config: OpaquePointer) -> crate_status {
        // The callbacks are C functions: they cannot capture, so they get this object as their
        // context and hop to the main actor before touching any app state.
        let context = Unmanaged.passUnretained(self).toOpaque()
        var callbacks = crate_console_callbacks(
            size: MemoryLayout<crate_console_callbacks>.size,
            context: context,
            output: { context, _, bytes, length in
                guard let context, length > 0, let bytes else { return }
                let console = Unmanaged<CrateMachine>.fromOpaque(context).takeUnretainedValue()
                console.received(bytes: bytes, length: length)
            },
            input_ready: nil
        )
        var index: UInt32 = 0
        return crate_config_add_console(config, CRATE_CONSOLE_SERIAL, &callbacks, &index)
    }

    private func addStateCallback(to config: OpaquePointer) -> crate_status {
        let context = Unmanaged.passUnretained(self).toOpaque()
        return crate_config_set_state_callback(config, { context, state, reason in
            guard let context else { return }
            let machine = Unmanaged<CrateMachine>.fromOpaque(context).takeUnretainedValue()
            machine.stateChanged(state: state, reason: reason)
        }, context)
    }

    // MARK: - Engine callbacks

    /// Runs on an engine thread, with bytes that are only valid for the length of the call.
    nonisolated private func received(bytes: UnsafePointer<UInt8>, length: Int) {
        let buffer = UnsafeRawBufferPointer(start: bytes, count: length)
        consoleLock.lock()
        let markers = decoder.feed(buffer)
        consoleLock.unlock()
        let text = String(decoding: buffer, as: UTF8.self)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.appendConsole(text)
                for marker in markers {
                    self.onMarker(marker)
                }
            }
        }
    }

    nonisolated private func stateChanged(state: crate_state, reason: crate_stop_reason) {
        let message: String
        switch state {
        case CRATE_STATE_RUNNING: message = "the guest is running"
        case CRATE_STATE_STOPPED:
            message = reason == CRATE_STOP_ERROR
                ? "the machine stopped on an error"
                : "the machine stopped"
        case CRATE_STATE_PAUSED: message = "the machine is paused"
        default: message = "the machine was created"
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.onLog(message)
            }
        }
    }

    // MARK: - Console text

    private func appendConsole(_ text: String) {
        consolePartial.append(contentsOf: Array(text.utf8))
        while let newline = consolePartial.firstIndex(of: 0x0A) {
            let line = String(decoding: consolePartial[consolePartial.startIndex..<newline], as: UTF8.self)
            consolePartial.removeSubrange(consolePartial.startIndex...newline)
            if !line.isEmpty { consoleLines.append(line) }
        }
        if consoleLines.count > Self.maximumConsoleLines {
            consoleLines.removeFirst(consoleLines.count - Self.maximumConsoleLines)
        }
        if consolePartial.count > GuestConsoleDecoder.maximumLineBytes {
            consolePartial.removeAll(keepingCapacity: true)
        }
        onLog(consoleLines.last ?? "")
    }

    private func check(_ status: crate_status, _ what: String) throws {
        guard status != CRATE_OK else { return }
        let message = crate_last_error().map { String(cString: $0) } ?? "no message"
        Logger.local.error("crate \(what, privacy: .public) failed: \(message, privacy: .public)")
        throw CrateMachineError.engine(status: name(of: status), message: message)
    }

    /// A name for an engine status, for the message the UI shows.
    private func name(of status: crate_status) -> String {
        if status == CRATE_ERR_INVALID_ARGUMENT { return "invalid argument" }
        if status == CRATE_ERR_UNSUPPORTED { return "unsupported" }
        if status == CRATE_ERR_NO_MEMORY { return "no memory" }
        if status == CRATE_ERR_IO { return "io" }
        if status == CRATE_ERR_JIT { return "jit" }
        if status == CRATE_ERR_GUEST { return "guest" }
        if status == CRATE_ERR_STATE { return "state" }
        if status == CRATE_ERR_TIMEOUT { return "timeout" }
        return "unknown"
    }
}
