import Foundation
import Observation
import OpenCodeKit
import os

/// Follows the agent's current turn over the server's event stream and publishes what
/// the Picture in Picture window shows.
///
/// The stream is the kit's `EventsAPIClient`, so the subscription is the app's: v1's
/// `/global/event` plus an instance `/event` per directory, and v2's `/api/event`, all
/// of it decoded by the same client that feeds the screens. This is the one deliberate
/// break from the app's rule that live events are foreground-only: the window exists to
/// show a turn while the person is in another app, and the keep-alive is what makes that
/// possible (see `SilentAudioKeeper`).
///
/// Only what the window draws is decoded here. The full event projection stays in
/// `EventDomainAdapter`, which the screens use; see `AgentTurnEventDecoder`.
@Observable
final class AgentTurnMonitor {
    /// How long the last snapshot stays trusted once the stream goes quiet. iOS can take
    /// the network away from a backgrounded app, and the window should say so rather than
    /// show a turn that may already be over.
    nonisolated static let staleAfter: TimeInterval = 15

    /// What the window draws. The last snapshot survives a dropped connection.
    private(set) var snapshot: AgentTurnSnapshot
    /// Whether the stream answered and has not ended since.
    private(set) var isConnected = false
    /// Why the stream stopped or never started, when that happened. Diagnostics, not copy.
    private(set) var lastError: String?

    nonisolated private static let log = Logger(subsystem: "dev.opencode.mobile.local", category: "keepalive.turns")

    private let fallbackTitle: String
    private var folder: AgentTurnFolder
    private var connectionIdentity: String?
    private var streamTask: Task<Void, Never>?
    private var consumerTask: Task<Void, Never>?
    private var signals: AsyncStream<AgentTurnStreamSignal>.Continuation?
    private let decoder = AgentTurnEventDecoder()

    /// `fallbackTitle` is the project or worktree name the window shows until the session
    /// title arrives.
    init(fallbackTitle: String = "") {
        let folder = AgentTurnFolder(fallbackTitle: fallbackTitle, now: Date())
        self.fallbackTitle = fallbackTitle
        self.folder = folder
        self.snapshot = folder.snapshot
    }

    deinit {
        streamTask?.cancel()
        consumerTask?.cancel()
        signals?.finish()
    }

    // MARK: - Following

    /// Starts following `connection`'s event stream, replacing any previous stream.
    ///
    /// `directories` adds v1 instance streams beside `/global/event` (the app passes the
    /// worktrees it added); v2 needs none.
    func start(connection: ServerConnection, directories: [String] = []) {
        stop()
        let identity = Self.identity(of: connection)
        if identity != connectionIdentity {
            // A different server keeps another session open; the snapshot belongs to the
            // one that is gone.
            folder = AgentTurnFolder(fallbackTitle: fallbackTitle, now: Date())
            connectionIdentity = identity
        }
        snapshot = folder.snapshot
        lastError = nil

        let (stream, continuation) = AsyncStream.makeStream(of: AgentTurnStreamSignal.self)
        signals = continuation
        consumerTask = Task { @MainActor [weak self] in
            for await signal in stream {
                guard let self else { return }
                self.apply(signal)
            }
        }
        // Detached: the stream reads bytes and yields lines, which must not run on the main
        // actor, and it holds no reference to this monitor, so `deinit` still runs if the
        // owner drops it without calling `stop()`.
        streamTask = Task.detached {
            await Self.stream(connection: connection, directories: directories, signals: continuation)
        }
        Self.log.info("following turns over \(connection.serverProtocol?.wireValue ?? "v1", privacy: .public)")
    }

    /// Stops following. The snapshot stays, so the window keeps the last thing it knew.
    func stop() {
        streamTask?.cancel()
        streamTask = nil
        consumerTask?.cancel()
        consumerTask = nil
        signals?.finish()
        signals = nil
        isConnected = false
    }

    /// Pins the session the person is looking at, so another session's run cannot take
    /// the window; nil goes back to following the newest busy session.
    func follow(sessionID: String?) {
        folder.follow(sessionID: sessionID)
        snapshot = folder.snapshot
    }

    /// Whether the last snapshot is older than `staleAfter`, so the window can say the
    /// picture may be out of date.
    func isStale(at date: Date = Date()) -> Bool {
        snapshot.isStale(at: date, staleAfter: Self.staleAfter)
    }

    // MARK: - Transport

