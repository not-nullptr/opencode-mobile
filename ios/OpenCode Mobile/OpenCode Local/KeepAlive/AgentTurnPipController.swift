import AVFoundation
import AVKit
import CoreGraphics
import CoreMedia
import CoreText
import Foundation
import Observation
import os
import UIKit

/// Floats what the agent is doing in a Picture in Picture window.
///
/// The window is not video: each snapshot is drawn into one 480 × 270 BGRA frame with Core
/// Graphics and Core Text, wrapped in a `CMSampleBuffer` and shown by an
/// `AVSampleBufferDisplayLayer`. Picture in Picture only floats a layer that is in the view
/// hierarchy, which is what `AgentTurnPipView` is for: it keeps the layer at 1 × 1, out of
/// sight, for as long as the person has the window armed.
///
/// Needs iOS 18, where `AVSampleBufferDisplayLayer` exposes the renderer this enqueues on.
@Observable
final class AgentTurnPipController: NSObject {
    /// Whether Picture in Picture can float a window now: supported, configured, and the
    /// layer in a window with a frame to show.
    private(set) var isPossible = false
    /// Whether a window is floating now.
    private(set) var isActive = false
    /// Why the window did not start or stopped, when that happened. Diagnostics, not copy.
    private(set) var lastError: String?
    /// Whether this device supports Picture in Picture at all.
    let isSupported: Bool

    /// How long the newest snapshot stays trusted; past it the window says so.
    private let staleAfter: TimeInterval
    /// A frame every second even when nothing moved, so the live-or-stale label and the
    /// layer's clock stay honest ("30 fps idle with 1-second frames" in miniature).
    private static let refreshInterval: TimeInterval = 1
    /// Streamed text can arrive far faster than a small window can use it; frames closer
    /// together than this are coalesced into the newest one.
    private static let minimumFrameInterval: TimeInterval = 0.25
    /// Four checks a second: soon enough after a frame arrives to show it, cheap enough to
    /// cost nothing while the agent works.
    private static let tickInterval: TimeInterval = 0.25
    nonisolated private static let log = Logger(subsystem: "dev.opencode.mobile.local", category: "keepalive.pip")

    private let displayLayer = AVSampleBufferDisplayLayer()
    private var pipController: AVPictureInPictureController?
    private var timebase: CMTimebase?
    private var ticker: Timer?
    private var snapshot: AgentTurnSnapshot?
    private var pendingSnapshot: AgentTurnSnapshot?
    private var lastRenderAt: Date?

    /// `staleAfter` matches the monitor's, so the window calls a turn stale on the same
    /// clock that publishes it.
    init(staleAfter: TimeInterval = AgentTurnMonitor.staleAfter) {
        self.staleAfter = staleAfter
        self.isSupported = AVPictureInPictureController.isPictureInPictureSupported()
        super.init()
        displayLayer.videoGravity = .resizeAspect
        guard isSupported else {
            Self.log.notice("Picture in Picture is not supported on this device")
            return
        }
        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        // A live window with nothing to seek: no scrubber and no pause button.
        controller.requiresLinearPlayback = true
        controller.delegate = self
        pipController = controller
    }

    // MARK: - What the view calls

    /// The layer the view hosts. A controller has one: Picture in Picture is configured for
    /// it, so this must be the one in the hierarchy.
    func makeLayer() -> AVSampleBufferDisplayLayer {
        displayLayer
    }

    /// Shows `snapshot` in the window, drawing it now or with the next frame when frames
    /// are arriving faster than the window can use them.
    func attach(_ snapshot: AgentTurnSnapshot) {
        self.snapshot = snapshot
        let now = Date()
        if let lastRenderAt, now.timeIntervalSince(lastRenderAt) < Self.minimumFrameInterval {
            pendingSnapshot = snapshot
            return
        }
        draw(now: now)
    }

    // MARK: - Arming

    /// Arms Picture in Picture and starts drawing: the layer's timebase runs, the first
    /// frame goes up, and the window may float itself when the app goes to the background
    /// until `stop()`.
    ///
    /// The audio session belongs to `SilentAudioKeeper`; this controller does not touch it,
    /// so the two never take the session from each other.
    func start() {
        guard pipController != nil else {
            lastError = "Picture in Picture is not available on this device."
            return
        }
        setUpTimebaseIfNeeded()
        if let timebase {
            _ = CMTimebaseSetRate(timebase, rate: 1)
        }
        pipController?.canStartPictureInPictureAutomaticallyFromInline = true
        draw(now: Date())
        startTicker()
        refreshState()
        Self.log.info("Picture in Picture armed")
    }

