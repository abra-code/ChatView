// Sources/ACP/ACPRemoteTransport.swift
//
// The `acp-remote` transport: ChatView driving an ACP agent that runs somewhere else, over
// the bridge protocol. Ungated - this is the one that runs on iOS.
//
// The shape differs from the stdio transport in exactly one way, and everything else follows
// from it: the connection is not the session. A socket can drop and come back many times
// inside one conversation, and the agent keeps working the whole time. So:
//
//  - A turn is NEVER ended because the socket died. A dropped socket says
//    nothing about a turn that is still running bridge-side; the truth arrives with the
//    replay. The composer is gated by connection state instead.
//  - Every transcript id is derived from the bridge's sequence number, so two
//    devices - and the same device after a restart - render byte-identical ids without any
//    reconciliation protocol.
//  - `lastSeq` advances only AFTER an entry is fully processed, so a reattach
//    asks for exactly what was missed. At-least-once delivery plus idempotent processing.
//
// The reconnect loop lives here rather than in ACPRemoteConnection: a connection object is
// single-use, and this owns the policy for making new ones.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import ChatView

final class ACPRemoteTransport: ChatTransport, @unchecked Sendable {

    let events: AsyncStream<ChatEvent>
    private let eventSink: AsyncStream<ChatEvent>.Continuation
    private let logger: any ChatLogger

    private let url: URL
    private let token: String
    private let sessionSelector: String        // "new" | "latest" | an explicit session id
    private let requestedCwd: String?
    let handshakeTimeout: TimeInterval         // internal so tests can pin the default
    private let configuredResumeAfterSeq: Int?
    private let socketFactory: any ACPRemoteSocketFactory

    private let lock = ChatLock()
    private var connection: ACPRemoteConnection?
    private var sessionID: String?
    private var sessionOptions: [SessionConfigOption] = []
    private var lastSeq = 0
    private var activeTurn: Int?
    private var stopped = false
    private var reconnectTask: Task<Void, Never>?
    private var handshakeGeneration = 0
    /// The bridge's `initialize` result, which carries the AGENT's identity verbatim. Kept so
    /// every sessionInfo reports the real agent rather than a placeholder - a phone has no
    /// other way to learn what it is talking to.
    private var agentIdentity: [String: Any] = [:]

    // Segmentation state, the same shape the stdio transport keeps, but keyed off seqs.
    private var openMessageID: String?
    private var openMessageRole: ChatRole = .agent
    private var openThoughtID: String?

    /// The ids in the transcript. A higher number is a later place.
    private var knownIDs: [String: Int] = [:]
    private var lastPlace = 0
    /// Ends the ids of the items of this session. Every session counts from 1, so without it they could be those of another
    /// session in the same transcript.
    private var idMark = ""
    /// The session the mark is for. It is chosen once, also when a connection is lost before the session is announced.
    private var markedSession: String?
    private var isOwnSession = false   // begun here

    /// What a Stop can be for: a prompt from here, or a turn that another device has begun.
    private final class StopTarget: @unchecked Sendable {   // guarded by `lock`
        let echoKey: String?
        /// The number the bridge has given, once it is known.
        var turn: Int?
        /// The connection the prompt went out on. Nil while it waits here.
        var sentOn: Int?
        /// The socket has it, so the next prompt cannot overtake it.
        var isWritten = false
        var isStopped = false
        /// The prompt has waited for the end of a stopped turn as long as it is to wait.
        var hasWaited = false
        /// The connection the cancel went out on. On another one it is to go out again, as it was perhaps not heard.
        var cancelSentOn: Int?
        /// An earlier Stop, for a turn that has not ended yet.
        var before: StopTarget?

        init(echoKey: String? = nil, turn: Int? = nil) {
            self.echoKey = echoKey
            self.turn = turn
        }
    }

    /// The prompts from here that the bridge has not told of yet, in the order they were written. The echo key comes back
    /// with the number of the turn, also when the answer to the prompt was lost. The chat has the text already, so a
    /// `bridge/user_message` with one of these keys is not shown.
    private var prompts: [StopTarget] = []

    // THE RULE FOR STOP. "session/cancel" names no turn, and the bridge ends whatever runs. So the cancel goes out only
    // when it is known that the turn it is meant for is the one that runs: it waits for the answer to the prompt, or for its
    // `bridge/user_message`, or for the replay after a reconnect. The Stop is dropped when the bridge refuses the prompt,
    // when the prompt has never arrived, and when the turn is over.

    /// What Stop was pressed for, until it is over.
    private var stopTarget: StopTarget?
    /// Whether the cancel is out, on this connection.
    private var isStopSent: Bool {
        isAttached && stopTarget?.cancelSentOn == connectionNumber
    }
    /// What is to go out after the lock is released, as a socket may call back at once.
    private var cancelToSend: (connection: ACPRemoteConnection, sessionID: String)?
    private var answersToGive: [(asker: CheckedContinuation<String?, Never>, optionID: String?)] = []

    /// Counts the connections, to tell them apart.
    private var connectionNumber = 0
    /// The bridge has told this connection what runs, up to `attachedSeq`; what comes with a higher
    /// seq is new, and the rest is replayed.
    private var isAttached = false
    private var attachedSeq = 0
    private var isReplaying = false
    /// The last turn that has begun, which can be told before the answer to the attach has been handled.
    private var lastBegun: (turn: Int, seq: Int)?
    /// Prompts that wait for the end of a turn that the user has stopped. Each looks again when it is woken.
    private var promptWaiters: [CheckedContinuation<Void, Never>] = []
    /// How long a prompt waits for that end once the cancel is out. Then it is sent all the same. The bridge may refuse it,
    /// and the user reads why. Changed by tests.
    var longestStopWait: TimeInterval = 10
    /// The highest turn the bridge has told us ended. `session/prompt` learns its turn number
    /// only from the reply, so a turn that ends before that reply lands would otherwise be
    /// written back into `activeTurn` as though it were live - and a later Stop would target a
    /// turn that is already over.
    private var lastEndedTurn = 0
    /// Set when the bridge refuses us for a reason retrying cannot fix (bad token, unknown
    /// session, ended session). Without it the failure path closed the socket, which looked
    /// like a network drop, which restarted the reconnect loop - retrying a bad token forever.
    private var abandoned = false
    /// After an attach, the replay is complete once `lastSeq` reaches this. Used to emit the
    /// quiet-attach checkpoint at the right moment rather than before the replay arrives.
    private var quietCheckpointTarget: Int?

