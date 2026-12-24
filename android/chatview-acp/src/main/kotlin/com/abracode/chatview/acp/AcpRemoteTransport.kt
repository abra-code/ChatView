package com.abracode.chatview.acp

// Port of Sources/ACP/ACPRemoteTransport.swift - the `acp-remote` transport: ChatView driving an ACP agent that runs
// somewhere else, over the bridge protocol.
//
// The shape differs from a local transport in exactly one way, and everything else follows from it: the connection
// is not the session. A socket can drop and come back many times inside one conversation, and the agent keeps
// working the whole time. So:
//
//  - A turn is NEVER ended because the socket died. A dropped socket says nothing about a turn that
//    is still running bridge-side; the truth arrives with the replay. The composer is gated by connection state.
//  - Every transcript id is derived from the bridge's sequence number, so two devices - and the same
//    device after a restart - render byte-identical ids without any reconciliation protocol.
//  - `lastSeq` advances only AFTER an entry is fully processed, so a reattach asks for exactly what
//    was missed. At-least-once delivery plus idempotent processing.
//
// The reconnect loop lives here rather than in AcpRemoteConnection: a connection object is single-use, and
// this owns the policy for making new ones. The Swift file is normative for anything left unstated here.

import com.abracode.chatview.AgentSessionInfo
import com.abracode.chatview.ChatCommand
import com.abracode.chatview.ChatConnectionState
import com.abracode.chatview.ChatEvent
import com.abracode.chatview.ChatLogLevel
import com.abracode.chatview.ChatLogger
import com.abracode.chatview.ChatRole
import com.abracode.chatview.ChatTransport
import com.abracode.chatview.ChatTransportCapabilities
import com.abracode.chatview.ChatTransportConfig
import com.abracode.chatview.PermissionRequest
import com.abracode.chatview.SessionConfigOption
import com.abracode.chatview.ToolCallUpdate
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import okhttp3.HttpUrl
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.WebSocket
import java.util.Locale
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow
import kotlin.coroutines.cancellation.CancellationException
import kotlin.random.Random

