import AVFoundation
import Foundation
import Observation
import OpenCodeKit
import os

/// The two keep-alives, and the switch that turns each of them off.
///
/// A guest only runs while this process is running, so a machine that must survive the home screen
/// needs the two things iOS does not offer an app like this: an audio session that plays silence,
/// and a Picture in Picture window. Both are turned off by default except the audio session, which
/// is what makes the machine usable at all, and both are the person's choice in Settings.
///
/// This is the one place that names the components behind them, so the machine host and the screens
/// only ever say "the machine started".
@Observable
final class LocalKeepAlive {
    static let shared = LocalKeepAlive()

    /// Set when a keep-alive could not start, so the machine screen can say why.
    private(set) var audioError: String?

    @ObservationIgnored private let audio = SilentAudioKeeper()
    @ObservationIgnored private let monitor = AgentTurnMonitor()
    @ObservationIgnored private let pip = AgentTurnPipController()
    @ObservationIgnored private var record: LocalMachineRecord?
    /// Feeds the window the monitor's newest snapshot; the monitor has no way to reach the window
    /// itself, and the two must not publish to each other.
    @ObservationIgnored private var windowTicker: Task<Void, Never>?

    /// The window's controller, for the view that keeps its layer on screen.
    var pictureInPicture: AgentTurnPipController { pip }
    /// What the window shows, for the app's own preview of it.
    var agentSnapshot: AgentTurnSnapshot? { monitor.snapshot }

    /// The machine is running: keep the process alive if the person asked for that.
    func machineDidStart(record: LocalMachineRecord) {
        self.record = record
        applyAudio(for: record)
    }

    /// The guest's server answers: start following the agent, and the window if it is wanted.
    func machineIsReady(record: LocalMachineRecord) {
        self.record = record
        applyAudio(for: record)
        applyPictureInPicture(for: record)
    }

    func machineDidStop() {
        record = nil
        stopWindowTicker()
        audio.stop()
        audioError = nil
        monitor.stop()
        pip.stop()
    }

    /// Called when a setting changes while a machine runs, so a toggle applies at once.
    func preferencesChanged() {
        guard let record else { return }
        applyAudio(for: record)
        applyPictureInPicture(for: record)
    }

    /// Hands the window the monitor's newest snapshot, which is the only link between the two.
    private func refreshWindow() {
        guard LocalPreferences.shared.showAgentInPictureInPicture else { return }
        pip.attach(monitor.snapshot)
    }

    private func startWindowTicker() {
        windowTicker?.cancel()
        refreshWindow()
        windowTicker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                self.refreshWindow()
            }
        }
    }

    private func stopWindowTicker() {
        windowTicker?.cancel()
        windowTicker = nil
    }

    private func applyAudio(for record: LocalMachineRecord) {
        if LocalPreferences.shared.keepAliveWithAudio {
            do {
                try audio.start()
                audioError = nil
            } catch {
                audioError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                Logger.local.error("silent audio could not start: \(error.localizedDescription, privacy: .public)")
            }
        } else {
            audio.stop()
            audioError = nil
        }
    }

    private func applyPictureInPicture(for record: LocalMachineRecord) {
        guard LocalPreferences.shared.showAgentInPictureInPicture else {
            stopWindowTicker()
            pip.stop()
            monitor.stop()
            return
        }
        guard let password = LocalMachineSecret.password(id: record.id),
              let connection = ServerConnection(
                  profile: ConnectionProfile(
                      baseURL: record.baseURL,
                      username: record.username,
                      password: password
                  )
              )
        else { return }
        monitor.start(connection: connection)
        pip.start()
        startWindowTicker()
    }
}