    /// Keeps one subscription dialled, with the kit's attempt policy deciding how long to
    /// wait after each end. Lines cross to the main actor through `signals`, so nothing on
    /// the SSE path touches the published state.
    private nonisolated static func stream(
        connection: ServerConnection,
        directories: [String],
        signals: AsyncStream<AgentTurnStreamSignal>.Continuation
    ) async {
        let api = EventsAPIClient(connectionProvider: { connection })
        var attempt = 1
        while !Task.isCancelled {
            let outcome: SseAttemptOutcome
            do {
                outcome = try await api.streamSubscriptions(
                    directories: directories,
                    onHTTPResponse: { status in _ = signals.yield(.opened(status)) },
                    onDataLine: { line in _ = signals.yield(.line(line)) }
                )
            } catch is CancellationError {
                return
            } catch {
                outcome = .transport(error)
            }
            guard !Task.isCancelled else { return }
            _ = signals.yield(.ended(Self.reason(for: outcome)))
            let decision = SseAttemptPolicy.decide(
                outcome: outcome,
                protocolConfirmed: connection.serverProtocol != nil,
                attempt: attempt
            )
            let delayMs = switch decision {
            case let .retry(afterMs): afterMs
            case let .authFailed(retryAfterMs): retryAfterMs
            }
            Self.log.notice("event stream ended; reconnecting in \(delayMs) ms")
            try? await Task.sleep(for: .milliseconds(Int64(delayMs)))
            attempt += 1
        }
    }

    private func apply(_ signal: AgentTurnStreamSignal) {
        switch signal {
        case let .opened(status):
            let connected = (200 ..< 300).contains(status)
            isConnected = connected
            if !connected {
                lastError = Self.httpFailure(status)
                Self.log.warning("event stream answered \(status)")
            }
        case let .line(line):
            isConnected = true
            lastError = nil
            let now = Date()
            var changed = false
            for event in decoder.events(fromDataLine: line) {
                if folder.apply(event, at: now) {
                    changed = true
                }
            }
            if changed {
                snapshot = folder.snapshot
            }
        case let .ended(reason):
            isConnected = false
            if let reason {
                lastError = reason
                Self.log.warning("event stream ended: \(reason, privacy: .public)")
            }
        }
    }

    /// Why an attempt ended, for the log and for `lastError`.
    private nonisolated static func reason(for outcome: SseAttemptOutcome) -> String? {
        switch outcome {
        case .ended: nil
        case let .http(status): httpFailure(status)
        case .transport: "The event stream could not connect."
        }
    }

    private nonisolated static func httpFailure(_ status: Int) -> String {
        switch status {
        case 401, 403: "The server rejected this connection's credentials."
        default: "The event stream answered HTTP \(status)."
        }
    }

    /// The server this stream follows. The credential stays out of it: the identity is
    /// only there to notice a profile switch.
    private static func identity(of connection: ServerConnection) -> String {
        "\(connection.baseURL.absoluteString)|\(connection.profileID)"
    }
}

/// What the SSE task hands the main actor: a response status, one data line, or the end
/// of an attempt. Small and `Sendable`, so the stream never reaches into the UI.
nonisolated enum AgentTurnStreamSignal: Sendable {
    case opened(Int)
    case line(String)
    case ended(String?)
}

// MARK: - Pure core: snapshot, decoded events, decoder and folder
//
// Everything below is Foundation-only and runs off the main actor, so it can be
// compiled and tested on a machine without iOS (see the agent-keepalive harness).
// `AgentTurnMonitor` decodes lines into these events and folds them into the snapshot
// the Picture in Picture window draws.

/// What the agent is doing right now, as the Picture in Picture window shows it.
nonisolated struct AgentTurnSnapshot: Equatable, Sendable {
    /// The one thing the window leads with.
    enum Phase: Equatable, Sendable {
        case idle
        /// The server acknowledged the turn but nothing has streamed yet.
        case thinking
        /// The model is reasoning; the excerpt is in `detail`.
        case reasoning
        /// A tool call is running; the phase carries its name.
        case tool(String)
        /// The assistant is writing its answer.
        case writing
        /// A permission request is waiting for the person.
        case waitingForPermission
        /// The run stopped with an error.
        case failed
        /// The turn finished.
        case done
    }

    var phase: Phase
    /// The session title, or the project or worktree the session belongs to.
    var title: String
    /// The current tool call's name, the reasoning excerpt, or the last output line.
    var detail: String
    /// Up to three trailing lines of the current output, newest last.
    var lastLines: [String]
    var updatedAt: Date

    init(
        phase: Phase = .idle,
        title: String = "",
        detail: String = "",
        lastLines: [String] = [],
        updatedAt: Date
    ) {
        self.phase = phase
        self.title = title
        self.detail = detail
        self.lastLines = lastLines
        self.updatedAt = updatedAt
    }

    /// Whether nothing has moved this snapshot for longer than `staleAfter`: the stream
    /// probably dropped, and the window should not claim to be live.
    func isStale(at date: Date, staleAfter: TimeInterval) -> Bool {
        date.timeIntervalSince(updatedAt) > staleAfter
    }
}

