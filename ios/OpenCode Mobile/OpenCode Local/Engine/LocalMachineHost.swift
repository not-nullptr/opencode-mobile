import Foundation
import Observation
import OpenCodeKit
import os

/// How much memory this app may still ask the system for.
///
/// The guest's RAM lives inside the app's own process, so the device's jetsam limit is the real
/// ceiling: asking for more than this ends with the app killed rather than the guest short of
/// memory. `os_proc_available_memory` is the system's own answer.
nonisolated enum LocalDeviceMemory {
    static var availableBytes: UInt64 {
        UInt64(max(0, os_proc_available_memory()))
    }

    /// The guest's RAM for a memory limit the person picked.
    static func guestBytes(forGB gb: Int) -> UInt64 {
        LocalVMOptions.memoryBytes(forGB: gb, available: availableBytes)
    }
}

/// Runs the one local machine: installs it, starts it, keeps it alive, and hands the app its
/// connection details once the server answers.
///
/// The engine allows one machine per process, so this is a singleton and the screen is a window
/// onto it. Everything here is main-actor state; the engine's own threads report back through
/// `CrateMachine`.
@Observable
final class LocalMachineHost {
    nonisolated enum State: Equatable, Sendable {
        case stopped
        case booting
        /// The guest's server answered on the forwarded port, so a client can use it.
        case running
        case failed(String)

        var isRunning: Bool { self == .running }
    }

    static let shared = LocalMachineHost()

    /// The machine that is up, or the one that was last asked to start.
    private(set) var runningMachineID: String?
    private(set) var state: State = .stopped
    /// The last lines the guest wrote to its serial console, newest last, for the machine screen.
    private(set) var consoleLines: [String] = []
    /// The first-boot script's steps, as the guest reported them, plus the app's own "waiting for
    /// the server" row.
    private(set) var bootSteps: [String] = []
    /// How many steps the *guest* printed. The app adds rows of its own, so counting the list cannot
    /// answer "did the install script ever speak?".
    private(set) var guestStepCount = 0
    /// When the guest last wrote to its console. A long, quiet install is normal; a console that
    /// says nothing at all for half an hour is not.
    private(set) var lastConsoleAt: Date?
    /// When the guest's boot work finished without the install script having said anything.
    ///
    /// cloud-init runs `runcmd` once per instance, so a machine whose script already ran boots to a
    /// login prompt and installs nothing else, for ever. Waiting an hour for that is not patience.
    private(set) var bootEndedWithoutStepsAt: Date?
    /// The instance id of the seed last rewritten here, for the screen to show.
    private(set) var lastSeedInstanceID: String?
    /// Set while a machine is being started, so the screen can disable its controls.
    private(set) var isBusy = false
    /// The protocol the server inside the guest answered with, once it did.
    private(set) var detectedProtocol: ServerProtocol?
    /// The installed machines, mirrored out of `LocalMachineStore`.
    ///
    /// The store is not observable on its own, and it is the screen's data: keeping a copy here means
    /// an install, a delete or a changed memory limit redraws the screen that made it.
    private(set) var machines: [LocalMachineRecord] = []

    @ObservationIgnored private var machine: CrateMachine?
    @ObservationIgnored private var probeTask: Task<Void, Never>?
    /// One automatic start per launch: the screen's `.task` can run again, and a second attempt after
    /// a refusal would only defeat the refusal.
    @ObservationIgnored private let store = LocalMachineStore.shared
    @ObservationIgnored private let preferences = LocalPreferences.shared

    /// Set while a machine is starting and cleared once it has stayed up for a moment: a launch that
    /// finds it still set knows the last start ended in a crash, which is what a process without JIT
    /// does when it runs guest code.
    private static let startInFlightKey = "local_machine_starting"
    /// How long a machine has to stay up before its start counts as one that did not crash.
    private static let startSettledSeconds = 5

    private static let maximumConsoleLines = 400
    /// How long to keep looking for the server on the forwarded port, at 4 s intervals: an hour.
    ///
    /// A first boot installs Node and opencode on emulated cores, which takes minutes, not the ten
    /// that the original ceiling allowed — that ended in a "never answered" failure while the guest
    /// was still working, which is a dead end the person cannot get out of.
    private static let probeAttempts = 900