    /// Stops drawing and closes the window. Picture in Picture no longer starts by itself
    /// afterwards, until the person arms it again.
    func stop() {
        stopTicker()
        pipController?.canStartPictureInPictureAutomaticallyFromInline = false
        pipController?.stopPictureInPicture()
        if let timebase {
            _ = CMTimebaseSetRate(timebase, rate: 0)
        }
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
        pendingSnapshot = nil
        lastRenderAt = nil
        isActive = false
        isPossible = false
        Self.log.info("Picture in Picture disarmed")
    }

    /// Floats the window now, from the person's tap: iOS starts Picture in Picture from a
    /// user action, or by itself when the app goes to the background.
    func startPictureInPicture() {
        guard let pipController else { return }
        guard pipController.isPictureInPicturePossible else {
            // The layer is not in a window yet, or the system has PiP paused for this app.
            lastError = "Picture in Picture cannot start yet."
            Self.log.notice("Picture in Picture asked to start while not possible")
            return
        }
        pipController.startPictureInPicture()
    }

    // MARK: - Drawing

    /// Renders the newest snapshot and hands it to the layer.
    private func draw(now: Date) {
        guard let snapshot else { return }
        let stale = snapshot.isStale(at: now, staleAfter: staleAfter)
        guard let buffer = AgentTurnPipFrame.sampleBuffer(for: snapshot, stale: stale) else {
            lastError = "The window could not draw its frame."
            Self.log.error("Picture in Picture frame could not be built")
            return
        }
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed {
            // A failed renderer refuses frames until it is flushed; this is the way back
            // the pairing card in the reference app uses too.
            renderer.flush()
        }
        renderer.enqueue(buffer)
        lastRenderAt = now
    }

    private func startTicker() {
        guard ticker == nil else { return }
        let timer = Timer(timeInterval: Self.tickInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        // `.common`, so scrolling or a video in the app cannot stop the window's clock.
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    /// Four times a second: keep `isPossible` and `isActive` honest, show a coalesced frame,
    /// and redraw once a second even when nothing changed.
    private func tick() {
        refreshState()
        let now = Date()
        let due = lastRenderAt.map { now.timeIntervalSince($0) >= Self.refreshInterval } ?? true
        if pendingSnapshot != nil || due {
            pendingSnapshot = nil
            draw(now: now)
        }
    }

    /// `pictureInPicturePossible` only turns true once the layer has a window and a frame,
    /// and back off when the system pauses Picture in Picture for this app. It is polled
    /// with the frame clock rather than watched with KVO: its only use is the flag, and
    /// polling keeps the reading on the main actor.
    private func refreshState() {
        guard let pipController else {
            isPossible = false
            isActive = false
            return
        }
        let possible = pipController.isPictureInPicturePossible
        if possible != isPossible {
            isPossible = possible
            Self.log.info("Picture in Picture possible: \(possible)")
        }
        let active = pipController.isPictureInPictureActive
        if active != isActive {
            isActive = active
        }
    }

    /// Starts the layer's clock. Picture in Picture reads frames against this timebase, so
    /// it must exist and be running before a window can float (a still frame with no clock
    /// looks like a stalled stream).
    private func setUpTimebaseIfNeeded() {
        guard timebase == nil else { return }
        var created: CMTimebase?
        guard CMTimebaseCreateWithSourceClock(
            allocator: nil,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &created
        ) == noErr, let created else {
            lastError = "The window's clock could not be created."
            Self.log.error("Picture in Picture timebase could not be created")
            return
        }
        _ = CMTimebaseSetTime(created, time: CMClockGetTime(CMClockGetHostTimeClock()))
        displayLayer.controlTimebase = created
        timebase = created
    }
}

// MARK: - Delegates

extension AgentTurnPipController: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isActive = true
            self.lastError = nil
            Self.log.info("Picture in Picture started")
        }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        failedToStartPictureInPictureWithError error: Error
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isActive = false
            self.lastError = error.localizedDescription
            Self.log.error("Picture in Picture did not start: \(error.localizedDescription, privacy: .public)")
            // A failed start can leave the layer without a current frame; restore it so the
            // next attempt has something to float.
            self.draw(now: Date())
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.isActive = false
            Self.log.info("Picture in Picture stopped")
        }
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        // The person tapped the window's button to come back. This app's own screen is the
        // window's only other form, and it is already there, so the restore is a redraw.
        Task { @MainActor [weak self] in
            self?.draw(now: Date())
        }
        completionHandler(true)
    }
}

