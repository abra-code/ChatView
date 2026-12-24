package com.abracode.chatview

// Port of Sources/ChatView/ChatStore.swift.
//
// The main-confined source of truth for one Chat element, and the router that pre-filters the transport's event
// stream. ChatStore owns the render model (the transcript `items`, the streaming flag, the pending-permission
// queue), builds the transport from the injected config, drains its ChatEvent stream, and reduces each event into a
// store mutation (route). Outbound, it appends the user's message optimistically, emits the host-facing
// ChatHostEvents, and hands a normalized ChatCommand to the transport.
//
// Kotlin mapping: Swift's @MainActor confinement maps to a single-threaded injected CoroutineScope
// - every `Task { ... }` becomes `scope.launch { ... }`, so route(), the send tasks, and the 50 ms flush all
// serialize on one dispatcher. AsyncStream<ChatEvent> is drained as a kotlinx ReceiveChannel. @Published fields are
// plain read-only properties here (A5 is pure logic); A6 wraps the same surface in Compose snapshot state without
// changing this class's public shape or mutation code. The scheduler is injectable for a virtual clock.

import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.runtime.mutableStateOf
import com.abracode.richtext.rendering.RichTextHighlightStyle
import com.abracode.richtext.rendering.RichTextHighlights
import com.abracode.richtext.search.RichTextRange
import com.abracode.richtext.search.RichTextSearch
import com.abracode.richtext.search.RichTextSearchOptions
import kotlin.time.Duration.Companion.milliseconds
import androidx.compose.runtime.setValue
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.put
import java.time.Instant
import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

/** A subscription handle; cancel to stop observing. Mirrors Swift's AnyCancellable at the ChatContentSource seam. */
fun interface Cancellable {
    fun cancel()
}

/**
 * The component's content + operational-config channels. In an ActionUI host these are states["content"] and
 * states["config"]. Each observer receives the current value on subscription and on every change (the @Published
 * semantics the store's dedup relies on). Cancel to stop. A protocol so any host can provide the channels and the
 * restore path is testable with a fake.
 */
interface ChatContentSource {
    fun observeChatContent(handler: (Any?) -> Unit): Cancellable
    fun observeChatConfig(handler: (Any?) -> Unit): Cancellable

    /**
     * Observes the append channel: one ChatItem JSON at a time, added to the END of the transcript on screen. The
     * content channel cannot do this, because it replaces the whole transcript and primes the agent again.
     *
     * Like the content channel it fires no entry: the host already has what it appends. An item whose id is already in
     * the transcript is ignored. Defaulted to a channel that never delivers.
     */
    fun observeChatAppend(handler: (Any?) -> Unit): Cancellable = Cancellable { }

    /**
     * Observes the lead channel: items HELD until the user sends, then placed in front of that message - for example a
     * marker naming the model that is about to answer. A host learns of a message only when it is already on screen, so
     * appending would put the marker under it; and a marker shown earlier would announce an answer to a conversation
     * the user only opened to read.
     *
     * The value is one ChatItem JSON per line and is the WHOLE waiting list: a new value replaces the old one, and an
     * empty one means nothing is waiting.
     *
     * A placed item fires no entry of its own. The entry of the message it leads carries it under `lead`, as placed.
     * An item without a timestamp is stamped with the moment it is placed, which only the store knows.
     * Defaulted to a channel that never delivers.
     */
    fun observeChatLead(handler: (Any?) -> Unit): Cancellable = Cancellable { }

    /**
     * Observes the search channel: a query String for the transcript find. A non-empty value runs the search,
     * highlights the hits and (when the configuration enables the find bar) presents the bar with that query -
     * without taking the keyboard focus, the reader being in the host's own field; "" dismisses it. null (the key
     * never set) is no opinion. Because a states channel re-delivers its current value on EVERY states change, a
     * value equal to the last one applied is ignored: the reader can close the bar without it springing back. To
     * re-open with the same term, set "" and then the term again. Defaulted to a channel that never delivers.
     */
    fun observeChatSearch(handler: (Any?) -> Unit): Cancellable = Cancellable { }
}

/** How a restored transcript relates to the agent's conversational context (the transient "prime" directive). */
internal enum class ChatPrimeDirective {
    RESUME,    // "prime": true / absent - replay the transcript into the agent NOW
    FRESH,     // "prime": false - display the transcript, seed an EMPTY context NOW
    DEFERRED,  // "prime": "defer" - display only; sync the context lazily on the next send
}

/** Whether the agent's context matches the displayed transcript (the status-bar indicator + deferred prime). */
enum class ChatContextState {
    SYNCED,    // the agent remembers the conversation shown
    PENDING,   // the conversation shown reaches the agent with the next message
    FRESH,     // intentionally empty context behind a displayed transcript ("prime": false)
}