    /// How long after the guest's boot work is over to wait for the install to say something before
    /// concluding that it will never run.
    private static let installNeverStartedSeconds: TimeInterval = 60

    /// How long a guest may go without printing anything before it is treated as stuck. Installing
    /// keeps saying where it is, so silence this long is not a slow install.
    private static let silentGuestSeconds: TimeInterval = 600

    private init() {
        machines = store.records
    }

    // MARK: - Machines

    func machine(id: String) -> LocalMachineRecord? { store.record(id: id) }

    /// Copies the store's records into the observed state after every change to them.
    private func refreshMachines() {
        machines = store.records
    }

    /// The machine a person most likely wants: the one that is running, else the newest install.
    ///
    /// Read out of the observed `machines`, not the store: the store is invisible to SwiftUI, so the
    /// screen would keep showing the install form after an install finished.
    var currentMachine: LocalMachineRecord? {
        runningMachineID.flatMap { id in machines.first { $0.id == id } } ?? machines.first
    }

    /// What this process can do about JIT, as it was when the flags were last read.
    ///
    /// Stored, not computed from a syscall: SwiftUI evaluates `jitAvailable` several times per
    /// redraw, and reading the code-signing flags there made the strip flip to "no JIT" whenever the
    /// answer wobbled mid-frame. `refreshJIT()` is the only thing that reads them.
    private(set) var jitState: ExecutableRegion.JITState = .unknown

    /// Set once guest code has run in this process.
    ///
    /// The flags predict whether code may run; a machine that started is proof that it did. After
    /// that, a later reading — a debugger that detached after doing its work, a `sysctl` that came
    /// back empty — must not turn the screen back into a warning about a process that is running.
    private(set) var jitVerified = false

    /// Whether this process may run generated code, or `nil` when that cannot be told. The machine
    /// screen warns on `false` before a start that would kill the app. Cheap: no syscall.
    var jitAvailable: Bool? {
        if jitVerified { return true }
        return jitState == .unknown ? nil : jitState.isReady
    }

    /// Reads the code-signing flags and the debugger's presence, at the moments that can change
    /// them: launch, before a start, and when the app comes back to the foreground.
    /// Says so when the last start ended the app, which is what a start without JIT does.
    ///
    /// Nothing is started here: a machine runs because its Start button was tapped. The note exists
    /// so the previous crash is not a mystery, and it is cleared as soon as it is read.
    func reportLastStartIfItCrashed() {
        guard UserDefaults.standard.bool(forKey: Self.startInFlightKey) else { return }
        UserDefaults.standard.set(false, forKey: Self.startInFlightKey)
        LocalLog.write("the previous start ended the process")
        state = .failed(
            "The last start ended the app. The guest's code only runs in a process with JIT: open "
                + "this app from LiveContainer with JIT enabled, then tap Start."
        )
    }

    func refreshJIT() {
        if !jitVerified, ExecutableRegion.didRunCode {
            // A region claimed in this process already ran an instruction.
            jitVerified = true
        }
        // Always re-read: a new claim needs the debugger that is attached now, not the one that was
        // attached when this process last ran guest code. The reading is cheap; calling it from a
        // view body was not, which is why this is the only caller.
        let state = ExecutableRegion.state()
        guard state != jitState else { return }
        let previous = jitState
        jitState = state
        LocalLog.write("jit availability: \(previous) -> \(state)")
    }

    /// Installs a distro and keeps the record it produces.
    @discardableResult
    func install(_ plan: LocalInstallPlan, with installer: DistroInstaller) async throws -> LocalMachineRecord {
        let record = try await installer.install(plan)
        store.upsert(record)
        refreshMachines()
        return record
    }