class AcpRemoteTransport(
    config: ChatTransportConfig,
    private val logger: ChatLogger,
    dispatcher: CoroutineDispatcher = Dispatchers.IO,
    webSocketFactory: WebSocket.Factory? = null,
) : ChatTransport {

    private val channel = Channel<ChatEvent>(Channel.UNLIMITED)
    override val events: ReceiveChannel<ChatEvent> get() = channel
    override val capabilities = ChatTransportCapabilities(reportsConnectionState = true)

    private val scope = CoroutineScope(SupervisorJob() + dispatcher)

    /**
     * The parsed endpoint, kept as the HttpUrl the socket is actually opened with rather than as the raw string.
     * Validating one URL and connecting with another is how a scheme check gets bypassed: OkHttp resolves hosts
     * java.net.URI does not (`ws://127.0.0.1%2eevil.com/` is one), so the private-host gate must run on the value
     * that decides where the token is sent. Parsing here also means a port or literal OkHttp rejects fails at
     * construction - the deferred-config seam - instead of throwing out of start().
     */
    private val url: HttpUrl
    private val token: String
    /** OkHttp rejects any header byte outside 0x20...0x7e; see the request builder in connectOnce. */
    private val tokenFitsAHeader: Boolean
    private val sessionSelector: String           // "new" | "latest" | an explicit session id
    private val requestedCwd: String?
    internal val handshakeTimeout: Double         // internal so tests can pin the default
    private val configuredResumeAfterSeq: Int?

    /**
     * Built on first use so a transport that never connects (a deferred config, a test that only checks
     * validation) never spins up a client. OkHttp's own pingInterval is the keepalive: a silently reaped flow
     * (NAT timeout, a phone changing networks) never delivers a read error, and without a ping a client sits
     * "connected" on a dead socket - on a phone the common case rather than the exotic one.
     *
     * Held as a `Lazy` rather than a `by lazy` property so stop() can tell whether one was ever created, and an
     * injected factory from whichever this one built: the store rebuilds its transport on every config change, and
     * a client left with a live dispatcher thread pool and connection pool per rebuild adds up.
     */
    private val ownsClient = webSocketFactory == null
    private val socketsLazy: Lazy<WebSocket.Factory> = lazy {
        webSocketFactory ?: OkHttpClient.Builder()
            .pingInterval(30, TimeUnit.SECONDS)
            // A WebSocket upgrade has no legitimate reason to be redirected, and following one
            // would undo the private-host gate: OkHttp strips the Authorization header across
            // hosts, but the token the bridge actually validates rides in the `initialize` params,
            // so a 3xx would hand a code-execution credential to wherever it points - in cleartext
            // if the new location says ws://. followSslRedirects would likewise let a wss://
            // endpoint be downgraded to plain ws://.
            .followRedirects(false)
            .followSslRedirects(false)
            .build()
    }
    private val sockets: WebSocket.Factory get() = socketsLazy.value

    private val lock = Any()
    private var connection: AcpRemoteConnection? = null
    private var sessionID: String? = null
    private var sessionOptions: List<SessionConfigOption> = emptyList()
    private var lastSeq = 0
    private var activeTurn: Int? = null
    private var stopped = false
    private var reconnectJob: Job? = null
    private var handshakeGeneration = 0

    /**
     * The bridge's `initialize` result, which carries the AGENT's identity verbatim. Kept so every sessionInfo
     * reports the real agent rather than a placeholder - a phone has no other way to learn what it is talking to.
     */
    private var agentIdentity: JsonObject = JsonObject(emptyMap())

    // Segmentation state, the same shape the stdio transport keeps, but keyed off seqs.
    private var openMessageID: String? = null
    private var openMessageRole: ChatRole = ChatRole.AGENT
    private var openThoughtID: String? = null

    /** The ids in the transcript, in its order. */
    private val knownIDs = LinkedHashSet<String>()

    /**
     * Ends the ids of the items of this session. Every session counts from 1, so without it they could be those of another
     * session in the same transcript.
     */
    private var idMark = ""

    /** The session the mark is for. It is chosen once, also when a connection is lost before the session is announced. */
    private var markedSession: String? = null
    private var isOwnSession = false   // begun here

    /**
     * What a Stop can be for: a prompt from here, or a turn that another device has begun.
     *
     * @property turn The number the bridge has given, once it is known.
     */
    private class StopTarget(val echoKey: String? = null, var turn: Int? = null) {
        /** The connection the prompt went out on. Null while it waits here. */
        var sentOn: Int? = null

        /** The socket has it, so the next prompt cannot overtake it. */
        var isWritten = false
        var isStopped = false

        /** The prompt has waited for the end of a stopped turn as long as it is to wait. */
        var hasWaited = false

        /** The connection the cancel went out on. On another one it is to go out again, as it was perhaps not heard. */
        var cancelSentOn: Int? = null

        /** An earlier Stop, for a turn that has not ended yet. */
        var before: StopTarget? = null
    }

    /**
     * The prompts from here that the bridge has not told of yet, in the order they were written. The echo key comes back
     * with the number of the turn, also when the answer to the prompt was lost. The chat has the text already, so a
     * `bridge/user_message` with one of these keys is not shown.
     */
    private val prompts = mutableListOf<StopTarget>()

    // THE RULE FOR STOP. "session/cancel" names no turn, and the bridge ends whatever runs. So the cancel goes out only
    // when it is known that the turn it is meant for is the one that runs: it waits for the answer to the prompt, or for its
    // `bridge/user_message`, or for the replay after a reconnect. The Stop is dropped when the bridge refuses the prompt,
    // when the prompt has never arrived, and when the turn is over.

    /** What Stop was pressed for, until it is over. */
    private var stopTarget: StopTarget? = null

    /** Whether the cancel is out, on this connection. */
    private val isStopSent: Boolean
        get() = isAttached && stopTarget?.cancelSentOn == connectionNumber

    /** What is to go out after the lock is released, as a socket may call back at once. */
    private val afterUpdate = mutableListOf<() -> Unit>()

    /** Counts the connections, to tell them apart. */
    private var connectionNumber = 0

    /**
     * The bridge has told this connection what runs, up to `attachedSeq`; what comes with a higher seq is new, and the
     * rest is replayed.
     */
    private var isAttached = false
    private var attachedSeq = 0
    private var isReplaying = false

    /** The last turn that has begun, with its seq, which can be told before the answer to the attach has been handled. */
    private var lastBegun: Pair<Int, Int>? = null

    /** Prompts that wait for the end of a turn that the user has stopped. Each looks again when it is woken. */
    private val promptWaiters = mutableListOf<CompletableDeferred<Unit>>()

    /**
     * How long, in milliseconds, a prompt waits for that end once the cancel is out. Then it is sent all the same. The
     * bridge may refuse it, and the user reads why. Changed by tests.
     */
    internal var longestStopWait = 10_000L

    /**
     * The highest turn the bridge has told us ended. `session/prompt` learns its turn number only from the reply,
     * so a turn that ends before that reply lands would otherwise be written back into `activeTurn` as though it
     * were live - and a later Stop would target a turn that is already over.
     */
    private var lastEndedTurn = 0

    /**
     * Set when the bridge refuses us for a reason retrying cannot fix (bad token, unknown session, ended session).
     * Without it the failure path closes the socket, which looks like a network drop, which restarts the reconnect
     * loop - retrying a bad token forever.
     */
    private var abandoned = false

    /** After an attach, the replay is complete once `lastSeq` reaches this. Drives the quiet-attach checkpoint. */
    private var quietCheckpointTarget: Int? = null

    /**
     * Answers the user has given, keyed by requestKey, kept until the bridge confirms the resolution. This is what
     * survives a socket that dropped between the tap and the send: the bridge re-issues unanswered requests after a
     * reattach, and the held answer settles them without asking the user twice. A LinkedHashMap so the eviction
     * below drops the oldest answer rather than an arbitrary one.
     */
    private val permissionAnswers = LinkedHashMap<String, String?>()

    /**
     * The requests that wait for the user. The bridge re-issues the same requestKey to every connection that attaches while
     * it is unanswered, and each re-issue is its own JSON-RPC request needing its own response.
     */
    private class Asker(val request: PermissionRequest, val update: ToolCallUpdate?) {
        val waiters = mutableListOf<CompletableDeferred<String?>>()
    }

    private val askers = LinkedHashMap<String, Asker>()

    /**
     * requestKeys whose gate the store has been given. A re-issue after a reconnect must not emit a second request for
     * a question the user is already looking at: the card would begin anew.
     */
    private val shownPermissionKeys = mutableSetOf<String>()

    // MARK: - Init and config validation

    init {
        val raw = config.string("url").orEmpty()
        if (raw.isEmpty()) {
            throw AcpRemoteError(null, "the acp-remote transport requires a 'url' setting")
        }
        // The errors do not show the address: it can hold a password or a key.
        val unreadable = "the acp-remote url cannot be read; it has to look like wss://host:8737/acp"
        val scheme = raw.substringBefore("://", missingDelimiterValue = "").lowercase()
        if (scheme.isEmpty()) {
            throw AcpRemoteError(null, unreadable)
        }
        if (scheme != "ws" && scheme != "wss") {
            throw AcpRemoteError(null, "the acp-remote url must start with ws:// or wss://")
        }
        // The same rewrite OkHttp's own Request.Builder.url(String) performs: HttpUrl models ws/wss as their
        // http/https twins. Doing it here means the endpoint is parsed once, by the parser that will connect it.
        val parsed = ("http" + raw.substring(2)).toHttpUrlOrNull()
            ?: throw AcpRemoteError(null, unreadable)
        val allowInsecure = config.bool("allowInsecure") ?: false
        if (scheme == "ws" && !allowInsecure && !isPrivateHost(parsed.host)) {
            // Cleartext to a public host would put a token that is remote code execution on the wire. Refuse at
            // construction, the way `acp` refuses a missing command: the registry treats a throwing factory as
            // "not viable yet" and the element waits for a complete config.
            throw AcpRemoteError(
                null,
                "refusing ws:// to the non-private host '${parsed.host}'; use wss:// or set allowInsecure",
            )
        }
        url = parsed
        token = config.string("token") ?: ""
        tokenFitsAHeader = token.all { it.code in 0x20..0x7e }
        if (token.isNotEmpty() && !tokenFitsAHeader) {
            // Not fatal: the bridge authenticates the copy inside `initialize`, and the header exists
            // for proxies. Building it would throw, and a throw here would take the whole connect down.
            logger.log(
                "acp-remote: the token has characters an HTTP header cannot carry (a stray newline?); sending it "
                    + "in the initialize params only",
                ChatLogLevel.WARNING,
            )
        }
        sessionSelector = config.string("session") ?: "new"
        requestedCwd = config.string("cwd")
        handshakeTimeout = clampedTimeout(config.double("handshakeTimeoutSeconds"), 15.0)

        // The cold-launch cursor. Only meaningful against the session id it was minted for: with "new"
        // or "latest" there is nothing for it to line up with, and a cursor applied to the wrong session silently
        // skips that session's history.
        configuredResumeAfterSeq = if (!config.settings.containsKey("resumeAfterSeq")) {
            null
        } else if (sessionSelector == "new" || sessionSelector == "latest") {
            logger.log(
                "acp-remote: ignoring resumeAfterSeq with session '$sessionSelector'; a checkpoint only means "
                    + "something against an explicit session id",
                ChatLogLevel.WARNING,
            )
            null
        } else {
            val value = config.int("resumeAfterSeq")
            if (value != null && value >= 0) {
                value
            } else {
                logger.log("acp-remote: ignoring a non-numeric or negative resumeAfterSeq", ChatLogLevel.WARNING)
                null
            }
        }
        if (configuredResumeAfterSeq != null) {
            lastSeq = configuredResumeAfterSeq
        }
    }

    // MARK: - Lifecycle

    override suspend fun start() {
        emit(ChatEvent.ConnectionStateChanged(ChatConnectionState.CONNECTING))
        connectOnce(isReconnect = false)
    }

    override suspend fun stop() {
        val (job, existing) = synchronized(lock) {
            stopped = true
            val job = reconnectJob
            reconnectJob = null
            val existing = connection
            connection = null
            job to existing
        }
        job?.cancel()
        existing?.close()
        update {
            askers.keys.toList().forEach { release(it, null) }
            wakePrompts()
        }
        channel.close()
        scope.cancel()
        // Only a client this transport built: an injected factory belongs to whoever injected it, and the store
        // rebuilds transports often enough that a per-instance dispatcher thread pool and connection pool left
        // running would accumulate.
        if (ownsClient && socketsLazy.isInitialized()) {
            (socketsLazy.value as? OkHttpClient)?.let { client ->
                client.dispatcher.executorService.shutdown()
                client.connectionPool.evictAll()
            }
        }
    }

    /** Does nothing: this transport's history lives server-side, so a restored transcript is never sent. */
    override fun primeHistory(messages: List<com.abracode.chatview.ChatMessage>) {}

    /** The ids of the transcript, before it is known which session follows, and those of items the host adds. */
    override fun reserveIDs(seen: List<String>) {
        synchronized(lock) {
            for (id in seen) {
                knownIDs.remove(id)   // to the end
                knownIDs.add(id)
            }
        }
    }

    /**
     * Changes the state with the lock held, and then sends what the change has brought up. Events can be told inside, which
     * keeps them in the order of the changes.
     */
    private fun update(change: () -> Unit) {
        val actions = synchronized(lock) {
            change()
            afterUpdate.toList().also { afterUpdate.clear() }
        }
        actions.forEach { it() }
    }

    // MARK: - Connect / reconnect

    private suspend fun connectOnce(isReconnect: Boolean) {
        if (synchronized(lock) { stopped }) {
            return
        }
        val connection = AcpRemoteConnection(
            logger = logger,
            scope = scope,
            onOpen = {},
            onNotification = { method, params -> handleNotification(method, params) },
            onRequest = { method, params -> handleBridgeRequest(method, params) },
            onClose = { error -> handleSocketClosed(error) },
        )
        // Publish and re-check stopped under ONE acquisition: a stop() that lands between the check above and this
        // assignment would otherwise be overwritten, and the socket opened below would have nothing left alive to
        // close it - a stopped transport holding an authenticated connection.
        val accepted = synchronized(lock) {
            if (stopped) {
                false
            } else {
                this.connection = connection
                connectionNumber += 1
                true
            }
        }
        if (!accepted) {
            connection.close()
            return
        }

        val request = Request.Builder().url(url).apply {
            if (token.isNotEmpty() && tokenFitsAHeader) {
                // Sent for proxies and for a future bridge that reads upgrade headers; the bridge itself validates
                // the in-band copy in initialize, because Network.framework does not reliably expose them.
                header("Authorization", "Bearer $token")
            }
        }.build()
        connection.adopt(sockets.newWebSocket(request, connection.listener()))

        // The watchdog closes the CONNECTION, it does not race the request. Racing an await against a timeout
        // deadlocked the stdio transport, and the same reasoning applies verbatim to a socket.
        val generation = synchronized(lock) { ++handshakeGeneration }
        val watchdog = if (handshakeTimeout > 0) {
            scope.launch {
                delay((handshakeTimeout * 1000).toLong())
                if (synchronized(lock) { handshakeGeneration == generation }) {
                    logger.log(
                        "acp-remote: no handshake within ${secondsText(handshakeTimeout)}; closing the socket",
                        ChatLogLevel.WARNING,
                    )
                    connection.close(
                        AcpRemoteError(
                            null,
                            "The agent bridge did not respond within ${secondsText(handshakeTimeout)}",
                        ),
                    )
                }
            }
        } else {
            null
        }

        try {
            val handshake = try {
                connection.request(
                    "initialize",
                    buildJsonObject {
                        put("protocolVersion", 1)
                        put("bridgeToken", token)
                        putJsonObject("clientInfo") {
                            put("name", "ChatView")
                            put("title", "ChatView")
                            put("version", "0.3.0")
                        }
                    },
                )
            } catch (error: AcpRemoteError) {
                // Later the same code can come from the agent, when nobody has signed in to it.
                throw if (error.code == AcpRemoteError.TOKEN_REFUSED_CODE) AcpRemoteError.tokenRefused() else error
            }
            synchronized(lock) { agentIdentity = handshake }
            establishSession(connection, isReconnect)
            // Only now is the handshake done; retire the watchdog so a later slow turn is not mistaken for a
            // failed connect. Cancelling it as well as bumping the generation matters when the timeout is long:
            // a sleeping coroutine pins its connection object for the whole duration otherwise.
            synchronized(lock) { handshakeGeneration++ }
            watchdog?.cancel()
            emit(ChatEvent.ConnectionStateChanged(ChatConnectionState.CONNECTED))
        } catch (cancellation: CancellationException) {
            // A cancelled caller is not a failed connect: reporting it as one would tell the user the bridge
            // refused them, and would swallow the cancellation the coroutine machinery is entitled to see.
            synchronized(lock) { handshakeGeneration++ }
            watchdog?.cancel()
            connection.close()
            throw cancellation
        } catch (error: Throwable) {
            synchronized(lock) { handshakeGeneration++ }
            watchdog?.cancel()
            val message = (error as? AcpRemoteError)?.message ?: error.toString()
            // Codes the bridge uses for "this will never work": a bad token, a session that does not exist, a
            // session that has ended. Latch so the close below is not mistaken for a network drop and answered
            // with a reconnect loop.
            val isHopeless = synchronized(lock) {
                if ((error as? AcpRemoteError)?.code in setOf(AcpRemoteError.TOKEN_REFUSED_CODE, -32001, -32002)) {
                    abandoned = true
                }
                abandoned
            }
            if (isReconnect && !isHopeless) {
                // A failed reconnect is not terminal: the loop keeps trying, and the composer stays gated by the
                // connection state in the meantime.
                logger.log("acp-remote: reconnect attempt failed: $message", ChatLogLevel.WARNING)
                connection.close()
                return
            }
            emit(ChatEvent.Error(message, recoverable = false))
            emit(ChatEvent.ConnectionStateChanged(ChatConnectionState.OFFLINE))
            connection.close()
        }
    }

    /**
     * Creates or attaches to the session, in the order attaching requires: the session is announced BEFORE any
     * replayed event, so the store leaves its unconfigured state first.
     */
    private suspend fun establishSession(connection: AcpRemoteConnection, isReconnect: Boolean) {
        val known = synchronized(lock) { sessionID }
        if (known != null) {
            attach(known, connection, resumed = true)
            return
        }

        when (sessionSelector) {
            "new" -> createSession(connection)

            "latest" -> {
                val listing = connection.request("bridge/sessions", JsonObject(emptyMap()))
                val rows = listing.objectArray("sessions") ?: emptyList()
                val preferred = rows.firstOrNull { it.text("state") == "live" } ?: rows.firstOrNull()
                val target = preferred?.text("sessionId")
                if (target == null) {
                    // No session to resume is not an error; it means this is a first run.
                    logger.log("acp-remote: no existing session to resume; creating one", ChatLogLevel.INFO)
                    synchronized(lock) { sessionID = null }
                    createSession(connection)
                } else {
                    attach(target, connection, resumed = isReconnect)
                }
            }

            else -> attach(sessionSelector, connection, resumed = isReconnect)
        }
    }

    private suspend fun createSession(connection: AcpRemoteConnection) {
        val params = buildJsonObject {
            if (requestedCwd != null) {
                put("cwd", requestedCwd)
            }
        }
        val result = connection.request("session/new", params)
        val newID = result.text("sessionId")
            ?: throw AcpRemoteError(null, "the agent bridge returned no sessionId")
        val options = AcpWireParsing.parseConfigOptions(result)
        synchronized(lock) {
            isOwnSession = true
            idMark = if (knownIDs.any { mark(it) != null }) "-$newID" else ""
            markedSession = newID
            sessionID = newID
            sessionOptions = options
            isAttached = true
        }
        emit(ChatEvent.SessionReady(newID, options))
        emit(ChatEvent.SessionInfo(makeSessionInfo(newID, resumed = false)))
    }

    private suspend fun attach(target: String, connection: AcpRemoteConnection, resumed: Boolean) {
        val cursor = synchronized(lock) {
            if (markedSession != target) {
                idMark = markInTranscript(target)
                markedSession = target
            }
            lastSeq
        }
        var result = connection.request(
            "bridge/attach",
            buildJsonObject {
                put("sessionId", target)
                put("afterSeq", cursor)
            },
        )

        // A cursor minted against a DIFFERENT session would silently skip this session's history up to that
        // number. Zeroing lastSeq is not enough - the attach that used the bad cursor has already gone out - so
        // ATTACH AGAIN from the beginning and use that result.
        val echoed = result.text("sessionId")
        if (echoed != null && echoed != target && cursor > 0) {
            logger.log(
                "acp-remote: the bridge attached '$echoed' but '$target' was requested; re-attaching and "
                    + "replaying from the beginning",
                ChatLogLevel.WARNING,
            )
            synchronized(lock) { lastSeq = 0 }
            result = connection.request(
                "bridge/attach",
                buildJsonObject {
                    put("sessionId", target)
                    put("afterSeq", 0)
                },
            )
        }

        val rawOptions = result["configOptions"] as? JsonArray
        val options = if (rawOptions == null) {
            emptyList()
        } else {
            AcpWireParsing.parseConfigOptions(buildJsonObject { put("configOptions", rawOptions) })
        }
        val turn = result.number("activeTurn")
        val latest = result.number("latestSeq") ?: 0
        synchronized(lock) {
            sessionID = target
            isAttached = true
            attachedSeq = latest
            isReplaying = true
            if (options.isNotEmpty()) {
                sessionOptions = options
            }
            // The messages after this answer may have been handled by now.
            activeTurn = null
            if (turn != null) {
                turnBegins(turn)
            }
            lastBegun?.let { (begun, seq) ->
                if (seq > latest) {
                    turnBegins(begun)
                }
            }
        }

        emit(ChatEvent.SessionReady(target, options))
        emit(ChatEvent.SessionInfo(makeSessionInfo(target, resumed = resumed)))

        if (result.text("state") == "ended") {
            val reason = result.text("endedReason") ?: "the session ended"
            // The transcript still replays after this; the error only says it cannot be continued. Emitted after
            // sessionReady so the store is configured first.
            emit(ChatEvent.Error("The remote agent session has ended ($reason)", recoverable = false))
        }

        update {
            settleStop()
            lookForReplayEnd()
        }

        // A quiet attach is a checkpoint moment - but only ONCE THE REPLAY HAS ARRIVED. The attach result returns
        // before its replayed notifications, so checkpointing here would hand the host a cursor describing the
        // state before the catch-up it is about to render. Arm a target instead, and fire when lastSeq reaches the
        // tail the bridge just told us about.
        if (turn == null) {
            val reached = synchronized(lock) {
                if (lastSeq >= latest) {
                    quietCheckpointTarget = null
                    true
                } else {
                    quietCheckpointTarget = latest
                    false
                }
            }
            if (reached) {
                emitCheckpointIfPossible()
            }
        } else {
            synchronized(lock) { quietCheckpointTarget = null }
        }
    }

    private fun handleSocketClosed(error: Throwable?) {
        var shouldReconnect = false
        update {
            // The bridge has not let us in, which connectOnce reports.
            if (!isAttached && (error as? AcpRemoteError)?.code == AcpRemoteError.TOKEN_REFUSED_CODE) {
                abandoned = true
            }
            connection = null
            isAttached = false
            wakePrompts()
            // The bridge asks again what nobody has seen, unless it is settled by then.
            askers.keys.filter { it !in shownPermissionKeys }.forEach { release(it, null) }
            shouldReconnect = !stopped && !abandoned
        }
        if (!shouldReconnect) {
            return
        }
        // The socket dying says NOTHING about the turn, which is still running bridge-side. Never synthesize a
        // turn end here - the composer is gated by connection state and the truth arrives with the replay.
        emit(ChatEvent.ConnectionStateChanged(ChatConnectionState.RECONNECTING))
        scheduleReconnect()
    }

    private fun scheduleReconnect() {
        // LAZY so the job is latched BEFORE it can run. Started eagerly, a body that reached its own
        // `reconnectJob = null` before the launcher's assignment would leave a finished job in the field, and
        // every later socket drop would then find the loop "already running" and never reconnect again.
        val job = scope.launch(start = CoroutineStart.LAZY) {
            var attempt = 0
            while (isActive && !synchronized(lock) { stopped }) {
                val base = min(2.0.pow(attempt) * 0.5, 30.0)
                val jitter = Random.nextDouble(0.8, 1.2)
                delay((base * jitter * 1000).toLong())
                if (!isActive || synchronized(lock) { stopped }) {
                    return@launch
                }
                connectOnce(isReconnect = true)
                // ONE acquisition for the check and the retirement. Split in two, a socket that
                // drops in the gap sees this job still latched, declines to schedule a new loop,
                // and is then followed by the clear below - leaving the transport reconnecting
                // forever with nothing running to reconnect it.
                val settled = synchronized(lock) {
                    if (connection != null || abandoned) {
                        reconnectJob = null
                        true
                    } else {
                        false
                    }
                }
                if (settled) {
                    return@launch
                }
                attempt++
            }
        }
        val accepted = synchronized(lock) {
            if (stopped || reconnectJob != null) {
                false
            } else {
                reconnectJob = job
                true
            }
        }
        if (!accepted) {
            job.cancel()
            return
        }
        job.start()
    }

    // MARK: - Commands

    override suspend fun send(command: ChatCommand) {
        when (command) {
            is ChatCommand.Prompt -> sendPrompt(command.text)
            is ChatCommand.Cancel -> cancel()
            is ChatCommand.PermissionResponse -> answerPermission(command.requestID, command.optionID)
            is ChatCommand.SetConfigOption -> setConfigOption(command.optionID, command.value)
            else -> Unit
        }
    }

    private suspend fun sendPrompt(text: String) {
        val echoKey = UUID.randomUUID().toString()
        val prompt = StopTarget(echoKey)
        synchronized(lock) { prompts.add(prompt) }
        var connection: AcpRemoteConnection? = null
        var session: String? = null
        try {
            waitForStop(prompt)
        } catch (cancellation: CancellationException) {
            update {
                prompts.remove(prompt)
                wakePrompts()
            }
            throw cancellation
        }
        // Read with the lock: once it has a connection, a Stop takes it for sent, and only waits for its turn.
        var isTakenBack = false
        update {
            isTakenBack = prompt.isStopped
            if (!isTakenBack) {
                connection = this.connection?.takeIf { isAttached && !it.isClosed }
                session = sessionID
                if (connection != null) {
                    prompt.sentOn = connectionNumber
                } else {
                    prompts.remove(prompt)
                    wakePrompts()
                }
            }
        }
        if (isTakenBack) {
            return
        }
        val target = connection
        if (target == null) {
            // Never queue a prompt: one firing after minutes of reconnect surprises the user, and the composer is
            // connection-gated anyway.
            emit(ChatEvent.Error("Not connected to the agent bridge; message not sent", recoverable = true))
            return
        }
        try {
            val result = target.request(
                "session/prompt",
                buildJsonObject {
                    put("sessionId", session)
                    putJsonArray("prompt") {
                        add(
                            buildJsonObject {
                                put("type", "text")
                                put("text", text)
                            },
                        )
                    }
                    put("echoKey", echoKey)
                },
                onSent = { letTheNextGo(prompt) },
            )
            val turn = result.number("turn") ?: return
            update {
                prompt.turn = turn
                if (turn <= lastEndedTurn) {
                    prompts.remove(prompt)
                } else if (isAttached && prompt.sentOn == connectionNumber) {
                    turnBegins(turn)
                }
                settleStop()
            }
        } catch (error: Throwable) {
            val failure = error as? AcpRemoteError
            val message = failure?.message ?: error.toString()
            letTheNextGo(prompt)
            update {
                if (failure?.code != null || failure?.isNotSent == true) {   // refused: there is no turn
                    prompts.remove(prompt)
                    emit(ChatEvent.Error(message, recoverable = true))
                    if (stopTarget === prompt) {
                        forgetStop()
                    }
                } else if (!prompt.isStopped) {
                    // The connection was lost. The bridge may have the prompt all the same, which the replay tells.
                    emit(ChatEvent.Error(message, recoverable = true))
                }
            }
        }
    }

    /** After [prompt]. */
    private fun letTheNextGo(prompt: StopTarget) = update {
        prompt.isWritten = true
        wakePrompts()
    }

    // MARK: - Stop

    private fun cancel() = update {
        val prompt = prompts.lastOrNull()
        val running = activeTurn
        // The turn that runs is not that of the prompt, and its questions are not ended by this Stop.
        val isOthers = prompt != null && prompt.turn == null && running != null
        if (!isOthers) {
            endOpenPermissions()
        }
        if (prompt != null && prompt.sentOn == null) {
            takeBackPrompts()
            if (isOthers) {
                showPermissionsAgain()
            }
            return@update
        }
        val target = prompt ?: StopTarget(turn = running ?: return@update)
        target.isStopped = true
        // The cancel is out already. Another could end the turn that begins after this one.
        if (isStopSent && target.turn != null && stopTarget?.turn == target.turn) {
            return@update
        }
        if (isOthers && stopTarget !== target) {
            target.before = stopTarget
        }
        stopTarget = target
        settleStop()
    }

    // The functions from here to `endOpenPermissions` are to be called in `update`.

    /** Those that wait, which are not sent any more. All of them: the others would begin a turn after the Stop. */
    private fun takeBackPrompts() {
        val waiting = prompts.filter { it.sentOn == null }
        prompts.removeAll(waiting)
        for (prompt in waiting) {
            prompt.isStopped = true
            endPrompt(prompt)
        }
        wakePrompts()
    }

    /** Tells the chat that a stopped prompt has no turn. */
    private fun endPrompt(prompt: StopTarget) {
        emit(ChatEvent.MessageEnd("acpr-prompt-${prompt.echoKey}", "cancelled"))
    }

    /** Told twice for a prompt from here, and in any order with its end. */
    private fun turnBegins(turn: Int) {
        if (turn > lastEndedTurn) {
            activeTurn = max(activeTurn ?: 0, turn)
        }
    }

    /** Sends the cancel if it is known that the stopped turn runs, and forgets the Stop if it is known that it does not. */
    private fun settleStop() {
        val target = stopTarget ?: return
        val connection = this.connection ?: return
        val session = sessionID ?: return
        if (isStopSent || !isAttached) {
            return
        }
        if (target.turn == null && (target.sentOn == connectionNumber || isReplaying)) {
            return   // the bridge has not said yet whether it takes the prompt, and another turn can run
        }
        if (target.turn == null || target.turn != activeTurn) {
            forgetStop()
            return
        }
        // Before the answers to the questions, which the agent would otherwise go on with.
        afterUpdate.add(0) { connection.notify("session/cancel", buildJsonObject { put("sessionId", session) }) }
        target.cancelSentOn = connectionNumber
        stopIsSent()
    }

    private fun stopIsSent() {
        wakePrompts()   // from now on they wait for a limited time
        askers.keys.toList().forEach { decidePermission(it) }
    }

    private fun forgetStop() {
        val before = stopTarget?.before
        stopTarget?.before = null
        if (before?.turn != null && before.turn == activeTurn) {   // that one is to end still
            stopTarget = before
            if (isStopSent) {
                stopIsSent()   // another cancel could end the turn that begins after this one
            } else {
                settleStop()
            }
            return
        }
        stopTarget = null
        wakePrompts()
        showPermissionsAgain()
    }

    /**
     * At the end of the replay, everything that happened before the reconnect has come. A prompt that is not in it has never
     * arrived.
     */
    private fun lookForReplayEnd() {
        if (!isReplaying || !isAttached || lastSeq < attachedSeq) {
            return
        }
        isReplaying = false
        val lost = prompts.filter { it.sentOn != null && it.sentOn != connectionNumber && it.turn == null }
        prompts.removeAll(lost)
        for (prompt in lost) {
            if (prompt.isStopped) {   // the others got an error when the connection was lost
                endPrompt(prompt)
            }
        }
        settleStop()
    }

    /**
     * The bridge refuses a prompt while a turn runs. The chat can have one all the same: an error, as of a lost connection,
     * frees its composer. So a prompt after a Stop waits for the end of the stopped turn, for a limited time once the cancel
     * is out. Before that it never goes out, as the cancel would end its turn. Another Stop and a lost connection end the
     * wait.
     */
    private suspend fun waitForStop(prompt: StopTarget) {
        var limit: Job? = null
        try {
            while (true) {
                val waiter = CompletableDeferred<Unit>()
                val isLimited = synchronized(lock) {
                    if (!isHeld(prompt)) {
                        return
                    }
                    promptWaiters.add(waiter)
                    isStopSent
                }
                if (isLimited && limit == null) {
                    limit = scope.launch {
                        delay(longestStopWait)
                        update {
                            prompt.hasWaited = true
                            wakePrompts()
                        }
                    }
                }
                waiter.await()
            }
        } finally {
            limit?.cancel()
        }
    }

    private fun isHeld(prompt: StopTarget): Boolean {
        if (connection == null || stopped || prompt.isStopped) {
            return false
        }
        if (prompts.firstOrNull { !it.isWritten } !== prompt) {
            return true   // in the order they were written
        }
        return stopTarget != null && !(isStopSent && prompt.hasWaited)
    }

    private fun wakePrompts() {
        val waiters = promptWaiters.toList()
        promptWaiters.clear()
        afterUpdate.add { waiters.forEach { it.complete(Unit) } }
    }

    // MARK: - Permission requests

    /** Answers the request if the answer is known, and asks the user otherwise. */
    private fun decidePermission(key: String) {
        val asker = askers[key] ?: return
        if (stopTarget != null && !isStopSent) {
            return   // until it is known whether the turn of the request is to end
        }
        if (stopTarget != null && !permissionAnswers.containsKey(key)) {
            remember(key, null)   // it is, and nobody is asked any more
        }
        if (permissionAnswers.containsKey(key)) {
            release(key, permissionAnswers[key])
        } else if (shownPermissionKeys.add(key)) {
            // What the request says about the call goes onto its card first, so the card has the input to show while it
            // waits.
            asker.update?.let { emit(ChatEvent.ToolCallUpdateEvent(it)) }
            emit(ChatEvent.PermissionRequestEvent(asker.request))
        }
    }

    /** The chat drops all questions when Stop is pressed. Those of a turn that goes on come back. */
    private fun showPermissionsAgain() {
        for (key in askers.keys.toList()) {
            shownPermissionKeys.remove(key)
            decidePermission(key)
        }
    }

    /** Kept until the bridge confirms it: the socket may be dead already, and the bridge asks again after a reattach. */
    private fun remember(key: String, optionID: String?) {
        permissionAnswers[key] = optionID
        if (permissionAnswers.size > PERMISSION_ANSWER_MEMORY) {
            permissionAnswers.remove(permissionAnswers.keys.first())
        }
    }

    private fun release(key: String, optionID: String?) {
        val waiters = askers.remove(key)?.waiters?.toList() ?: return
        afterUpdate.add { waiters.forEach { it.complete(optionID) } }
    }

    /**
     * Answers each request that the bridge has not settled as cancelled, as the chat has dropped them all. Also one with
     * an answer that waits for a reconnect: the bridge asks again as soon as the client is back, which is before it hears
     * of the cancel, and an "allow" would run the call in a turn that the user has ended. The event is for a request that
     * reached the chat only after the Stop: its card has to go too.
     */
    private fun endOpenPermissions() {
        for (key in shownPermissionKeys) {
            remember(key, null)
            release(key, null)
            emit(ChatEvent.PermissionResolved(key))
        }
    }

    /**
     * The user's answer does not replace one that is recorded, as the bridge takes the first: an "allow" from a card that
     * reached the chat after the Stop would otherwise undo the cancel, and go out after a reconnect. While it is not known
     * whether a Stop ends the turn, an answer is ignored: if the turn goes on, the user is asked again.
     */
    private fun answerPermission(requestKey: String, optionID: String?) = update {
        if (!permissionAnswers.containsKey(requestKey) && (stopTarget == null || isStopSent)) {
            remember(requestKey, optionID)
            release(requestKey, optionID)
        }
    }

    private suspend fun setConfigOption(optionID: String, value: String) {
        val (connection, session) = synchronized(lock) { this.connection to this.sessionID }
        if (connection == null || session == null || connection.isClosed) {
            return
        }
        try {
            val result = connection.request(
                "session/set_config_option",
                buildJsonObject {
                    put("sessionId", session)
                    put("configId", optionID)
                    put("type", "select")
                    put("value", value)
                },
            )
            val refreshed = AcpWireParsing.parseConfigOptions(result)
            if (refreshed.isNotEmpty()) {
                synchronized(lock) { sessionOptions = refreshed }
                emit(ChatEvent.ConfigOptionsChanged(refreshed))
            }
        } catch (error: Throwable) {
            logger.log("acp-remote: set_config_option failed: $error", ChatLogLevel.WARNING)
        }
    }

    // MARK: - Inbound

    private suspend fun handleBridgeRequest(method: String, params: JsonObject): JsonObject? {
        if (method != "session/request_permission") {
            return null
        }
        val requestKey = params.text("requestKey") ?: return null

        val asker = Asker(
            parsePermissionRequest(params, requestKey),
            AcpWireParsing.permissionToolCallUpdate(params.obj("toolCall")),
        )
        val answer = CompletableDeferred<String?>()
        update {
            if (stopped) {
                answer.complete(null)
            } else {
                askers.getOrPut(requestKey) { asker }.waiters.add(answer)   // asked again, the card stays
                decidePermission(requestKey)
            }
        }
        return permissionOutcome(answer.await())
    }

    /**
     * Builds the identity event from the bridge's cached `initialize` result. `agentPid` is deliberately null: the
     * agent's pid is a fact about the BRIDGE host, and a remote client has no business acting on it.
     */
    private fun makeSessionInfo(sessionID: String, resumed: Boolean): AgentSessionInfo {
        val identity = synchronized(lock) { agentIdentity }
        val info = identity.obj("agentInfo")
        val capabilities = identity.obj("agentCapabilities")
        return AgentSessionInfo(
            sessionId = sessionID,
            agentName = info?.text("name"),
            agentVersion = info?.text("version"),
            protocolVersion = identity.number("protocolVersion"),
            agentPid = null,
            canLoadSession = capabilities?.flag("loadSession") ?: false,
            canPrime = capabilities?.flag("sessionPrime") ?: false,
            resumed = resumed,
        )
    }

    private fun handleNotification(method: String, params: JsonObject) {
        val seq = params.number("seq")
        if (seq == null) {
            logger.log("acp-remote: dropping '$method' with no seq", ChatLogLevel.WARNING)
            return
        }
        // Process first, advance lastSeq after. A cursor ahead of what was processed loses content on the next
        // attach.
        if (synchronized(lock) { seq <= lastSeq }) {
            return
        }

        when (method) {
            "session/update" -> routeSessionUpdate(params.obj("update") ?: JsonObject(emptyMap()), seq)
            "bridge/user_message" -> routeUserMessage(params, seq)
            "bridge/turn_ended" -> routeTurnEnded(params, seq)
            "bridge/permission_resolved" -> routePermissionResolved(params)
            "bridge/session_ended" -> routeSessionEnded(params)
            else -> logger.log("acp-remote: ignoring unknown notification '$method'", ChatLogLevel.INFO)
        }

        val quietTargetReached = synchronized(lock) {
            lastSeq = max(lastSeq, seq)
            val target = quietCheckpointTarget
            if (target != null && lastSeq >= target && activeTurn == null) {
                quietCheckpointTarget = null
                true
            } else {
                false
            }
        }
        update {
            settleStop()
            lookForReplayEnd()
        }
        if (quietTargetReached) {
            emitCheckpointIfPossible()
        }

        if (method == "bridge/turn_ended") {
            // A turn boundary is the only moment the transcript is quiescent, which is what makes the cursor and
            // the host's stored entries describe the same instant.
            emitCheckpointIfPossible()
        }
    }

    private fun routeSessionUpdate(update: JsonObject, seq: Int) {
        when (update.text("sessionUpdate")) {
            "agent_message_chunk" ->
                appendMessageChunk(AcpWireParsing.contentText(update["content"]), ChatRole.AGENT, seq)
            "user_message_chunk" ->
                appendMessageChunk(AcpWireParsing.contentText(update["content"]), ChatRole.LOCAL, seq)
            "agent_thought_chunk" ->
                appendThoughtChunk(AcpWireParsing.contentText(update["content"]), seq)
            "tool_call" -> {
                finalizeOpenItems()
                emit(ChatEvent.ToolCall(AcpWireParsing.parseToolCall(update)))
            }
            "tool_call_update" -> emit(ChatEvent.ToolCallUpdateEvent(AcpWireParsing.parseToolCallUpdate(update)))
            "plan" -> emit(ChatEvent.Plan(AcpWireParsing.parsePlan(update)))
            "usage_update" -> AcpWireParsing.parseUsage(update)?.let { emit(ChatEvent.Usage(it)) }
            "current_mode_update" -> update.text("currentModeId")?.let { emit(ChatEvent.CurrentModeChanged(it)) }
            "available_commands_update" -> emit(ChatEvent.CommandsAvailable(AcpWireParsing.parseCommands(update)))
            else -> logger.log("acp-remote: ignoring unknown session/update kind", ChatLogLevel.INFO)
        }
    }

    private fun routeUserMessage(params: JsonObject, seq: Int) {
        val echoKey = params.text("echoKey") ?: ""
        val isOurs = synchronized(lock) {
            val prompt = prompts.firstOrNull { it.echoKey == echoKey }
            val turn = params.number("turn")
            if (turn != null) {
                prompt?.turn = turn
                lastBegun = turn to seq
                // Of a replayed one the attach has said whether its turn still runs: the end can come later in the replay.
                if (!isAttached || seq > attachedSeq) {
                    turnBegins(turn)
                }
            }
            prompts.remove(prompt)
        }
        if (isOurs) {
            // Our own send; the store already appended it optimistically.
            return
        }
        val text = (params.objectArray("content") ?: emptyList())
            .mapNotNull { it.text("text") }
            .joinToString("\n\n")
        if (text.isEmpty()) {
            return
        }
        finalizeOpenItems()
        val id = synchronized(lock) { itemID("m", seq) }
        emit(ChatEvent.MessageStart(id, ChatRole.LOCAL))
        emit(ChatEvent.MessageDelta(id, text))
        emit(ChatEvent.MessageEnd(id, null))
    }

    private fun routeTurnEnded(params: JsonObject, seq: Int) {
        val stopReason = params.text("stopReason") ?: "end_turn"
        update {
            val ended = params.number("turn") ?: activeTurn ?: lastEndedTurn
            lastEndedTurn = max(lastEndedTurn, ended)
            if ((activeTurn ?: Int.MAX_VALUE) <= ended) {   // the replay has the ends of earlier turns
                activeTurn = null
            }
            prompts.removeAll { (it.turn ?: Int.MAX_VALUE) <= ended }
            // The terminal messageEnd is what clears the store's streaming flag and its pending permissions, so it must
            // be emitted for every turn - with an open bubble if there is one, and against a synthetic id if the turn
            // produced nothing.
            val id = openMessageID ?: "acpr-turn-$seq$idMark"
            openMessageID = null
            openThoughtID = null
            emit(ChatEvent.MessageEnd(id, stopReason))
            if ((stopTarget?.turn ?: Int.MAX_VALUE) <= ended) {
                forgetStop()
            }
        }
    }

    private fun routePermissionResolved(params: JsonObject) {
        val requestKey = params.text("requestKey") ?: return
        // Somebody else settled it (another device, or the bridge's timeout). Unpark every request handler still
        // waiting on this key, and clear the gate in the store.
        update {
            permissionAnswers.remove(requestKey)
            shownPermissionKeys.remove(requestKey)
            release(requestKey, null)
            emit(ChatEvent.PermissionResolved(requestKey))
        }
        if (params.text("outcome") == "timeout") {
            emit(ChatEvent.System("The permission request timed out and was declined"))
        }
    }

    private fun routeSessionEnded(params: JsonObject) {
        finalizeOpenItems()
        val reason = params.text("reason") ?: "unknown"
        emit(ChatEvent.Error("The remote agent session has ended ($reason)", recoverable = false))
    }

    // MARK: - Segmentation (ids derived from seq)

    private fun appendMessageChunk(text: String, role: ChatRole, seq: Int) {
        if (text.isEmpty()) {
            return
        }
        // A whitespace-only chunk never OPENS a bubble (it may extend one) - carried over from the stdio transport,
        // where agents emit leading whitespace before real content.
        val existing = synchronized(lock) { openMessageID }
        if (existing == null && text.isBlank()) {
            return
        }
        synchronized(lock) { openThoughtID = null }
        val (id, isNew, replaced) = synchronized(lock) {
            val open = openMessageID
            if (open != null && openMessageRole == role) {
                Triple(open, false, null)
            } else {
                val minted = itemID("m", seq)
                openMessageID = minted
                openMessageRole = role
                Triple(minted, true, open)
            }
        }
        // A role switch mid-turn (agent chunk then user chunk) must CLOSE the bubble it replaces. Leaving it open
        // keeps the store streaming that item until the turn ends, and the turn-end only closes the newest id.
        if (replaced != null) {
            emit(ChatEvent.MessageEnd(replaced, null))
        }
        if (isNew) {
            emit(ChatEvent.MessageStart(id, role))
        }
        emit(ChatEvent.MessageDelta(id, text))
    }

    private fun appendThoughtChunk(text: String, seq: Int) {
        if (text.isEmpty()) {
            return
        }
        val openMessage = synchronized(lock) {
            val id = openMessageID
            openMessageID = null
            id
        }
        if (openMessage != null) {
            emit(ChatEvent.MessageEnd(openMessage, null))
        }
        val id = synchronized(lock) {
            openThoughtID ?: itemID("t", seq).also { openThoughtID = it }
        }
        emit(ChatEvent.ThoughtDelta(id, text))
    }

    private fun finalizeOpenItems() {
        val open = synchronized(lock) {
            val id = openMessageID
            openMessageID = null
            openThoughtID = null
            id
        }
        if (open != null) {
            emit(ChatEvent.MessageEnd(open, null))
        }
    }

    // MARK: - Ids

    /**
     * To be called with the lock. In a session that was begun here no number comes twice: an id that is there is from
     * another one, in a transcript that the host has given meanwhile.
     */
    private fun itemID(kind: String, seq: Int): String {
        val id = "acpr-$kind-$seq$idMark"
        return if (isOwnSession && id in knownIDs) "$id-$sessionID" else id
    }

    /**
     * To be called with the lock. A transcript does not tell which session it is from. If it has ids with the mark of this
     * one, they go on. Otherwise those without the name of a session are taken as from this one: the host has given both.
     * "-r1" comes from the web, for a session that has begun anew.
     */
    private fun markInTranscript(sessionID: String): String {
        val marks = knownIDs.toList().asReversed().mapNotNull { mark(it) }
        val own = "-$sessionID"
        return marks.firstOrNull { it == own || (it.startsWith(own) && isRestart(it.removePrefix(own))) }
            ?: marks.firstOrNull { it.isEmpty() || isRestart(it) }
            ?: ""
    }

    // MARK: - Cold-launch checkpoint

    private fun emitCheckpointIfPossible() {
        val (session, seq) = synchronized(lock) { this.sessionID to this.lastSeq }
        if (session == null || seq <= 0) {
            return
        }
        emit(ChatEvent.ResumeCheckpoint(session, seq))
    }

    private fun emit(event: ChatEvent) {
        channel.trySend(event)
    }

    companion object {
        private const val PERMISSION_ANSWER_MEMORY = 64

        /** What follows the number in the id of a message or a thought of this transport. Null for any other id. */
        private fun mark(id: String): String? {
            if (!id.startsWith("acpr-m-") && !id.startsWith("acpr-t-")) {
                return null
            }
            val rest = id.substring("acpr-m-".length)
            val mark = rest.dropWhile { it in '0'..'9' }
            return mark.takeIf { it.length < rest.length }
        }

        private fun isRestart(mark: String): Boolean =
            mark.startsWith("-r") && mark.length > 2 && mark.drop(2).all { it in '0'..'9' }

        /**
         * Loopback, `.local`, RFC 1918, link-local, CGNAT (Tailscale), and their IPv6 twins. Internal for tests.
         *
         * This gate decides whether a token that is remote code execution on the bridge host may travel in
         * cleartext, so it fails CLOSED and parses strictly. Splitting on "." and keeping only the numeric labels
         * would make `127.0.0.1.evil.com` look like 127.0.0.1 - an attacker who registers that name gets the token
         * over plain ws://. Every label must parse, or the host is public.
         */
        internal fun isPrivateHost(host: String): Boolean {
            val name = host.lowercase()
            // "mac.local." is the same name as "mac.local". An address has no such form: "10.0.0.1." is looked up as a
            // name, and the answer can be any address.
            val withoutRootDot = name.removeSuffix(".")
            if (withoutRootDot == "localhost" || withoutRootDot.endsWith(".local") || withoutRootDot.endsWith(".localhost")) {
                return true
            }
            if (name.contains(":")) {
                return isPrivateIPv6(name)
            }

            // Exactly four labels, every one a plain decimal 0...255. No octal, no hex, no shorthand forms, and
            // crucially no non-numeric labels sneaking through.
            val labels = name.split(".")
            if (labels.size != 4) {
                return false
            }
            val parts = mutableListOf<Int>()
            for (label in labels) {
                if (label.length !in 1..3 || !label.all { it.isDigit() && it.code < 128 }) {
                    return false
                }
                if (label.length > 1 && label.first() == '0') {   // 0177 must not read as 127
                    return false
                }
                val value = label.toIntOrNull() ?: return false
                if (value > 255) {
                    return false
                }
                parts.add(value)
            }

            return when {
                parts[0] == 127 || parts[0] == 10 -> true
                parts[0] == 192 && parts[1] == 168 -> true
                parts[0] == 169 && parts[1] == 254 -> true
                parts[0] == 172 && parts[1] in 16..31 -> true
                parts[0] == 100 && parts[1] in 64..127 -> true    // CGNAT / Tailscale
                else -> false
            }
        }

        /**
         * IPv6 loopback, unique-local (fc00::/7), and link-local (fe80::/10). The address arrives without its
         * brackets, and a zone id ("fe80::1%en0") is stripped first.
         */
        private fun isPrivateIPv6(name: String): Boolean {
            val address = name.substringBefore("%")
            if (!address.all { it == ':' || (it.code < 128 && (it.isDigit() || it in 'a'..'f')) }) {
                return false
            }
            if (address == "::1") {
                return true
            }
            val head = address.substringBefore(":")
            val leading = head.toIntOrNull(16)?.takeIf { it in 0..0xFFFF } ?: return false
            if (leading and 0xFE00 == 0xFC00) {      // fc00::/7, unique local
                return true
            }
            if (leading and 0xFFC0 == 0xFE80) {      // fe80::/10, link local
                return true
            }
            return false
        }

        internal fun clampedTimeout(raw: Double?, fallback: Double): Double {
            if (raw == null) {
                return fallback
            }
            if (!raw.isFinite() || raw <= 0) {
                return 0.0     // 0 or a nonsense value means "no watchdog", matching acp's startupTimeout
            }
            return min(raw, 86_400.0)
        }

        private fun secondsText(seconds: Double): String =
            if (seconds == Math.floor(seconds)) "${seconds.toInt()}s" else String.format(Locale.US, "%.1fs", seconds)

        private fun permissionOutcome(optionID: String?): JsonObject = buildJsonObject {
            putJsonObject("outcome") {
                if (optionID != null) {
                    put("outcome", "selected")
                    put("optionId", optionID)
                } else {
                    put("outcome", "cancelled")
                }
            }
        }

        private fun parsePermissionRequest(params: JsonObject, requestKey: String): PermissionRequest {
            val toolCall = params.obj("toolCall")
            val options = (params.objectArray("options") ?: emptyList())
                .mapNotNull { option ->
                    val id = option.text("optionId") ?: return@mapNotNull null
                    PermissionRequest.Option(
                        id = id,
                        name = option.text("name") ?: id,
                        kind = PermissionRequest.Option.Kind.entries
                            .firstOrNull { it.wire == option.text("kind") }
                            ?: PermissionRequest.Option.Kind.ALLOW_ONCE,
                    )
                }
            // The id IS the requestKey, so the gate keeps its identity across reconnects and across devices - that
            // is what lets the bridge re-issue the same request after a reattach.
            return PermissionRequest(
                id = requestKey,
                toolCallID = toolCall?.text("toolCallId"),
                title = toolCall?.text("title") ?: "Allow this action?",
                options = options,
            )
        }
    }
}

// Terse readers for the wire payloads. File-private so they never collide with the ones the test source set
// defines for its own assertions.
private fun JsonObject.text(key: String): String? = (this[key] as? JsonPrimitive)?.takeIf { it.isString }?.content

private fun JsonObject.number(key: String): Int? = (this[key] as? JsonPrimitive)?.takeUnless { it.isString }?.intOrNull

private fun JsonObject.flag(key: String): Boolean? =
    (this[key] as? JsonPrimitive)?.takeUnless { it.isString }?.content?.toBooleanStrictOrNull()

private fun JsonObject.obj(key: String): JsonObject? = this[key] as? JsonObject

/**
 * An array of objects, ALL of them or none: one malformed element voids the list. That is Swift's
 * `as? [[String: Any]]` cast semantics, which AcpWireParsing already follows, and the safer reading of a payload
 * whose shape we do not recognize - half a list of permission options is worse than no list at all.
 */
private fun JsonObject.objectArray(key: String): List<JsonObject>? {
    val array = this[key] as? JsonArray ?: return null
    return array.map { it as? JsonObject ?: return null }
}
