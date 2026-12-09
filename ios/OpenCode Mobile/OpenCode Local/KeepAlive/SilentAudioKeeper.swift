import AVFAudio
import Foundation
import Observation
import os

/// Keeps this app running in the background by playing a loop of silence.
///
/// The local machine is a process outside the app (see `CrateMachine`), and the
/// agent's turn has to keep arriving while the person is in another app, which is
/// what the Picture in Picture window shows. iOS suspends an app that backgrounds
/// itself unless it holds a grant that keeps it runnable; the grant this app takes
/// is the audio background mode, held by an active `.playback` session that mixes
/// with whatever else is playing and a silent buffer queued again and again.
///
/// **This is deliberately app-store-hostile.** The audio background mode exists
/// for audio the person is listening to, not for keeping a Linux machine and a
/// server connection alive, and a reviewer who finds this keeps the app off the
/// store. It is for the experimental app, built by the person running it, only.
/// It must stay off unless that person turned it on: `start()` belongs to that
/// switch, never to app launch.
@Observable
final class SilentAudioKeeper {
    /// Whether the silent loop is playing now.
    private(set) var isRunning = false
    /// The last failure, in the system's words, or nil while the loop is healthy.
    private(set) var lastError: String?

    /// A loop of silence leaves nothing to read in the app's own log, so its
    /// transitions go to the system log under the local machine's subsystem.
    nonisolated private static let log = Logger(subsystem: "dev.opencode.mobile.local", category: "keepalive.audio")

    private static let sampleRate = 44_100.0
    private static let channelCount: AVAudioChannelCount = 2
    /// Two seconds of stereo silence: long enough that one late timer tick cannot
    /// leave the player with nothing queued, short enough to be cheap to rewrite.
    private static let bufferSeconds = 2
    private static let framesPerBuffer = AVAudioFrameCount(sampleRate) * AVAudioFrameCount(bufferSeconds)
    /// Buffers kept queued ahead of the player: two give the timer four seconds of
    /// runway, so a coalesced or delayed background tick cannot leave it empty.
    private static let queuedBuffers = 2
    /// How often the queue is topped up and the graph checked.
    private static let tickInterval: TimeInterval = 1

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var buffer: AVAudioPCMBuffer?
    private var ticker: Timer?
    private var observers: [NSObjectProtocol] = []
    /// Whether this keeper activated the shared session and so owes it back. A
    /// failed start can leave it active with no loop, which `stop()` must still undo.
    private var sessionIsActive = false
    /// Shared with the scheduling completion handler, which runs on an audio thread.
    private let queue = SilenceQueue()