/// The trailing lines of one part's text, bounded so a long turn cannot grow the app's
/// memory: at most three lines of at most 200 characters, whatever the server sends.
nonisolated struct AgentTurnLineTail: Equatable, Sendable {
    /// How many lines the window has room for.
    static let maxLines = 3
    /// How much of one line the window can show.
    static let maxLineCharacters = 200

    /// Lines that have ended, newest last, already clipped to the window's width.
    private var finished: [String] = []
    /// The line still being written.
    private var current = ""

    init() {}

    /// The lines the window shows, oldest first, newest last.
    var lines: [String] {
        Array(
            (finished + [current])
                .map(\.trimmedForDisplay)
                .map { $0.count <= Self.maxLineCharacters ? $0 : String($0.suffix(Self.maxLineCharacters)) }
                .filter { !$0.isEmpty }
                .suffix(Self.maxLines)
        )
    }

    /// Replaces the whole text, as a full part update carries it.
    mutating func replace(with text: String) {
        finished.removeAll()
        current = ""
        append(text)
    }

    /// Adds streamed text, as a delta carries it. Text arriving in one piece and text
    /// arriving in deltas end in the same buffer.
    mutating func append(_ text: String) {
        guard !text.isEmpty else { return }
        current += text
        while let newline = current.firstIndex(of: "\n") {
            let line = String(current[..<newline])
            current = String(current[current.index(after: newline)...])
            finish(line)
        }
        if current.count > Self.maxLineCharacters {
            current = String(current.suffix(Self.maxLineCharacters))
        }
    }

    /// `text` on one line and at most `maxLineCharacters` long, for the detail line.
    static func clipped(_ text: String, limit: Int = maxLineCharacters) -> String {
        let single = text
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return single.count <= limit ? single : String(single.suffix(limit)).trimmedForDisplay
    }

    private mutating func finish(_ line: String) {
        let clipped = line.count <= Self.maxLineCharacters ? line : String(line.suffix(Self.maxLineCharacters))
        finished.append(clipped)
        if finished.count > Self.maxLines {
            finished.removeFirst(finished.count - Self.maxLines)
        }
    }
}