    /// Answers the user has given, keyed by requestKey, kept until the bridge confirms the
    /// resolution. This is what survives a socket that dropped between the tap and the send:
    /// the bridge re-issues unanswered requests after a reattach, and the held answer settles
    /// them without asking the user twice.
    private var permissionAnswers: [String: String?] = [:]
    /// The requests that wait for the user. The bridge re-issues the same requestKey to every connection that attaches
    /// while it is unanswered, and each re-issue is its own JSON-RPC request needing its own response.
    private struct Asker {
        let request: PermissionRequest
        let update: ToolCallUpdate?
        var waiters: [CheckedContinuation<String?, Never>] = []
    }
    private var askers: [Asker] = []
    /// requestKeys whose gate the store has been given. A re-issue after a reconnect must not
    /// emit a second `.permissionRequest` for a prompt the user is already looking at: the
    /// card would begin anew.
    private var shownPermissionKeys: Set<String> = []
    private static let permissionAnswerMemory = 64

    var capabilities: ChatTransportCapabilities {
        ChatTransportCapabilities(reportsConnectionState: true)
    }

    // MARK: - Init and config validation

    init(config: ChatTransportConfig,
         logger: any ChatLogger,
         socketFactory: any ACPRemoteSocketFactory) throws {
        self.logger = logger
        self.socketFactory = socketFactory

        let settings = config.settings
        guard let rawURL = settings["url"] as? String, !rawURL.isEmpty else {
            throw ACPRemoteError(code: nil, message: "the acp-remote transport requires a 'url' setting")
        }
        // The errors do not show the address: it can hold a password or a key.
        guard let parsed = URL(string: rawURL), let scheme = parsed.scheme?.lowercased() else {
            throw ACPRemoteError(code: nil, message: "the acp-remote url cannot be read; it has to look like wss://host:8737/acp")
        }
        guard scheme == "ws" || scheme == "wss" else {
            throw ACPRemoteError(code: nil, message: "the acp-remote url must start with ws:// or wss://")
        }
        let allowInsecure = ChatHostValue.flag(settings["allowInsecure"]) ?? false
        if scheme == "ws", !allowInsecure, !ChatHost.isPrivate(parsed.host ?? "") {
            // Cleartext to a public host would put a token that is remote code execution on
            // the wire. Refuse at construction, the way `acp` refuses a missing command.
            throw ACPRemoteError(code: nil, message: "refusing ws:// to the non-private host "
                                 + "'\(parsed.host ?? "")'; use wss:// or set allowInsecure")
        }
        self.url = parsed
        self.token = (settings["token"] as? String) ?? ""
        self.sessionSelector = (settings["session"] as? String) ?? "new"
        self.requestedCwd = settings["cwd"] as? String
        self.handshakeTimeout = Self.clampedTimeout(settings["handshakeTimeoutSeconds"], default: 15)

        // The cold-launch cursor. Only meaningful against the session id it was
        // minted for: with "new" or "latest" there is nothing for it to line up with, and a
        // cursor applied to the wrong session silently skips that session's history.
        if let raw = settings["resumeAfterSeq"] {
            let value = ChatHostValue.int(raw)
            if sessionSelector == "new" || sessionSelector == "latest" {
                logger.log("acp-remote: ignoring resumeAfterSeq with session '\(sessionSelector)'; "
                           + "a checkpoint only means something against an explicit session id", .warning)
                self.configuredResumeAfterSeq = nil
            } else if let value, value >= 0 {
                self.configuredResumeAfterSeq = value
            } else {
                logger.log("acp-remote: ignoring a non-numeric or negative resumeAfterSeq", .warning)
                self.configuredResumeAfterSeq = nil
            }
        } else {
            self.configuredResumeAfterSeq = nil
        }

        var captured: AsyncStream<ChatEvent>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .unbounded) { captured = $0 }
        self.eventSink = captured