    /// Why silence could not be played. These are diagnostics the person can report,
    /// not app copy: the wording the app shows around them lives in its UI.
    nonisolated enum Failure: Error, LocalizedError {
        case buffer
        case engine(Error)

        var errorDescription: String? {
            switch self {
            case .buffer:
                "No stereo format at 44.1 kHz to play silence in."
            case let .engine(error):
                "The audio engine did not start: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Starting and stopping

    /// Starts the loop, activating the audio session first.
    ///
    /// Throws when the session or the engine refuses, and keeps the same failure in
    /// `lastError`: activation failures are reported, never swallowed, because a
    /// loop that is not running is the one thing this type exists to prevent.
    func start() throws {
        guard !isRunning else { return }
        lastError = nil
        do {
            try activateSession()
            try makeEngine()
        } catch {
            lastError = error.localizedDescription
            tearDownEngine()
            releaseSession()
            Self.log.error("silent loop did not start: \(error.localizedDescription, privacy: .public)")
            throw error
        }
        observeSession()
        startTicker()
        isRunning = true
        Self.log.info("silent loop started")
    }

    /// Stops the loop and gives the audio session back, so whatever the person was
    /// listening to becomes un-mixed again.
    func stop() {
        stopTicker()
        removeObservers()
        tearDownEngine()
        releaseSession()
        guard isRunning else { return }
        isRunning = false
        Self.log.info("silent loop stopped")
    }

    // MARK: - The audio graph

    /// Takes the audio background grant: `.playback` with `.mixWithOthers` and
    /// deliberately without `.duckOthers`, in the default mode. A loop of silence
    /// must never turn down what the person is listening to.
    private func activateSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
        sessionIsActive = true
    }

    /// Gives the session back, if this keeper took it.
    private func releaseSession() {
        guard sessionIsActive else { return }
        sessionIsActive = false
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            // Something else holds the session now; there is nothing left to undo.
            Self.log.notice("audio session not given back: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Builds the engine, fills one buffer with silence and starts it playing.
    private func makeEngine() throws {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: Self.channelCount),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: Self.framesPerBuffer)
        else { throw Failure.buffer }
        buffer.frameLength = buffer.frameCapacity
        writeSilence(into: buffer, format: format)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
        } catch {
            throw Failure.engine(error)
        }
        self.engine = engine
        self.player = player
        self.buffer = buffer
        fillQueue()
    }

    /// Writes the buffer's frames as zeroes. The allocation is already zeroed, but
    /// writing them says what the buffer is for and keeps it true if the allocation
    /// ever stops being zeroed.
    private func writeSilence(into buffer: AVAudioPCMBuffer, format: AVAudioFormat) {
        guard let channels = buffer.floatChannelData else { return }
        for channel in 0 ..< Int(format.channelCount) {
            channels[channel].update(repeating: 0, count: Int(buffer.frameCapacity))
        }
    }

    /// Tops the player up to its runway of silent buffers. Each completion handler runs
    /// on an audio thread, so the count is behind a lock.
    private func fillQueue() {
        guard let player, let buffer else { return }
        while queue.claim(upTo: Self.queuedBuffers) {
            player.scheduleBuffer(buffer, completionHandler: { [queue] in queue.release() })
        }
        if !player.isPlaying {
            player.play()
        }
    }

    private func tearDownEngine() {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        buffer = nil
        queue.reset()
    }

    // MARK: - Staying up

    /// One tick a second: restart the graph if the system took it away, and queue the
    /// next buffer of silence. This tick is also what keeps the process's timers and
    /// run loop alive while it is backgrounded.
    private func tick() {
        guard isRunning else { return }
        guard engine?.isRunning == true else {
            restart(reason: "engine stopped")
            return
        }
        if player?.isPlaying != true {
            player?.play()
        }
        fillQueue()
    }

    /// Rebuilds the whole graph. An interruption, a media-services reset and a route
    /// the engine cannot follow all leave audio objects unusable in different ways,
    /// and rebuilding costs two buffers of silence.
    private func restart(reason: String) {
        guard isRunning else { return }
        Self.log.notice("silent loop restarting: \(reason, privacy: .public)")
        tearDownEngine()
        do {
            try activateSession()
            try makeEngine()
        } catch {
            lastError = error.localizedDescription
            stopTicker()
            removeObservers()
            isRunning = false
            Self.log.error("silent loop stopped after restart failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func startTicker() {
        let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        // `.common` rather than the default mode: scrolling, a video or Picture in
        // Picture itself can keep the main run loop in tracking mode, and the next
        // buffer must still be queued then.
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    // MARK: - Session changes

    /// Interruptions (a call, Siri) and media-services resets both end in the same
    /// place: build the graph again as soon as iOS says it may play.
    private func observeSession() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                let rawType = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ?? 0
                let rawOptions = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
                let type = AVAudioSession.InterruptionType(rawValue: rawType)
                let options = AVAudioSession.InterruptionOptions(rawValue: rawOptions)
                Task { @MainActor [weak self] in self?.handleInterruption(type: type, options: options) }
            }
        )
        observers.append(
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
                // Every audio object this keeper holds is invalid now, including the
                // session: the graph has to be built from scratch.
                Task { @MainActor [weak self] in self?.restart(reason: "media services reset") }
            }
        )
    }

    private func handleInterruption(type: AVAudioSession.InterruptionType?, options: AVAudioSession.InterruptionOptions) {
        switch type {
        case .began:
            // iOS paused the graph. Nothing to do until it says the interruption ended.
            stopTicker()
            Self.log.notice("silent loop interrupted")
        case .ended:
            if options.contains(.shouldResume) {
                startTicker()
                restart(reason: "interruption ended")
            } else {
                // iOS will not let this app play again until the person acts (another
                // app holds the session, or they ended the interruption themselves).
                // Leaving a session this app cannot honour would keep the host
                // thinking it has the grant, so give it back.
                Self.log.notice("interruption ended without resume")
                stop()
            }
        case .none:
            break
        }
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        for observer in observers {
            center.removeObserver(observer)
        }
        observers.removeAll()
    }
}

/// How many silent buffers are queued, for a completion handler that runs on an audio
/// thread rather than the main actor.
private nonisolated final class SilenceQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var queued = 0

    /// Claims room for one more buffer, while fewer than `limit` are queued.
    func claim(upTo limit: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard queued < limit else { return false }
        queued += 1
        return true
    }

    /// One queued buffer has played out.
    func release() {
        lock.lock()
        if queued > 0 {
            queued -= 1
        }
        lock.unlock()
    }

    /// Forgets every queued buffer, when the graph is torn down.
    func reset() {
        lock.lock()
        queued = 0
        lock.unlock()
    }
}