internal class ChatStore(
    val config: ChatConfiguration,
    val logger: ChatLogger,
    private val contentSource: ChatContentSource? = null,
    scheduler: ChatScheduler? = null,
    private val hostEvents: ChatHostEventSink? = null,
    private val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate),
) {
    private val scheduler: ChatScheduler = scheduler ?: RealChatScheduler(scope)

    // --- Published render model, backed by Compose snapshot state so the ChatView composable recomposes on every
    // mutation. The mutation code below is identical to a plain-List backing (SnapshotStateList is a MutableList);
    // the A5 unit tests read these same getters and pass unchanged (snapshot reads/writes work outside composition).
    private val _items = mutableStateListOf<ChatItem>()
    val items: List<ChatItem> get() = _items
    var transcriptGeneration by mutableStateOf(0); private set    // bumped when the transcript is replaced wholesale (view resets scroll/pin)
    var isStreaming by mutableStateOf(false); private set         // a reply turn is in flight
    var awaitingReply by mutableStateOf(false); private set       // a prompt was submitted but no reply event has arrived yet
    var isConfigured by mutableStateOf(false); private set        // a viable transport was built from states["config"]; the composer gates on this
    private val _pendingPermissions = mutableStateListOf<PermissionRequest>()
    val pendingPermissions: List<PermissionRequest> get() = _pendingPermissions   // FIFO; the card shows the head

    /** The calls that were asked about. Their cards stay long: what is read does not get shorter with the answer. */
    internal var askedToolCalls by mutableStateOf<Set<String>>(emptySet())
        private set
    var plan by mutableStateOf<List<PlanEntry>>(emptyList()); private set         // the agent's current plan (whole-list replace)
    var usage by mutableStateOf<UsageInfo?>(null); private set                    // latest token/cost status, when reported
    var configOptions by mutableStateOf<List<SessionConfigOption>>(emptyList()); private set   // model/mode/... advertised at session start
    var sessionInfo by mutableStateOf<AgentSessionInfo?>(null); private set      // identity/capabilities of the live agent session (null until one is established)
    var availableCommands by mutableStateOf<List<SlashCommand>>(emptyList()); private set      // the agent's slash commands (composer menu)
    var contextState by mutableStateOf(ChatContextState.SYNCED); private set      // does the agent context match the display
    var draft by mutableStateOf("")

    // Person-to-person (v2) surfaces the view observes.
    var participants by mutableStateOf<List<Participant>>(emptyList()); private set  // group roster
    private val _typingParticipants = mutableStateListOf<TypingParticipant>()
    val typingParticipants: List<TypingParticipant> get() = _typingParticipants  // who is currently typing
    var hasEarlier by mutableStateOf(true); private set                          // false once a history page reports no more
    var isLoadingEarlier by mutableStateOf(false); private set                   // a history page is in flight
    var connectionState by mutableStateOf(ChatConnectionState.CONNECTING); private set  // link state (reportsConnectionState transports)

    /** A participant currently shown in the typing indicator. `id` is the sender key; `name` labels the row. */
    data class TypingParticipant(val id: String, val name: String?)

    var title by mutableStateOf<String?>(null); private set    // app-owned session label, passed through the transcript

    private var transport: ChatTransport? = null
    private var eventJob: Job? = null
    private var localCounter = 0L
    private var didLoadInitial = false

    // Config-injection seam (states["config"]).
    private var didConfigure = false
    // One re-configuration at a time: a config the host injects from inside one is held until it is done.
    private var isReconfiguring = false
    private var heldConfigInjection: Any? = null
    private var resolvedTransportConfig: ChatTransportConfig? = null
    private var configCancellable: Cancellable? = null

    // Coalescing: streaming deltas accumulate per item and flush at most ~20 Hz.
    private val streamBuffers = mutableMapOf<String, String>()
    private var flushJob: Job? = null

    /** The ids that sent messages had before the server gave them others, for what was begun before that. */
    private val confirmedIDs = mutableMapOf<String, String>()

    /** The thoughts of the turn in flight. Only these can go on after something has closed them. */
    private val thoughtsOfThisTurn = mutableSetOf<String>()

    /** The card of a tool call whose id the transport has used before, by that id (see showToolCall). */
    private val toolCallCards = mutableMapOf<String, String>()

    // Session transcript seam: restore-in + incremental per-entry persistence.
    private var lastLoadedContent: ChatTranscript? = null
    private var contentCancellable: Cancellable? = null
    private var appendCancellable: Cancellable? = null
    // The ids added through the append channel. The channel delivers its current value again after a reappearance and on
    // unrelated state changes, and must not add it twice.
    private val appendedItemIDs = mutableSetOf<String>()
    private var leadCancellable: Cancellable? = null
    // What waits for the next message: the host's current list without what was already placed.
    private var leadItems: List<ChatItem> = emptyList()
    // The ids already placed. A restore does not clear these, unlike appendedItemIDs: the lead channel keeps its value
    // after the send that used it, and delivering it again would put the same item in front of the next message too.
    private val placedLeadIDs = mutableSetOf<String>()
    // The last value each channel rejected, so a bad value delivered again warns once.
    private var lastRejectedAppend: String? = null
    private var lastRejectedLead: String? = null

    /** The moment of a sent message, and of the held items placed in front of it; a test sets it. */
    var now: () -> Instant = { Instant.now() }
    private var searchCancellable: Cancellable? = null

    // Transcript find: the bar's state (query, hits, cursor). Recomputed when the query changes and when the
    // FINDABLE text of the transcript changes - never per streaming delta (see refreshFindIfNeeded).
    var find by mutableStateOf(ChatFindState()); private set
    private val findTextCache = ChatSearchTextCache()
    private var findItemsSnapshot: List<ChatItem> = emptyList()
    private var lastAppliedSearchQuery: String? = null
    private var lastRejectedSearchValue: String? = null
    private var entrySequence = 0
    private var lastPrimeDirective: ChatPrimeDirective = ChatPrimeDirective.RESUME

    // Context-identity tracking behind `contextState` and the deferred prime. nil = unknown (a cancelled / errored
    // turn left a partial exchange agent-side), which forces a re-prime on the next send.
    private var wireContext: List<WireEntry>? = emptyList()

    // A restore that arrived while a turn was in flight supersedes that turn: swallow the superseded turn's terminal
    // messageEnd once so it does not re-run the turn-end bookkeeping. Reset on attach (a new event stream).
    private var supersededTurnPending = false

    // Raised by attach and teardown. An event handler that calls the host before it is done compares it afterwards:
    // when it changed, the host has replaced the transport, whose open turn is already closed, and the rest of the
    // event has no session to act on.
    private var transportGeneration = 0
    // The user's messages while the host is told about them and the transport is not yet - more than one when the host
    // sends from inside an entry. A prime from inside that window leaves them out, because the agent is about to get
    // each as its prompt.
    private val messagesBeingSent = mutableListOf<ChatMessage>()

    /** True in teardown until the transport is gone. */
    private var isTearingDown = false

    /** What waits in whenSettled. */
    private val waitingToSend = ArrayDeque<() -> Unit>()

    /** One (speaker, text) pair of the agent-visible conversation - the equality unit for context matching. */
    private data class WireEntry(val local: Boolean, val text: String)

    // Person-to-person (v2) time-based behavior state.
    private var pinnedToBottom = true            // the view reports scroll pinning (drives read marks)
    private var isNearTop = false                // the view reports a reader near the top (drives paging)
    private var sceneActive = true               // the view reports foreground/active (drives read marks)
    private var lastReadMarkItemID: String? = null   // the last id we emitted markRead up to (advance-only)
    private var isTypingActive = false           // we have an outstanding setTyping(true) not yet stopped
    private var lastTypingSentAt: Instant? = null    // throttle: when we last emitted setTyping(true)

    /** The active transport's advertised P2P capabilities (none before the transport is built). */
    private val capabilities: ChatTransportCapabilities
        get() = transport?.capabilities ?: ChatTransportCapabilities()

    /** The composer may accept input only when the transport is not connection-gated, or is connected. */
    val isConnectionReady: Boolean
        get() = !capabilities.reportsConnectionState || connectionState == ChatConnectionState.CONNECTED

    /** A one-line banner when a reporting transport is not yet connected; null otherwise. */
    val connectionBannerText: String?
        get() {
            if (!capabilities.reportsConnectionState || connectionState == ChatConnectionState.CONNECTED) {
                return null
            }
            return when (connectionState) {
                ChatConnectionState.CONNECTING -> "Connecting..."
                ChatConnectionState.RECONNECTING -> "Reconnecting..."
                ChatConnectionState.OFFLINE -> "Offline"
                ChatConnectionState.CONNECTED -> null
            }
        }

    /**
     * Loads any pre-populated transcript once, (re)starts observing runtime restores through the content channel,
     * and - unless readOnly - builds the transport and drains its event stream. Safe to call again after teardown
     * (which tears the transport / subscription down but preserves the transcript).
     */
    fun start() {
        // One-time pre-populated load (a preview / testing convenience, NOT the production path).
        if (!didLoadInitial) {
            didLoadInitial = true
            config.initialContentRaw?.let { raw ->
                val transcript = ChatTranscript.decode(raw)
                if (transcript != null) {
                    applyLoadedTranscript(transcript)
                    lastLoadedContent = transcript
                } else {
                    logger.log("Chat properties.content is not a decodable transcript; ignoring", ChatLogLevel.WARNING)
                }
            }
        }
        // (Re)subscribe to runtime restores through the content channel. The dedup against lastLoadedContent ignores
        // the subscription's immediate delivery of a value already loaded.
        if (contentCancellable == null) {
            contentSource?.let { source ->
                contentCancellable = source.observeChatContent { newContent -> reconcileRestoredContent(newContent) }
            }
        }

        // Append and lead, in readOnly too: a history viewer may show a marker about its conversation, and neither
        // channel touches a transport. With no composer, a held item simply stays held.
        if (appendCancellable == null) {
            contentSource?.let { source ->
                appendCancellable = source.observeChatAppend { value -> reconcileAppendedItem(value) }
            }
        }
        if (leadCancellable == null) {
            contentSource?.let { source ->
                leadCancellable = source.observeChatLead { value -> reconcileLeadItems(value) }
            }
        }

        // The search channel: a host's query for the transcript find. Subscribed in readOnly too - a history
        // viewer opened from a filtered list is the main reason it exists.
        if (searchCancellable == null) {
            contentSource?.let { source ->
                searchCancellable = source.observeChatSearch { value -> reconcileSearchQuery(value) }
            }
        }

        // readOnly is the history-viewer mode: no transport, no config observation.
        if (config.readOnly) {
            return
        }

        // (Re)subscribe to the host-injected operational config. The sink delivers the current value on subscription
        // AND on every change, so init-time injection is never "too late".
        if (configCancellable == null) {
            contentSource?.let { source ->
                configCancellable = source.observeChatConfig { newConfig -> reconcileConfig(newConfig) }
            }
        }

        // Reappearance: rebuild the torn-down transport from the frozen decision (ignoring any post-freeze change).
        val resolved = resolvedTransportConfig
        if (didConfigure && transport == null && resolved != null) {
            val rebuilt = ChatTransportRegistry.shared.makeIfViable(resolved.protocolName, resolved.settings, logger)
            if (rebuilt != null) {
                attach(rebuilt)
            }
        }
    }

    // MARK: - Config injection (states["config"]) -> deferred, frozen transport

    /**
     * Handles a host-injected operational config. Builds the transport the FIRST time the config resolves to a
     * viable one; after that an IDENTICAL config is ignored while a DIFFERENT viable one RE-CONFIGURES (close the turn
     * in flight + tear down + attach + re-prime). A not-yet-viable config neither builds nor re-configures. Internal so
     * tests can drive it.
     */
    fun reconcileConfig(raw: Any?) {
        if (config.readOnly) {
            return
        }
        // Applying a config fires entries, which reach the host inline, and a host that answers by writing any state
        // gets this channel re-delivered. Handled right there, the inner call would attach a transport that the outer
        // one then replaces. So the value is held, and not dropped: it may name a config newer than the one being
        // applied. When it does not, the dedup discards it below.
        if (isReconfiguring) {
            logger.log("Chat config re-injected during a re-configuration; holding it until this one finishes", ChatLogLevel.VERBOSE)
            heldConfigInjection = raw
            return
        }
        isReconfiguring = true
        try {
            applyTransportConfig(raw)
            // A loop and not recursion, with a limit: a host that answers every entry with a config it has never sent
            // before would otherwise never come to rest.
            var applied = 0
            while (true) {
                val held = heldConfigInjection ?: break
                heldConfigInjection = null
                applied += 1
                if (applied > MAX_HELD_CONFIG_INJECTIONS) {
                    logger.log("Chat config kept changing during its own re-configuration; ignoring further injections", ChatLogLevel.WARNING)
                    break
                }
                applyTransportConfig(held)
            }
        } finally {
            isReconfiguring = false
            sendWaiting()
        }
    }

    /** Applies one config. Only reconcileConfig calls this; it keeps two of these from overlapping. */
    private fun applyTransportConfig(raw: Any?) {
        val parsed = parseTransportConfig(raw) ?: return   // no config object yet - stay inert
        val (protocolName, transportSettings) = parsed
        // Dedup: the resolved config only re-applies when it actually CHANGED.
        val resolved = resolvedTransportConfig
        if (didConfigure && resolved != null &&
            resolved.protocolName == protocolName && resolved.settings == transportSettings
        ) {
            return
        }
        val built = ChatTransportRegistry.shared.makeIfViable(protocolName, transportSettings, logger)
        if (built == null) {
            logger.log(
                "Chat config for protocol '$protocolName' is not viable yet; awaiting a complete states[\"config\"]",
                ChatLogLevel.VERBOSE,
            )
            return
        }
        if (didConfigure) {
            // Re-configuration: stop the old transport cleanly and clear any in-flight turn state it can no longer
            // resolve, plus the old session's status surfaces (the new session re-emits its own at sessionReady).
            logger.log("Chat config changed; re-configuring the transport (protocol '$protocolName')", ChatLogLevel.VERBOSE)
            eventJob?.cancel()
            eventJob = null
            // First close the turn this interrupts. The host cannot see that one is in flight, and its agent is about
            // to be stopped, so no MessageEnd is coming. Without this, text the user has already read would leave the
            // screen, fire no entry, and be missing from what the new transport is primed with.
            val generation = transportGeneration
            closeInterruptedTurn("The conversation was handed to another agent before this finished.")
            if (generation != transportGeneration) {
                // The host has closed the chat from inside an entry. start() applies the configuration of then.
                scope.launch { built.stop() }
                return
            }
            discardStreamedText()
            _pendingPermissions.clear()
            scheduler.cancel(readMarkKey)   // it is about an item of the old transport
            forgetTyping()
            isLoadingEarlier = false        // nobody will answer the old transport's request
            hasEarlier = true               // the new one has not said yet
            isStreaming = false
            awaitingReply = false
            plan = emptyList()
            usage = null
            configOptions = emptyList()
            availableCommands = emptyList()
            val old = transport
            transport = null
            scope.launch { old?.stop() }
        }
        didConfigure = true
        resolvedTransportConfig = ChatTransportConfig(protocolName = protocolName, settings = transportSettings)
        isConfigured = true
        attach(built)
    }

    /**
     * Parses the config channel's value into (protocolName, transport). Accepts a dict / map, a JSON string, or JSON
     * bytes. A missing `protocol` defaults to "local"; a missing `transport` is an empty object. Null when there is
     * no config object.
     */
    private fun parseTransportConfig(raw: Any?): Pair<String, JsonObject>? {
        val dict = rawToJsonObject(raw) ?: return null
        val protocolName = (dict["protocol"] as? JsonPrimitive)?.takeIf { it.isString }?.content
            ?: ChatTransportRegistry.reservedLocalName
        val transportSettings = dict["transport"] as? JsonObject ?: JsonObject(emptyMap())
        return protocolName to transportSettings
    }

    /** Installs a built transport and starts draining its event stream. */
    private fun attach(transport: ChatTransport) {
        this.transport = transport
        transportGeneration += 1
        connectionState = ChatConnectionState.CONNECTING   // ignored unless the transport reports it; re-gates a rebuild
        // A freshly attached transport fronts a NEW agent session (context known-empty until a prime reaches it), and
        // is a new event stream (a stale supersession flag must not swallow a real turn end).
        wireContext = emptyList()
        supersededTurnPending = false
        // A new transport is a new agent session: the old one's identity must not linger (it names a pid and a
        // session id that are both gone) until the new one reports.
        sessionInfo = null
        // Seed the new transport's wire history from any already-restored items (applying the last prime directive).
        primeTransportFromItems()
        // Lazy, so eventJob is set before the job runs. On Main.immediate it runs inline, and an event it routes can make
        // the host inject a config, which has to find this job to cancel it.
        val job = scope.launch(start = CoroutineStart.LAZY) {
            transport.start()
            for (event in transport.events) {
                // Receiving an event that is already queued does not check for cancellation. This transport may have
                // been abandoned while the previous event was routed, and the store now belongs to the next one.
                if (!isActive) {
                    break
                }
                route(event)
            }
        }
        eventJob = job
        job.start()
        loadEarlierIfNearTop()   // no event says that a transport is ready which does not report its connection
    }

    /**
     * Seeds the active transport's wire history from the current transcript's message items, so a continued
     * conversation is sent with its prior turns as context. No-op when no transport exists yet. Called synchronously
     * from applyLoadedTranscript and attach, always before any subsequent prompt.
     */
    private fun primeTransportFromItems() {
        val transport = this.transport ?: return
        // Reserve every loaded item id first (ALL ids, including thoughts / tool cards), so a continued turn cannot
        // mint an id the transport already used. Id reservation is collision safety, independent of the prime choice.
        transport.reserveIDs(items.map { it.id })
        val current = wireEntries(itemsToPrime())
        when (lastPrimeDirective) {
            ChatPrimeDirective.RESUME -> {
                // Context follows display, immediately (the documented default).
                transport.primeHistory(messageItems())
                wireContext = current
                contextState = ChatContextState.SYNCED
            }
            ChatPrimeDirective.FRESH -> {
                // "prime": false shows the transcript but seeds an EMPTY wire history. Never re-primed at send time.
                transport.primeHistory(emptyList())
                wireContext = emptyList()
                contextState = if (current.isEmpty()) ChatContextState.SYNCED else ChatContextState.FRESH
            }
            ChatPrimeDirective.DEFERRED -> {
                // Display only: the agent is untouched. Synced if its context already matches the display, else pending.
                contextState = if (wireContext == current) ChatContextState.SYNCED else ChatContextState.PENDING
            }
        }
    }

    /**
     * The transcript without [messagesBeingSent]. The text is compared too, because the host may have loaded another
     * conversation meanwhile, with its own message under the same id.
     */
    private fun itemsToPrime(): List<ChatItem> {
        if (messagesBeingSent.isEmpty()) return items
        return items.filterNot { item ->
            item is ChatItem.Message && messagesBeingSent.any { it.id == item.message.id && it.text == item.message.text }
        }
    }

    /** The transcript's message items (role + text) - the payload primeHistory takes. */
    private fun messageItems(): List<ChatMessage> =
        itemsToPrime().mapNotNull { (it as? ChatItem.Message)?.message }

    // MARK: - User intent

    /**
     * Runs [action], which sends something the user wrote. When the host asks for it from inside a switch or close, the
     * transport there still is would not carry it out, so it waits for the next one, or for there being none. It also
     * waits behind what is waiting already: the host may send while those go out.
     */
    private fun whenSettled(action: () -> Unit) {
        if (mustWait) {
            waitingToSend.addLast(action)
        } else {
            action()
        }
    }

    private val isBetweenTransports: Boolean get() = isReconfiguring || isTearingDown

    private val mustWait: Boolean get() = isBetweenTransports || waitingToSend.isNotEmpty()

    private fun sendWaiting() {
        // One at a time: an action can tell the host, which may switch or close again.
        while (!isBetweenTransports && waitingToSend.isNotEmpty()) {
            val action = waitingToSend.removeFirst()
            try {
                action()
            } catch (error: Throwable) {
                // The host has thrown. The rest still go out: left here, they would hold up every later message.
                sendWaiting()
                throw error
            }
        }
    }

    /** Submits the current composer draft, if non-empty. `replyTo` quotes a message. */
    fun submitDraft(replyTo: String? = null) {
        val text = draft.trim()
        if (text.isEmpty()) {
            return
        }
        draft = ""
        stopTypingSignal()                 // sending ends the typing state
        send(text, replyTo)
    }

    /**
     * Appends the user's message optimistically, emits Send / MessageFinalized, and forwards it to the transport. A
     * plain send goes as Prompt (the v1 path); a reply goes as SendMessage when both the document's replies feature
     * and the transport's replies capability allow it. A readReceipts transport starts the message at sending.
     */
    fun send(text: String, replyTo: String? = null) = sendReply(text, replyTo?.let(::currentID))

    /**
     * The time of now, but not earlier than the newest one in the transcript that is at most an hour ahead: a clock that
     * is a little off must not put the message on the day before. A time further ahead does not count, so that one item
     * dated far in the future does not date every message after it.
     */
    private fun momentOfSending(): String {
        val clock = now()
        val limit = clock.plusSeconds(3600)
        val times = (items + leadItems).mapNotNull { ChatTimestamp.parse(it.timestamp) }.filter { it <= limit }
        return ChatTimestamp.format(maxOf(clock, times.maxOrNull() ?: clock))
    }

    private fun sendReply(text: String, replyTo: String?) {
        // Before the deferred sync, so a placed item the agent must know about is part of what that sync primes.
        val moment = momentOfSending()   // also for what leads the message
        val placed = placeLeadItems(moment)
        if (!mustWait) {
            syncDeferredContext()
        }
        localCounter += 1
        val itemID = "user-$localCounter"
        val repliesAllowed = replyTo != null && config.features.replies && capabilities.replies
        val replyRef = if (repliesAllowed) replyTo?.let { makeReplyRef(it) } else null
        val status: MessageStatus? = if (capabilities.readReceipts) MessageStatus.SENDING else null
        val message = ChatMessage(id = itemID, role = ChatRole.LOCAL, text = text, isStreaming = false,
            timestamp = moment, status = status, replyTo = replyRef)
        _items.add(ChatItem.Message(message))
        refreshFindIfNeeded()
        // These three reach the host inline, and it may answer with another transport or transcript.
        val transportBefore = transportGeneration
        val transcriptBefore = transcriptGeneration
        messagesBeingSent.add(message)
        var isTold = false
        try {
            emit(ChatHostEvent.Send)
            emit(ChatHostEvent.MessageFinalized)
            // The host may have loaded another conversation, which does not have the message, and must not save it there.
            if (transcriptBefore == transcriptGeneration) {
                fireEntry("message", itemID, lead = placed) { itemElement(ChatItem.Message(message)) }
            }
            isTold = true
        } finally {
            // When the host throws: a message left here would be missing from every later prime.
            if (!isTold) {
                messagesBeingSent.remove(message)
            }
        }
        whenSettled {
            if (transportBefore != transportGeneration || transcriptBefore != transcriptGeneration) {
                syncDeferredContext()   // a "defer" directive waits for the next send, and this is it
            }
            messagesBeingSent.remove(message)
            transmit(message, if (repliesAllowed) replyTo else null, transcriptBefore)
        }
    }

    /**
     * Hands a message to the transport there is now. [transcript] is the generation it was added to: a restore since then
     * may have brought another message with its id.
     */
    private fun transmit(message: ChatMessage, replyTo: String?, transcript: Int) {
        val itemID = message.id
        val text = message.text
        if (this.transport == null && didConfigure) {
            // The chat is closed: nobody will send it, so let the user retry.
            changeSending(itemID, MessageStatus.FAILED, transcript)
            return
        }
        val transport = this.transport
        // A messageIdentity transport always sends through SendMessage (carrying the optimistic itemID as localID); a
        // v1 / agent transport still uses Prompt, byte-for-byte as before.
        val sendsReply = replyTo != null && capabilities.replies   // the transport may be another one by now
        val useMessageSend = capabilities.messageIdentity || sendsReply
        if (useMessageSend) {
            val ref = if (sendsReply) replyTo else null
            scope.launch { transport?.send(ChatCommand.SendMessage(text = text, replyTo = ref, localID = itemID)) }
        } else {
            // Enter the awaiting-reply state until the terminal messageEnd / error (or a restore). Not for a SendMessage:
            // between people no messageEnd comes that would clear it.
            awaitingReply = true
            scope.launch { transport?.send(ChatCommand.Prompt(text = text)) }
        }
        if (!capabilities.readReceipts) {
            // It was added for a transport that reports how far a message has come. This one, after a switch, does not, and
            // "sending" would stay for good.
            changeSending(itemID, null, transcript)
        }
    }

    /** Changes the status of a message that is SENDING in this transcript. */
    private fun changeSending(itemID: String, status: MessageStatus?, transcript: Int) {
        val current = (item(itemID) as? ChatItem.Message)?.message
        if (transcript == transcriptGeneration && current?.status == MessageStatus.SENDING) {
            mutateMessage(itemID, "send") { it.copy(status = status) }
        }
    }

    /**
     * The lazy half of a deferred restore: when the displayed conversation has not reached the agent, replay it NOW,
     * synchronously before the prompt is dispatched. Skipped when the agent's context already matches the display; a
     * fresh context is never re-primed. Called at the top of send().
     */
    private fun syncDeferredContext() {
        if (contextState != ChatContextState.PENDING) {
            return
        }
        val transport = this.transport ?: return
        val current = wireEntries(itemsToPrime())
        if (wireContext != current) {
            transport.primeHistory(messageItems())
        }
        wireContext = current
        contextState = ChatContextState.SYNCED
    }

    /**
     * Requests cancellation of the in-flight turn. The waiting permission requests go at once, as no option may allow
     * something in a turn that the user has ended. The transport ends them on its side (see ChatCommand.Cancel).
     */
    fun stop() {
        val generation = transportGeneration
        _pendingPermissions.clear()
        emit(ChatHostEvent.Stop)
        if (generation != transportGeneration) {
            return   // the turn ended with its transport
        }
        val transport = this.transport
        scope.launch { transport?.send(ChatCommand.Cancel) }
    }

    /** Changes a session option from the status-line menus. Deliberately NOT optimistic. */
    fun setConfigOption(optionID: String, value: String) {
        val transport = this.transport
        scope.launch { transport?.send(ChatCommand.SetConfigOption(optionID = optionID, value = value)) }
    }

    /** Answers a pending permission request (`optionID` = a choice, or null for a dismissal). */
    fun respondToPermission(requestID: String, optionID: String?) {
        _pendingPermissions.removeAll { it.id == requestID }
        val transport = this.transport
        scope.launch { transport?.send(ChatCommand.PermissionResponse(requestID = requestID, optionID = optionID)) }
    }

    // MARK: - Person-to-person (v2) affordance availability (view display gating)

    val canReact: Boolean get() = config.features.reactions && capabilities.reactions
    val canEditMessages: Boolean get() = config.features.editing && capabilities.editing
    val canDeleteMessages: Boolean get() = config.features.deletion && capabilities.deletion
    val canReply: Boolean get() = config.features.replies && capabilities.replies
    val canAttach: Boolean get() = config.attachEnabled

    /** Emits the attach host event (the composer paperclip). No-op when the host did not enable attach. */
    fun triggerAttach() {
        emit(ChatHostEvent.Attach)
    }

    // MARK: - Person-to-person (v2) command helpers (view -> transport)

    /** Toggles the local user's reaction with `emoji` (remove when already mine, else add). */
    fun toggleReaction(itemID: String, emoji: String) {
        if (!config.features.reactions || !capabilities.reactions) {
            return
        }
        val currentID = currentID(itemID)
        val mine = reactions(currentID)?.firstOrNull { it.emoji == emoji }?.mine ?: false
        val transport = this.transport
        scope.launch { transport?.send(ChatCommand.ToggleReaction(itemID = currentID, emoji = emoji, add = !mine)) }
    }

    /** Edits an own message. Not optimistic: the transport confirms with messageEdited. */
    fun editMessage(itemID: String, newText: String) {
        if (!config.features.editing || !capabilities.editing) {
            return
        }
        val trimmed = newText.trim()
        if (trimmed.isEmpty()) {
            return
        }
        val transport = this.transport
        val currentID = currentID(itemID)
        scope.launch { transport?.send(ChatCommand.EditMessage(itemID = currentID, newText = trimmed)) }
    }

    /** Deletes an own message. Not optimistic: the transport confirms with messageDeleted. */
    fun deleteMessage(itemID: String) {
        if (!config.features.deletion || !capabilities.deletion) {
            return
        }
        val transport = this.transport
        val currentID = currentID(itemID)
        scope.launch { transport?.send(ChatCommand.DeleteMessage(itemID = currentID)) }
    }

    /**
     * Retries a failed message OR a failed file / voice transfer. Not feature-gated - resend is intrinsic to sending;
     * it only reaches a P2P transport that produced the failed state. Both reuse the one ResendMessage command.
     */
    fun resendMessage(itemID: String) {
        if (transport == null) {
            return   // the chat is closed: nobody would send it
        }
        val id = currentID(itemID)
        val transcript = transcriptGeneration
        when (val existing = item(id)) {
            is ChatItem.Message -> {
                if (existing.message.status != MessageStatus.FAILED) {
                    return
                }
                mutateMessage(id, "resend") { it.copy(status = MessageStatus.SENDING) }
            }
            is ChatItem.File -> {
                if (existing.file.transferStatus != FileTransferStatus.FAILED) {
                    return
                }
                mutateFile(id, fireEntry = false) {
                    it.copy(transferStatus = FileTransferStatus.TRANSFERRING, progress = 0.0)
                }
            }
            else -> return
        }
        whenSettled {
            val transport = this.transport
            if (transport != null) {
                scope.launch { transport.send(ChatCommand.ResendMessage(itemID = id)) }
            } else {
                // The host has closed the chat. Nobody will send it, so let the user retry.
                changeSending(id, MessageStatus.FAILED, transcript)
                val file = (item(id) as? ChatItem.File)?.file
                if (transcript == transcriptGeneration && file?.transferStatus == FileTransferStatus.TRANSFERRING) {
                    mutateFile(id, fireEntry = false) { it.copy(transferStatus = FileTransferStatus.FAILED) }   // as the host knows it
                }
            }
        }
    }

    /** Cancels an in-flight file / voice transfer. */
    fun cancelFileTransfer(itemID: String) {
        if (!capabilities.fileTransfer) {
            return
        }
        val transport = this.transport
        scope.launch { transport?.send(ChatCommand.CancelFileTransfer(itemID = itemID)) }
    }

    // MARK: - Person-to-person (v2) store-initiated behaviors

    /**
     * The view reports whether the reader is near the top. The previous page is requested then, or as soon as there is a
     * connection.
     */
    fun setNearTop(isNearTop: Boolean) {
        this.isNearTop = isNearTop
        loadEarlierIfNearTop()
    }

    /**
     * Requests the previous page when the transport pages and there is (or may be) earlier history that is not loading
     * already. Without a connection the request could get lost.
     */
    private fun loadEarlierIfNearTop() {
        val topID = items.firstOrNull()?.id
        if (!isNearTop || !capabilities.paging || !isConnectionReady || !hasEarlier || isLoadingEarlier || topID == null) {
            return
        }
        isLoadingEarlier = true
        val transport = this.transport
        scope.launch { transport?.send(ChatCommand.LoadEarlier(beforeItemID = topID, limit = 50)) }
    }

    /** The view reports whether the transcript is pinned to the bottom (drives read receipts). */
    fun setPinnedToBottom(pinned: Boolean) {
        pinnedToBottom = pinned
        maybeScheduleReadMark()
    }

    /** The view reports whether the scene is active / foreground (drives read receipts). */
    fun setSceneActive(active: Boolean) {
        sceneActive = active
        maybeScheduleReadMark()
    }

    /** Composer text activity: emit an outgoing typing signal, throttled to at most one per typingThrottle. */
    fun notifyComposerActivity() {
        if (!capabilities.typing) {
            return
        }
        val now = scheduler.now
        val last = lastTypingSentAt
        if (last != null && (now.toEpochMilli() - last.toEpochMilli()) < typingThrottleMillis) {
            return
        }
        lastTypingSentAt = now
        isTypingActive = true
        val transport = this.transport
        scope.launch { transport?.send(ChatCommand.SetTyping(isTyping = true)) }
    }

    /** Ends the outgoing typing state (on send, clear, or blur). A no-op when not currently typing. */
    fun stopTypingSignal() {
        if (!capabilities.typing || !isTypingActive) {
            return
        }
        isTypingActive = false
        lastTypingSentAt = null
        val transport = this.transport
        scope.launch { transport?.send(ChatCommand.SetTyping(isTyping = false)) }
    }

    /** Finishes the transport and tears down. Called from the view's onDisappear; idempotent. */
    fun teardown() {
        isTearingDown = true
        try {
            endSession()
        } finally {
            isTearingDown = false
            sendWaiting()
        }
    }

    private fun endSession() {
        transportGeneration += 1
        eventJob?.cancel()
        eventJob = null
        contentCancellable?.cancel()
        contentCancellable = null
        appendCancellable?.cancel()
        appendCancellable = null
        leadCancellable?.cancel()
        leadCancellable = null
        searchCancellable?.cancel()
        searchCancellable = null
        configCancellable?.cancel()
        configCancellable = null
        heldConfigInjection = null   // from inside a switch, which would open the chat again
        // As in a re-configuration: nothing will end the turn in flight, and the store outlives the view, so the user
        // comes back to these items and start() primes the rebuilt transport from them.
        closeInterruptedTurn("The conversation was closed before this finished.")
        discardStreamedText()
        _pendingPermissions.clear()
        scheduler.cancel(readMarkKey)
        forgetTyping()
        // Clear the in-flight turn state too: the store outlives a disappear/reappear cycle, so a turn abandoned by
        // teardown must not leave isStreaming / awaitingReply stuck true.
        isStreaming = false
        awaitingReply = false
        connectionState = ChatConnectionState.CONNECTING   // reset for cleanliness; the composer is gated by isConfigured while torn down
        sessionInfo = null                                 // the agent is being stopped; its session id and pid name nothing after this
        isLoadingEarlier = false                           // nobody will answer the request; hasEarlier stays, start() resumes this conversation
        val transport = this.transport
        this.transport = null
        scope.launch { transport?.stop() }
    }

    // MARK: - Router (pre-filter): ChatEvent -> store mutation

    // Internal (not private) so tests can drive the reduction directly.
    // --- Find (transcript search). ---

    /**
     * Set the query. With [debounce] > 0 (the bar, per keystroke) the query is published at once so the field
     * stays responsive, and the search itself runs once typing pauses; a host's channel and the tests pass zero and
     * get the hits immediately.
     */
    fun setFindQuery(query: String, debounce: Duration = Duration.ZERO) {
        if (find.query == query) return
        find = find.copy(query = query)
        if (debounce > Duration.ZERO) {
            scheduler.schedule(findQueryDebounceKey, debounce) { recomputeFind() }
        } else {
            scheduler.cancel(findQueryDebounceKey)
            recomputeFind()
        }
    }

    fun setFindOptions(options: RichTextSearchOptions) {
        if (find.options == options) return
        find = find.copy(options = options)
        recomputeFind()
    }

    fun setFindScope(scope: Set<ChatSearchScope>) {
        if (find.scope == scope) return
        find = find.copy(scope = scope)
        recomputeFind()
    }

    fun findNext() {
        find = find.stepped(1)
    }

    fun findPrevious() {
        find = find.stepped(-1)
    }

    /**
     * Show the bar. With [focus] (the reader's own gesture) its field takes focus, again if the bar is already
     * open; without it (a host's search channel) the bar appears and focus stays where the reader is typing.
     */
    fun presentFind(focus: Boolean = true) {
        find = find.copy(isPresented = true, focusRequests = if (focus) find.focusRequests + 1 else find.focusRequests)
    }

    /** The bar took the focus `focusRequests` asked for. */
    fun markFindFocusHonored() {
        find = find.copy(focusHonored = find.focusRequests)
    }

    /** Hide the bar and clear the query, so nothing stays painted. */
    fun dismissFind() {
        find = find.copy(isPresented = false)
        setFindQuery("")
    }

    /**
     * The search channel's value: a query String ("" dismisses; null is no opinion). A non-empty query runs and
     * presents the bar (without focus) when the configuration has one; with `find` off it only highlights. A value
     * equal to the last one applied is ignored - the channel re-delivers on every states change.
     */
    private fun reconcileSearchQuery(value: Any?) {
        if (value == null) return
        val query = value as? String
        if (query == null) {
            val description = value.toString()
            if (description != lastRejectedSearchValue) {
                lastRejectedSearchValue = description
                logger.log("Chat search value is not a String; ignoring", ChatLogLevel.WARNING)
            }
            return
        }
        if (query == lastAppliedSearchQuery) return
        lastAppliedSearchQuery = query
        if (query.isBlank()) {
            if (find.isPresented || find.query.isNotEmpty()) dismissFind()
            return
        }
        setFindQuery(query)
        if (config.showFindBar) presentFind(focus = false)
    }

    private fun recomputeFind() {
        findItemsSnapshot = _items.toList()
        findTextCache.retain(findItemsSnapshot.mapTo(HashSet()) { it.id })
        val hits = ChatSearch.matches(findItemsSnapshot, find.query, find.options, find.scope, findTextCache, askedToolCalls)
        find = find.withHits(hits)
    }

    /**
     * Called after every change to `items`. Re-searches only when the text the search looks at changed. Most items
     * are untouched between two snapshots and compare equal by identity, so the common streaming delta costs one
     * pass of reference compares; a changed item is asked for its searchable fields, and a streaming message or a
     * running tool call has none, so a delta on one never re-runs the search - the item is searched when it settles.
     */
    private fun refreshFindIfNeeded() {
        if (find.query.isEmpty()) return
        val previous = findItemsSnapshot
        if (!findableTextChanged(previous, _items)) return
        recomputeFind()
    }

    private fun findableTextChanged(old: List<ChatItem>, new: List<ChatItem>): Boolean {
        if (old.size != new.size) return true
        for (i in old.indices) {
            val before = old[i]
            val after = new[i]
            if (before === after || before == after) continue
            // A re-keyed item (the server confirming an optimistic message's id) keeps its text and loses its
            // hits, which are stored by id.
            if (before.id != after.id) return true
            val limits = ChatSearch.limits(after, askedToolCalls)
            if (ChatSearch.searchableFields(before, find.scope, limits) != ChatSearch.searchableFields(after, find.scope, limits)) {
                return true
            }
        }
        return false
    }

    /** Routes one transport event onto the transcript, then re-searches if the findable text changed. */
    fun route(event: ChatEvent) {
        routeEvent(event)
        refreshFindIfNeeded()
    }

    private fun routeEvent(event: ChatEvent) {
        val generation = transportGeneration
        when (event) {
            is ChatEvent.SessionReady -> {
                configOptions = event.configOptions
                logger.log("Chat session ready: ${event.sessionID}", ChatLogLevel.VERBOSE)
            }

            is ChatEvent.SessionEventReceived -> {
                val item = ChatItem.SessionEventItem(event.event)
                _items.add(item)
                fireEntry("sessionEvent", item.id) { itemElement(item) }
            }

            is ChatEvent.SessionInfo -> {
                sessionInfo = event.info
                fireEntry("session", event.info.sessionId) {
                    chatJson.encodeToJsonElement(AgentSessionInfo.serializer(), event.info)
                }
            }

            is ChatEvent.MessageStart -> {
                finalizeOpenThoughts()
                if (generation != transportGeneration) return
                val index = anyItemIndex(event.itemID)
                if (index == null) {
                    _items.add(ChatItem.Message(ChatMessage(id = event.itemID, role = event.role, text = "", isStreaming = true)))
                } else {
                    // The same message once more. It is written anew in its place, as two rows with one id would share the
                    // text and crash the list. Its text stays until the new one comes.
                    val existing = items[index] as? ChatItem.Message
                    if (existing == null) {
                        logger.log("Chat: a message starts with the id '${event.itemID}' of another kind of item; ignoring", ChatLogLevel.VERBOSE)
                        return
                    }
                    _items[index] = ChatItem.Message(existing.message.copy(isStreaming = true))
                }
                streamBuffers[event.itemID] = ""
                if (event.role != ChatRole.LOCAL) {
                    isStreaming = true
                }
            }

            is ChatEvent.MessageDelta -> {
                if (streamBuffers[event.itemID] != null) {
                    streamBuffers[event.itemID] = streamBuffers[event.itemID] + event.text
                    scheduleFlush()
                } else if (anyItemIndex(event.itemID) != null) {
                    logger.log("Chat: text for '${event.itemID}', which is complete; ignoring", ChatLogLevel.VERBOSE)
                } else {
                    // A delta with no prior start: open an agent message implicitly.
                    _items.add(ChatItem.Message(ChatMessage(id = event.itemID, role = ChatRole.AGENT, text = "", isStreaming = true)))
                    streamBuffers[event.itemID] = event.text
                    isStreaming = true
                    scheduleFlush()
                }
            }

            is ChatEvent.MessageEnd -> {
                finalizeMessage(event.itemID, event.stopReason)
            }

            is ChatEvent.ThoughtDelta -> {
                if (config.surfaces.thoughts == ChatConfiguration.SurfaceMode.HIDDEN) {
                    return
                }
                val index = anyItemIndex(event.itemID)
                if (streamBuffers[event.itemID] != null) {
                    streamBuffers[event.itemID] = streamBuffers[event.itemID] + event.text
                } else if (index != null) {
                    // A thought has no end of its own. This one was closed by something else, a permission request for
                    // example, and goes on now.
                    val existing = items[index] as? ChatItem.Thought
                    if (existing == null) {
                        logger.log("Chat: a thought has the id '${event.itemID}' of another kind of item; ignoring", ChatLogLevel.VERBOSE)
                        return
                    }
                    if (event.itemID !in thoughtsOfThisTurn) {
                        logger.log("Chat: text for the thought '${event.itemID}', whose turn is over; ignoring", ChatLogLevel.VERBOSE)
                        return
                    }
                    _items[index] = ChatItem.Thought(existing.thought.copy(isStreaming = true))
                    streamBuffers[event.itemID] = existing.thought.text + event.text
                    isStreaming = true
                } else {
                    _items.add(ChatItem.Thought(ChatMessage(id = event.itemID, role = ChatRole.AGENT, text = "", isStreaming = true)))
                    thoughtsOfThisTurn.add(event.itemID)
                    streamBuffers[event.itemID] = event.text
                    isStreaming = true
                }
                scheduleFlush()
            }

            is ChatEvent.ToolCall -> {
                finalizeOpenThoughts()
                if (generation != transportGeneration) return
                if (config.surfaces.toolCalls == ChatConfiguration.SurfaceMode.HIDDEN) {
                    return
                }
                showToolCall(event.call)
            }

            is ChatEvent.ToolCallUpdateEvent -> {
                if (config.surfaces.toolCalls == ChatConfiguration.SurfaceMode.HIDDEN) {
                    return
                }
                val index = toolCallIndex(toolCallCards[event.update.id] ?: event.update.id)
                if (index == null) {
                    logger.log("Chat tool_call_update for unknown call '${event.update.id}'; ignoring", ChatLogLevel.VERBOSE)
                    return
                }
                var call = (items[index] as? ChatItem.ToolCall)?.call ?: return
                val u = event.update
                if (u.title != null) call = call.copy(title = u.title)
                if (u.kind != null) call = call.copy(kind = u.kind)
                if (u.status != null) call = call.copy(status = u.status)
                if (u.contentText != null) call = call.copy(contentText = u.contentText)
                if (u.diff != null) call = call.copy(diff = u.diff)
                if (u.rawInput != null) call = call.copy(rawInput = u.rawInput)
                if (u.rawOutput != null) call = call.copy(rawOutput = u.rawOutput)
                _items[index] = ChatItem.ToolCall(call)
                fireEntryForCompletedToolCall(call)
            }

            is ChatEvent.PermissionRequestEvent -> {
                finalizeOpenThoughts()
                if (generation != transportGeneration) return
                val shown = event.request.copy(toolCallID = event.request.toolCallID?.let { toolCallCards[it] ?: it })
                shown.toolCallID?.let { askedToolCalls = askedToolCalls + it }
                // One with an id that waits is asked anew, in the place of the first: an answer names only the id.
                val index = _pendingPermissions.indexOfFirst { it.id == shown.id }
                if (index < 0) _pendingPermissions.add(shown) else _pendingPermissions[index] = shown
                isStreaming = true
                emit(ChatHostEvent.ToolApprovalRequested)
            }

            is ChatEvent.PermissionResolved -> {
                // Somebody else settled this one: a second device attached to the same remote session answered it, or
                // the bridge default-denied it on a timeout. Drop the gate without sending an answer of our own - the
                // answer already happened upstream. An id we never saw is normal (we may have attached after the
                // request was issued), so this is a no-op rather than a warning.
                _pendingPermissions.removeAll { it.id == event.requestID }
            }

            is ChatEvent.ResumeCheckpoint -> {
                fireResumeCheckpoint(event.sessionID, event.afterSeq)
            }

            is ChatEvent.Plan -> {
                if (config.surfaces.plan == ChatConfiguration.SurfaceMode.HIDDEN) {
                    return
                }
                // The agent re-emits its WHOLE plan as it progresses: replace, never merge.
                plan = event.entries
                fireEntry("plan", null) { chatJson.encodeToJsonElement(ListSerializer(PlanEntry.serializer()), event.entries) }
            }

            is ChatEvent.Usage -> {
                usage = event.usage
                fireEntry("usage", null) { chatJson.encodeToJsonElement(UsageInfo.serializer(), event.usage) }
            }

            is ChatEvent.CurrentModeChanged -> {
                // current_mode_update names only the new value; it targets the mode option (by category, else id "mode").
                val index = configOptions.indexOfFirst { it.category == "mode" || it.id == "mode" }
                if (index < 0) {
                    logger.log("Chat current_mode_update '${event.modeID}' with no mode option; ignoring", ChatLogLevel.VERBOSE)
                    return
                }
                configOptions = configOptions.toMutableList().also {
                    it[index] = it[index].copy(currentValue = event.modeID)
                }
            }

            is ChatEvent.CommandsAvailable -> {
                // The agent re-emits its WHOLE command set as it changes: replace, never merge.
                availableCommands = event.commands
            }

            is ChatEvent.ConfigOptionsChanged -> {
                // A setter's confirmation: the refreshed option set replaces the display.
                configOptions = event.options
            }

            is ChatEvent.Image -> {
                receive(ChatItem.Image(ChatImageItem(id = event.itemID, role = event.role, image = event.image)), "image")
            }

            is ChatEvent.ImageAdded -> {
                receive(ChatItem.Image(event.item), "image")
            }

            is ChatEvent.System -> {
                localCounter += 1
                val itemID = "system-$localCounter"
                _items.add(ChatItem.System(id = itemID, text = event.text))
                fireEntry("system", itemID) { itemElement(ChatItem.System(id = itemID, text = event.text)) }
            }

            is ChatEvent.TransientSystem -> {
                // No entry (see the event). One restore can be primed several times, and each prime reports the same
                // thing again, so a line that is already the last one is not repeated.
                if ((items.lastOrNull() as? ChatItem.System)?.text == event.text) {
                    return
                }
                localCounter += 1
                _items.add(ChatItem.System(id = "system-$localCounter", text = event.text))
            }

            is ChatEvent.Error -> {
                localCounter += 1
                val itemID = "error-$localCounter"
                _items.add(ChatItem.Error(id = itemID, text = event.message))
                awaitingReply = false   // defensive: an error without a trailing messageEnd still drops the spinner
                emit(ChatHostEvent.Error)
                fireEntry("error", itemID) { itemElement(ChatItem.Error(id = itemID, text = event.message)) }
            }

            // --- P2P (v2) events. These do NOT drive awaitingReply / isStreaming.

            is ChatEvent.MessageReceived -> {
                receive(ChatItem.Message(event.message.finalized()), "message")
            }

            is ChatEvent.MessageIDConfirmed -> {
                reconcileMessageID(event.localID, event.serverID)
            }

            is ChatEvent.MessageStatusChanged -> {
                mutateMessage(event.itemID, "message_status") { it.copy(status = event.status) }
            }

            is ChatEvent.MessageStatusWatermark -> {
                applyStatusWatermark(event.status, event.upToItemID)
            }

            is ChatEvent.ReactionsChanged -> {
                // A file / voice or image item carries reactions like a message does; the event is keyed by item id only.
                when (item(event.itemID)) {
                    is ChatItem.File -> mutateFile(event.itemID, fireEntry = true) { it.copy(reactions = event.reactions) }
                    is ChatItem.Image -> mutateImage(event.itemID) { it.copy(reactions = event.reactions) }
                    else -> mutateMessage(event.itemID, "reactions") { it.copy(reactions = event.reactions) }
                }
            }

            is ChatEvent.MessageEdited -> {
                mutateMessage(event.itemID, "edit") { it.copy(text = event.newText, editedAt = event.editedAt) }
            }

            is ChatEvent.MessageDeleted -> {
                mutateMessage(event.itemID, "delete") {
                    // a tombstone renders no text; blank it so a persisted copy carries none
                    it.copy(deleted = true, text = "")
                }
            }

            is ChatEvent.MemberEventReceived -> {
                receive(ChatItem.MemberEventItem(event.event), "memberEvent", isLogLine = true)
            }

            is ChatEvent.CallEventReceived -> {
                receive(ChatItem.CallEventItem(event.event), "callEvent", isLogLine = true)
            }

            is ChatEvent.FileAdded -> {
                // Fire on add, and again (updated) once terminal - so per-tick progress does not spam the channel.
                val terminal = event.file.transferStatus == FileTransferStatus.COMPLETED ||
                    event.file.transferStatus == FileTransferStatus.FAILED ||
                    event.file.transferStatus == FileTransferStatus.CANCELLED
                receive(ChatItem.File(event.file), "file", hasEntry = { isNew -> isNew || terminal })
            }

            is ChatEvent.FileProgress -> {
                val terminal = event.transferStatus == FileTransferStatus.COMPLETED ||
                    event.transferStatus == FileTransferStatus.FAILED ||
                    event.transferStatus == FileTransferStatus.CANCELLED
                mutateFile(event.itemID, fireEntry = terminal) {
                    it.copy(progress = event.progress, transferStatus = event.transferStatus)
                }
            }

            is ChatEvent.TypingChanged -> {
                updateTypingIndicator(event.isTyping, event.senderID, event.senderName)
            }

            is ChatEvent.ParticipantsChanged -> {
                participants = event.participants
                fireEntry("participants", null) { chatJson.encodeToJsonElement(ListSerializer(Participant.serializer()), event.participants) }
            }

            is ChatEvent.HistoryPage -> {
                prependHistory(event.items, event.hasMore)
            }

            is ChatEvent.ConnectionStateChanged -> {
                connectionState = event.state
                if (event.state == ChatConnectionState.RECONNECTING || event.state == ChatConnectionState.OFFLINE) {
                    isLoadingEarlier = false   // the answer went with the connection
                }
                loadEarlierIfNearTop()
            }
        }
    }

    // MARK: - Append and lead channels

    /** True for a value that says "nothing here", as opposed to one that cannot be read. */
    private fun isEmptyContent(value: Any?): Boolean = when (value) {
        null, JsonNull -> true
        is String -> value.isBlank()
        is ByteArray -> value.isEmpty()
        else -> false
    }

    // Bytes by size and hash, not by content: contentToString makes a string about five times the size of the bytes,
    // and a rejected value is described again on every redelivery.
    private fun describe(value: Any?): String =
        if (value is ByteArray) "${value.size} bytes, hash ${value.contentHashCode()}" else value.toString()

    /**
     * Adds one host-supplied item to the end of the transcript (see observeChatAppend). Fires no entry and does not
     * prime. Internal so tests can drive it.
     */
    fun reconcileAppendedItem(value: Any?) {
        val item = ChatItem.decode(value)
        if (item == null) {
            val description = describe(value)
            if (!isEmptyContent(value) && description != lastRejectedAppend) {
                lastRejectedAppend = description
                logger.log("Chat append channel delivered a value that is not a decodable item; it was ignored", ChatLogLevel.WARNING)
            }
            return
        }
        lastRejectedAppend = null
        // By id and not by value, so a corrected version of the same marker does not become a second line.
        if (item.id in appendedItemIDs || anyItemIndex(item.id) != null) {
            return
        }
        appendedItemIDs.add(item.id)
        addHostItem(item)
        maybeScheduleReadMark()
        // Mid-turn, wireContext is behind the transcript anyway, so only an item that itself reaches the agent may be
        // compared with it. A marker does not, and must not mark a healthy context as stale.
        if (reachesAgent(item) && wireEntries(items) != wireContext) {
            contextState = ChatContextState.PENDING
        }
        refreshFindIfNeeded()
    }

    /** Takes the host's whole waiting list (see observeChatLead). Internal so tests can drive it. */
    fun reconcileLeadItems(value: Any?) {
        if (isEmptyContent(value)) {
            leadItems = emptyList()
            lastRejectedLead = null
            return
        }
        val elements = leadElements(value)
        val decoded = elements.mapNotNull { ChatItem.decode(it) }
        val rejected = elements.size - decoded.size
        if (rejected > 0) {
            val description = describe(value)
            if (description != lastRejectedLead) {
                lastRejectedLead = description
                logger.log("Chat lead channel delivered $rejected value(s) that are not decodable items; they were ignored", ChatLogLevel.WARNING)
            }
            // Nothing readable is not a withdrawal. What was waiting stays.
            if (decoded.isEmpty()) {
                return
            }
        } else {
            lastRejectedLead = null
        }
        leadItems = decoded.filter { it.id !in placedLeadIDs && anyItemIndex(it.id) == null }
    }

    /**
     * Splits the lead channel's value into one element per item. Only on "\n": a JSON encoder may leave U+2028, U+2029
     * and U+0085 as they are inside a string, and splitting there would break an item in two.
     */
    private fun leadElements(value: Any?): List<Any?> {
        val elements = when (value) {
            is String -> value.split("\n")
            // Bytes that are not text stay one element, which is then rejected.
            is ByteArray -> runCatching { value.decodeToString(throwOnInvalidSequence = true).split("\n") }.getOrElse { listOf(value) }
            is List<*> -> value
            else -> listOf(value)
        }
        return elements.filterNot { it is String && it.isBlank() }
    }

    /** Puts what the lead channel holds at the end of the transcript, for the message about to follow, and returns it as placed. */
    private fun placeLeadItems(stamp: String): List<ChatItem> {
        if (leadItems.isEmpty()) {
            return emptyList()
        }
        val waiting = leadItems
        leadItems = emptyList()
        val placed = mutableListOf<ChatItem>()
        for (held in waiting) {
            // Also when a restore brought it back meanwhile: either way it is done.
            placedLeadIDs.add(held.id)
            if (anyItemIndex(held.id) != null) {
                continue
            }
            val item = held.stampedIfUnstamped(stamp)   // all share the moment of the message they lead
            addHostItem(item)
            placed.add(item)
            if (reachesAgent(item)) {
                contextState = ChatContextState.PENDING
            }
        }
        return placed
    }

    /** Adds an item with an id the store did not mint, and keeps later ids clear of it. */
    private fun addHostItem(item: ChatItem) {
        _items.add(item)
        advanceLocalCounter(listOf(item))
        transport?.reserveIDs(listOf(item.id))
    }

    /**
     * Whether the agent has to be told about the item: it carries conversational text, and the context is not FRESH.
     * An empty context behind a "prime": false restore is the user's choice, and a line the host adds must not undo it.
     */
    private fun reachesAgent(item: ChatItem): Boolean =
        transport != null && contextState != ChatContextState.FRESH && wireEntries(listOf(item)).isNotEmpty()

    // MARK: - Session transcript seam: restore-in + incremental per-entry persistence

    /**
     * Handles a transcript a host restored through the content channel. Ignores content already loaded; a new
     * transcript replaces the session. Internal so tests can drive a restore directly.
     */
    fun reconcileRestoredContent(newContent: Any?) {
        val transcript = ChatTranscript.decode(newContent) ?: return
        // The transient "prime" directive rides on the raw injected JSON (the codec drops the unknown key). It
        // participates in the dedup: the same transcript re-injected with a flipped flag must re-apply.
        val prime = parsePrimeDirective(newContent)
        if (transcript == lastLoadedContent && prime == lastPrimeDirective) {
            return
        }
        lastPrimeDirective = prime
        applyLoadedTranscript(transcript)
        lastLoadedContent = transcript
    }

    /**
     * Reads the transient `prime` directive off a raw content value. true / absent / unparseable -> resume; false ->
     * fresh; "defer" -> deferred.
     */
    private fun parsePrimeDirective(raw: Any?): ChatPrimeDirective {
        val dict = rawToJsonObject(raw) ?: return ChatPrimeDirective.RESUME
        val prime = dict["prime"]
        if (prime is JsonPrimitive && !prime.isString) {
            prime.booleanOrNull?.let { return if (it) ChatPrimeDirective.RESUME else ChatPrimeDirective.FRESH }
            when (prime.intOrNull) {
                0 -> return ChatPrimeDirective.FRESH
                1 -> return ChatPrimeDirective.RESUME
            }
        }
        if (prime is JsonPrimitive && prime.isString && prime.content == "defer") {
            return ChatPrimeDirective.DEFERRED
        }
        return ChatPrimeDirective.RESUME
    }

    /**
     * Replaces the session state with a loaded transcript: items render in their final states, the streaming /
     * permission / buffer state is cleared, and the status surfaces are restored.
     */
    private fun applyLoadedTranscript(transcript: ChatTranscript) {
        // Both restore paths funnel through here, so this is the one place that sees every decode. The placeholder
        // rows make the loss visible to the READER of the conversation; this makes it searchable for whoever has to
        // work out why an entry is unreadable - and it is what stops a damaged restore looking like silence.
        if (transcript.unreadableItemCount > 0) {
            logger.log(
                "Chat restored a transcript with ${transcript.unreadableItemCount} unreadable item(s); " +
                    "each is shown in place as an error row",
                ChatLogLevel.WARNING,
            )
        }
        val turnWasInFlight = isStreaming || awaitingReply
        // A conversation replaced wholesale: rendered bodies of the old one are dead weight.
        findTextCache.removeAll()
        askedToolCalls = emptySet()
        _items.clear()
        _items.addAll(transcript.items)
        confirmedIDs.clear()
        transcriptGeneration += 1
        usage = transcript.usage
        plan = transcript.plan
        title = transcript.title
        participants = transcript.participants ?: emptyList()
        isStreaming = false
        awaitingReply = false
        _pendingPermissions.clear()
        discardStreamedText()
        // What was asked and learned about earlier history belongs to the replaced conversation.
        isLoadingEarlier = false
        hasEarlier = true
        isNearTop = false   // the view shows the end of the new one
        // A restored session supersedes any read-mark / typing state.
        lastReadMarkItemID = null
        _typingParticipants.clear()
        // These describe the items just replaced. What waits in the lead channel stays: the same conversation may come
        // back through a restore, and its marker must still lead the next message.
        appendedItemIDs.clear()
        // Advance the id counter past any store-generated ids in the loaded transcript.
        advanceLocalCounter(transcript.items)
        // A restore mid-turn supersedes the turn: its terminal messageEnd must not re-run the turn-end bookkeeping.
        if (turnWasInFlight) {
            supersededTurnPending = true
        }
        // A deferred restore arriving mid-turn still cancels the in-flight turn - its stream has nowhere to render
        // now. The agent is left holding a partial exchange, so the context becomes unknown and the next send re-primes.
        if (lastPrimeDirective == ChatPrimeDirective.DEFERRED && turnWasInFlight) {
            wireContext = null
            val transport = this.transport
            scope.launch { transport?.send(ChatCommand.Cancel) }
        }
        // Seed the transport's wire history from the loaded transcript (continue-in seam). No-op if not built yet.
        primeTransportFromItems()
        refreshFindIfNeeded()
    }

    /**
     * Emits Entry (when the host enabled entry events) with a sorted-keys JSON envelope for one finalized transcript
     * entry. Never called on streaming deltas. The sequence commits only when the payload encodes. [lead] is what the
     * lead channel placed in front of a message; the key is left out when there is nothing.
     */
    private fun fireEntry(
        type: String,
        id: String?,
        updated: Boolean = false,
        lead: List<ChatItem> = emptyList(),
        payload: () -> JsonElement,
    ) {
        if (!config.emitsEntryEvents || hostEvents == null) {
            return
        }
        // Compute the next sequence but commit it only if the payload encodes (an encode failure must not burn a number).
        val next = entrySequence + 1
        val json = runCatching {
            val obj = buildJsonObject {
                put("sequence", next)
                put("type", type)
                if (id != null) put("id", id)
                put("data", payload())
                if (updated) put("updated", true)
                if (lead.isNotEmpty()) put("lead", JsonArray(lead.map { itemElement(it) }))
            }
            canonicalEntryJson(sortJsonElement(obj))
        }.getOrElse {
            logger.log("Chat: could not encode entry payload for '$type'; skipping", ChatLogLevel.WARNING)
            return
        }
        entrySequence = next
        emit(ChatHostEvent.Entry(json))
    }

    /**
     * Hands the host the resume cursor for the transcript it has stored so far, as `{"afterSeq":N,"sessionId":"..."}`
     * (`sessionId` with a lowercase d matches the wire spelling the bridge uses, not Kotlin's `sessionID`).
     *
     * Gated on emitsEntryEvents deliberately: a host that is not persisting entries has no transcript for this cursor
     * to pair with, and a cursor stored WITHOUT its transcript is the worse of the two failure modes - it silently
     * skips the history before it on the next attach. No entries out, no cursor out.
     */
    private fun fireResumeCheckpoint(sessionID: String, afterSeq: Int) {
        if (!config.emitsEntryEvents || hostEvents == null) {
            // Say so once rather than dropping silently: a host that wired a checkpoint store but left
            // emitsEntryEvents false would otherwise see cold-launch replay from zero forever with nothing to
            // explain it.
            logger.log(
                "Chat: dropping a resume checkpoint; the host is not persisting entries "
                    + "(set emitsEntryEvents to receive it)",
                ChatLogLevel.VERBOSE,
            )
            return
        }
        val json = runCatching {
            canonicalEntryJson(
                sortJsonElement(
                    buildJsonObject {
                        put("sessionId", sessionID)
                        put("afterSeq", afterSeq)
                    },
                ),
            )
        }.getOrElse {
            logger.log("Chat: could not encode resume checkpoint for session '$sessionID'; skipping", ChatLogLevel.WARNING)
            return
        }
        emit(ChatHostEvent.ResumeCheckpoint(json))
    }

    /** Fires the "toolCall" entry whenever a tool call is in (or reaches) a terminal state; re-fires on later updates. */
    private fun fireEntryForCompletedToolCall(call: ToolCallModel) {
        if (call.status != ToolCallModel.Status.COMPLETED && call.status != ToolCallModel.Status.FAILED) {
            return
        }
        fireEntry("toolCall", call.id) { itemElement(ChatItem.ToolCall(call)) }
    }

    // MARK: - Coalescing

    /** Ensures one flush is scheduled ~50 ms out. Repeated deltas within the window all land in streamBuffers. */
    private fun scheduleFlush() {
        if (flushJob != null) {
            return
        }
        flushJob = scope.launch {
            delay(50)
            applyBufferedText()
        }
    }

    /**
     * Drops the buffered text and the flush scheduled for it. Left scheduled, the flush would run on what the next
     * session has buffered by then: a message that has just started, still empty, would empty a finished one with the
     * same id.
     */
    private fun discardStreamedText() {
        streamBuffers.clear()
        toolCallCards.clear()
        thoughtsOfThisTurn.clear()
        flushJob?.cancel()
        flushJob = null
    }

    private fun applyBufferedText() {
        flushJob = null
        for ((itemID, text) in streamBuffers) {
            val index = messageIndex(itemID) ?: continue
            // Empty: its message has started again, and the old text stays until the new one comes.
            if (text.isNotEmpty() && streamingText(index) != text) {
                mutateStreamingText(index) { it.copy(text = text) }
            }
        }
        refreshFindIfNeeded()
    }

    /** Context bookkeeping at turn end (see the Swift source for the full rationale). */
    private fun trackContextAfterTurn(stopReason: String) {
        // The terminal event of a turn a restore already superseded: the restore path set the truthful state.
        if (supersededTurnPending) {
            supersededTurnPending = false
            return
        }
        if (stopReason == "cancelled" || stopReason == "error") {
            wireContext = null
            if (contextState == ChatContextState.SYNCED) {
                contextState = ChatContextState.PENDING
            }
        } else if (contextState == ChatContextState.SYNCED) {
            wireContext = wireEntries(items)
        } else {
            wireContext = null
        }
    }

    /**
     * Closes every item a turn left open when its agent is being stopped (a re-configuration, or teardown) and no
     * terminal event is coming. Streaming thoughts and messages keep their buffered text; unfinished tool calls fail
     * with [reason]. Each fires its entry.
     *
     * In transcript order, because a persisting host keeps entries in the order it first sees them.
     *
     * The ids are collected first, and each item is found and checked again before it is closed: fireEntry calls the
     * host, which can replace the items meanwhile. A saved index could then name another item, and a tool call the
     * restore brought back completed would be marked failed.
     *
     * The turn-end bookkeeping is left to the callers and attach(): it must run once, not once per item.
     */
    private fun closeInterruptedTurn(reason: String) {
        for (id in items.filter(::isOpen).map { it.id }) {
            val index = items.indexOfFirst { it.id == id && isOpen(it) }
            if (index < 0) {
                continue
            }
            when (val item = items[index]) {
                is ChatItem.Thought -> closeThought(index)
                is ChatItem.Message -> {
                    closeStreamingMessage(index)
                    emit(ChatHostEvent.MessageFinalized)
                }
                is ChatItem.ToolCall -> {
                    val call = item.call.copy(
                        status = ToolCallModel.Status.FAILED,
                        contentText = item.call.contentText.ifEmpty { reason },
                    )
                    _items[index] = ChatItem.ToolCall(call)
                    fireEntryForCompletedToolCall(call)
                }
                else -> {}
            }
        }
        refreshFindIfNeeded()
    }

    /** Whether the item still waits for its turn to finish it. */
    private fun isOpen(item: ChatItem): Boolean = when (item) {
        is ChatItem.Thought -> item.thought.isStreaming
        // The buffer counts too: it can hold text the coalescing tick has not applied yet.
        is ChatItem.Message -> item.message.isStreaming || streamBuffers[item.message.id] != null
        is ChatItem.ToolCall ->
            item.call.status == ToolCallModel.Status.PENDING || item.call.status == ToolCallModel.Status.IN_PROGRESS
        else -> false
    }

    /**
     * Ends one message. A null [stopReason] closes only this message (a segmented transport puts tool calls between
     * messages of one turn). A non-null one ends the whole turn: streaming clears and an abandoned permission is moot.
     */
    private fun finalizeMessage(itemID: String, stopReason: String?) {
        // Final flush is immediate (do not wait for the coalescing tick), then finalize.
        val generation = transportGeneration
        finalizeOpenThoughts()
        if (generation != transportGeneration) return   // the switch has closed this message too
        val index = messageIndex(itemID)
        if (index != null) {
            closeStreamingMessage(index)
        } else {
            streamBuffers.remove(itemID)
        }
        emit(ChatHostEvent.MessageFinalized)
        if (stopReason != null && generation == transportGeneration) {
            isStreaming = false
            thoughtsOfThisTurn.clear()
            awaitingReply = false
            _pendingPermissions.clear()
            trackContextAfterTurn(stopReason)
        }
    }

    /** Applies the message's buffered text, clears its streaming flag and fires its entry. */
    private fun closeStreamingMessage(index: Int) {
        val finalText = streamBuffers.remove(items[index].id)
        mutateStreamingText(index) { it.copy(text = finalText?.ifEmpty { null } ?: it.text, isStreaming = false) }
        val finalized = items[index] as? ChatItem.Message ?: return
        fireEntry("message", finalized.id) { itemElement(finalized) }
    }

    /**
     * Closes every still-streaming thought. A thought has no end event: it ends when the next item begins, or when
     * the turn ends.
     */
    private fun finalizeOpenThoughts() {
        for (index in items.indices) {
            closeThought(index)
        }
    }

    /**
     * Closes one streaming thought: applies its buffered text, clears the flag and fires its entry. Does nothing for
     * any other item, or for an index that is gone because the host replaced the items during a sweep.
     */
    private fun closeThought(index: Int) {
        var thought = (items.getOrNull(index) as? ChatItem.Thought)?.thought ?: return
        if (!thought.isStreaming) {
            return
        }
        thought = thought.copy(text = streamBuffers.remove(thought.id) ?: thought.text, isStreaming = false)
        _items[index] = ChatItem.Thought(thought)
        fireEntry("thought", thought.id) { itemElement(ChatItem.Thought(thought)) }
    }

    // MARK: - Helpers

    /** Index of the message or thought with this id (the two item kinds that stream text). */
    private fun messageIndex(id: String): Int? {
        val index = items.indexOfFirst {
            when (it) {
                is ChatItem.Message -> it.message.id == id
                is ChatItem.Thought -> it.thought.id == id
                else -> false
            }
        }
        return if (index >= 0) index else null
    }

    /**
     * Adds the card of a tool call. A call with an id that is there takes the place of the one that has it while that one
     * is open. When it has ended, this is another call: a transport whose server gives no ids counts them anew in every
     * turn. It gets a card with an id of its own, which what the transport says about its id then goes to.
     */
    private fun showToolCall(call: ToolCallModel) {
        var card = call
        val id = toolCallCards[call.id] ?: call.id
        val index = anyItemIndex(id)
        if (index == null) {
            _items.add(ChatItem.ToolCall(card))
        } else {
            val existing = (items[index] as? ChatItem.ToolCall)?.call
            if (existing == null) {
                logger.log("Chat: a tool call has the id '${call.id}' of another kind of item; ignoring", ChatLogLevel.VERBOSE)
                return
            }
            // The store may have given this id to another call of the transport.
            val isOfAnotherCall = call.id !in toolCallCards && toolCallCards.containsValue(id)
            if (isOpen(items[index]) && !isOfAnotherCall) {
                card = call.copy(id = existing.id)
                _items[index] = ChatItem.ToolCall(card)
            } else {
                val number = generateSequence(2) { it + 1 }.first { anyItemIndex("${call.id}-$it") == null }
                card = call.copy(id = "${call.id}-$number")
                toolCallCards[call.id] = card.id
                _items.add(ChatItem.ToolCall(card))
            }
        }
        isStreaming = true
        fireEntryForCompletedToolCall(card)
    }

    private fun toolCallIndex(id: String): Int? {
        val index = items.indexOfFirst { it is ChatItem.ToolCall && it.call.id == id }
        return if (index >= 0) index else null
    }

    private fun streamingText(index: Int): String? = when (val it = items[index]) {
        is ChatItem.Message -> it.message.text
        is ChatItem.Thought -> it.thought.text
        else -> null
    }

    private fun mutateStreamingText(index: Int, transform: (ChatMessage) -> ChatMessage) {
        when (val it = items[index]) {
            is ChatItem.Message -> _items[index] = ChatItem.Message(transform(it.message))
            is ChatItem.Thought -> _items[index] = ChatItem.Thought(transform(it.thought))
            else -> {}
        }
    }

    // MARK: - Person-to-person (v2) routing helpers

    /**
     * Adds a complete item, or puts it in the place of the one with its id (a correction by the server). The same item
     * again, as after a lost connection, changes nothing and is not told to the host a second time. An item with the id
     * of another kind of item is dropped, entry included: the host must not store what the transcript does not show.
     */
    private fun receive(received: ChatItem, type: String, isLogLine: Boolean = false, hasEntry: (isNew: Boolean) -> Boolean = { true }) {
        val index = anyItemIndex(received.id)
        var item = received
        if (index != null) {
            val before = items[index]
            val time = (before as? ChatItem.Message)?.message?.timestamp
            if (time != null && (received as? ChatItem.Message)?.message?.role == ChatRole.LOCAL) {
                item = received.stampedIfUnstamped(time)   // the time of sending stays until the server gives one
            }
            if (before::class != item::class) {
                logger.log("Chat: a received $type has the id '${item.id}' of another kind of item; ignoring", ChatLogLevel.VERBOSE)
                return
            }
            if (before == item) {
                return
            }
            _items[index] = item
        } else {
            _items.add(item)
            advanceLocalCounter(listOf(item))
        }
        if (item is ChatItem.Message) {
            // What had arrived in pieces under this id must not replace the whole message.
            streamBuffers.remove(item.id)
        }
        val generation = transportGeneration
        val transcript = transcriptGeneration
        if (!isLogLine) {
            emit(ChatHostEvent.MessageFinalized)
        }
        // The host may have loaded another conversation, which does not have the item, and must not save it there.
        if (transcript == transcriptGeneration && hasEntry(index == null)) {
            fireEntry(type, item.id, updated = index != null) { itemElement(item) }
        }
        if (generation == transportGeneration) maybeScheduleReadMark()
    }

    /**
     * Re-keys the optimistic message `localID` to the server-assigned `serverID` in place. Tolerant: an unknown /
     * already-reconciled localID is a logged no-op; a serverID that already names a different item drops the
     * optimistic duplicate (the confirmation entry still fires so a persisting host renames rather than orphaning it).
     */
    private fun reconcileMessageID(localID: String, serverID: String) {
        if (localID == serverID) {
            return
        }
        val index = anyItemIndex(localID)
        val message = (items.getOrNull(index ?: -1) as? ChatItem.Message)?.message
        if (index == null || message == null) {
            logger.log("Chat messageIDConfirmed for unknown/optimistic id '$localID'; ignoring", ChatLogLevel.VERBOSE)
            return
        }
        confirmedIDs[localID] = serverID
        // The text that is still arriving goes with the message, or away with it.
        val buffered = streamBuffers.remove(localID)
        val changed = mutableListOf<String>()
        val delivered = anyItemIndex(serverID)
        if (delivered != null) {
            // The server already delivered this as its own item: drop the optimistic duplicate, but keep its time when
            // the server has given none.
            val other = items[delivered] as? ChatItem.Message
            if (other != null && other.message.timestamp == null && message.timestamp != null) {
                _items[delivered] = other.stampedIfUnstamped(message.timestamp)
                changed.add(serverID)
            }
            _items.removeAt(index)
            logger.log("Chat messageIDConfirmed serverID '$serverID' already present; dropped optimistic '$localID'", ChatLogLevel.VERBOSE)
        } else {
            _items[index] = ChatItem.Message(message.copy(id = serverID))
            if (buffered != null) {
                streamBuffers[serverID] = buffered
            }
            advanceLocalCounter(listOf(items[index]))   // a server may count "user-2" too
        }
        changed += renameQuotes(localID, serverID)

        // In both cases, so a persisting host renames its optimistic row onto the server one rather than orphaning it.
        val transcript = transcriptGeneration
        fireEntry("messageIdConfirmed", serverID) {
            chatJson.encodeToJsonElement(MessageIDConfirmation.serializer(), MessageIDConfirmation(localID, serverID))
        }
        for (id in changed) {
            if (transcript != transcriptGeneration) return   // the host has loaded another one
            val reply = (items.getOrNull(anyItemIndex(id) ?: -1) as? ChatItem.Message)?.message ?: continue
            fireEntry("message", id, updated = true) { itemElement(ChatItem.Message(reply.finalized())) }
        }
    }

    /**
     * The replies to a message whose id has changed quote it by the new one, so that their quotes still lead to it.
     * Returns their ids.
     */
    private fun renameQuotes(localID: String, serverID: String): List<String> {
        val replies = mutableListOf<String>()
        for (index in items.indices) {
            val message = (items[index] as? ChatItem.Message)?.message ?: continue
            val quote = message.replyTo?.takeIf { it.itemID == localID } ?: continue
            _items[index] = ChatItem.Message(message.copy(replyTo = quote.copy(itemID = serverID)))
            replies.add(message.id)
        }
        return replies
    }

    /**
     * What an item is called now, for what was begun under its first id: a menu, a reply, an edit. An id that is in use
     * again means the item that has it.
     */
    fun currentID(id: String): String = if (anyItemIndex(id) == null) confirmedIDs[id] ?: id else id

    /** Mutates a message by id in place and re-fires its entry as an update. Unknown id is a logged no-op. */
    private fun mutateMessage(id: String, kind: String, transform: (ChatMessage) -> ChatMessage) {
        val index = anyItemIndex(id)
        val message = (items.getOrNull(index ?: -1) as? ChatItem.Message)?.message
        if (index == null || message == null) {
            logger.log("Chat $kind for unknown message '$id'; ignoring", ChatLogLevel.VERBOSE)
            return
        }
        val updated = transform(message)
        _items[index] = ChatItem.Message(updated)
        fireEntry("message", id, updated = true) { itemElement(ChatItem.Message(updated.finalized())) }
    }

    /** Mutates an image item by id in place and re-fires its entry (an image has no per-tick updates). */
    private fun mutateImage(id: String, transform: (ChatImageItem) -> ChatImageItem) {
        val index = anyItemIndex(id)
        val item = (items.getOrNull(index ?: -1) as? ChatItem.Image)?.item
        if (index == null || item == null) {
            logger.log("Chat image update for unknown image '$id'; ignoring", ChatLogLevel.VERBOSE)
            return
        }
        val updated = transform(item)
        _items[index] = ChatItem.Image(updated)
        fireEntry("image", id, updated = true) { itemElement(ChatItem.Image(updated)) }
    }

    /** Mutates a file by id in place; re-fires its entry only when asked (a terminal transfer state, a reactions change), so per-tick progress does not spam the entry channel. */
    private fun mutateFile(id: String, fireEntry: Boolean, transform: (ChatFile) -> ChatFile) {
        val index = anyItemIndex(id)
        val file = (items.getOrNull(index ?: -1) as? ChatItem.File)?.file
        if (index == null || file == null) {
            logger.log("Chat file update for unknown file '$id'; ignoring", ChatLogLevel.VERBOSE)
            return
        }
        val updated = transform(file)
        _items[index] = ChatItem.File(updated)
        if (fireEntry) {
            fireEntry("file", id, updated = true) { itemElement(ChatItem.File(updated)) }
        }
    }

    /**
     * Applies a delivery/read watermark: every OWN message at or before `upToItemID` with a LOWER ladder status
     * advances to `status`. A message with no status or a failed status is skipped. Unknown target is a logged no-op.
     */
    private fun applyStatusWatermark(status: MessageStatus, upToItemID: String) {
        val targetIndex = anyItemIndex(upToItemID)
        if (targetIndex == null) {
            logger.log("Chat status watermark for unknown item '$upToItemID'; ignoring", ChatLogLevel.VERBOSE)
            return
        }
        val newRank = status.watermarkRank ?: return   // a watermark to failed is not a ladder move
        fun isBelowWatermark(item: ChatItem): Boolean {
            val message = (item as? ChatItem.Message)?.message ?: return false
            // A null rank is no status, or failed.
            val currentRank = message.status?.watermarkRank ?: return false
            return isSelfMessage(message) && currentRank < newRank
        }
        // By id, and found again each time: an entry reaches the host, which can replace the items.
        val generation = transportGeneration
        for (id in items.take(targetIndex + 1).filter(::isBelowWatermark).map { it.id }) {
            if (generation != transportGeneration) return
            val index = items.indexOfFirst { it.id == id && isBelowWatermark(it) }
            val message = (items.getOrNull(index) as? ChatItem.Message)?.message ?: continue
            val advanced = message.copy(status = status)
            _items[index] = ChatItem.Message(advanced)
            fireEntry("message", message.id, updated = true) { itemElement(ChatItem.Message(advanced.finalized())) }
        }
    }

    /** Maintains the typing indicator for one sender, with a per-sender expiry failsafe. */
    private fun updateTypingIndicator(isTyping: Boolean, senderID: String?, senderName: String?) {
        val key = senderID ?: "anon"
        if (isTyping) {
            val index = typingParticipants.indexOfFirst { it.id == key }
            if (index >= 0) {
                _typingParticipants[index] = TypingParticipant(key, senderName)
            } else {
                _typingParticipants.add(TypingParticipant(key, senderName))
            }
            scheduler.schedule(typingExpiryKey(key), typingExpiry) { removeTypingParticipant(key) }
        } else {
            removeTypingParticipant(key)
            scheduler.cancel(typingExpiryKey(key))
        }
    }

    /**
     * Ends the typing state of a session, both ways: who was typing, and that this user was, which the next transport
     * has not been told.
     */
    private fun forgetTyping() {
        for (participant in typingParticipants) {
            scheduler.cancel(typingExpiryKey(participant.id))
        }
        _typingParticipants.clear()
        isTypingActive = false
        lastTypingSentAt = null
    }

    private fun removeTypingParticipant(key: String) {
        _typingParticipants.removeAll { it.id == key }
    }

    /** Prepends an older history page to the top, updates the paging flags, advances the id counter past the page. */
    private fun prependHistory(page: List<ChatItem>, hasMore: Boolean) {
        // Pages can overlap what is there, for example after a lost connection, and one can name an item twice.
        val known = items.mapTo(mutableSetOf()) { it.id }
        val older = page.filter { known.add(it.id) }
        if (older.isNotEmpty()) {
            _items.addAll(0, older)
            advanceLocalCounter(older)
        }
        hasEarlier = hasMore
        isLoadingEarlier = false
    }

    /** Schedules a debounced markRead when pinned + active and the last incoming item advanced past what was marked. */
    private fun maybeScheduleReadMark() {
        if (!capabilities.readReceipts || !pinnedToBottom || !sceneActive) {
            return
        }
        val target = lastIncomingItemID()
        if (target == null || target == lastReadMarkItemID) {
            return
        }
        scheduler.schedule(readMarkKey, readMarkDebounce) { emitReadMark(target) }
    }

    private fun emitReadMark(target: String) {
        // Re-assert the guard at FIRE time (the user may have scrolled away / backgrounded during the debounce window).
        if (!capabilities.readReceipts || !pinnedToBottom || !sceneActive) {
            return
        }
        if (anyItemIndex(target) == null || target == lastReadMarkItemID) {
            return
        }
        lastReadMarkItemID = target
        val transport = this.transport
        scope.launch { transport?.send(ChatCommand.MarkRead(upToItemID = target)) }
    }

    /** The last transcript item from someone else (a message or file not authored by the local user). */
    private fun lastIncomingItemID(): String? {
        for (item in items.asReversed()) {
            when (item) {
                is ChatItem.Message -> if (!isSelfMessage(item.message)) return item.message.id
                is ChatItem.File -> if (!isSelfFile(item.file)) return item.file.id
                is ChatItem.Image -> if (!isSelfImage(item.item)) return item.item.id
                else -> {}
            }
        }
        return null
    }

    /** Advances `localCounter` past any store-generated ids (user- / system- / error-N) in `items`. */
    private fun advanceLocalCounter(items: List<ChatItem>) {
        val generatedPrefixes = listOf("user-", "system-", "error-")
        val maxSuffix = items.mapNotNull { item ->
            val id = item.id
            for (prefix in generatedPrefixes) {
                if (id.startsWith(prefix)) {
                    // A longer number is no count of a store, and the largest one could not be counted past.
                    return@mapNotNull id.removePrefix(prefix).takeIf { it.length <= 15 }?.toLongOrNull()
                }
            }
            null
        }.maxOrNull()
        if (maxSuffix != null) {
            localCounter = maxOf(localCounter, maxSuffix)
        }
    }

    // Self-authorship: role local, or a senderID that resolves to a participant marked isSelf.
    private fun isSelfMessage(message: ChatMessage): Boolean {
        if (message.role == ChatRole.LOCAL) {
            return true
        }
        val senderID = message.senderID ?: return false
        return participants.firstOrNull { it.id == senderID }?.isSelf == true
    }

    private fun isSelfImage(item: ChatImageItem): Boolean {
        if (item.role == ChatRole.LOCAL) {
            return true
        }
        val senderID = item.senderID ?: return false
        return participants.firstOrNull { it.id == senderID }?.isSelf == true
    }

    private fun isSelfFile(file: ChatFile): Boolean {
        if (file.role == ChatRole.LOCAL) {
            return true
        }
        val senderID = file.senderID ?: return false
        return participants.firstOrNull { it.id == senderID }?.isSelf == true
    }

    private fun anyItemIndex(id: String): Int? {
        val index = items.indexOfFirst { it.id == id }
        return if (index >= 0) index else null
    }

    private fun item(id: String): ChatItem? = items.firstOrNull { it.id == id }

    /** Coerces a raw content / config value (a Map, a JSON string, JSON bytes, or a JsonObject) into a JsonObject. */
    private fun rawToJsonObject(raw: Any?): JsonObject? = when (raw) {
        is JsonObject -> raw
        is Map<*, *> -> runCatching { anyToJsonElement(raw) as? JsonObject }.getOrNull()
        is String -> runCatching { chatJson.parseToJsonElement(raw) as? JsonObject }.getOrNull()
        is ByteArray -> runCatching { chatJson.parseToJsonElement(raw.toString(Charsets.UTF_8)) as? JsonObject }.getOrNull()
        else -> null
    }

    private fun reactions(id: String): List<Reaction>? = when (val existing = item(id)) {
        is ChatItem.Message -> existing.message.reactions
        is ChatItem.File -> existing.file.reactions
        is ChatItem.Image -> existing.item.reactions
        else -> null
    }

    /** Builds the reply reference for an optimistic reply. */
    private fun makeReplyRef(itemID: String): ReplyRef? {
        return when (val existing = item(itemID)) {
            is ChatItem.Message -> ReplyRef(itemID = itemID, excerpt = replyExcerpt(existing.message.text),
                senderName = resolvedSenderName(existing.message))
            is ChatItem.File -> ReplyRef(
                itemID = itemID, excerpt = ChatItemExcerpt.file(existing.file, ::replyExcerpt),
                senderName = resolvedSenderName(existing.file.senderName, existing.file.senderID),
            )
            is ChatItem.Image -> ReplyRef(
                itemID = itemID, excerpt = ChatItemExcerpt.image(existing.item, ::replyExcerpt),
                senderName = resolvedSenderName(existing.item.senderName, existing.item.senderID),
            )
            else -> null
        }
    }

    private fun replyExcerpt(text: String): String {
        val oneLine = text.replace("\n", " ").trim()
        return if (oneLine.length > 200) oneLine.take(200) else oneLine
    }

    private fun resolvedSenderName(message: ChatMessage): String? = resolvedSenderName(message.senderName, message.senderID)

    /** The item's own sender name when it carries one, else the roster's name for its sender id. */
    private fun resolvedSenderName(senderName: String?, senderID: String?): String? {
        senderName?.let { return it }
        val id = senderID ?: return null
        return participants.firstOrNull { it.id == id }?.name
    }

    private fun itemElement(item: ChatItem): JsonElement = chatJson.encodeToJsonElement(ChatItemSerializer, item)

    private fun emit(event: ChatHostEvent) {
        hostEvents?.invoke(event)
    }

    /** The agent-visible pairs of a transcript: message items with a conversational role and non-empty text. */
    private fun wireEntries(items: List<ChatItem>): List<WireEntry> =
        items.mapNotNull { item ->
            val message = (item as? ChatItem.Message)?.message ?: return@mapNotNull null
            if ((message.role == ChatRole.LOCAL || message.role == ChatRole.AGENT) && message.text.isNotEmpty()) {
                WireEntry(local = message.role == ChatRole.LOCAL, text = message.text)
            } else {
                null
            }
        }

    // Injectable-clock timings.
    private val typingExpiry: Duration = 10.seconds  // failsafe removal of a stuck typing indicator
    private val readMarkDebounce: Duration = 2.seconds
    private val typingThrottleMillis = 4_000L        // minimum gap between outgoing setTyping(true) signals

    companion object {
        /** The bar's typing pause before the transcript is searched (see setFindQuery). */
        val findTypingDebounce: Duration = 150.milliseconds
        private const val findQueryDebounceKey = "find.query"
        private const val readMarkKey = "readmark"

        /** How many held configs one re-configuration applies before it gives up on a host that keeps sending new ones. */
        private const val MAX_HELD_CONFIG_INJECTIONS = 8
        private fun typingExpiryKey(senderKey: String) = "typing.expire.$senderKey"
    }
}