        if let resume = configuredResumeAfterSeq {
            lastSeq = resume
        }
    }

    private static func clampedTimeout(_ raw: Any?, default fallback: TimeInterval) -> TimeInterval {
        guard let seconds = ChatHostValue.double(raw) else {
            return fallback
        }
        guard seconds.isFinite, seconds > 0 else {
            return 0      // 0 or a nonsense value means "no watchdog", matching acp's startupTimeout
        }
        return min(seconds, 86_400)
    }

    // MARK: - Lifecycle

    func start() async {
        eventSink.yield(.connectionStateChanged(.connecting))
        await connectOnce(isReconnect: false)
    }

    func stop() async {
        let (task, existing): (Task<Void, Never>?, ACPRemoteConnection?) = lock.withLock {
            stopped = true
            let task = reconnectTask
            reconnectTask = nil
            let connection = self.connection
            self.connection = nil
            return (task, connection)
        }
        task?.cancel()
        existing?.close()
        // A continuation that is never resumed is a hard runtime error, so teardown has to drain them.
        update {
            for asker in askers {
                answersToGive += asker.waiters.map { ($0, nil) }
            }
            askers.removeAll()
            wakePrompts()
        }
        eventSink.finish()
    }

    /// Changes the state with the lock held, and then sends what the change has brought up. Events can be told inside, which
    /// keeps them in the order of the changes.
    private func update(_ change: () -> Void) {
        let (cancel, answers) = lock.withLock {
            change()
            defer {
                cancelToSend = nil
                answersToGive.removeAll()
            }
            return (cancelToSend, answersToGive)
        }
        cancel?.connection.notify("session/cancel", ["sessionId": cancel?.sessionID ?? ""])
        for (asker, optionID) in answers {
            asker.resume(returning: optionID)
        }
    }

    // MARK: - Connect / reconnect

    private func connectOnce(isReconnect: Bool) async {
        if lock.withLock({ stopped }) {
            return
        }
        let connection = ACPRemoteConnection(
            logger: logger,
            onNotification: { [weak self] method, params in
                self?.handleNotification(method: method, params: params)
            },
            onRequest: { [weak self] method, params in
                await self?.handleBridgeRequest(method: method, params: params)
            },
            onOpen: {},
            onClose: { [weak self] error in
                self?.handleSocketClosed(error: error)
            })
        lock.withLock {
            self.connection = connection
            connectionNumber += 1
        }

        var headers = ["Authorization": "Bearer \(token)"]
        if token.isEmpty {
            headers.removeValue(forKey: "Authorization")
        }
        connection.attach(socket: socketFactory.makeSocket(url: url, headers: headers, delegate: connection))

        // The watchdog closes the CONNECTION, it does not race the request. Racing an
        // await against a timeout in a task group deadlocks - this was proven painfully in the
        // stdio transport and the same reasoning applies verbatim to a socket.
        let generation = lock.withLock { () -> Int in
            handshakeGeneration += 1
            return handshakeGeneration
        }
        if handshakeTimeout > 0 {
            let limit = handshakeTimeout
            Task { [weak self, weak connection] in
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                guard let self, self.lock.withLock({ self.handshakeGeneration == generation }) else {
                    return
                }
                self.logger.log("acp-remote: no handshake within \(Self.secondsText(limit)); closing the socket", .warning)
                connection?.close(error: ACPRemoteError(code: nil, message:
                    "The agent bridge did not respond within \(Self.secondsText(limit))"))
            }
        }

        do {
            let handshake: [String: Any]
            do {
                handshake = try await connection.request("initialize", [
                    "protocolVersion": 1,
                    "bridgeToken": token,
                    "clientInfo": ["name": "ChatView", "title": "ChatView", "version": "0.3.0"],
                ])
            } catch let error as ACPRemoteError where error.code == ACPRemoteError.tokenRefusedCode {
                // Later the same code can come from the agent, when nobody has signed in to it.
                throw ACPRemoteError.tokenRefused
            }
            lock.withLock { agentIdentity = handshake }
            try await establishSession(on: connection, isReconnect: isReconnect)
            // Only now is the handshake done; retire the watchdog so a later slow turn is not
            // mistaken for a failed connect.
            lock.withLock { handshakeGeneration += 1 }
            eventSink.yield(.connectionStateChanged(.connected))
        } catch {
            lock.withLock { handshakeGeneration += 1 }
            let message = (error as? ACPRemoteError)?.message ?? "\(error)"
            // Codes the bridge uses for "this will never work": a bad token, a session that
            // does not exist, a session that has ended. Latch so the close below is not mistaken
            // for a network drop and answered with a reconnect loop.
            let isHopeless: Bool = lock.withLock {
                if let code = (error as? ACPRemoteError)?.code, [ACPRemoteError.tokenRefusedCode, -32001, -32002].contains(code) {
                    abandoned = true
                }
                return abandoned
            }
            if isReconnect, !isHopeless {
                // A failed reconnect is not terminal: the loop keeps trying, and the composer
                // stays gated by the connection state in the meantime.
                logger.log("acp-remote: reconnect attempt failed: \(message)", .warning)
                connection.close()
                return
            }
            eventSink.yield(.error(message: message, recoverable: false))
            eventSink.yield(.connectionStateChanged(.offline))
            connection.close()
        }
    }

    /// Creates or attaches to the session, in the order attaching requires: the session is
    /// announced BEFORE any replayed event, so the store leaves its unconfigured state first.
    private func establishSession(on connection: ACPRemoteConnection, isReconnect: Bool) async throws {
        let known = lock.withLock { sessionID }

        if let known {
            try await attach(sessionID: known, on: connection, resumed: true)
            return
        }

        switch sessionSelector {
        case "new":
            try await createSession(on: connection)

        case "latest":
            let listing = try await connection.request("bridge/sessions", [:])
            let rows = (listing["sessions"] as? [[String: Any]]) ?? []
            let preferred = rows.first { ($0["state"] as? String) == "live" } ?? rows.first
            guard let target = preferred?["sessionId"] as? String else {
                // No session to resume is not an error; it means this is a first run.
                logger.log("acp-remote: no existing session to resume; creating one", .info)
                try await createSession(on: connection)
                return
            }
            try await attach(sessionID: target, on: connection, resumed: isReconnect)

        default:
            try await attach(sessionID: sessionSelector, on: connection, resumed: isReconnect)
        }
    }

    private func createSession(on connection: ACPRemoteConnection) async throws {
        var params: [String: Any] = [:]
        if let requestedCwd {
            params["cwd"] = requestedCwd
        }
        let result = try await connection.request("session/new", params)
        guard let newID = result["sessionId"] as? String else {
            throw ACPRemoteError(code: nil, message: "the agent bridge returned no sessionId")
        }
        let options = ACPWire.parseConfigOptions(result)
        lock.withLock {
            isOwnSession = true
            idMark = knownIDs.keys.contains { Self.mark(of: $0) != nil } ? "-\(newID)" : ""
            markedSession = newID
            sessionID = newID
            sessionOptions = options
            isAttached = true
        }
        eventSink.yield(.sessionReady(sessionID: newID, configOptions: options))
        eventSink.yield(.sessionInfo(makeSessionInfo(sessionID: newID, resumed: false)))
    }

    private func attach(sessionID target: String, on connection: ACPRemoteConnection, resumed: Bool) async throws {
        let cursor = lock.withLock { () -> Int in
            if markedSession != target {
                idMark = markInTranscript(of: target)
                markedSession = target
            }
            return lastSeq
        }
        var result = try await connection.request("bridge/attach", [
            "sessionId": target,
            "afterSeq": cursor,
        ])

        // A cursor minted against a DIFFERENT session would silently skip this session's history
        // up to that number. Zeroing lastSeq is not enough - the attach that used the bad cursor
        // has already gone out - so ATTACH AGAIN from the beginning and use that result.
        if let echoed = result["sessionId"] as? String, echoed != target, cursor > 0 {
            logger.log("acp-remote: the bridge attached '\(echoed)' but '\(target)' was requested; "
                       + "re-attaching and replaying from the beginning", .warning)
            lock.withLock { lastSeq = 0 }
            result = try await connection.request("bridge/attach", [
                "sessionId": target,
                "afterSeq": 0,
            ])
        }

        let options = (result["configOptions"] as? [[String: Any]]).map { raw in
            ACPWire.parseConfigOptions(["configOptions": raw])
        } ?? []
        let turn = ChatHostValue.wholeNumber(result["activeTurn"])
        let latest = ChatHostValue.wholeNumber(result["latestSeq"]) ?? 0
        lock.withLock {
            sessionID = target
            isAttached = true
            attachedSeq = latest
            isReplaying = true
            if !options.isEmpty {
                sessionOptions = options
            }
            // The messages after this answer may have been handled by now.
            activeTurn = nil
            if let turn {
                turnBegins(turn)
            }
            if let lastBegun, lastBegun.seq > latest {
                turnBegins(lastBegun.turn)
            }
        }

        eventSink.yield(.sessionReady(sessionID: target, configOptions: options))
        eventSink.yield(.sessionInfo(makeSessionInfo(sessionID: target, resumed: resumed)))

        if (result["state"] as? String) == "ended" {
            let reason = (result["endedReason"] as? String) ?? "the session ended"
            // The transcript still replays after this; the error only says it cannot be
            // continued. Emitted after sessionReady so the store is configured first.
            eventSink.yield(.error(message: "The remote agent session has ended (\(reason))", recoverable: false))
        }

        update {
            settleStop()
            lookForReplayEnd()
        }

        // A quiet attach is a checkpoint moment - but only ONCE THE REPLAY HAS ARRIVED. The
        // attach result returns before its replayed notifications, so checkpointing here would
        // hand the host a cursor describing the state before the catch-up it is about to
        // render. Arm a target instead, and fire when lastSeq reaches the tail the bridge just
        // told us about.
        if turn == nil {
            let reached: Bool = lock.withLock {
                if lastSeq >= latest {
                    quietCheckpointTarget = nil
                    return true
                }
                quietCheckpointTarget = latest
                return false
            }
            if reached {
                emitCheckpointIfPossible()
            }
        } else {
            lock.withLock { quietCheckpointTarget = nil }
        }
    }

    private func handleSocketClosed(error: (any Error)?) {
        var shouldReconnect = false
        update {
            // The bridge has not let us in, which connectOnce reports.
            if !isAttached, (error as? ACPRemoteError)?.code == ACPRemoteError.tokenRefusedCode {
                abandoned = true
            }
            connection = nil
            isAttached = false
            wakePrompts()
            // The bridge asks again what nobody has seen, unless it is settled by then.
            for asker in askers where !shownPermissionKeys.contains(asker.request.id) {
                answersToGive += asker.waiters.map { ($0, nil) }
            }
            askers.removeAll { !shownPermissionKeys.contains($0.request.id) }
            shouldReconnect = !stopped && !abandoned
        }
        guard shouldReconnect else {
            return
        }
        // The socket dying says NOTHING about the turn, which is still running bridge-side.
        // Never synthesize a turn end here - the composer is gated by connection state and the
        // truth arrives with the replay.
        eventSink.yield(.connectionStateChanged(.reconnecting))
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        let alreadyRunning: Bool = lock.withLock {
            if stopped || reconnectTask != nil {
                return true
            }
            return false
        }
        if alreadyRunning {
            return
        }
        let task = Task { [weak self] in
            var attempt = 0
            while let self, !self.lock.withLock({ self.stopped }) {
                let base = min(Double(1 << min(attempt, 6)) * 0.5, 30.0)
                let jitter = Double.random(in: 0.8...1.2)
                try? await Task.sleep(nanoseconds: UInt64(base * jitter * 1_000_000_000))
                if Task.isCancelled || self.lock.withLock({ self.stopped }) {
                    return
                }
                await self.connectOnce(isReconnect: true)
                // ONE acquisition for the check and the retirement. Split in two, a socket that
                // drops in the gap sees this task still latched, declines to schedule a new loop,
                // and is then followed by the clear below - leaving the transport reconnecting
                // forever with nothing running to reconnect it.
                let settled: Bool = self.lock.withLock {
                    if self.connection != nil || self.abandoned {
                        self.reconnectTask = nil
                        return true
                    }
                    return false
                }
                if settled {
                    return
                }
                attempt += 1
            }
        }
        lock.withLock { reconnectTask = task }
    }

    // MARK: - Commands

    func send(_ command: ChatCommand) async {
        switch command {
        case .prompt(let text):
            await sendPrompt(text)
        case .cancel:
            cancel()
        case .permissionResponse(let requestID, let optionID):
            answerPermission(requestKey: requestID, optionID: optionID)
        case .setConfigOption(let optionID, let value):
            await setConfigOption(optionID: optionID, value: value)
        default:
            break
        }
    }

    private func sendPrompt(_ text: String) async {
        let echoKey = UUID().uuidString
        let prompt = StopTarget(echoKey: echoKey)
        lock.withLock { prompts.append(prompt) }
        await waitForStop(prompt)
        let (isTakenBack, connection, session) = lock.withLock { () -> (Bool, ACPRemoteConnection?, String?) in
            guard !prompt.isStopped else {
                return (true, nil, nil)
            }
            guard isAttached, let connection, !connection.isClosed else {
                prompts.removeAll { $0 === prompt }
                return (false, nil, nil)
            }
            prompt.sentOn = connectionNumber
            return (false, connection, sessionID)
        }
        if isTakenBack {
            return
        }
        guard let connection, let session else {
            update { wakePrompts() }
            // Never queue a prompt: one firing after minutes of reconnect surprises the user,
            // and the composer is connection-gated anyway.
            eventSink.yield(.error(message: "Not connected to the agent bridge; message not sent",
                                   recoverable: true))
            return
        }
        do {
            let result = try await connection.request("session/prompt", [
                "sessionId": session,
                "prompt": [["type": "text", "text": text]],
                "echoKey": echoKey,
            ], onSent: { letTheNextGo(after: prompt) })
            guard let turn = ChatHostValue.wholeNumber(result["turn"]) else {
                return
            }
            update {
                prompt.turn = turn
                if turn <= lastEndedTurn {
                    prompts.removeAll { $0 === prompt }
                } else if isAttached, prompt.sentOn == connectionNumber {
                    turnBegins(turn)
                }
                settleStop()
            }
        } catch {
            let failure = error as? ACPRemoteError
            let message = failure?.message ?? "\(error)"
            letTheNextGo(after: prompt)
            update {
                if failure?.code != nil || failure?.isNotSent == true {   // refused: there is no turn
                    prompts.removeAll { $0 === prompt }
                    eventSink.yield(.error(message: message, recoverable: true))
                    if stopTarget === prompt {
                        forgetStop()
                    }
                } else if !prompt.isStopped {
                    // The connection was lost. The bridge may have the prompt all the same, which the replay tells.
                    eventSink.yield(.error(message: message, recoverable: true))
                }
            }
        }
    }

    private func letTheNextGo(after prompt: StopTarget) {
        update {
            prompt.isWritten = true
            wakePrompts()
        }
    }

    // MARK: - Stop

    private func cancel() {
        update {
            let prompt = prompts.last
            // The turn that runs is not that of the prompt, and its questions are not ended by this Stop.
            let isOthers = prompt != nil && prompt?.turn == nil && activeTurn != nil
            if !isOthers {
                endOpenPermissions()
            }
            if let prompt, prompt.sentOn == nil {
                takeBackPrompts()
                if isOthers {
                    showPermissionsAgain()
                }
                return
            }
            guard let target = prompt ?? activeTurn.map({ StopTarget(turn: $0) }) else {
                return
            }
            target.isStopped = true
            // The cancel is out already. Another could end the turn that begins after this one.
            if isStopSent, let turn = target.turn, stopTarget?.turn == turn {
                return
            }
            if isOthers, stopTarget !== target {
                target.before = stopTarget
            }
            stopTarget = target
            settleStop()
        }
    }

    // The functions from here to `endOpenPermissions` are to be called in `update`.

    /// Those that wait, which are not sent any more. All of them: the others would begin a turn after the Stop.
    private func takeBackPrompts() {
        for prompt in prompts where prompt.sentOn == nil {
            prompt.isStopped = true
            endPrompt(prompt)
        }
        prompts.removeAll { $0.sentOn == nil }
        wakePrompts()
    }

    /// Tells the chat that a stopped prompt has no turn.
    private func endPrompt(_ prompt: StopTarget) {
        eventSink.yield(.messageEnd(itemID: "acpr-prompt-\(prompt.echoKey ?? "")", stopReason: "cancelled"))
    }

    /// Told twice for a prompt from here, and in any order with its end.
    private func turnBegins(_ turn: Int) {
        if turn > lastEndedTurn {
            activeTurn = max(activeTurn ?? 0, turn)
        }
    }

    /// Sends the cancel if it is known that the stopped turn runs, and forgets the Stop if it is known that it does not.
    private func settleStop() {
        guard let target = stopTarget, !isStopSent, isAttached, let connection, let sessionID else {
            return
        }
        if target.turn == nil, target.sentOn == connectionNumber || isReplaying {
            return   // the bridge has not said yet whether it takes the prompt, and another turn can run
        }
        guard let turn = target.turn, turn == activeTurn else {
            forgetStop()
            return
        }
        cancelToSend = (connection, sessionID)
        target.cancelSentOn = connectionNumber
        stopIsSent()
    }

    private func stopIsSent() {
        wakePrompts()   // from now on they wait for a limited time
        for asker in askers {
            decidePermission(asker.request.id)
        }
    }

    private func forgetStop() {
        let before = stopTarget?.before
        stopTarget?.before = nil
        if let before, before.turn != nil, before.turn == activeTurn {   // that one is to end still
            stopTarget = before
            if isStopSent {
                stopIsSent()   // another cancel could end the turn that begins after this one
            } else {
                settleStop()
            }
            return
        }
        stopTarget = nil
        wakePrompts()
        showPermissionsAgain()
    }

    /// At the end of the replay, everything that happened before the reconnect has come. A prompt that is not in it has never
    /// arrived.
    private func lookForReplayEnd() {
        guard isReplaying, isAttached, lastSeq >= attachedSeq else {
            return
        }
        isReplaying = false
        let lost = prompts.filter { $0.sentOn != nil && $0.sentOn != connectionNumber && $0.turn == nil }
        prompts.removeAll { prompt in lost.contains { $0 === prompt } }
        for prompt in lost where prompt.isStopped {   // the others got an error when the connection was lost
            endPrompt(prompt)
        }
        settleStop()
    }

    /// The bridge refuses a prompt while a turn runs. The chat can have one all the same: an error, as of a lost connection,
    /// frees its composer. So a prompt after a Stop waits for the end of the stopped turn, for a limited time once the cancel
    /// is out. Before that it never goes out, as the cancel would end its turn. Another Stop and a lost connection end the
    /// wait.
    private func waitForStop(_ prompt: StopTarget) async {
        var limit: Task<Void, Never>?
        while true {
            let (isHeld, isLimited) = lock.withLock { (self.isHeld(prompt), isStopSent) }
            if !isHeld {
                break
            }
            if isLimited, limit == nil {
                limit = Task { [weak self, longestStopWait] in
                    try? await Task.sleep(nanoseconds: UInt64(longestStopWait * 1_000_000_000))
                    if !Task.isCancelled {
                        self?.update {
                            prompt.hasWaited = true
                            self?.wakePrompts()
                        }
                    }
                }
            }
            await withCheckedContinuation { continuation in
                let waits = lock.withLock { () -> Bool in
                    guard self.isHeld(prompt), isStopSent == isLimited else {
                        return false
                    }
                    promptWaiters.append(continuation)
                    return true
                }
                if !waits {
                    continuation.resume()
                }
            }
        }
        limit?.cancel()
    }

    private func isHeld(_ prompt: StopTarget) -> Bool {
        guard connection != nil, !stopped, !prompt.isStopped else {
            return false
        }
        if let first = prompts.first(where: { !$0.isWritten }), first !== prompt {
            return true   // in the order they were written
        }
        return stopTarget != nil && !(isStopSent && prompt.hasWaited)
    }

    private func wakePrompts() {
        promptWaiters.forEach { $0.resume() }
        promptWaiters.removeAll()
    }

    // MARK: - Permission requests

    /// Answers the request if the answer is known, and asks the user otherwise.
    private func decidePermission(_ key: String) {
        guard let asker = askers.first(where: { $0.request.id == key }), stopTarget == nil || isStopSent else {
            return   // or until it is known whether the turn of the request is to end
        }
        if stopTarget != nil, permissionAnswers[key] == nil {
            remember(key, nil)   // it is, and nobody is asked any more
        }
        if let answer = permissionAnswers[key] {
            release(key, answer)
        } else if shownPermissionKeys.insert(key).inserted {
            // What the request says about the call goes onto its card first, so the card has the
            // input to show while it waits.
            if let update = asker.update {
                eventSink.yield(.toolCallUpdate(update))
            }
            eventSink.yield(.permissionRequest(asker.request))
        }
    }

    /// The chat drops all questions when Stop is pressed. Those of a turn that goes on come back.
    private func showPermissionsAgain() {
        for key in askers.map(\.request.id) {
            shownPermissionKeys.remove(key)
            decidePermission(key)
        }
    }

    /// Kept until the bridge confirms it: the socket may be dead already, and the bridge asks again after a reattach.
    private func remember(_ key: String, _ optionID: String?) {
        permissionAnswers.updateValue(optionID, forKey: key)
        if permissionAnswers.count > Self.permissionAnswerMemory, let other = permissionAnswers.keys.first(where: { $0 != key }) {
            permissionAnswers.removeValue(forKey: other)
        }
    }

    private func release(_ key: String, _ optionID: String?) {
        for asker in askers where asker.request.id == key {
            answersToGive += asker.waiters.map { ($0, optionID) }
        }
        askers.removeAll { $0.request.id == key }
    }

    /// Answers each request that the bridge has not settled as cancelled, as the chat has dropped
    /// them all. Also one with an answer that waits for a reconnect: the bridge asks again as soon
    /// as the client is back, which is before it hears of the cancel, and an "allow" would run the
    /// call in a turn that the user has ended.
    /// The event is for a request that reached the chat only after the Stop: its card has to go too.
    private func endOpenPermissions() {
        for key in shownPermissionKeys {
            remember(key, nil)
            release(key, nil)
            eventSink.yield(.permissionResolved(requestID: key))
        }
    }

    /// The user's answer does not replace one that is recorded, as the bridge takes the first: an "allow" from a card that
    /// reached the chat after the Stop would otherwise undo the cancel, and go out after a reconnect. While it is not known
    /// whether a Stop ends the turn, an answer is ignored: if the turn goes on, the user is asked again.
    private func answerPermission(requestKey: String, optionID: String?) {
        update {
            guard permissionAnswers[requestKey] == nil, stopTarget == nil || isStopSent else {
                return
            }
            remember(requestKey, optionID)
            release(requestKey, optionID)
        }
    }

    private func setConfigOption(optionID: String, value: String) async {
        let (connection, session) = lock.withLock { (self.connection, self.sessionID) }
        guard let connection, let session, !connection.isClosed else {
            return
        }
        do {
            let result = try await connection.request("session/set_config_option", [
                "sessionId": session,
                "configId": optionID,
                "type": "select",
                "value": value,
            ])
            let refreshed = ACPWire.parseConfigOptions(result)
            if !refreshed.isEmpty {
                lock.withLock { sessionOptions = refreshed }
                eventSink.yield(.configOptionsChanged(refreshed))
            }
        } catch {
            logger.log("acp-remote: set_config_option failed: \(error)", .warning)
        }
    }

    // MARK: - Inbound

    private func handleBridgeRequest(method: String, params: [String: Any]) async -> [String: Any]? {
        guard method == "session/request_permission",
              let requestKey = params["requestKey"] as? String else {
            return nil
        }

        let request = Self.parsePermissionRequest(params, requestKey: requestKey)
        let toolCallUpdate = ACPWire.permissionToolCallUpdate(params["toolCall"] as? [String: Any])
        let choice: String? = await withCheckedContinuation { continuation in
            update {
                guard !stopped else {
                    answersToGive.append((continuation, nil))
                    return
                }
                if let index = askers.firstIndex(where: { $0.request.id == requestKey }) {
                    askers[index].waiters.append(continuation)   // asked again, and the card stays
                } else {
                    askers.append(Asker(request: request, update: toolCallUpdate, waiters: [continuation]))
                }
                decidePermission(requestKey)
            }
        }
        return Self.permissionOutcome(optionID: choice)
    }

    /// Builds the identity event from the bridge's cached `initialize` result. `agentPid` is
    /// deliberately nil: the agent's pid is a fact about the BRIDGE host, and a remote client
    /// has no business acting on it.
    private func makeSessionInfo(sessionID: String, resumed: Bool) -> AgentSessionInfo {
        let identity = lock.withLock { agentIdentity }
        let info = identity["agentInfo"] as? [String: Any]
        let capabilities = identity["agentCapabilities"] as? [String: Any]
        return AgentSessionInfo(sessionId: sessionID,
                                agentName: info?["name"] as? String,
                                agentVersion: info?["version"] as? String,
                                protocolVersion: ChatHostValue.wholeNumber(identity["protocolVersion"]),
                                agentPid: nil,
                                canLoadSession: ChatHostValue.flag(capabilities?["loadSession"]) ?? false,
                                canPrime: ChatHostValue.flag(capabilities?["sessionPrime"]) ?? false,
                                resumed: resumed)
    }

    private static func permissionOutcome(optionID: String?) -> [String: Any] {
        if let optionID {
            return ["outcome": ["outcome": "selected", "optionId": optionID]]
        }
        return ["outcome": ["outcome": "cancelled"]]
    }

    private static func parsePermissionRequest(_ params: [String: Any], requestKey: String) -> PermissionRequest {
        let toolCall = params["toolCall"] as? [String: Any]
        let options = (params["options"] as? [[String: Any]] ?? []).compactMap { option -> PermissionRequest.Option? in
            guard let id = option["optionId"] as? String else {
                return nil
            }
            return PermissionRequest.Option(id: id,
                                            name: (option["name"] as? String) ?? id,
                                            kind: (option["kind"] as? String)
                                                .flatMap(PermissionRequest.Option.Kind.init(rawValue:)) ?? .allowOnce)
        }
        // The id IS the requestKey, so the gate keeps its identity across reconnects and across
        // devices - that is what lets the bridge re-issue the same request after a reattach.
        return PermissionRequest(id: requestKey,
                                 toolCallID: toolCall?["toolCallId"] as? String,
                                 title: (toolCall?["title"] as? String) ?? "Allow this action?",
                                 options: options)
    }

    private func handleNotification(method: String, params: [String: Any]) {
        guard let seq = ChatHostValue.wholeNumber(params["seq"]) else {
            logger.log("acp-remote: dropping '\(method)' with no seq", .warning)
            return
        }
        // Process first, advance lastSeq after. A cursor ahead of what was processed loses
        // content on the next attach.
        let alreadySeen: Bool = lock.withLock { seq <= lastSeq }
        if alreadySeen {
            return
        }

        switch method {
        case "session/update":
            routeSessionUpdate((params["update"] as? [String: Any]) ?? [:], seq: seq)
        case "bridge/user_message":
            routeUserMessage(params, seq: seq)
        case "bridge/turn_ended":
            routeTurnEnded(params, seq: seq)
        case "bridge/permission_resolved":
            routePermissionResolved(params)
        case "bridge/session_ended":
            routeSessionEnded(params)
        default:
            logger.log("acp-remote: ignoring unknown notification '\(method)'", .info)
        }

        let quietTargetReached: Bool = lock.withLock {
            lastSeq = max(lastSeq, seq)
            guard let target = quietCheckpointTarget, lastSeq >= target, activeTurn == nil else {
                return false
            }
            quietCheckpointTarget = nil
            return true
        }
        update {
            settleStop()
            lookForReplayEnd()
        }
        if quietTargetReached {
            emitCheckpointIfPossible()
        }

        if method == "bridge/turn_ended" {
            // A turn boundary is the only moment the transcript is quiescent, which is what
            // makes the cursor and the host's stored entries describe the same instant.
            emitCheckpointIfPossible()
        }
    }

    private func routeSessionUpdate(_ update: [String: Any], seq: Int) {
        switch update["sessionUpdate"] as? String {
        case "agent_message_chunk":
            appendMessageChunk(ACPWire.contentText(update["content"]), role: .agent, seq: seq)
        case "user_message_chunk":
            appendMessageChunk(ACPWire.contentText(update["content"]), role: .local, seq: seq)
        case "agent_thought_chunk":
            appendThoughtChunk(ACPWire.contentText(update["content"]), seq: seq)
        case "tool_call":
            finalizeOpenItems()
            eventSink.yield(.toolCall(ACPWire.parseToolCall(update)))
        case "tool_call_update":
            eventSink.yield(.toolCallUpdate(ACPWire.parseToolCallUpdate(update)))
        case "plan":
            eventSink.yield(.plan(ACPWire.parsePlan(update)))
        case "usage_update":
            if let usage = ACPWire.parseUsage(update) {
                eventSink.yield(.usage(usage))
            }
        case "current_mode_update":
            if let mode = update["currentModeId"] as? String {
                eventSink.yield(.currentModeChanged(modeID: mode))
            }
        case "available_commands_update":
            eventSink.yield(.commandsAvailable(ACPWire.parseCommands(update)))
        default:
            logger.log("acp-remote: ignoring unknown session/update kind", .info)
        }
    }

    private func routeUserMessage(_ params: [String: Any], seq: Int) {
        let echoKey = (params["echoKey"] as? String) ?? ""
        let isOurs: Bool = lock.withLock {
            let index = prompts.firstIndex { $0.echoKey == echoKey }
            if let turn = ChatHostValue.wholeNumber(params["turn"]) {
                if let index {
                    prompts[index].turn = turn
                }
                lastBegun = (turn, seq)
                // Of a replayed one the attach has said whether its turn still runs: the end can come later in the replay.
                if !isAttached || seq > attachedSeq {
                    turnBegins(turn)
                }
            }
            guard let index else {
                return false
            }
            prompts.remove(at: index)
            return true
        }
        if isOurs {
            // Our own send; the store already appended it optimistically.
            return
        }
        let text = (params["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
            .joined(separator: "\n\n")
        guard !text.isEmpty else {
            return
        }
        finalizeOpenItems()
        let id = lock.withLock { itemID("m", seq) }
        eventSink.yield(.messageStart(itemID: id, role: .local))
        eventSink.yield(.messageDelta(itemID: id, text: text))
        eventSink.yield(.messageEnd(itemID: id, stopReason: nil))
    }

    private func routeTurnEnded(_ params: [String: Any], seq: Int) {
        let stopReason = (params["stopReason"] as? String) ?? "end_turn"
        update {
            let ended = ChatHostValue.wholeNumber(params["turn"]) ?? activeTurn ?? lastEndedTurn
            lastEndedTurn = max(lastEndedTurn, ended)
            if let running = activeTurn, running <= ended {   // the replay has the ends of earlier turns
                activeTurn = nil
            }
            prompts.removeAll { ($0.turn ?? .max) <= ended }
            // The terminal messageEnd is what clears the store's streaming flag and its pending
            // permissions, so it must be emitted for every turn - with an open bubble if there is
            // one, and against a synthetic id if the turn produced nothing.
            let id = openMessageID ?? "acpr-turn-\(seq)\(idMark)"
            openMessageID = nil
            openThoughtID = nil
            eventSink.yield(.messageEnd(itemID: id, stopReason: stopReason))
            if let turn = stopTarget?.turn, turn <= ended {
                forgetStop()
            }
        }
    }

    private func routePermissionResolved(_ params: [String: Any]) {
        guard let requestKey = params["requestKey"] as? String else {
            return
        }
        // Somebody else settled it (another device, or the bridge's timeout). Unpark every
        // request handler still waiting on this key, and clear the gate in the store.
        update {
            permissionAnswers.removeValue(forKey: requestKey)
            shownPermissionKeys.remove(requestKey)
            release(requestKey, nil)
            eventSink.yield(.permissionResolved(requestID: requestKey))
        }
        if (params["outcome"] as? String) == "timeout" {
            eventSink.yield(.system(text: "The permission request timed out and was declined"))
        }
    }

    private func routeSessionEnded(_ params: [String: Any]) {
        finalizeOpenItems()
        let reason = (params["reason"] as? String) ?? "unknown"
        eventSink.yield(.error(message: "The remote agent session has ended (\(reason))", recoverable: false))
    }

    // MARK: - Segmentation (ids derived from seq)

    private func appendMessageChunk(_ text: String, role: ChatRole, seq: Int) {
        guard !text.isEmpty else {
            return
        }
        // A whitespace-only chunk never OPENS a bubble (it may extend one) - carried over from
        // the stdio transport, where agents emit leading whitespace before real content.
        let existing: String? = lock.withLock { openMessageID }
        if existing == nil, text.trimmingWhitespaceAndNewlines().isEmpty {
            return
        }
        if lock.withLock({ openThoughtID != nil }) {
            lock.withLock { openThoughtID = nil }
        }
        let (id, isNew, replaced): (String, Bool, String?) = lock.withLock {
            if let openMessageID, openMessageRole == role {
                return (openMessageID, false, nil)
            }
            let previous = openMessageID
            let minted = itemID("m", seq)
            openMessageID = minted
            openMessageRole = role
            return (minted, true, previous)
        }
        // A role switch mid-turn (agent chunk then user chunk) must CLOSE the bubble it
        // replaces. Leaving it open keeps the store streaming that item until the turn ends,
        // and the turn-end only closes the newest id. The stdio transport does the same.
        if let replaced {
            eventSink.yield(.messageEnd(itemID: replaced, stopReason: nil))
        }
        if isNew {
            eventSink.yield(.messageStart(itemID: id, role: role))
        }
        eventSink.yield(.messageDelta(itemID: id, text: text))
    }

    private func appendThoughtChunk(_ text: String, seq: Int) {
        guard !text.isEmpty else {
            return
        }
        let openMessage: String? = lock.withLock {
            let id = openMessageID
            openMessageID = nil
            return id
        }
        if let openMessage {
            eventSink.yield(.messageEnd(itemID: openMessage, stopReason: nil))
        }
        let id: String = lock.withLock {
            if let openThoughtID {
                return openThoughtID
            }
            let minted = itemID("t", seq)
            openThoughtID = minted
            return minted
        }
        eventSink.yield(.thoughtDelta(itemID: id, text: text))
    }

    private func finalizeOpenItems() {
        let open: String? = lock.withLock {
            let id = openMessageID
            openMessageID = nil
            openThoughtID = nil
            return id
        }
        if let open {
            eventSink.yield(.messageEnd(itemID: open, stopReason: nil))
        }
    }

    // MARK: - Ids

    /// The ids of the transcript, before it is known which session follows, and those of items the host adds.
    func reserveIDs(seen ids: [String]) {
        lock.withLock {
            for id in ids {
                lastPlace += 1
                knownIDs[id] = lastPlace
            }
        }
    }

    /// To be called with the lock. In a session that was begun here no number comes twice: an id that is there is from
    /// another one, in a transcript that the host has given meanwhile.
    private func itemID(_ kind: String, _ seq: Int) -> String {
        let id = "acpr-\(kind)-\(seq)\(idMark)"
        if isOwnSession, let sessionID, knownIDs[id] != nil {
            return "\(id)-\(sessionID)"
        }
        return id
    }

    /// To be called with the lock. A transcript does not tell which session it is from. If it has ids with the mark of this
    /// one, they go on. Otherwise those without the name of a session are taken as from this one: the host has given both.
    /// "-r1" comes from the web, for a session that has begun anew.
    private func markInTranscript(of sessionID: String) -> String {
        let marks = knownIDs.sorted { $0.value > $1.value }.compactMap { Self.mark(of: $0.key) }
        let own = "-\(sessionID)"
        return marks.first { $0 == own || ($0.hasPrefix(own) && Self.isRestart($0.dropFirst(own.count))) }
            ?? marks.first { $0.isEmpty || Self.isRestart($0[...]) } ?? ""
    }

    /// What follows the number in the id of a message or a thought of this transport. Nil for any other id.
    static func mark(of id: String) -> String? {
        guard id.hasPrefix("acpr-m-") || id.hasPrefix("acpr-t-") else {
            return nil
        }
        let rest = id.dropFirst("acpr-m-".count)
        let mark = rest.drop { ("0"..."9").contains($0) }
        return mark.startIndex == rest.startIndex ? nil : String(mark)
    }

    private static func isRestart(_ mark: Substring) -> Bool {
        mark.hasPrefix("-r") && mark.count > 2 && mark.dropFirst(2).allSatisfy { ("0"..."9").contains($0) }
    }

    // MARK: - Cold-launch checkpoint

    private func emitCheckpointIfPossible() {
        let (session, seq) = lock.withLock { (self.sessionID, self.lastSeq) }
        guard let session, seq > 0 else {
            return
        }
        eventSink.yield(.resumeCheckpoint(sessionID: session, afterSeq: seq))
    }

    /// "15s", or with one decimal as "%.1fs" writes it, "2.5s". Internal for tests.
    static func secondsText(_ seconds: TimeInterval) -> String {
        if seconds == seconds.rounded() {
            return "\(Int(seconds))s"
        }
        // The product can round onto a half that the exact value is just beside: `error` says on which side.
        let product = seconds * 10
        let error = (-product).addingProduct(seconds, 10)
        var tenths = product.rounded(.toNearestOrEven)
        if abs(product - product.rounded(.down)) == 0.5, error != 0 {
            tenths = product.rounded(error > 0 ? .up : .down)
        }
        return "\(Int(tenths) / 10).\(Int(tenths) % 10)s"
    }
}