/// A live stream with nothing to seek: Picture in Picture shows no scrubber, and there is
/// no playback to pause, because each frame is a still of the agent's state.
extension AgentTurnPipController: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {}

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        didTransitionToRenderSize newRenderSize: CMVideoDimensions
    ) {}

    nonisolated func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        skipByInterval skipInterval: CMTime
    ) async {}
}

// MARK: - The frame

/// Draws the window's one frame: the session's title, what the agent is doing, the last
/// lines it produced, and whether the picture is live, as a 480 × 270 BGRA sample buffer.
///
/// The type ramp is the store design system's (`OpenCodeTypography`), scaled up for a
/// frame shown at roughly its drawn size. The colors are the platform's semantic ones: the
/// store app's `OpenCodeColors` lives in a target this one does not compile yet, and a frame
/// drawn from named roles (`title`, `lines`, `warning`) is a mechanical swap when it does.
/// Drawing happens on the main actor; a frame is small and is drawn at most four times a
/// second.
enum AgentTurnPipFrame {
    /// The frame size in pixels: 16:9, the shape Picture in Picture floats.
    static let size = CGSize(width: 480, height: 270)
    /// Each frame is timed as one frame of a 30 fps stream; frames are drawn when the state
    /// changes, not 30 times a second.
    static let timescale: CMTimeScale = 30

    /// The type ramp at the size the window reads at: the design system's sizes and weights
    /// (heading 16 semibold, body secondary 14, code 14 monospaced, caption 13 medium),
    /// scaled up because Picture in Picture shows this frame at roughly its drawn width.
    private static let titleFont = UIFont.systemFont(ofSize: 16 * 1.6, weight: .semibold)
    private static let headlineFont = UIFont.systemFont(ofSize: 14 * 1.4)
    private static let lineFont = UIFont.monospacedSystemFont(ofSize: 14 * 1.3, weight: .regular)
    private static let labelFont = UIFont.systemFont(ofSize: 13 * 1.2, weight: .medium)

    /// The frame's text column, inside the leading bar.
    private static let inset: CGFloat = 24

    /// What the window says when it cannot see the stream any more.
    private static let staleLabel = "Stale"
    /// What the window says while the stream is answering.
    private static let liveLabel = "Live"