private nonisolated extension String {
    /// The line without leading or trailing whitespace, which a width-limited window
    /// would otherwise spend on nothing.
    var trimmedForDisplay: String {
        trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A message part the agent is working in, decoded from a live event.
nonisolated struct AgentTurnPart: Equatable, Sendable {
    /// What the part holds.
    nonisolated enum Kind: Equatable, Sendable {
        case text
        case reasoning
        case tool
        /// A part this window has nothing to say about, such as a file or a snapshot.
        case other
    }

    /// A tool call's state, as v1's `part.state.status` and v2's event names carry it.
    nonisolated enum ToolState: Equatable, Sendable {
        case pending
        case running
        case completed
        case failed
    }

    var sessionID: String?
    /// The part's id. v1 names it; some v2 events name only the message and the field.
    var partID: String?
    var kind: Kind
    /// The part's text when the event carries all of it.
    var text: String?
    var toolName: String?
    var toolState: ToolState?
    /// A tool's live title, such as the command line it runs.
    var toolTitle: String?
    /// A tool's output, or the error it ended with.
    var output: String?

    init(
        sessionID: String? = nil,
        partID: String? = nil,
        kind: Kind,
        text: String? = nil,
        toolName: String? = nil,
        toolState: ToolState? = nil,
        toolTitle: String? = nil,
        output: String? = nil
    ) {
        self.sessionID = sessionID
        self.partID = partID
        self.kind = kind
        self.text = text
        self.toolName = toolName
        self.toolState = toolState
        self.toolTitle = toolTitle
        self.output = output
    }
}

/// Which stream a delta belongs to.
nonisolated enum AgentTurnDeltaField: Equatable, Sendable {
    case text
    case reasoning
}

/// One live event the window follows, decoded from a server SSE data line.
nonisolated enum AgentTurnEvent: Equatable, Sendable {
    /// The stream (re)connected. It says nothing about the agent.
    case streamOpened
    /// `session.status` (v1, v2 after projection) or `session.execution.started` (v2).
    case status(sessionID: String?, busy: Bool)
    /// `session.idle` (v1) or `session.execution.succeeded` (v2): the run ended.
    case settled(sessionID: String?)
    /// `session.error` or `session.execution.failed`: the run stopped with an error.
    case failed(sessionID: String?, message: String)
    /// A message part changed.
    case part(AgentTurnPart)
    /// Text or reasoning streamed into a part.
    case delta(sessionID: String?, partID: String?, field: AgentTurnDeltaField, text: String)
    /// An assistant message completed.
    case messageCompleted(sessionID: String?)
    /// A permission request is waiting for the person's answer.
    case permissionAsked(sessionID: String?, permission: String, pattern: String?)
    /// A permission request was answered.
    case permissionReplied(sessionID: String?)
    /// The session's title is known or changed.
    case sessionTitle(sessionID: String?, title: String)
}

/// Turns an SSE data line into the events the folder understands, for both server
/// protocols: v1's `{type, properties}` (also wrapped as `{payload: …}`, with `data`
/// sometimes an encoded JSON string) and v2's `{type | event, data}` envelopes with
/// `session.next.*` event names.
///
/// This decodes only the fields the window draws. The screens' full projection, with
/// its timeline notices and message ordering, stays in the app's `EventDomainAdapter`.
nonisolated struct AgentTurnEventDecoder: Sendable {
    /// Decodes one SSE data line. Empty when the line is not an event the window follows,
    /// which is most of them: the stream carries every event the server sends.
    func events(fromDataLine line: String) -> [AgentTurnEvent] {
        guard let json = Self.jsonObject(line) else { return [] }
        return events(fromEnvelope: json)
    }

    // MARK: Envelopes

    private func events(fromEnvelope json: [String: Any]) -> [AgentTurnEvent] {
        let payload = json["payload"] as? [String: Any]
        let data = Self.object(json["data"])
        // v1 wraps events in `payload`; v2 sends `{type | event, data}`.
        guard var type = Self.string(payload, "type")
            ?? Self.string(json, "type")
            ?? Self.string(json, "event")
        else { return [] }
        type = Self.canonical(type)
        if type == "sync" {
            // v2's sync envelope carries another event inside it.
            guard let sync = Self.object(payload?["syncEvent"])
                ?? Self.object(json["syncEvent"])
                ?? Self.object(data?["syncEvent"]),
                let inner = Self.string(sync, "type")
            else { return [] }
            return events(type: Self.canonical(inner), properties: Self.object(sync["data"]) ?? [:])
        }
        return events(type: type, properties: Self.properties(payload: payload, json: json, data: data))
    }

    /// The object an event's fields live in, across the v1 and v2 envelope shapes.
    private static func properties(
        payload: [String: Any]?,
        json: [String: Any],
        data: [String: Any]?
    ) -> [String: Any] {
        if let properties = payload?["properties"] as? [String: Any] { return properties }
        if let properties = json["properties"] as? [String: Any] { return properties }
        guard let data else { return payload ?? [:] }
        if let properties = data["properties"] as? [String: Any] { return properties }
        if let inner = object(data["data"]) { return inner }
        return data
    }

    /// v2 numbers repeated event types (`session.next.text.delta.1`); the projection the
    /// screens use strips that, and so does this.
    private static func canonical(_ type: String) -> String {
        guard let dot = type.lastIndex(of: ".") else { return type }
        let suffix = type[type.index(after: dot)...]
        guard !suffix.isEmpty, suffix.allSatisfy(\.isNumber) else { return type }
        return String(type[..<dot])
    }

    // MARK: Events

    private func events(type: String, properties: [String: Any]) -> [AgentTurnEvent] {
        let sessionID = Self.string(properties, "sessionID") ?? Self.string(properties, "sessionId")
        switch type {
        case "server.connected", "stream.reconnected":
            return [.streamOpened]

        case "session.status":
            let status = Self.string(Self.object(properties["status"]), "type")
            guard let status else { return [] }
            // v1 reports `busy`, `retry` and `idle`; a retry is still work.
            return [.status(sessionID: sessionID, busy: status != "idle")]

        case "session.idle":
            return [.settled(sessionID: sessionID)]

        case "session.error":
            return [.failed(sessionID: sessionID, message: Self.errorMessage(properties) ?? "")]

        case "session.execution.started":
            return [.status(sessionID: sessionID, busy: true)]

        case "session.execution.succeeded":
            return [.settled(sessionID: sessionID)]

        case "session.execution.interrupted":
            // A steer supersedes the running step and starts the next one at once, so it
            // does not end the run.
            return Self.string(properties, "reason") == "superseded"
                ? []
                : [.settled(sessionID: sessionID)]

        case "session.execution.failed", "session.next.step.failed":
            return [.failed(sessionID: sessionID, message: Self.errorMessage(properties) ?? "")]

        case "session.next.retried", "session.retry.scheduled":
            return [.status(sessionID: sessionID, busy: true)]

        case "message.part.updated":
            guard let part = Self.object(properties["part"]) else { return [] }
            return [.part(Self.part(from: part, sessionID: sessionID))]

        case "message.part.delta":
            return Self.deltaEvents(properties, sessionID: sessionID, field: Self.string(properties, "field"))

        case "message.updated":
            return Self.messageCompletedEvents(properties, sessionID: sessionID)

        case "permission.asked", "permission.v2.asked":
            guard let permission = Self.string(properties, "permission") else { return [] }
            return [.permissionAsked(
                sessionID: sessionID,
                permission: permission,
                pattern: Self.firstPattern(properties)
            )]

        case "permission.replied", "permission.v2.replied":
            return [.permissionReplied(sessionID: sessionID)]

        case "session.created", "session.updated", "session.renamed":
            return Self.titleEvents(properties)

        // v2's own stream events, which the app projects onto the names above.
        case "session.next.text.started", "session.text.started":
            return [.part(AgentTurnPart(sessionID: sessionID, kind: .text, text: ""))]

        case "session.next.text.delta", "session.text.delta":
            return Self.deltaEvents(properties, sessionID: sessionID, field: "text")

        case "session.next.text.ended", "session.text.ended":
            return [.part(AgentTurnPart(
                sessionID: sessionID,
                partID: Self.string(properties, "partID"),
                kind: .text,
                text: Self.string(properties, "text") ?? ""
            ))]

        case "session.next.reasoning.started", "session.reasoning.started":
            return [.part(AgentTurnPart(sessionID: sessionID, kind: .reasoning, text: ""))]

        case "session.next.reasoning.delta", "session.reasoning.delta":
            return Self.deltaEvents(properties, sessionID: sessionID, field: "reasoning")

        case "session.next.reasoning.ended", "session.reasoning.ended":
            return [.part(AgentTurnPart(
                sessionID: sessionID,
                partID: Self.string(properties, "partID"),
                kind: .reasoning,
                text: Self.string(properties, "text") ?? ""
            ))]

        case "session.next.tool.input.started", "session.tool.input.started",
             "session.next.tool.input.ended", "session.tool.input.ended",
             "session.next.tool.called", "session.tool.called",
             "session.next.tool.progress", "session.tool.progress",
             "session.next.tool.success", "session.tool.success",
             "session.next.tool.failed", "session.tool.failed":
            return [.part(Self.toolPart(type: type, properties: properties, sessionID: sessionID))]

        default:
            return []
        }
    }

    private static func deltaEvents(
        _ properties: [String: Any],
        sessionID: String?,
        field: String?
    ) -> [AgentTurnEvent] {
        guard let delta = string(properties, "delta"), !delta.isEmpty else { return [] }
        // v1 streams tool input as `field: "input"`; the window shows tool output, not the
        // arguments being typed.
        guard field != "input" else { return [] }
        return [.delta(
            sessionID: sessionID,
            partID: string(properties, "partID") ?? string(properties, "partId"),
            field: field == "reasoning" ? .reasoning : .text,
            text: delta
        )]
    }

    private static func messageCompletedEvents(
        _ properties: [String: Any],
        sessionID: String?
    ) -> [AgentTurnEvent] {
        let info = object(properties["info"])
        guard string(info, "role") == "assistant" else { return [] }
        let time = object(info?["time"])
        guard let completed = time?["completed"], !(completed is NSNull) else { return [] }
        return [.messageCompleted(sessionID: sessionID ?? string(info, "sessionID"))]
    }

    private static func titleEvents(_ properties: [String: Any]) -> [AgentTurnEvent] {
        let info = object(properties["info"])
        guard let title = string(info, "title") ?? string(properties, "title") else { return [] }
        let sessionID = string(properties, "sessionID")
            ?? string(info, "id")
            ?? string(info, "sessionID")
        return [.sessionTitle(sessionID: sessionID, title: title)]
    }

    /// A v1 `message.part.updated` part, which v2 also uses once its events are projected.
    private static func part(from part: [String: Any], sessionID: String?) -> AgentTurnPart {
        let type = string(part, "type")
        let kind: AgentTurnPart.Kind = switch type {
        case "text": .text
        case "reasoning": .reasoning
        case "tool": .tool
        default: .other
        }
        let state = object(part["state"])
        return AgentTurnPart(
            sessionID: string(part, "sessionID") ?? sessionID,
            partID: string(part, "id"),
            kind: kind,
            text: string(part, "text"),
            toolName: string(part, "tool") ?? string(part, "name"),
            toolState: toolState(string(state, "status")),
            toolTitle: string(state, "title"),
            output: string(state, "output") ?? string(state, "error")
        )
    }

    private static func toolState(_ status: String?) -> AgentTurnPart.ToolState? {
        switch status {
        case "pending": .pending
        case "running": .running
        case "completed": .completed
        case "error": .failed
        default: nil
        }
    }

    /// A v2 tool event, whose name carries the call's state.
    private static func toolPart(
        type: String,
        properties: [String: Any],
        sessionID: String?
    ) -> AgentTurnPart {
        let state: AgentTurnPart.ToolState = if type.hasSuffix("tool.input.started") || type.hasSuffix("tool.input.ended") {
            .pending
        } else if type.hasSuffix("tool.success") {
            .completed
        } else if type.hasSuffix("tool.failed") {
            .failed
        } else {
            .running
        }
        let content = properties["content"] as? [[String: Any]]
        let contentText = content?.compactMap { $0["text"] as? String }.joined()
        let error = object(properties["error"])
        var output = string(properties, "output")
        if output?.isEmpty != false, let contentText, !contentText.isEmpty {
            output = contentText
        }
        if output?.isEmpty != false, let message = string(error, "message") {
            output = message
        }
        return AgentTurnPart(
            sessionID: sessionID,
            partID: string(properties, "id") ?? string(properties, "callID"),
            kind: .tool,
            toolName: string(properties, "tool") ?? string(properties, "name"),
            toolState: state,
            toolTitle: string(object(properties["metadata"]), "title"),
            output: output
        )
    }

    /// What a session error says went wrong: v2 nests it under `error.data`, v1 may put it
    /// at the top level.
    private static func errorMessage(_ properties: [String: Any]) -> String? {
        let error = object(properties["error"])
        return string(object(error?["data"]), "message")
            ?? string(error, "message")
            ?? string(properties, "message")
            ?? string(error, "name")
    }

    private static func firstPattern(_ properties: [String: Any]) -> String? {
        (properties["patterns"] as? [String])?.first ?? string(properties, "pattern")
    }

    /// An object, from an object or from a string that holds an encoded one.
    private static func object(_ value: Any?) -> [String: Any]? {
        if let object = value as? [String: Any] { return object }
        guard let text = value as? String else { return nil }
        return jsonObject(text)
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let object = parsed as? [String: Any]
        else { return nil }
        return object
    }

    private static func string(_ object: [String: Any]?, _ key: String) -> String? {
        guard let object else { return nil }
        return switch object[key] {
        case let value as String: value
        case let value as NSNumber: value.stringValue
        default: nil
        }
    }
}

/// Folds decoded live events into the snapshot the Picture in Picture window draws.
///
/// The folder is the window's whole model: it decides which session is being watched,
/// keeps the trailing lines of whatever the agent is producing, and remembers how the run
/// ended. It reads no clock and holds no references — every event carries its own date —
/// so a turn can be replayed in a test.
nonisolated struct AgentTurnFolder: Sendable {
    /// How many parts the folder keeps lines for. A long turn makes many tool calls and
    /// none of the old ones can come back to the window, so the oldest go first.
    static let maxTrackedParts = 16

    /// What the window draws.
    private(set) var snapshot: AgentTurnSnapshot
    /// The session the snapshot describes, once one reported activity.
    private(set) var sessionID: String?
    /// The project or worktree name, shown until a session title is known.
    private(set) var fallbackTitle: String

    private var pinnedSessionID: String?
    private var sessionTitle: String?
    private var tails: [String: AgentTurnLineTail] = [:]
    /// Part keys, oldest first, so `tails` stays bounded.
    private var tailOrder: [String] = []
    /// The part whose lines the window shows, so a late delta for an older part cannot
    /// take the window back from a running tool call.
    private var currentPartKey: String?
    /// Tool names by part: a later output event may arrive without one.
    private var toolNames: [String: String] = [:]

    init(fallbackTitle: String = "", now: Date) {
        self.fallbackTitle = fallbackTitle
        self.snapshot = AgentTurnSnapshot(title: fallbackTitle, updatedAt: now)
    }

    /// Pins the session the person is looking at, so another session's run cannot take the
    /// window; nil goes back to following the newest busy session.
    mutating func follow(sessionID: String?) {
        pinnedSessionID = sessionID
        guard sessionID != self.sessionID else { return }
        self.sessionID = sessionID
        resetTurn()
        snapshot.phase = .idle
        snapshot.detail = ""
        snapshot.lastLines = []
        snapshot.title = fallbackTitle
    }

    /// Sets the project or worktree name shown until a session title is known.
    mutating func setFallbackTitle(_ title: String) {
        fallbackTitle = title
        if sessionTitle == nil { snapshot.title = title }
    }

    /// Folds one event. Returns whether the snapshot changed, so the monitor publishes only
    /// real changes.
    @discardableResult
    mutating func apply(_ event: AgentTurnEvent, at date: Date) -> Bool {
        let before = snapshot
        switch event {
        case .streamOpened:
            // A reconnection is not agent activity: freshness is measured from the last
            // thing the agent did.
            break

        case let .sessionTitle(sessionID, title):
            adopt(sessionID)
            guard follows(sessionID) else { break }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { break }
            sessionTitle = AgentTurnLineTail.clipped(trimmed, limit: 120)
            snapshot.title = sessionTitle ?? fallbackTitle
            snapshot.updatedAt = date

        case let .status(sessionID, busy):
            adopt(sessionID, busy: busy)
            guard follows(sessionID) else { break }
            if busy {
                if !isActive {
                    snapshot.phase = .thinking
                    snapshot.detail = ""
                }
            } else if isActive {
                snapshot.phase = .done
            }
            snapshot.updatedAt = date

        case let .settled(sessionID):
            adopt(sessionID)
            guard follows(sessionID) else { break }
            if isActive { snapshot.phase = .done }
            snapshot.updatedAt = date

        case let .failed(sessionID, message):
            adopt(sessionID, busy: true)
            guard follows(sessionID) else { break }
            snapshot.phase = .failed
            let clipped = AgentTurnLineTail.clipped(message)
            if !clipped.isEmpty { snapshot.detail = clipped }
            snapshot.updatedAt = date

        case let .messageCompleted(sessionID):
            adopt(sessionID)
            guard follows(sessionID) else { break }
            // The answer is written; the run's idle arrives next, and a permission prompt
            // can still be waiting for the person.
            if snapshot.phase != .waitingForPermission {
                snapshot.phase = .done
            }
            snapshot.updatedAt = date

        case let .permissionAsked(sessionID, permission, pattern):
            adopt(sessionID, busy: true)
            guard follows(sessionID) else { break }
            snapshot.phase = .waitingForPermission
            snapshot.detail = AgentTurnLineTail.clipped(
                [permission, pattern ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
            )
            snapshot.updatedAt = date

        case let .permissionReplied(sessionID):
            adopt(sessionID)
            guard follows(sessionID) else { break }
            if snapshot.phase == .waitingForPermission {
                snapshot.phase = .thinking
            }
            snapshot.updatedAt = date

        case let .part(part):
            adopt(part.sessionID, busy: true)
            guard follows(part.sessionID) else { break }
            apply(part, at: date)

        case let .delta(sessionID, partID, field, text):
            adopt(sessionID, busy: true)
            guard follows(sessionID) else { break }
            apply(delta: text, partID: partID, field: field, at: date)
        }
        return snapshot != before
    }

    // MARK: Folding a part

    private mutating func apply(_ part: AgentTurnPart, at date: Date) {
        switch part.kind {
        case .text, .reasoning:
            let isText = part.kind == .text
            let key = Self.key(partID: part.partID, fallback: isText ? "text" : "reasoning")
            if let text = part.text, !text.isEmpty {
                // A full part update is the authority; v2's start and end events carry no
                // text, and the deltas have already written what the person sees.
                write(text, key: key, replacing: true)
            } else {
                _ = tail(key: key)
            }
            guard canTakeWindow(part: key) else {
                snapshot.updatedAt = date
                return
            }
            currentPartKey = key
            snapshot.phase = isText ? .writing : .reasoning
            show(key: key, at: date)

        case .tool:
            let key = Self.key(partID: part.partID, fallback: "tool")
            if let name = part.toolName, !name.isEmpty {
                toolNames[key] = name
            }
            if let output = part.output, !output.isEmpty {
                write(output, key: key, replacing: true)
            } else if part.toolTitle?.isEmpty == false, tail(key: key).lines.isEmpty {
                // Before it prints anything, a tool's title says what it is doing.
                write(part.toolTitle ?? "", key: key, replacing: true)
            }
            currentPartKey = key
            snapshot.phase = .tool(toolNames[key] ?? "")
            snapshot.detail = AgentTurnLineTail.clipped(toolNames[key] ?? "")
            snapshot.lastLines = tail(key: key).lines
            snapshot.updatedAt = date

        case .other:
            break
        }
    }

    private mutating func apply(
        delta text: String,
        partID: String?,
        field: AgentTurnDeltaField,
        at date: Date
    ) {
        let key = Self.key(partID: partID, fallback: field == .reasoning ? "reasoning" : "text")
        write(text, key: key, replacing: false)
        guard canTakeWindow(part: key) else {
            snapshot.updatedAt = date
            return
        }
        currentPartKey = key
        snapshot.phase = field == .text ? .writing : .reasoning
        show(key: key, at: date)
    }

    /// Puts a part's lines in the window: the newest one as the detail, and the three
    /// trailing ones under it.
    private mutating func show(key: String, at date: Date) {
        let lines = tails[key]?.lines ?? []
        snapshot.lastLines = lines
        snapshot.detail = AgentTurnLineTail.clipped(lines.last ?? "")
        snapshot.updatedAt = date
    }

    /// Whether a text or reasoning part may take the window over. A part already shown
    /// keeps it; a different one only enters when no tool call is in the window.
    private func canTakeWindow(part key: String) -> Bool {
        currentPartKey == nil || currentPartKey == key || !isToolPhase
    }

    // MARK: Line buffers

    /// Writes whole or streamed text into a part's line buffer.
    private mutating func write(_ text: String, key: String, replacing: Bool) {
        var lines = tails[key] ?? AgentTurnLineTail()
        if replacing {
            lines.replace(with: text)
        } else {
            lines.append(text)
        }
        store(lines, key: key)
    }

    /// A part's line buffer, creating it when the part is new.
    @discardableResult
    private mutating func tail(key: String) -> AgentTurnLineTail {
        if let lines = tails[key] { return lines }
        store(AgentTurnLineTail(), key: key)
        return tails[key] ?? AgentTurnLineTail()
    }

    /// Keeps a part's buffer, dropping the parts the window can no longer come back to.
    /// Most recently written last, so the bound drops the oldest first.
    private mutating func store(_ lines: AgentTurnLineTail, key: String) {
        tails[key] = lines
        tailOrder.removeAll { $0 == key }
        tailOrder.append(key)
        while tailOrder.count > Self.maxTrackedParts, let oldest = tailOrder.first {
            tailOrder.removeFirst()
            tails.removeValue(forKey: oldest)
            toolNames.removeValue(forKey: oldest)
        }
    }

    /// The line buffer a part writes into. v2's step events name the field but not always
    /// the part, so the field stands in for the part id there.
    private static func key(partID: String?, fallback: String) -> String {
        guard let partID, !partID.isEmpty else { return fallback }
        return partID
    }

    // MARK: Session and phase

    /// Follows `sessionID` unless the caller pinned one: the first session to act, then the
    /// newest session that starts working once the one shown has stopped. Switching on
    /// every busy event instead would make the window flip between a parent and its
    /// subagent mid-turn.
    private mutating func adopt(_ sessionID: String?, busy: Bool = false) {
        guard pinnedSessionID == nil, let sessionID, !sessionID.isEmpty else { return }
        guard sessionID != self.sessionID else { return }
        guard self.sessionID == nil || (busy && !isActive) else { return }
        self.sessionID = sessionID
        resetTurn()
        snapshot.phase = .idle
        snapshot.detail = ""
        snapshot.lastLines = []
        snapshot.title = fallbackTitle
    }

    /// Whether an event belongs to the session the window shows. An event that names no
    /// session is taken: it cannot be attributed to another one.
    private func follows(_ sessionID: String?) -> Bool {
        if let pinnedSessionID { return sessionID == nil || sessionID == pinnedSessionID }
        guard let shown = self.sessionID else { return true }
        return sessionID == nil || sessionID == shown
    }

    /// Everything learned about the session the window was showing.
    private mutating func resetTurn() {
        tails.removeAll()
        tailOrder.removeAll()
        toolNames.removeAll()
        currentPartKey = nil
        sessionTitle = nil
    }

    /// Whether the agent is in the middle of a turn.
    private var isActive: Bool {
        switch snapshot.phase {
        case .thinking, .reasoning, .tool, .writing, .waitingForPermission: true
        case .idle, .failed, .done: false
        }
    }

    /// Whether the window is showing something a text or reasoning part must not interrupt.
    private var isToolPhase: Bool {
        switch snapshot.phase {
        case .tool, .waitingForPermission: true
        case .idle, .thinking, .reasoning, .writing, .failed, .done: false
        }
    }
}