/** A copy guaranteed non-streaming, for persistence / upsert. */
private fun ChatMessage.finalized(): ChatMessage = if (isStreaming) copy(isStreaming = false) else this

/** The messageIdConfirmed entry payload: lets a persisting host rename its optimistic localID row to serverID. */
@Serializable
private data class MessageIDConfirmation(val localID: String, val serverID: String)

// --- Canonical (sorted-keys, compact) JSON for the entry envelope, mirroring Swift's JSONEncoder [.sortedKeys].

private fun sortJsonElement(element: JsonElement): JsonElement = when (element) {
    is JsonObject -> JsonObject(element.toSortedMap().mapValues { sortJsonElement(it.value) })
    is kotlinx.serialization.json.JsonArray -> kotlinx.serialization.json.JsonArray(element.map { sortJsonElement(it) })
    else -> element
}

// Matches Swift fireEntry's `JSONEncoder` with `outputFormatting = [.sortedKeys]` (ChatStore.swift:1045) byte-for-
// byte for the host entry channel. That encoder does NOT set `.withoutEscapingSlashes` (unlike the fixture emitter),
// so Foundation escapes every `/` as `\/`; kotlinx never escapes slashes, so we do it here. Every `/` in compact
// JSON output lives inside a string value (no structural slashes), so a blanket replace is safe. A whole-value
// Double still renders as `1.0` here vs Swift's `1` - the documented cross-language number-format divergence.
private fun canonicalEntryJson(element: JsonElement): String =
    Json.Default.encodeToString(JsonElement.serializer(), element).replace("/", "\\/")

