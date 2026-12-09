import Foundation
import Observation

/// The settings of the local machine feature, in UserDefaults beside the app's others.
///
/// Two of them are the keep-alives the user asked to be able to turn off: a silent audio session
/// that keeps the process alive while the guest runs, and a Picture in Picture window that shows
/// what the agent is doing. Both are app-store-hostile, both are deliberate. The audio session
/// defaults to on, since it is what keeps a running machine alive when the app is not on screen;
/// the window defaults to off.
///
/// The values are stored, not computed, so observing a change redraws the screen that shows it and
/// the write to UserDefaults happens in the same step.
@Observable
final class LocalPreferences {
    static let shared = LocalPreferences()

    private enum Key {
        static let keepAliveWithAudio = "local_keep_alive_with_audio"
        static let showAgentInPiP = "local_show_agent_in_pip"
        static let executableRegion = "local_executable_region_mb"
        static let memoryGB = "local_memory_gb"
        static let cpuCount = "local_cpu_count"
        static let diskGB = "local_disk_gb"
        static let flavour = "local_server_flavour"
        static let autoPair = "local_auto_pair"
    }

    @ObservationIgnored private let defaults: UserDefaults

    /// Whether the app plays silence in the background so the guest keeps running when the app is
    /// not on screen.
    var keepAliveWithAudio: Bool {
        didSet { defaults.set(keepAliveWithAudio, forKey: Key.keepAliveWithAudio) }
    }

    /// Whether a Picture in Picture window follows the agent's current turn.
    var showAgentInPictureInPicture: Bool {
        didSet { defaults.set(showAgentInPictureInPicture, forKey: Key.showAgentInPiP) }
    }

    /// How much executable memory the translator gets. Applies at the next start.
    var executableRegion: ExecutableRegionSize {
        didSet { defaults.set(executableRegion.rawValue, forKey: Key.executableRegion) }
    }

    /// The memory limit a new install starts with.
    var memoryGB: Int {
        didSet { defaults.set(memoryGB, forKey: Key.memoryGB) }
    }

    var diskGB: Int {
        didSet { defaults.set(diskGB, forKey: Key.diskGB) }
    }

    /// The guest's CPU count for a new install.
    var cpuCount: Int {
        didSet { defaults.set(cpuCount, forKey: Key.cpuCount) }
    }

    /// Which opencode server a new install puts in the guest.
    var flavour: GuestServerSettings.Flavour {
        didSet { defaults.set(flavour.rawValue, forKey: Key.flavour) }
    }

    /// Whether a machine that comes up adds and selects its own Connection Profile without asking.
    var autoPair: Bool {
        didSet { defaults.set(autoPair, forKey: Key.autoPair) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [
            Key.keepAliveWithAudio: true,
            Key.showAgentInPiP: false,
            Key.executableRegion: ExecutableRegionSize.default.rawValue,
            Key.memoryGB: LocalVMOptions.defaultMemoryGB,
            Key.cpuCount: LocalVMOptions.defaultCPUCount(cores: ProcessInfo.processInfo.activeProcessorCount),
            Key.diskGB: LocalVMOptions.defaultDiskGB,
            Key.flavour: GuestServerSettings.Flavour.official.rawValue,
            Key.autoPair: true,
        ])
        keepAliveWithAudio = defaults.bool(forKey: Key.keepAliveWithAudio)
        showAgentInPictureInPicture = defaults.bool(forKey: Key.showAgentInPiP)
        executableRegion = ExecutableRegionSize(rawValue: defaults.integer(forKey: Key.executableRegion))
            ?? .default
        memoryGB = defaults.integer(forKey: Key.memoryGB)
        cpuCount = defaults.integer(forKey: Key.cpuCount)
        diskGB = defaults.integer(forKey: Key.diskGB)
        flavour = GuestServerSettings.Flavour(rawValue: defaults.string(forKey: Key.flavour) ?? "") ?? .official
        autoPair = defaults.bool(forKey: Key.autoPair)
    }
}