    /// Starts a machine and watches its forwarded port for the server.
    func start(machineID: String) {
        guard !isBusy, machine == nil else { return }
        guard let record = store.record(id: machineID) else {
            state = .failed("That machine is not installed any more.")
            return
        }
        let files = LocalMachineFiles(id: record.id)
        guard files.exists else {
            state = .failed("The machine's disk is missing, so it cannot be started.")
            return
        }

        // The seed is rebuilt on every start, so the password, the flavour and the editor's config
        // are the ones this boot gets rather than the ones the install had.
        do {
            try writeSeed(for: record)
        } catch {
            state = .failed(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            )
            return
        }

        // The port is the machine's for good, because a Connection Profile is paired against the
        // address it makes. If something else on the device holds it the forward would be skipped
        // and the server silently unreachable, so this says so instead of moving it.
        guard LocalPortAllocator.isFree(port: record.hostPort) else {
            state = .failed(
                "Port \(record.hostPort) is already in use on this device, so its server could not be "
                    + "reached there. Free the port, or change it in Settings, then start again."
            )
            return
        }

        LocalLog.write("starting \(record.id): \(record.memoryGB) GB guest RAM, "
            + "\(record.cpus) cpus × \(record.perCoreRegion.label) region, "
            + "host port \(record.hostPort)")
        isBusy = true
        state = .booting
        runningMachineID = record.id
        // Written before the engine touches guest code: if the process has no JIT, iOS kills it here
        // rather than returning an error, and the next launch reports it instead of repeating it.
        UserDefaults.standard.set(true, forKey: Self.startInFlightKey)
        consoleLines = []
        bootSteps = []
        guestStepCount = 0
        lastConsoleAt = nil
        bootEndedWithoutStepsAt = nil
        detectedProtocol = nil

        let configuration = CrateMachineConfiguration(
            kernelPath: files.kernel.path,
            initrdPath: files.initrd.path,
            cmdline: record.cmdline,
            rootDiskPath: files.rootDisk.path,
            seedDiskPath: files.seedDisk.path,
            memoryBytes: LocalDeviceMemory.guestBytes(forGB: record.memoryGB),
            cpuCount: record.cpus,
            executableRegionBytes: record.regionBytes,
            hostPort: UInt16(record.hostPort),
            guestPort: UInt16(record.guestPort)
        )

        let machine = CrateMachine(
            onMarker: { [weak self] marker in self?.handle(marker: marker) },
            onLog: { [weak self] line in self?.appendConsole(line) }
        )
        self.machine = machine
        do {
            try machine.start(configuration)
            // The guest is executing, so this process really can run generated code.
            jitVerified = true
            var started = record
            started.lastBootedAt = Date()
            store.upsert(started)
            refreshMachines()
            LocalKeepAlive.shared.machineDidStart(record: started)
            watchForServer(started)
            settleStart()
            LocalLog.write("machine running call returned; waiting for the guest's console")
        } catch {
            LocalLog.write("start failed: \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            machine.stop()
            self.machine = nil
            runningMachineID = nil
            isBusy = false
            state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Clears the in-flight marker once the machine has stayed up for a few seconds, so only a start
    /// that really did end the process leaves it behind.
    private func settleStart() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.startSettledSeconds))
            guard let self, self.machine != nil else { return }
            UserDefaults.standard.set(false, forKey: Self.startInFlightKey)
        }
    }

    /// Stops the machine and everything that was keeping it alive.
    func stop() {
        probeTask?.cancel()
        probeTask = nil
        LocalKeepAlive.shared.machineDidStop()
        machine?.stop()
        machine = nil
        runningMachineID = nil
        isBusy = false
        detectedProtocol = nil
        state = .stopped
    }

    /// Rewrites a machine's seed with a new instance id, so the guest runs its first-boot script
    /// again on the next start — no reinstall, no disk lost.
    ///
    /// cloud-init's `runcmd` is per instance: a first boot whose server install failed would never
    /// be retried, and the machine would sit there for ever. A new instance id is cloud-init's own
    /// way of being told this is a new instance, and the kernel, the disk and the server password
    /// are untouched by it.
    func reprovision(machineID: String) throws {
        guard let record = store.record(id: machineID) else { throw LocalRepairError.notInstalled }
        guard !isBusy, machine == nil else { throw LocalRepairError.running }
        let instanceID = try writeSeed(for: record)
        state = .stopped
        lastSeedInstanceID = instanceID
    }

    /// Builds the machine's seed from its record, its password and the app's copy of the config, and
    /// returns the instance id it was given. Written on every start, so the config the editor holds is
    /// the one the guest boots with.
    @discardableResult
    private func writeSeed(for record: LocalMachineRecord) throws -> String {
        guard let password = LocalMachineSecret.password(id: record.id) else {
            throw LocalRepairError.noPassword
        }
        let settings = GuestServerSettings(
            flavour: record.flavour,
            port: record.guestPort,
            password: password,
            username: record.username,
            configFile: appConfigText(for: record.id)
        )
        let instanceID = "\(record.id)-\(UUID().uuidString)"
        let metaData = GuestProvisioning.metaData(
            instanceID: instanceID,
            hostname: DistroImage.hostname(for: record.imageID)
        )
        let seed = try CloudInitSeed.image(
            userData: GuestProvisioning.userData(settings: settings),
            metaData: metaData
        )
        let destination = LocalMachineFiles(id: record.id).seedDisk
        try seed.write(to: destination, options: .atomic)
        // Read it back: a seed that was not written is indistinguishable from a boot that ignores
        // it, and the two need different answers.
        let written = try Data(contentsOf: destination)
        guard written.count == seed.count, written.range(of: Data(instanceID.utf8)) != nil else {
            throw LocalRepairError.seedNotWritten
        }
        LocalLog.write(
            "wrote the seed for \(record.id): \(written.count) bytes, instance \(instanceID)"
        )
        return instanceID
    }

    /// Changes the port a stopped machine is reached on. The address a client was paired with moves
    /// with it, so the pairing card shows the new one.
    func setHostPort(_ port: Int, machineID: String) throws {
        guard let record = store.record(id: machineID) else { throw LocalRepairError.notInstalled }
        guard !isBusy, machine == nil else { throw LocalPortError.running }
        guard LocalPortAllocator.isValid(port: port) else { throw LocalPortError.outOfRange }
        guard !store.records.contains(where: { $0.id != machineID && $0.hostPort == port }) else {
            throw LocalPortError.takenByAnotherMachine
        }
        var updated = record
        updated.hostPort = port
        store.upsert(updated)
        refreshMachines()
    }

    // MARK: - The config editor's file

    /// What the editor shows: what the guest reported it has, because that is the file a person
    /// means to edit, and the app's own copy only when the guest has not said yet.
    func configText(for machineID: String) -> String? {
        let files = LocalMachineFiles(id: machineID)
        for url in [files.guestConfigFile, files.configFile] {
            if let data = try? Data(contentsOf: url) {
                return String(decoding: data, as: UTF8.self)
            }
        }
        return nil
    }

    /// The document the seed carries: the app's copy alone, so the guest's echo of an older file
    /// cannot overwrite what was just saved.
    private func appConfigText(for machineID: String) -> String? {
        guard let data = try? Data(contentsOf: LocalMachineFiles(id: machineID).configFile) else {
            return nil
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Keeps what the guest said it has, for the editor to open on.
    private func storeGuestConfig(_ text: String, machineID: String) {
        let url = LocalMachineFiles(id: machineID).guestConfigFile
        do {
            try Data(text.utf8).write(to: url, options: .atomic)
        } catch {
            LocalLog.write("could not keep the guest's config: \(error.localizedDescription)")
        }
    }

    /// Where the guest file lives, for the editor's subtitle.
    func configPath(for record: LocalMachineRecord) -> String {
        GuestProvisioning.configPath(account: GuestProvisioning.accountName)
    }

    /// Stores the document and, when the machine is stopped, rewrites its seed so the next start
    /// boots with it. An empty document removes the app's copy, so the image's own config is used.
    func saveConfig(_ text: String, machineID: String) throws {
        guard let record = store.record(id: machineID) else { throw LocalRepairError.notInstalled }
        let files = LocalMachineFiles(id: record.id)
        if text.isEmpty {
            try? FileManager.default.removeItem(at: files.configFile)
            try? FileManager.default.removeItem(at: files.guestConfigFile)
        } else {
            try Data(text.utf8).write(to: files.configFile, options: .atomic)
            storeGuestConfig(text, machineID: record.id)
        }
        guard !isBusy, machine == nil else { return }
        try writeSeed(for: record)
        lastSeedInstanceID = nil
    }


    /// Deletes a machine's files, its record and its secret.
    func remove(machineID: String) {
        if runningMachineID == machineID { stop() }
        do {
            try store.remove(id: machineID)
            refreshMachines()
        } catch {
            state = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }

    /// Writes the machine's memory limit; the guest learns it at the next start.
    func setMemoryGB(_ gigabytes: Int, for machineID: String) {
        guard var record = store.record(id: machineID) else { return }
        record.memoryGB = gigabytes
        store.upsert(record)
        refreshMachines()
    }

    /// Writes the guest's CPU count; it applies at the next start. Clamped to what this device and
    /// the engine allow, so a record can never ask for a machine that cannot start.
    func setCPUCount(_ cpus: Int, for machineID: String) {
        guard var record = store.record(id: machineID) else { return }
        let range = LocalVMOptions.cpuRange()
        record.cpuCount = min(max(cpus, range.lowerBound), range.upperBound)
        store.upsert(record)
        refreshMachines()
    }

    /// Writes each CPU's slice of the executable region; the machine applies it at the next start.
    func setPerCoreRegion(_ region: PerCoreRegionSize, for machineID: String) {
        guard var record = store.record(id: machineID) else { return }
        record.perCoreRegionMB = region.rawValue
        store.upsert(record)
        refreshMachines()
    }

    // MARK: - Connection details

    /// The address a client app connects to: the machine's own forwarded loopback port.
    func baseURL(for record: LocalMachineRecord) -> String { record.baseURL }

    /// The server's password, for the pairing card and for a QR.
    func password(for record: LocalMachineRecord) -> String? {
        LocalMachineSecret.password(id: record.id)
    }

    /// The QR payload the opencode mobile app's scanner reads: its own pairing format, so scanning
    /// the code in this app fills in the address and the password without typing either.
    func pairingPayload(for record: LocalMachineRecord) -> String? {
        guard let password = password(for: record),
              let data = try? JSONSerialization.data(withJSONObject: [
                  "urls": [record.baseURL],
                  "username": record.username,
                  "password": password,
              ])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Console and markers

    private func appendConsole(_ line: String) {
        guard !line.isEmpty else { return }
        if consoleLines.last != line {
            consoleLines.append(line)
            lastConsoleAt = Date()
        }
        if consoleLines.count > Self.maximumConsoleLines {
            consoleLines.removeFirst(consoleLines.count - Self.maximumConsoleLines)
        }
    }

    private func handle(marker: GuestBootMarker) {
        switch marker {
        case .booted:
            appendConsole("The guest's kernel is up.")
        case let .step(name):
            guestStepCount += 1
            // Heartbeats repeat a step's name with its elapsed time, so the list keeps the newest
            // wording instead of growing a row every twenty seconds.
            if bootSteps.last?.hasPrefix(Self.heartbeatPrefix(of: name)) == true,
               bootSteps.last?.contains("still running") == true {
                bootSteps[bootSteps.count - 1] = name
            } else {
                bootSteps.append(name)
            }
        case let .serverReady(flavour, port):
            bootSteps.append("\(flavour) server listening on guest port \(port)")
        case .loginPrompt, .bootFinished:
            if bootEndedWithoutStepsAt == nil, guestStepCount == 0 {
                bootEndedWithoutStepsAt = Date()
            }
        case let .config(text):
            if let machineID = runningMachineID {
                storeGuestConfig(text, machineID: machineID)
            }
        case let .failed(reason):
            // The guest worked and said why. Leave the engine running and Start does nothing, so the
            // machine is stopped here and the reason kept for the screen.
            stop()
            state = .failed(reason)
        }
    }

    /// The part of a heartbeat line before its elapsed time, which is what repeats.
    private static func heartbeatPrefix(of step: String) -> String {
        guard let range = step.range(of: " is still running (") else { return step }
        return String(step[..<range.lowerBound])
    }

    // MARK: - Looking for the server

    /// Polls the forwarded port rather than trusting a marker: the port answers as soon as the
    /// server is listening, and that is the fact the app cares about, whatever the guest printed.
    private func watchForServer(_ record: LocalMachineRecord) {
        probeTask?.cancel()
        probeTask = Task { [weak self] in
            for _ in 0..<Self.probeAttempts {
                if Task.isCancelled { return }
                try? await Task.sleep(for: .seconds(4))
                guard let self, self.runningMachineID == record.id else { return }
                if let detected = await self.probe(record) {
                    self.detectedProtocol = detected
                    self.state = .running
                    self.isBusy = false
                    LocalKeepAlive.shared.machineIsReady(record: record)
                    return
                }
                // The guest is installing, not stuck: say what is being waited for, and give up
                // only when the guest itself has stopped talking.
                if self.bootSteps.last?.hasPrefix("waiting for the server") != true {
                    self.bootSteps.append("waiting for the server on port \(record.hostPort)")
                }
                if let ended = self.bootEndedWithoutStepsAt,
                   self.guestStepCount == 0,
                   Date().timeIntervalSince(ended) > Self.installNeverStartedSeconds {
                    LocalLog.write("the guest's boot ended with no install steps; giving up")
                    self.stop()
                    self.state = .failed(
                        "The guest booted to a login prompt and never ran its install script: "
                            + "cloud-init runs that once per instance, and this machine's has "
                            + "already run. Retry the server install to give it another first boot, "
                            + "or install a fresh machine."
                    )
                    return
                }
                if let last = self.lastConsoleAt,
                   Date().timeIntervalSince(last) > Self.silentGuestSeconds {
                    self.stop()
                    self.state = .failed(
                        "The guest has printed nothing for \(Int(Self.silentGuestSeconds / 60)) "
                            + "minutes and its server has not answered on port \(record.hostPort). "
                            + "The console below says where it stopped. Retry the server install to "
                            + "run the guest's first-boot script again."
                    )
                    return
                }
            }
            guard let self, self.runningMachineID == record.id else { return }
            self.stop()
            self.state = .failed(
                "The guest booted but its server did not answer on port \(record.hostPort) within "
                    + "an hour. The console below says how far it got."
            )
        }
    }

    /// Asks the server whether it is there, through the kit's own detection so the app also learns
    /// which protocol it speaks.
    private func probe(_ record: LocalMachineRecord) async -> ServerProtocol? {
        guard let password = LocalMachineSecret.password(id: record.id),
              let connection = ServerConnection(
                  profile: ConnectionProfile(
                      baseURL: record.baseURL,
                      username: record.username,
                      password: password
                  )
              )
        else { return nil }
        return try? await ConnectionProbeService().probe(connection: connection)
    }
}

/// Why a port cannot be given to a machine: each one is something the editor can say.
nonisolated enum LocalPortError: Error, Equatable, LocalizedError {
    case outOfRange
    case running
    case takenByAnotherMachine

    var errorDescription: String? {
        switch self {
        case .outOfRange:
            "Use a port between 1024 and 65535: the system keeps the ones below that for itself."
        case .running:
            "Stop the machine first: its address changes while it runs."
        case .takenByAnotherMachine:
            "Another machine in this app already uses that port."
        }
    }
}

/// Why a machine's seed could not be rewritten: each one is something the screen can say.
nonisolated enum LocalRepairError: Error, Equatable, LocalizedError {
    case notInstalled
    case running
    case noPassword
    case seedNotWritten

    var errorDescription: String? {
        switch self {
        case .notInstalled:
            "That machine is not installed any more."
        case .running:
            "Stop the machine first: its seed is read while it boots."
        case .noPassword:
            "The machine's server password is missing from the keychain, so a new seed would have "
                + "nothing to give it."
        case .seedNotWritten:
            "The seed was written but does not read back as the one just built, so the guest would "
                + "boot the old one."
        }
    }
}