    /// One frame for `snapshot`, or nil when the pixel buffer, the context or the sample
    /// buffer could not be made.
    static func sampleBuffer(for snapshot: AgentTurnSnapshot, stale: Bool) -> CMSampleBuffer? {
        var pixels: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(
            nil,
            Int(size.width),
            Int(size.height),
            kCVPixelFormatType_32BGRA,
            attributes,
            &pixels
        ) == kCVReturnSuccess, let pixels else { return nil }
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixels),
            width: Int(size.width),
            height: Int(size.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixels),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        draw(snapshot, stale: stale, in: context)

        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: timescale),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil,
            imageBuffer: pixels,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        guard let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                first,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sample
    }

    // MARK: Drawing

    private static func draw(_ snapshot: AgentTurnSnapshot, stale: Bool, in context: CGContext) {
        let palette = Palette()
        context.setFillColor(palette.background.cgColor)
        context.fill(CGRect(origin: .zero, size: size))
        // A bar down the leading edge, so the phase reads before any text is legible.
        context.setFillColor(palette.accent(for: snapshot.phase, stale: stale).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 6, height: size.height))

        let textWidth = size.width - inset * 2
        // Core Text draws in this context's own coordinates, and the context is not flipped:
        // y grows upwards, so the block is laid out from the top of the frame downwards.
        var top = size.height - inset
        place(snapshot.title, font: titleFont, color: palette.title, top: &top, width: textWidth, spacing: 6, in: context)

        // The detail is the tool call's name, the reasoning excerpt or the last output line.
        // When it is the newest transcript line, the line itself says it; drawing both would
        // repeat one line in a very small window.
        let showsDetail = !snapshot.detail.isEmpty && !snapshot.lastLines.contains(snapshot.detail)
        let headline = showsDetail ? "\(label(for: snapshot.phase)) · \(snapshot.detail)" : label(for: snapshot.phase)
        place(headline, font: headlineFont, color: palette.detail, top: &top, width: textWidth, spacing: 10, in: context)

        for line in snapshot.lastLines {
            place(line, font: lineFont, color: palette.lines, top: &top, width: textWidth, spacing: 4, in: context)
        }

        // The state label sits at the foot of the frame, on its own, so the block above can
        // be as tall as it needs.
        _ = drawLine(
            stale ? staleLabel : liveLabel,
            font: labelFont,
            color: stale ? palette.warning : palette.quiet,
            x: inset,
            baselineY: 18,
            width: textWidth,
            in: context
        )
    }

    /// Draws `text` at the block's current top and moves the top below it.
    private static func place(
        _ text: String,
        font: UIFont,
        color: UIColor,
        top: inout CGFloat,
        width: CGFloat,
        spacing: CGFloat,
        in context: CGContext
    ) {
        guard !text.isEmpty else { return }
        let height = drawLine(
            text,
            font: font,
            color: color,
            x: inset,
            baselineY: top - font.ascender,
            width: width,
            in: context
        )
        top -= height + spacing
    }

    /// Draws one line truncated to the column and returns its height. The baseline comes
    /// from the caller because a bottom-left-origin context places text by baseline.
    private static func drawLine(
        _ text: String,
        font: UIFont,
        color: UIColor,
        x: CGFloat,
        baselineY: CGFloat,
        width: CGFloat,
        in context: CGContext
    ) -> CGFloat {
        let attributes = attributes(font: font, color: color)
        let source = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        let token = CTLineCreateWithAttributedString(NSAttributedString(string: "…", attributes: attributes))
        let line = CTLineCreateTruncatedLine(source, Double(width), .end, token) ?? source
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
        context.textPosition = CGPoint(x: x, y: baselineY)
        CTLineDraw(line, context)
        return ascent + descent + leading
    }

    /// The Core Text attributes for one design-system font and color. Building the `CTFont`
    /// from the font's name keeps this off the `UIFont`/`CTFont` bridging.
    private static func attributes(font: UIFont, color: UIColor) -> [NSAttributedString.Key: Any] {
        [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(
                font.fontName as CFString,
                font.pointSize,
                nil
            ),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color.cgColor,
        ]
    }

    /// What the window calls each phase. The app's copy lives in the UI layer, which this is.
    private static func label(for phase: AgentTurnSnapshot.Phase) -> String {
        switch phase {
        case .idle: "Idle"
        case .thinking: "Thinking"
        case .reasoning: "Reasoning"
        case .tool: "Running a tool"
        case .writing: "Writing"
        case .waitingForPermission: "Needs your answer"
        case .failed: "Stopped with an error"
        case .done: "Done"
        }
    }

    /// The window's colors: the platform's semantic ones, so they carry the system's
    /// contrast and color-blind settings. Picture in Picture floats over other apps, so the
    /// frame always resolves them for the dark palette: a light card on someone else's screen
    /// would be the odd one out, and the session's text reads better small on dark.
    private struct Palette {
        private static let traits = UITraitCollection(userInterfaceStyle: .dark)

        let background = Palette.color(.systemBackground)
        let title = Palette.color(.label)
        let detail = Palette.color(.secondaryLabel)
        let lines = Palette.color(.secondaryLabel)
        let quiet = Palette.color(.tertiaryLabel)
        let interactive = Palette.color(.tintColor)
        let success = Palette.color(.systemGreen)
        let warning = Palette.color(.systemOrange)
        let error = Palette.color(.systemRed)
        let border = Palette.color(.separator)

        /// The leading bar's color: the phase at a glance, and the warning color once the
        /// picture is stale, because that is the one thing the person should notice.
        func accent(for phase: AgentTurnSnapshot.Phase, stale: Bool) -> UIColor {
            if stale { return warning }
            return switch phase {
            case .failed: error
            case .done: success
            case .waitingForPermission: warning
            case .idle: border
            case .thinking, .reasoning, .tool, .writing: interactive
            }
        }

        private static func color(_ color: UIColor) -> UIColor {
            color.resolvedColor(with: traits)
        }
    }
}