// --- Find (transcript search). Port of the Find section of ChatStore.swift. -------------------------------------

/**
 * The transcript find bar's state. The store owns and recomputes it; the transcript renders it and hands each row
 * the ranges that belong to it. [hits] are in transcript order, so next / previous walk the conversation top to
 * bottom regardless of which item a hit is in.
 */
data class ChatFindState(
    val query: String = "",
    val options: RichTextSearchOptions = RichTextSearchOptions.Default,
    val scope: Set<ChatSearchScope> = ChatSearchScope.Default,
    /** Whether the bar is shown. Independent of [query]: a host query with the bar disabled highlights without it. */
    val isPresented: Boolean = false,
    /**
     * Bumped by every `presentFind(focus = true)`; the bar records the request it honored in [focusHonored], so a
     * bar re-created later does not honor it twice and a host-driven present never takes focus.
     */
    val focusRequests: Int = 0,
    val focusHonored: Int = 0,
    val hits: List<ChatSearchHit> = emptyList(),
    /** Index into [hits] of the hit the reader is on; null when there are none. */
    val currentIndex: Int? = null,
    /** Hit indices grouped by item, for the rows. */
    val hitIndicesByItem: Map<String, List<Int>> = emptyMap(),
) {
    val current: ChatSearchHit? get() = currentIndex?.let { hits.getOrNull(it) }

    /**
     * "3 of 12", "No matches", or "" for an empty (or blank) query; "Invalid expression" for a regular expression
     * that does not compile, which is not the same as the conversation lacking it.
     */
    val summary: String
        get() {
            if (query.isBlank()) return ""
            if (!RichTextSearch.isValidQuery(query, options)) return "Invalid expression"
            val index = currentIndex ?: return "No matches"
            if (hits.isEmpty()) return "No matches"
            return "${index + 1} of ${hits.size}"
        }

    /**
     * The ranges to paint in one field of one item, and which of them is the current hit (an index into the
     * returned ranges, not into [hits]). null when the item has no hit in that field.
     */
    fun ranges(itemID: String, field: ChatSearchField): Pair<List<RichTextRange>, Int?>? {
        val indices = hitIndicesByItem[itemID] ?: return null
        val ranges = mutableListOf<RichTextRange>()
        var current: Int? = null
        for (index in indices) {
            val hit = hits[index]
            if (hit.field != field) continue
            if (index == currentIndex) current = ranges.size
            ranges.add(hit.range)
        }
        return if (ranges.isEmpty()) null else ranges to current
    }

    /** The same, as what `RichText(highlights = ...)` takes. */
    fun highlights(itemID: String, field: ChatSearchField = ChatSearchField.BODY, style: RichTextHighlightStyle): RichTextHighlights? {
        val (ranges, current) = ranges(itemID, field) ?: return null
        return RichTextHighlights(ranges, current, style)
    }

    /**
     * Replace the hits, keeping the reader on the hit they were on when it survived (the same item, field and
     * range), or on the same place when only the item's id changed (the server confirming an optimistic message's
     * id), and otherwise going back to the first.
     */
    internal fun withHits(newHits: List<ChatSearchHit>): ChatFindState {
        val previous = current
        val previousIndex = currentIndex
        val byItem = HashMap<String, MutableList<Int>>()
        newHits.forEachIndexed { index, hit -> byItem.getOrPut(hit.itemID) { mutableListOf() }.add(index) }
        val kept = when {
            newHits.isEmpty() -> null
            previous != null && newHits.indexOf(previous) >= 0 -> newHits.indexOf(previous)
            previous != null && previousIndex != null && previousIndex in newHits.indices &&
                newHits[previousIndex].field == previous.field && newHits[previousIndex].range == previous.range -> previousIndex
            else -> 0
        }
        return copy(hits = newHits, currentIndex = kept, hitIndicesByItem = byItem)
    }

    internal fun stepped(delta: Int): ChatFindState {
        if (hits.isEmpty()) return this
        val count = hits.size
        val base = currentIndex ?: if (delta > 0) -1 else 0
        return copy(currentIndex = ((base + delta) % count + count) % count)
    }
}
