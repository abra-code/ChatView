// Sources/ChatView/ChatStore.swift
//
// The @MainActor source of truth for one `Chat` element, and the router that
// pre-filters the transport's event stream.
//
// ChatStore owns the render model (the transcript `items`, the streaming flag, and
// the pending-permission queue), builds the transport from the config, drains its
// `ChatEvent` stream, and reduces each event into a store mutation (`route(_:)`).
// `route` is the PRE-FILTER the design centers on: chat text lands in the
// transcript; thoughts and tool-call cards are transcript items whose presentation
// (and whether they appear at all) is driven by the `surfaces` config; permission
// requests queue for the approval card and are answered back through the transport.
// A non-agentic transport that never emits those events renders a plain
// conversation with no special cases. Outbound, it appends the user's message
// optimistically, emits the host-facing ChatHostEvents, and hands a normalized
// `ChatCommand` to the transport.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
#if canImport(Combine)
import Combine
#endif
import RichText

/// The component's content channel. In an ActionUI host this is `states["content"]`, the same
/// place Table / List keep their content: a host RESTORES a saved session by injecting a
/// serialized transcript there at runtime, AFTER the interface is built; the store observes it
/// and loads. This is one-way (restore-in only): the store never writes it back - persistence
/// flows the other way, per finalized entry, through the host event sink's `.entry` event.
/// A protocol (rather than a concrete host type) so any host can provide the channels and the
/// restore path is testable with a fake.
@MainActor
public protocol ChatContentSource: AnyObject {
    /// Observes the session-content channel; the handler is called with the current value on
    /// subscription and on every subsequent change (matching @Published semantics). Cancel to stop.
    func observeChatContent(_ handler: @escaping (Any?) -> Void) -> ChatObservation
    /// Observes the operational-config channel - the host-injected config (protocol + transport) -
    /// with the same current-value-on-subscription-and-on-change semantics. Cancel to stop.
    func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> ChatObservation
    /// Observes the single-item append channel: one `ChatItem` JSON at a time, added to the END of
    /// the live transcript without replacing it.
    ///
    /// This exists because the content channel is all-or-nothing. Restoring through it replaces
    /// `items` wholesale and re-primes the agent, so a host that wants to add ONE line to a
    /// conversation already on screen - a session marker saying which model is about to answer -
    /// had to choose between not showing it until the next load and re-priming the whole
    /// conversation to show it.
    ///
    /// LIKE THE CONTENT CHANNEL, THIS DOES NOT FIRE AN ENTRY. Both are the host saying "here is
    /// something you already have"; persistence flows the other way, and a host that appends an
    /// item it just wrote to its own store would otherwise get it back and write it twice.
    ///
    /// Defaulted to a channel that never delivers, so existing hosts compile unchanged.
    func observeChatAppend(_ handler: @escaping (Any?) -> Void) -> ChatObservation

    /// Observes the lead channel: items HELD until the user sends, then placed in front of that
    /// message. One `ChatItem` JSON per line, and the value is the whole waiting list - a host
    /// REPLACES it rather than adding to it, and an empty value means nothing is waiting.
    ///
    /// The append channel cannot serve what this is for. A session marker naming the model that
    /// is about to answer INTRODUCES the message the user is about to send, and a host learns
    /// that message exists only when its entry finalizes - by which time it has been on screen
    /// since the user pressed Return, so appending puts the marker underneath the line it was
    /// meant to introduce. There is no "insert before" and this is not one: what was missing is a
    /// way to say "when there is a next message, put this in front of it".
    ///
    /// THE WAIT IS THE POINT, and it is not something a host can arrange by appending EARLY
    /// instead. A conversation the user opened and read is not a conversation resumed, so a marker
    /// shown when the transcript was displayed announces a handover that never happened - once per
    /// row the user clicks through. Held here, the line exists only if a message follows it.
    ///
    /// IT FIRES NO ENTRY OF ITS OWN, BUT THE MESSAGE IT LEADS REPORTS IT: the `.entry` envelope of
    /// that message carries the placed items under `lead`, as placed. That is how a host that
    /// persists entries learns the two things it cannot know from its own copy - THAT the line was
    /// placed (a held line is for a message that may never come) and WHEN. An item handed over
    /// without a timestamp is stamped with the moment it is placed: the host hands it over when it
    /// learns the line will be needed, which can be an hour before the user types, and the line
    /// says what happened when the message was sent. Only the send knows that moment. A host that
    /// stamps its items keeps its stamps - the rule is about the field being empty, not about who
    /// owns it.
    ///
    /// Defaulted to a channel that never delivers, so existing hosts compile unchanged.
    func observeChatLead(_ handler: @escaping (Any?) -> Void) -> ChatObservation

    /// Observes the search channel: a query String for the transcript find. A non-empty value runs
    /// the search, highlights the hits and (when the configuration enables the find bar) presents
    /// the bar with that query; "" dismisses it. This is how a host's OWN search field - a chat
    /// list filtered by a term - opens the conversation with the same term already lit, so the
    /// reader lands on why the list matched.
    ///
    /// The value is always a String, never a dictionary: options belong to the bar's own toggles,
    /// and a host that changed the value's shape between writes would trip the type check an
    /// element-state store applies. nil (the key never set) is no opinion, not a dismissal. And
    /// because a states channel re-delivers its current value on EVERY states change, a value equal
    /// to the last one applied is ignored: the reader can close the bar without it springing back
    /// the next time the host touches an unrelated key. To re-open with the same term, set "" and
    /// then the term again.
    ///
    /// Defaulted to a channel that never delivers, so existing hosts compile unchanged.
    func observeChatSearch(_ handler: @escaping (Any?) -> Void) -> ChatObservation
}

public extension ChatContentSource {
    func observeChatAppend(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        ChatObservation {}
    }
    func observeChatLead(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        ChatObservation {}
    }
    func observeChatSearch(_ handler: @escaping (Any?) -> Void) -> ChatObservation {
        ChatObservation {}
    }
}

/// The transient restore directive riding on injected content JSON (the `"prime"` key):
/// how a restored transcript relates to the agent's conversational context.
enum ChatPrimeDirective: Equatable {
    case resume     // "prime": true / absent - replay the transcript into the agent NOW
    case fresh      // "prime": false - display the transcript, seed an EMPTY context NOW
    case deferred   // "prime": "defer" - display only; sync the context lazily on the next send
}

/// Whether the agent's conversational context matches the displayed transcript - the state
/// behind the status bar's context indicator (an online/offline-style cue) and the deferred
/// prime decision at send time. Optimistic by construction: a transport that cannot prime
/// (no capability) logs a warning instead of failing, so the indicator reflects intent.
@_spi(ChatViewHost) public enum ChatContextState: Equatable {
    case synced    // the agent remembers the conversation shown
    case pending   // the conversation shown reaches the agent with the next message
    case fresh     // intentionally empty context behind a displayed transcript ("prime": false)
}

@MainActor
@_spi(ChatViewHost) public final class ChatStore: ObservableObject {

    @Published public private(set) var items: [ChatItem] = [] {
        didSet { refreshFindIfNeeded(previous: oldValue) }
    }
    @Published public private(set) var transcriptGeneration = 0   // bumped when the transcript is replaced wholesale (a conversation loaded in place), so the view can reset scroll/pin state for the new conversation
    @Published public private(set) var isStreaming = false       // a reply turn is in flight
    @Published public private(set) var awaitingReply = false      // a prompt was submitted but no reply event has arrived yet - the "connecting / thinking" gap before the first token. The view shows a spinner while awaitingReply && !isStreaming (isStreaming only flips true on the first streamed event, not at submit).
    @Published public private(set) var isConfigured = false      // a viable transport has been built from states["config"]; the composer gates on this
    @Published public private(set) var pendingPermissions: [PermissionRequest] = []   // FIFO; the card shows the head
    /// The calls that were asked about. Their cards stay long: what is read does not get shorter with the answer.
    public private(set) var askedToolCalls: Set<String> = []
    @Published public private(set) var plan: [PlanEntry] = []    // the agent's current plan (whole-list replace)
    @Published public private(set) var usage: UsageInfo?         // latest token/cost status, when the agent reports it
    @Published public private(set) var configOptions: [SessionConfigOption] = []   // model/mode/... advertised at session start
    @Published private(set) var sessionInfo: AgentSessionInfo?              // identity/capabilities of the live agent session (nil until one is established)
    @Published public private(set) var availableCommands: [SlashCommand] = []      // the agent's slash commands (composer menu)
    @Published public private(set) var contextState: ChatContextState = .synced    // does the agent context match the display (status-bar indicator)
    @Published public var draft: String = ""                     // composer text

    // Person-to-person (v2) surfaces the view observes.
    @Published public private(set) var participants: [Participant] = []             // group roster (sender-name / avatar resolution)
    @Published public private(set) var typingParticipants: [TypingParticipant] = [] // who is currently typing (drives the typing row)
    @Published private(set) var hasEarlier: Bool = true                      // false once a history page reports no more
    @Published public private(set) var isLoadingEarlier: Bool = false               // a history page is in flight
    // Transcript find: the bar's state (query, hits, cursor). Recomputed when the query changes and
    // when the FINALIZED text of the transcript changes - never per streaming delta.
    @Published public private(set) var find = ChatFindState()
    private let findTextCache = ChatSearchTextCache()
    private var lastAppliedSearchQuery: String?
    private var lastRejectedSearchValue: String?
    private static let findQueryDebounceKey = "find.query"
    @Published private(set) var connectionState: ChatConnectionState = .connecting  // link state; only a reportsConnectionState transport drives it (else the composer ignores it)

    /// A participant currently shown in the typing indicator. `id` is the sender key (senderID, or a
    /// stable fallback for a rosterless 1:1 chat); `name` labels the row when known.
    public struct TypingParticipant: Identifiable, Equatable {
        public let id: String
        public let name: String?
    }

    private(set) var title: String?                       // app-owned session label, passed through the transcript

    public let config: ChatConfiguration
    let logger: any ChatLogger

    // The host's event sink: outbound host-facing notifications (send / stop / attach /
    // messageFinalized / error / toolApprovalRequested / entry). Nil when the host does
    // not observe them. In the ActionUI add-on the sink maps each event to its configured
    // action ID and dispatches through ActionUIModel.actionHandler.
    private let hostEvents: ChatHostEventSink?

    private var transport: (any ChatTransport)?
    private var commands: ChatCommandSender?   // for `transport`: every command goes through it
    private var eventTask: Task<Void, Never>?
    private var localCounter = 0
    private var didLoadInitial = false

    // Config-injection seam (states["config"]). The operational config (protocol + transport) is NOT
    // document-declared: the store observes states["config"] and builds the transport once it first
    // resolves to a VIABLE config. `resolvedTransportConfig` holds the applied decision: an IDENTICAL
    // later injection is ignored (the observation re-delivers on every states change), a DIFFERENT
    // viable one re-configures in place (tear down + attach; the wire history re-primes from the
    // loaded items). On reappearance the torn-down transport is rebuilt from the applied decision
    // (not from a possibly-changed state).
    private var didConfigure = false
    /// Guards the re-configure branch against a host that re-injects a config from inside the
    /// entries that branch fires, and holds that injection until the branch is done (see
    /// reconcileConfig).
    private var isReconfiguring = false
    private var deferredConfigInjection: Any?
    private var resolvedTransportConfig: ChatTransportConfig?
    private var configCancellable: ChatObservation?

    // Coalescing: streaming deltas accumulate per item here and are flushed to the published
    // transcript at most ~20 Hz, so the Markdown re-parse runs on a fixed cadence instead of once
    // per token (however fast the transport streams).
    private var streamBuffers: [String: String] = [:]
    private var flushTask: Task<Void, Never>?
    /// The ids that sent messages had before the server gave them others, for what was begun before that.
    private var confirmedIDs: [String: String] = [:]
    /// The thoughts of the turn in flight. Only these can go on after something has closed them.
    private var thoughtsOfThisTurn: Set<String> = []
    /// The card of a tool call whose id the transport has used before, by that id (see showToolCall).
    private var toolCallCards: [String: String] = [:]

    // Session transcript seam. A saved session RESTORES through the content source's
    // content channel at runtime (in an ActionUI host: states["content"] via setElementState /
    // setElementStateFromString), observed here. `lastLoadedContent` dedups so a given content
    // value loads once. Persistence flows the other way, per finalized entry, through the host
    // event sink's `.entry` event - the store never writes the content channel back.
    private weak var contentSource: (any ChatContentSource)?
    private var lastLoadedContent: ChatTranscript?
    private var contentCancellable: ChatObservation?
    private var appendCancellable: ChatObservation?
    // The ids appended through the append channel, so the subscription's immediate delivery of a
    // value already applied (a reappearance re-subscribes) does not double it.
    private var appendedItemIDs: Set<String> = []
    private var leadCancellable: ChatObservation?
    private var searchCancellable: ChatObservation?
    // What the lead channel is holding for the next message: the host's current list, minus
    // anything already promoted out of it. Mirrors the channel rather than accumulating from it,
    // so a re-delivery of an unchanged value (the bridge republishes every channel on any state
    // change) recomputes the same list instead of doubling it.
    private var leadItems: [ChatItem] = []
    // The ids already placed in front of a message, and NEVER FORGOTTEN - unlike appendedItemIDs,
    // which a restore clears. The two channels rest differently: a host parks the append channel
    // empty after each write, while the lead channel goes on holding what it is waiting to place,
    // so the resting value is re-delivered long after the send that consumed it. Clearing these on
    // restore would let that re-delivery re-arm a marker already in the transcript, and put it in
    // front of the NEXT message too.
    private var promotedLeadIDs: Set<String> = []
    // The moment of a sent message, and of the held items placed in front of it (see promoteLeadItems). A seam
    // rather than a call to Date(), so a test can pin the stamp it expects to see in the entry.
    var now: () -> Date = { Date() }
    // The last value each channel rejected, so a re-delivered bad value warns once rather than
    // once per unrelated state change.
    private var lastRejectedAppend: String?
    private var lastRejectedLead: String?
    private var lastRejectedContent: String?
    private var entrySequence = 0
    // Transient restore directive riding on the injected content JSON (not part of the
    // ChatTranscript persistence codec): "prime": false displays the transcript but seeds the
    // transport with an EMPTY wire history (fresh context); "prime": "defer" displays the
    // transcript WITHOUT touching the agent and syncs the context lazily when the user next
    // sends (the seamless-browsing restore); absent/true keeps the documented contract -
    // context follows display, immediately. Remembered so a transport rebuilt on reappearance
    // or re-configure (attach) re-applies the user's last choice, and so a re-inject that only
    // flips the flag is not swallowed by the lastLoadedContent dedup.
    private var lastPrimeDirective: ChatPrimeDirective = .resume
    // The condense request that rode in with the current content, replayed on every prime this
    // restore causes - including the DEFERRED one, which happens at send time, long after the
    // injection that asked for it.
    private var lastCondenseRequest: PrimeCondense?

    // Context-identity tracking behind `contextState` (published above with the other view
    // surfaces) and the deferred prime. `wireContext` mirrors what the agent's context is
    // believed to hold, as (speaker, text) pairs under the same filter primeHistory targets;
    // nil = unknown (a cancelled / errored turn left a partial exchange agent-side), which
    // forces a re-prime on the next send. Updated only at discrete events (prime, turn end,
    // restore) - never during streaming.
    private var wireContext: [WireEntry]? = []
    // The condense request the agent's CURRENT context was built with, tracked alongside the
    // messages for the same reason: "is the agent's context what the display asks for" is not
    // answered by the messages alone once a restore can ask for them to be summarized.
    private var wireCondense: PrimeCondense?

    // A restore that arrived while a turn was in flight supersedes that turn: the restore
    // path already set the truthful context state (and the transport chains any prime behind
    // the cancelled prompt's resolution), so the superseded turn's terminal messageEnd -
    // which is always the NEXT terminal on the ordered event stream - must not re-run the
    // turn-end bookkeeping (it would nil the snapshot and downgrade a correct .synced,
    // costing a wasted duplicate prime on the next send). Swallow-once; reset on attach
    // (a new transport is a new event stream, so a stale flag must not swallow a real end).
    private var supersededTurnPending = false

    // Raised by attach and teardown. An event handler that calls the host before it is done compares
    // it afterwards: when it changed, the host has replaced the transport, whose open turn is already
    // closed, and the rest of the event has no session to act on.
    private var transportGeneration = 0
    /// The user's messages while the host is told about them and the transport is not yet - more than
    /// one when the host sends from inside an entry. A prime from inside that window leaves them out,
    /// because the agent is about to get each as its prompt.
    private var messagesBeingSent: [ChatMessage] = []
    /// True in `teardown` until the transport is gone.
    private var isTearingDown = false
    /// What waits in `whenSettled`.
    private var waitingToSend: [() -> Void] = []

    /// One (speaker, text) pair of the agent-visible conversation - the equality unit for
    /// "does the agent's context match the display".
    private struct WireEntry: Equatable {
        let local: Bool
        let text: String
    }

    /// The agent-visible pairs of a transcript: message items with a conversational role and
    /// non-empty text (the same filter the ACP transport applies to a prime payload).
    private static func wireEntries(from items: [ChatItem]) -> [WireEntry] {
        items.compactMap { item in
            guard case .message(let message) = item,
                  message.role == .local || message.role == .agent, !message.text.isEmpty else {
                return nil
            }
            return WireEntry(local: message.role == .local, text: message.text)
        }
    }

    // Person-to-person (v2) time-based behavior state. The scheduler is injectable so the
    // typing-expiry / read-mark-debounce / typing-throttle logic is tested with a virtual clock.
    private let scheduler: any ChatScheduler
    private var pinnedToBottom = true            // the view reports scroll pinning (drives read marks)
    /// The item that older ones were last asked for with, the first at the time. It stays set when they arrive:
    /// the view may hear of the request and of the answer in one update.
    private(set) var itemEarlierWasAskedWith: String?
    private var isNearTop = false                // the view reports a reader near the top (drives paging)
    private var sceneActive = true               // the view reports foreground/active (drives read marks)
    private var lastReadMarkItemID: String?      // the last id we emitted markRead up to (advance-only)
    private var isTypingActive = false           // we have an outstanding setTyping(true) not yet stopped
    private var lastTypingSentAt: Date?          // throttle: when we last emitted setTyping(true)

    // Injectable-clock timings (seconds).
    private let typingExpiry: TimeInterval = 10  // failsafe removal of a typing indicator if "stopped" is lost
    private let readMarkDebounce: TimeInterval = 2
    private let typingThrottle: TimeInterval = 4 // minimum gap between outgoing setTyping(true) signals
    private static let readMarkKey = "readmark"
    private static func typingExpiryKey(_ senderKey: String) -> String { "typing.expire.\(senderKey)" }

    init(config: ChatConfiguration, logger: any ChatLogger,
         contentSource: (any ChatContentSource)? = nil, scheduler: (any ChatScheduler)? = nil,
         hostEvents: ChatHostEventSink? = nil) {
        self.config = config
        self.logger = logger
        self.contentSource = contentSource
        self.scheduler = scheduler ?? RealChatScheduler()
        self.hostEvents = hostEvents
    }

    /// For a view outside this package.
    public convenience init(configuration: ChatConfiguration, logger: any ChatLogger, contentSource: (any ChatContentSource)?,
                            hostEvents: ChatHostEventSink?) {
        self.init(config: configuration, logger: logger, contentSource: contentSource, hostEvents: hostEvents)
    }

    /// The active transport's advertised P2P capabilities (none before the transport is built).
    /// Every v2 affordance is gated on this AND the document's `features` config.
    private var capabilities: ChatTransportCapabilities {
        transport?.capabilities ?? ChatTransportCapabilities()
    }

    /// The composer may accept input only when the transport is not connection-gated, or is connected.
    /// A v1 / agent transport (reportsConnectionState == false) is always ready, so its composer is
    /// never connection-gated.
    public var isConnectionReady: Bool {
        !capabilities.reportsConnectionState || connectionState == .connected
    }

    /// A one-line banner string when a reporting transport is not yet connected; nil otherwise (so a
    /// v1 / agent transport, or a connected one, shows no banner).
    public var connectionBannerText: String? {
        guard capabilities.reportsConnectionState, connectionState != .connected else {
            return nil
        }
        switch connectionState {
        case .connecting:   return "Connecting..."
        case .reconnecting: return "Reconnecting..."
        case .offline:      return "Offline"
        case .connected:    return nil
        }
    }

    /// Loads any pre-populated transcript (a document `properties.content`, a testing convenience) once,
    /// (re)starts observing runtime restores through `states["content"]`, and - unless `readOnly` -
    /// builds the transport and drains its event stream. Called from the view's `.onAppear`; safe to
    /// call again after `.onDisappear` (which tears the transport / subscription down but preserves the
    /// transcript): the pre-populated load runs only the first time, and the transport is rebuilt.
    public func start() {
        // One-time pre-populated load. A document `properties.content` (a preview / testing convenience,
        // NOT the production path) seeds the transcript before any transport runs.
        if !didLoadInitial {
            didLoadInitial = true
            if let raw = config.initialContentRaw {
                if let transcript = ChatTranscript.decode(from: raw) {
                    applyLoadedTranscript(transcript)
                    lastLoadedContent = transcript
                } else {
                    logger.log("Chat properties.content is not a decodable transcript; ignoring", .warning)
                }
            }
        }
        // (Re)subscribe to runtime restores through the content channel (in an ActionUI host:
        // states["content"] via setElementState[FromString]).
        // The dedup against `lastLoadedContent` ignores the subscription's immediate delivery of a
        // value already loaded (e.g. the pre-populated content).
        if contentCancellable == nil, let contentSource {
            contentCancellable = contentSource.observeChatContent { [weak self] newContent in
                self?.reconcileRestoredContent(newContent)
            }
        }

        // The single-item append channel. Subscribed even in readOnly: a history viewer showing a
        // conversation is exactly where a marker naming what happened to it belongs, and appending
        // touches no transport.
        if appendCancellable == nil, let contentSource {
            appendCancellable = contentSource.observeChatAppend { [weak self] value in
                self?.reconcileAppendedItem(value)
            }
        }

        // The lead channel: what to place in front of the next message this user sends. Subscribed
        // beside the append channel and for the same reason - it costs one sink and no transport
        // traffic - though in readOnly it can only ever hold, there being no composer to send from.
        if leadCancellable == nil, let contentSource {
            leadCancellable = contentSource.observeChatLead { [weak self] value in
                self?.reconcileLeadItems(value)
            }
        }

        // The search channel: a host's query for the transcript find. Subscribed in readOnly too - a
        // history viewer opened from a filtered list is the main reason it exists.
        if searchCancellable == nil, let contentSource {
            searchCancellable = contentSource.observeChatSearch { [weak self] value in
                self?.reconcileSearchQuery(value)
            }
        }

        // readOnly is the history-viewer mode: no transport, no config observation (ChatRootView
        // gates the composer / menus).
        guard !config.readOnly else {
            return
        }

        // (Re)subscribe to the host-injected operational config through states["config"]. The sink
        // delivers the current value on subscription AND on every change, so INIT-time injection is
        // never "too late": whenever a viable config arrives, reconcileConfig builds the transport.
        if configCancellable == nil, let contentSource {
            configCancellable = contentSource.observeChatConfig { [weak self] newConfig in
                self?.reconcileConfig(newConfig)
            }
        }

        // Reappearance: the transport was torn down on disappear but the config decision is frozen -
        // rebuild it from the frozen decision (ignoring any post-freeze states["config"] change).
        if didConfigure, transport == nil, let resolved = resolvedTransportConfig,
           let rebuilt = ChatTransportRegistry.shared.makeIfViable(
               protocolName: resolved.protocolName, transport: resolved.settings, logger: logger) {
            attach(rebuilt)
        }
    }

    // MARK: - Config injection (states["config"]) -> deferred build, in-place re-configure

    /// Handles a host-injected operational config from states["config"]. Builds the transport the
    /// FIRST time the config resolves to a viable one; after that an IDENTICAL config is ignored
    /// (the subscription re-delivers the current value on every states change), while a DIFFERENT
    /// viable config RE-CONFIGURES: any turn in flight is closed first (its partial answer kept,
    /// its entries fired), then the old transport is torn down and the new one attached, and
    /// attach() re-seeds the new transport's wire history from the loaded items - this is the
    /// host-driven in-place switch (e.g. MLXChat re-injects the transport argv with a new --model,
    /// and the conversation carries over via the prime). A config that is not yet viable (e.g.
    /// openai-sse before its baseURL, or acp before its command) neither builds nor re-configures -
    /// the element keeps its current state and waits for a completer config.
    /// Internal so tests can drive an injection directly (as the config subscription does).
    func reconcileConfig(_ raw: Any?) {
        guard !config.readOnly else {
            return
        }
        // The re-configure branch calls out to the host synchronously (the entries it fires reach
        // the host's handler inline), and a host that answers by writing ANY state re-delivers
        // this channel - the subscription fires on every states change, not only on a config one.
        // Landing back in here mid-branch would find the old config still recorded as the resolved
        // one: the dedup would miss, the inner call would attach a transport, and the outer frame
        // would then stop the transport it had just attached and replace it with another.
        //
        // So one re-configuration at a time, and the reentrant value is HELD rather than dropped.
        // Ordinarily it is the same config this frame is already applying and the dedup discards
        // it a moment later; when it is genuinely a new one, deferring it is the difference
        // between the element ending up on the config the host last asked for and the element
        // silently keeping the previous one.
        guard !isReconfiguring else {
            logger.log("Chat config re-injected during a re-configuration; holding it until this one finishes", .verbose)
            deferredConfigInjection = raw
            return
        }
        isReconfiguring = true
        defer {
            isReconfiguring = false
            sendWaiting()
        }
        applyTransportConfig(raw)
        // The held injections, drained ITERATIVELY and under a cap. Applying one fires entries into
        // host code that can hold the next, so a recursive drain is a stack that grows with a
        // host's chattiness: one that answers every entry with a config carrying anything varying
        // (a nonce, a timestamp) never repeats itself, never hits the dedup, and runs the stack
        // into the ground. A cap turns a host stuck in that loop into one log line.
        var applied = 0
        while let deferred = deferredConfigInjection {
            deferredConfigInjection = nil
            applied += 1
            if applied > Self.maxHeldConfigInjections {
                logger.log("Chat config kept changing during its own re-configuration; ignoring further injections", .warning)
                break
            }
            applyTransportConfig(deferred)
        }
    }

    /// How many times one re-configuration will chase a config the host injected from inside it.
    /// Generous for any real host - a re-injection per fired entry is already unusual - and finite
    /// for one that has no fixed point.
    private static let maxHeldConfigInjections = 8

    /// Applies one config: dedup, viability, and (when the element already had one) the
    /// re-configuration itself. Only ever called from reconcileConfig, which owns the guard that
    /// keeps two of these from overlapping.
    private func applyTransportConfig(_ raw: Any?) {
        guard let (protocolName, transportSettings) = Self.parseTransportConfig(raw) else {
            return   // no config object yet (states["config"] absent / not a dict) - stay inert
        }
        // Dedup: the config observation delivers the current value on subscription and on every
        // states change; the resolved config only re-applies when it actually CHANGED.
        if didConfigure, let resolved = resolvedTransportConfig,
           resolved.protocolName == protocolName,
           ChatHostValue.isEqual(resolved.settings, transportSettings) {
            return
        }
        guard let built = ChatTransportRegistry.shared.makeIfViable(
                protocolName: protocolName, transport: transportSettings, logger: logger) else {
            logger.log("Chat config for protocol '\(protocolName)' is not viable yet; awaiting a complete states[\"config\"]", .verbose)
            return
        }
        if didConfigure {
            // Re-configuration: stop the old transport cleanly and clear any in-flight turn
            // state it can no longer resolve (a stuck isStreaming would show a permanent
            // spinner and a dead Stop button on the new transport), plus the old session's
            // status surfaces (plan/usage/options/commands) - the new session re-emits its
            // own at sessionReady, and stale ones would misdescribe it until then.
            logger.log("Chat config changed; re-configuring the transport (protocol '\(protocolName)')", .verbose)
            eventTask?.cancel()
            eventTask = nil
            // CLOSE THE TURN THIS INTERRUPTS, FIRST. The host that re-injects a config cannot see
            // whether a turn is in flight - there is no such event on the host channel - so this
            // arrives mid-answer as readily as between turns, and the agent that was writing that
            // answer is about to be stopped, so no `.messageEnd` is ever coming for it. Clearing
            // the buffers below without finalizing would drop text the user has already READ off
            // the screen and fire no entry for it, leaving a persisting host's journal disagreeing
            // with the transcript it just showed - and the new transport, primed from `items`
            // immediately afterwards, would start from that same shortened conversation.
            let generation = transportGeneration
            closeInterruptedTurn(reason: "The conversation was handed to another agent before this finished.")
            guard generation == transportGeneration else {
                // The host has closed the chat from inside an entry. `start` applies the configuration of then.
                Task { await built.stop() }
                return
            }
            discardStreamedText()
            pendingPermissions.removeAll()
            scheduler.cancel(Self.readMarkKey)   // it is about an item of the old transport
            forgetTyping()
            isLoadingEarlier = false             // nobody will answer the old transport's request
            hasEarlier = true                    // the new one has not said yet
            isStreaming = false
            awaitingReply = false
            plan = []
            usage = nil
            configOptions = []
            availableCommands = []
            transport = nil
            commands?.stop()
            commands = nil
        }
        didConfigure = true
        resolvedTransportConfig = ChatTransportConfig(protocolName: protocolName, settings: transportSettings)
        isConfigured = true
        attach(built)
    }

    /// Parses the config channel's value into (protocolName, transport). Accepts a dict, a JSON
    /// string, or JSON Data (whatever the host's injection path delivers). A missing `protocol` defaults to
    /// "local"; a missing `transport` is an empty object. Returns nil when there is no config object.
    private static func parseTransportConfig(_ raw: Any?) -> (protocolName: String, transport: [String: Any])? {
        guard let dict = ChatHostValue.object(from: raw, keys: ["protocol", "transport"]) else {
            return nil
        }
        let protocolName = (dict["protocol"] as? String) ?? ChatTransportRegistry.reservedLocalName
        let transportSettings = (dict["transport"] as? [String: Any]) ?? [:]
        return (protocolName, transportSettings)
    }

    /// Installs a built transport and starts draining its event stream.
    private func attach(_ transport: any ChatTransport) {
        self.transport = transport
        transportGeneration += 1
        connectionState = .connecting   // ignored unless the transport reports connection state; a rebuilt transport re-gates until it reconnects
        // A freshly attached transport fronts a NEW agent session, so its context is
        // known-empty until a prime reaches it (immediately below, or lazily at send time
        // for a deferred directive). A new transport is also a new event stream: a stale
        // supersession flag from the old one must not swallow a real turn end.
        wireContext = []
        supersededTurnPending = false
        // A new transport is a new agent session: the old one's identity must not linger
        // (it names a pid and a session id that are both gone) until the new one reports.
        sessionInfo = nil
        // If a transcript was restored before the transport existed (content injected before a
        // viable config), seed the new transport's wire history from it so a continue carries
        // context - applying the last prime directive: an immediate directive seeds the wire
        // now; the deferred one leaves the new agent untouched until the user actually sends.
        // For a fresh session `items` is empty, so this primes an empty history.
        primeTransportFromItems()
        let commands = ChatCommandSender(transport)
        self.commands = commands
        eventTask = commands.start { [weak self] in
            for await event in transport.events {
                // The task is cancelled when this transport is abandoned, but an event already
                // taken from the stream would still be routed - into the store the NEW transport
                // now owns, which is a duplicate entry at best and a turn-end bookkeeping run
                // against the wrong session at worst.
                if Task.isCancelled {
                    break
                }
                self?.route(event)
            }
        }
        loadEarlierIfNearTop()   // no event says that a transport is ready which does not report its connection
    }

    /// Seeds the active transport's wire history from the current transcript's message items,
    /// so a continued conversation is sent with its prior turns as context (and an empty /
    /// cleared transcript resets the wire). No-op when no transport exists yet (attach()
    /// re-primes once one is built). Message items only (role + text); the transport maps
    /// role -> its own wire format. Called synchronously from applyLoadedTranscript and attach,
    /// always before any subsequent prompt, so no command-channel serialization is needed.
    private func primeTransportFromItems() {
        guard let transport else { return }
        // Reserve every loaded item id first, so a continued turn cannot mint an id the transport
        // already used in this transcript (ChatTransport.reserveIDs). This passes ALL ids -
        // including thoughts and tool cards, which primeHistory omits - because a transport's
        // per-turn id counter is shared across item kinds (a reasoning-only turn leaves a thought
        // id with no paired message id, invisible to a messages-only prime). Id reservation is
        // independent of the prime directive: it is collision safety, not context choice.
        transport.reserveIDs(seen: items.map(\.id))
        let current = Self.wireEntries(from: itemsToPrime)
        switch lastPrimeDirective {
        case .resume:
            // Context follows display, immediately (the documented default).
            transport.primeHistory(messageItems, condense: lastCondenseRequest)
            wireContext = current
            wireCondense = lastCondenseRequest
            contextState = .synced
        case .fresh:
            // "prime": false (a Read Only restore) shows the transcript but seeds an EMPTY wire
            // history, so continuing types against a fresh context instead of a misleading one.
            // Never re-primed at send time - the divergence is the user's choice.
            transport.primeHistory([])
            wireContext = []
            contextState = current.isEmpty ? .synced : .fresh
        case .deferred:
            // Display only: the agent is untouched. If its context already matches the display
            // (the user browsed away and back without sending), it is still synced and the next
            // send skips the prime entirely; otherwise the prime fires lazily in
            // syncDeferredContext() when the user next sends.
            //
            // THE REQUEST IS PART OF THE COMPARISON, not just the messages. Changing only the
            // summarize choice leaves the transcript byte-identical, so a messages-only test says
            // "already synced" and the next send skips the prime - the user picks Summarize,
            // nothing happens, and nothing reports why. It is reachable the moment a conversation
            // has been sent into once, which is when the menu is most likely to be used.
            contextState = (wireContext == current && wireCondense == lastCondenseRequest)
                ? .synced : .pending
        }
    }

    /// The transcript without `messagesBeingSent`. The text is compared too, because the host may have
    /// loaded another conversation meanwhile, with its own message under the same id.
    private var itemsToPrime: [ChatItem] {
        guard !messagesBeingSent.isEmpty else { return items }
        return items.filter { item in
            guard case .message(let message) = item else { return true }
            return !messagesBeingSent.contains { $0.id == message.id && $0.text == message.text }
        }
    }

    /// The transcript's message items (role + text) - the payload primeHistory takes
    /// (the transport maps role -> its own wire format and filters display-only roles).
    private var messageItems: [ChatMessage] {
        itemsToPrime.compactMap { item in
            if case let .message(message) = item { return message }
            return nil
        }
    }

    // MARK: - User intent

    /// Runs `action`, which sends something the user wrote. When the host asks for it from inside a switch
    /// or close, the transport there still is would not carry it out, so it waits for the next one, or for
    /// there being none. It also waits behind what is waiting already: the host may send while those go out.
    private func whenSettled(_ action: @escaping () -> Void) {
        if mustWait {
            waitingToSend.append(action)
        } else {
            action()
        }
    }

    private var isBetweenTransports: Bool { isReconfiguring || isTearingDown }

    private var mustWait: Bool { isBetweenTransports || !waitingToSend.isEmpty }

    private func sendWaiting() {
        // One at a time: an action can tell the host, which may switch or close again.
        while !isBetweenTransports, !waitingToSend.isEmpty {
            waitingToSend.removeFirst()()
        }
    }

    /// Submits the current composer draft, if non-empty. `replyTo` (set by the reply flow) quotes a message.
    public func submitDraft(replyTo: String? = nil) {
        let text = draft.trimmingWhitespaceAndNewlines()
        guard !text.isEmpty else { return }
        draft = ""
        stopTypingSignal()                 // sending ends the typing state
        send(text, replyTo: replyTo)
    }

    /// Appends the user's message optimistically, emits `.send` / `.messageFinalized`, and
    /// forwards it to the transport. A plain send goes as `.prompt` (the v1 path, honored by every
    /// transport); a reply goes as `.sendMessage(text, replyTo:)` when both the document's `replies`
    /// feature and the transport's `replies` capability allow it (otherwise it degrades to a plain
    /// send). When the transport backs read receipts, the optimistic message starts at `.sending` so
    /// the delivery ladder shows; otherwise it carries no status (v1 / agent transports unchanged).
    func send(_ text: String, replyTo: String? = nil) {
        // Whatever the host is holding to introduce this message goes in first - the one moment at
        // which "in front of the next message" is a place that exists. See observeChatLead. What
        // was placed rides on this message's entry, so the host records the line as it was placed.
        let moment = momentOfSending()   // also for what leads the message
        let led = promoteLeadItems(at: moment)
        if !mustWait { syncDeferredContext() }
        localCounter += 1
        let itemID = "user-\(localCounter)"
        let replyTo = replyTo.map(currentID)
        let repliesAllowed = replyTo != nil && config.features.replies && capabilities.replies
        let replyRef = repliesAllowed ? replyTo.flatMap(makeReplyRef) : nil
        let status: MessageStatus? = capabilities.readReceipts ? .sending : nil
        let message = ChatMessage(id: itemID, role: .local, text: text, isStreaming: false,
                                  timestamp: moment, status: status, replyTo: replyRef)
        items.append(.message(message))
        // These three reach the host inline, and it may answer with another transport or transcript.
        let before = (transportGeneration, transcriptGeneration)
        messagesBeingSent.append(message)
        emit(.send)
        emit(.messageFinalized)
        // The host may have loaded another conversation, which does not have the message, and must not save it there.
        if before.1 == transcriptGeneration {
            fireEntry(type: "message", id: itemID, data: ChatItem.message(message),
                      lead: led.isEmpty ? nil : led)
        }
        whenSettled { [self] in
            if before != (transportGeneration, transcriptGeneration) {
                syncDeferredContext()   // a "defer" directive waits for the next send, and this is it
            }
            if let index = messagesBeingSent.firstIndex(of: message) { messagesBeingSent.remove(at: index) }
            transmit(message, replyTo: repliesAllowed ? replyTo : nil, transcript: before.1)
        }
    }

    /// The time of now, but not earlier than the newest one in the transcript that is at most an hour ahead: a clock
    /// that is a little off must not put the message on the day before. A time further ahead does not count, so that one
    /// item dated far in the future does not date every message after it.
    private func momentOfSending() -> String {
        let clock = now()
        let times = (items + leadItems).compactMap { ChatTimestamp.parse($0.timestamp) }
        return ChatTimestamp.format(times.filter { $0 <= clock + 3600 }.reduce(clock, max))
    }

    /// Hands a message to the transport there is now. `transcript` is the generation it was added to: a
    /// restore since then may have brought another message with its id.
    private func transmit(_ message: ChatMessage, replyTo: String?, transcript: Int) {
        let itemID = message.id
        let text = message.text
        if transport == nil, didConfigure {
            // The chat is closed: nobody will send it, so let the user retry.
            changeSending(itemID, to: .failed, transcript: transcript)
            return
        }
        // A `messageIdentity` transport always sends through `.sendMessage` (reply or not), carrying the
        // optimistic `itemID` as `localID` so the transport can address the in-flight message before it
        // has a server id (to fail it) and reconcile it (via `.messageIDConfirmed`) once it does. A v1 /
        // agent transport (messageIdentity false, replies false) still uses `.prompt`, byte-for-byte as before.
        let sendsReply = replyTo != nil && capabilities.replies   // the transport may be another one by now
        let useMessageSend = capabilities.messageIdentity || sendsReply
        if useMessageSend {
            let ref = sendsReply ? replyTo : nil
            commands?.send(.sendMessage(text: text, replyTo: ref, localID: itemID))
        } else {
            // Enter the awaiting-reply state: the turn is submitted but nothing has streamed back yet.
            // Cleared by the terminal messageEnd / error (or a restore); until then the view shows a
            // "thinking" spinner, because isStreaming only flips true on the first streamed event.
            // Not for a `.sendMessage`: between people no messageEnd comes that would clear it.
            awaitingReply = true
            commands?.send(.prompt(text: text))
        }
        if !capabilities.readReceipts {
            // It was added for a transport that reports how far a message has come. This one, after a switch,
            // does not, and "sending" would stay for good.
            changeSending(itemID, to: nil, transcript: transcript)
        }
    }

    /// Changes the status of a message that is `.sending` in this transcript.
    private func changeSending(_ itemID: String, to status: MessageStatus?, transcript: Int) {
        guard transcript == transcriptGeneration,
              case .message(let current) = item(itemID), current.status == .sending else { return }
        mutateMessage(itemID, kind: "send") { $0.status = status }
    }

    /// The lazy half of a deferred restore: when the displayed conversation has not reached
    /// the agent (contextState .pending), replay it NOW - synchronously, before the prompt is
    /// dispatched, so the transport's prime-before-prompt ordering holds (ACP chains the
    /// prompt behind the registered prime task). Skipped when the agent's context already
    /// matches the display, so browsing away and back never pays a prime; a .fresh context is
    /// never re-primed (its divergence is the user's choice). Called at the top of send() - after
    /// any held lead items are placed, so they are part of the conversation this primes - and
    /// before the optimistic user message appends (the prompt itself carries the new text).
    private func syncDeferredContext() {
        guard contextState == .pending, let transport else { return }
        let current = Self.wireEntries(from: itemsToPrime)
        if wireContext != current || wireCondense != lastCondenseRequest {
            // Carries the request the RESTORE arrived with, not one from now: this fires at send
            // time, and the user's choice was made when they opened the conversation.
            transport.primeHistory(messageItems, condense: lastCondenseRequest)
        }
        wireContext = current
        wireCondense = lastCondenseRequest
        contextState = .synced
    }

    /// Requests cancellation of the in-flight turn. The waiting permission requests go at once, as no option may
    /// allow something in a turn that the user has ended. The transport ends them on its side (see ChatCommand.cancel).
    public func stop() {
        let generation = transportGeneration
        pendingPermissions.removeAll()
        emit(.stop)
        guard generation == transportGeneration else { return }   // the turn ended with its transport
        commands?.send(.cancel)
    }

    /// Changes a session option (mode / model / ...) from the status-line menus.
    /// Deliberately NOT optimistic: the display updates when the transport confirms
    /// (.configOptionsChanged, or the agent's own current_mode_update), so a failed
    /// change never needs a revert.
    public func setConfigOption(_ optionID: String, value: String) {
        commands?.send(.setConfigOption(optionID: optionID, value: value))
    }

    /// Answers a pending permission request. `optionID` is one of the request's
    /// option IDs, or nil for a dismissal (the cancelled outcome). Dequeues the
    /// request and forwards the response to the transport, which unblocks (or
    /// abandons) the gated tool call.
    public func respondToPermission(_ requestID: String, optionID: String?) {
        pendingPermissions.removeAll { $0.id == requestID }
        commands?.send(.permissionResponse(requestID: requestID, optionID: optionID))
    }

    // MARK: - Person-to-person (v2) affordance availability (view display gating)

    // An affordance shows only when the document enables the feature AND the transport backs it. The
    // command helpers below re-check the same gate defensively. `canAttach` is host-action-gated
    // (attach is a host concern, not a transport capability).
    public var canReact: Bool { config.features.reactions && capabilities.reactions }
    public var canEditMessages: Bool { config.features.editing && capabilities.editing }
    public var canDeleteMessages: Bool { config.features.deletion && capabilities.deletion }
    public var canReply: Bool { config.features.replies && capabilities.replies }
    public var canAttach: Bool { config.attachEnabled }

    /// Emits the attach host event (the composer paperclip). The host mediates the picker
    /// and hands the file to its transport out of band. No-op when the host did not enable attach.
    public func triggerAttach() {
        emit(.attach)
    }

    // MARK: - Person-to-person (v2) command helpers (view -> transport)

    // Each affordance is gated on the document's `features` AND the transport's `capabilities`;
    // the view gates the same way for display, so a command only reaches here when both allow it,
    // but the guard is repeated defensively (a stale view, a programmatic call).

    /// Toggles the local user's reaction with `emoji` on a message or a file / voice item. The add /
    /// remove direction is derived from the item's current reaction set (remove when already `mine`, else add).
    public func toggleReaction(itemID: String, emoji: String) {
        guard config.features.reactions, capabilities.reactions else {
            return
        }
        let itemID = currentID(itemID)
        let mine = reactions(of: itemID)?.first(where: { $0.emoji == emoji })?.mine ?? false
        commands?.send(.toggleReaction(itemID: itemID, emoji: emoji, add: !mine))
    }

    /// Edits an own message. Not optimistic: the transport confirms with `.messageEdited`.
    public func editMessage(itemID: String, newText: String) {
        guard config.features.editing, capabilities.editing else {
            return
        }
        let trimmed = newText.trimmingWhitespaceAndNewlines()
        guard !trimmed.isEmpty else {
            return
        }
        commands?.send(.editMessage(itemID: currentID(itemID), newText: trimmed))
    }

    /// Deletes an own message. Not optimistic: the transport confirms with `.messageDeleted`.
    public func deleteMessage(itemID: String) {
        guard config.features.deletion, capabilities.deletion else {
            return
        }
        commands?.send(.deleteMessage(itemID: currentID(itemID)))
    }

    /// Retries a `failed` message OR a `failed` file / voice transfer (the "tap to retry" affordance).
    /// Not feature-gated - resend is intrinsic to sending; it only reaches a P2P transport that produced
    /// the failed state. Both reuse the one `.resendMessage(itemID:)` command (no separate file case).
    public func resendMessage(itemID: String) {
        guard transport != nil else { return }   // the chat is closed: nobody would send it
        let itemID = currentID(itemID)
        let transcript = transcriptGeneration
        switch item(itemID) {
        case .message(let message) where message.status == .failed:
            mutateMessage(itemID, kind: "resend") { $0.status = .sending }
        case .file(let file) where file.transferStatus == .failed:
            mutateFile(itemID, fireEntry: false) {
                $0.transferStatus = .transferring
                $0.progress = 0
            }
        default:
            return
        }
        whenSettled { [self] in
            if let commands {
                commands.send(.resendMessage(itemID: itemID))
                return
            }
            // The host has closed the chat. Nobody will send it, so let the user retry.
            changeSending(itemID, to: .failed, transcript: transcript)
            if transcript == transcriptGeneration, case .file(let file) = item(itemID), file.transferStatus == .transferring {
                mutateFile(itemID, fireEntry: false) { $0.transferStatus = .failed }   // as the host knows it
            }
        }
    }

    /// Cancels an in-flight file / voice transfer.
    public func cancelFileTransfer(itemID: String) {
        guard capabilities.fileTransfer else {
            return
        }
        commands?.send(.cancelFileTransfer(itemID: itemID))
    }

    // MARK: - Person-to-person (v2) store-initiated behaviors

    /// The view reports whether the reader is near the top. The previous page is requested then, or as
    /// soon as there is a connection.
    public func setNearTop(_ isNearTop: Bool) {
        self.isNearTop = isNearTop
        loadEarlierIfNearTop()
    }

    /// Requests the previous page when the transport pages and there is (or may be) earlier history that
    /// is not loading already. Without a connection the request could get lost.
    private func loadEarlierIfNearTop() {
        guard isNearTop, capabilities.paging, isConnectionReady, hasEarlier, !isLoadingEarlier, let topID = items.first?.id else {
            return
        }
        isLoadingEarlier = true
        itemEarlierWasAskedWith = topID
        commands?.send(.loadEarlier(beforeItemID: topID, limit: 50))
    }

    /// The view reports whether the transcript is pinned to the bottom (drives read receipts).
    public func setPinnedToBottom(_ pinned: Bool) {
        pinnedToBottom = pinned
        maybeScheduleReadMark()
    }

    /// The view reports whether the scene is active / foreground (drives read receipts).
    public func setSceneActive(_ active: Bool) {
        sceneActive = active
        maybeScheduleReadMark()
    }

    /// Composer text activity: emit an outgoing typing signal, throttled to at most one per
    /// `typingThrottle` seconds. Called on each keystroke by the view when the draft is non-empty.
    public func notifyComposerActivity() {
        guard capabilities.typing else {
            return
        }
        let now = scheduler.now
        if let last = lastTypingSentAt, now.timeIntervalSince(last) < typingThrottle {
            return
        }
        lastTypingSentAt = now
        isTypingActive = true
        commands?.send(.setTyping(isTyping: true))
    }

    /// Ends the outgoing typing state (on send, clear, or blur). A no-op when not currently typing.
    public func stopTypingSignal() {
        guard capabilities.typing, isTypingActive else {
            return
        }
        isTypingActive = false
        lastTypingSentAt = nil
        commands?.send(.setTyping(isTyping: false))
    }

    /// Finishes the transport (ending its event stream so the drain task completes)
    /// and tears down. Called from the view's `.onDisappear`; idempotent.
    public func teardown() {
        isTearingDown = true
        transportGeneration += 1
        eventTask?.cancel()
        eventTask = nil
        contentCancellable?.cancel()
        contentCancellable = nil
        appendCancellable?.cancel()
        appendCancellable = nil
        leadCancellable?.cancel()
        leadCancellable = nil
        searchCancellable?.cancel()
        searchCancellable = nil
        configCancellable?.cancel()
        configCancellable = nil
        deferredConfigInjection = nil   // from inside a switch, which would open the chat again
        // The same close a re-configuration performs, for the same reason: the transport is being
        // stopped below, so nothing will ever end the turn it was in the middle of. The store is a
        // @StateObject and outlives the disappear, so what is dropped here is dropped from a
        // conversation the user comes back to - and start() re-primes the rebuilt transport from
        // exactly these items.
        closeInterruptedTurn(reason: "The conversation was closed before this finished.")
        discardStreamedText()
        pendingPermissions.removeAll()
        scheduler.cancel(Self.readMarkKey)
        forgetTyping()
        // Clear the in-flight turn state too: the @StateObject store outlives a disappear/reappear
        // cycle, so a turn abandoned by teardown must not leave isStreaming / awaitingReply stuck
        // true - which would show a permanent spinner and a dead Stop button on reappearance.
        isStreaming = false
        awaitingReply = false
        connectionState = .connecting   // reset for cleanliness; the composer is already gated by isConfigured while torn down
        sessionInfo = nil               // the agent is being stopped; its session id and pid name nothing after this
        isLoadingEarlier = false        // nobody will answer the request; hasEarlier stays, start() resumes this conversation
        transport = nil
        commands?.stop()
        commands = nil
        isTearingDown = false
        sendWaiting()
    }

    // MARK: - Router (pre-filter): ChatEvent -> store mutation

    // Internal (not private) so tests can drive the reduction directly.
    func route(_ event: ChatEvent) {
        let generation = transportGeneration
        switch event {
        case .sessionReady(let sessionID, let options):
            configOptions = options
            logger.log("Chat session ready: \(sessionID)", .verbose)

        case .sessionEvent(let event):
            // Appended like any other item, and journaled like one: a host that persists the
            // transcript keeps the record of what its model was actually given, so reopening the
            // conversation tomorrow still answers "what was summarized away here".
            items.append(.sessionEvent(event))
            // ChatItem.sessionEvent(event), NOT the bare event. `data` is the persisted ChatItem,
            // and every other case here wraps; this one did not, so the entry went out with the
            // payload at the top level and no `type` discriminator. A host that stored it verbatim
            // and restored it later handed ChatItem's decoder an object with no `type`: it throws,
            // ChatTranscript decodes `items` as one array, and the WHOLE conversation fails to
            // decode. What this element wrote, it could not read back.
            fireEntry(type: "sessionEvent", id: event.id, data: ChatItem.sessionEvent(event))

        case .sessionInfo(let info):
            sessionInfo = info
            fireEntry(type: "session", id: info.sessionId, data: info)

        case .messageStart(let itemID, let role):
            finalizeOpenThoughts()
            guard generation == transportGeneration else { return }
            if let index = anyItemIndex(itemID) {
                // The same message once more. It is written anew in its place, as two rows with one id would
                // share the text. Its text stays until the new one comes.
                guard case .message(var message) = items[index] else {
                    logger.log("Chat: a message starts with the id '\(itemID)' of another kind of item; ignoring", .verbose)
                    return
                }
                message.isStreaming = true
                items[index] = .message(message)
            } else {
                items.append(.message(ChatMessage(id: itemID, role: role, text: "", isStreaming: true)))
            }
            streamBuffers[itemID] = ""
            if role != .local {
                isStreaming = true
            }

        case .messageDelta(let itemID, let text):
            if streamBuffers[itemID] != nil {
                streamBuffers[itemID]? += text
                scheduleFlush()
            } else if anyItemIndex(itemID) != nil {
                logger.log("Chat: text for '\(itemID)', which is complete; ignoring", .verbose)
            } else {
                // A delta with no prior start: open an agent message implicitly.
                items.append(.message(ChatMessage(id: itemID, role: .agent, text: "", isStreaming: true)))
                streamBuffers[itemID] = text
                isStreaming = true
                scheduleFlush()
            }

        case .messageEnd(let itemID, let stopReason):
            finalizeMessage(itemID, stopReason: stopReason)

        case .thoughtDelta(let itemID, let text):
            if config.surfaces.thoughts == .hidden {
                return
            }
            if streamBuffers[itemID] != nil {
                streamBuffers[itemID]? += text
            } else if let index = anyItemIndex(itemID) {
                // A thought has no end of its own. This one was closed by something else, a permission request
                // for example, and goes on now.
                guard case .thought(var thought) = items[index] else {
                    logger.log("Chat: a thought has the id '\(itemID)' of another kind of item; ignoring", .verbose)
                    return
                }
                guard thoughtsOfThisTurn.contains(itemID) else {
                    logger.log("Chat: text for the thought '\(itemID)', whose turn is over; ignoring", .verbose)
                    return
                }
                thought.isStreaming = true
                items[index] = .thought(thought)
                streamBuffers[itemID] = thought.text + text
                isStreaming = true
            } else {
                items.append(.thought(ChatMessage(id: itemID, role: .agent, text: "", isStreaming: true)))
                thoughtsOfThisTurn.insert(itemID)
                streamBuffers[itemID] = text
                isStreaming = true
            }
            scheduleFlush()

        case .toolCall(let call):
            finalizeOpenThoughts()
            guard generation == transportGeneration else { return }
            if config.surfaces.toolCalls == .hidden {
                return
            }
            showToolCall(call)

        case .toolCallUpdate(let update):
            if config.surfaces.toolCalls == .hidden {
                return
            }
            guard let index = toolCallIndex(toolCallCards[update.id] ?? update.id) else {
                logger.log("Chat tool_call_update for unknown call '\(update.id)'; ignoring", .verbose)
                return
            }
            guard case .toolCall(var call) = items[index] else { return }
            if let title = update.title {
                call.title = title
            }
            if let kind = update.kind {
                call.kind = kind
            }
            if let status = update.status {
                call.status = status
            }
            if let contentText = update.contentText {
                call.contentText = contentText
            }
            if let diff = update.diff {
                call.diff = diff
            }
            if let rawInput = update.rawInput {
                call.rawInput = rawInput
            }
            if let rawOutput = update.rawOutput {
                call.rawOutput = rawOutput
            }
            items[index] = .toolCall(call)
            fireEntryForCompletedToolCall(call)

        case .permissionRequest(let request):
            finalizeOpenThoughts()
            guard generation == transportGeneration else { return }
            let shown = PermissionRequest(
                id: request.id, toolCallID: request.toolCallID.map { toolCallCards[$0] ?? $0 },
                title: request.title, options: request.options)
            if let id = shown.toolCallID {
                askedToolCalls.insert(id)
            }
            // One with an id that waits is asked anew, in the place of the first: an answer names only the id.
            if let index = pendingPermissions.firstIndex(where: { $0.id == shown.id }) {
                pendingPermissions[index] = shown
            } else {
                pendingPermissions.append(shown)
            }
            isStreaming = true
            emit(.toolApprovalRequested)

        case .permissionResolved(let requestID):
            // Somebody else settled this one: a second device attached to the same remote session
            // answered it, or the bridge default-denied it on a timeout. Drop the gate without
            // sending an answer of our own - the answer already happened upstream. An id we never
            // saw is normal (we may have attached after the request was issued), so this is a
            // no-op rather than a warning.
            pendingPermissions.removeAll { $0.id == requestID }

        case .resumeCheckpoint(let sessionID, let afterSeq):
            fireResumeCheckpoint(sessionID: sessionID, afterSeq: afterSeq)

        case .plan(let entries):
            if config.surfaces.plan == .hidden {
                return
            }
            // The agent re-emits its WHOLE plan as it progresses: replace, never merge.
            plan = entries
            fireEntry(type: "plan", id: nil, data: entries)

        case .usage(let info):
            usage = info
            fireEntry(type: "usage", id: nil, data: info)

        case .currentModeChanged(let modeID):
            // The spec's current_mode_update names only the new value; it targets the
            // mode option (matched by category, falling back to the "mode" id).
            guard let index = configOptions.firstIndex(where: { $0.category == "mode" || $0.id == "mode" }) else {
                logger.log("Chat current_mode_update '\(modeID)' with no mode option; ignoring", .verbose)
                return
            }
            configOptions[index].currentValue = modeID

        case .commandsAvailable(let commands):
            // The agent re-emits its WHOLE command set as it changes: replace, never merge.
            availableCommands = commands

        case .configOptionsChanged(let options):
            // A setter's confirmation: the refreshed option set replaces the display.
            configOptions = options

        case .image(let itemID, let role, let image):
            receive(.image(ChatImageItem(id: itemID, role: role, image: image)), type: "image")

        case .imageAdded(let item):
            receive(.image(item), type: "image")

        case .system(let text):
            localCounter += 1
            let itemID = "system-\(localCounter)"
            items.append(.system(id: itemID, text: text))
            fireEntry(type: "system", id: itemID, data: ChatItem.system(id: itemID, text: text))

        case .transientSystem(let text):
            // Shown, not journaled. No `fireEntry`, deliberately - see the case's documentation:
            // this describes the restore that just happened, and a host that stored it would
            // accumulate one identical copy per restore and replay all of them next time.
            //
            // Not repeated back to back either. The same restore can be re-primed several times
            // in one session - a cancelled or errored turn re-arms the context, and the request
            // that rode in with the content is replayed with it - so the same sentence can arrive
            // three times for three Stops. Once is the news; the rest is noise.
            if case .system(_, let previous) = items.last, previous == text { return }
            localCounter += 1
            items.append(.system(id: "system-\(localCounter)", text: text))

        case .error(let message, _):
            localCounter += 1
            let itemID = "error-\(localCounter)"
            items.append(.error(id: itemID, text: message))
            awaitingReply = false   // defensive: a transport that errors without a trailing messageEnd still drops the spinner
            emit(.error)
            fireEntry(type: "error", id: itemID, data: ChatItem.error(id: itemID, text: message))

        // --- P2P (v2) events. Only the `local-p2p` and real P2P transports emit these; a v1
        //     transport never does, so v1 behavior is untouched. These do NOT drive
        //     awaitingReply / isStreaming (that is agentic-turn state, kept separate).

        case .messageReceived(let message):
            receive(.message(message.finalized), type: "message")

        case .messageIDConfirmed(let localID, let serverID):
            reconcileMessageID(localID: localID, serverID: serverID)

        case .messageStatusChanged(let itemID, let status):
            mutateMessage(itemID, kind: "message_status") { $0.status = status }

        case .messageStatusWatermark(let status, let upToItemID):
            applyStatusWatermark(status: status, upTo: upToItemID)

        case .reactionsChanged(let itemID, let reactions):
            // A file / voice or image item carries reactions like a message does; the event is keyed by item id only.
            switch item(itemID) {
            case .file?:  mutateFile(itemID, fireEntry: true) { $0.reactions = reactions }
            case .image?: mutateImage(itemID) { $0.reactions = reactions }
            default:      mutateMessage(itemID, kind: "reactions") { $0.reactions = reactions }
            }

        case .messageEdited(let itemID, let newText, let editedAt):
            mutateMessage(itemID, kind: "edit") {
                $0.text = newText
                $0.editedAt = editedAt
            }

        case .messageDeleted(let itemID):
            mutateMessage(itemID, kind: "delete") {
                $0.deleted = true
                $0.text = ""     // a tombstone renders no text; blank it so a persisted copy carries none
            }

        case .memberEvent(let event):
            receive(.memberEvent(event), type: "memberEvent", isLogLine: true)

        case .callEvent(let event):
            receive(.callEvent(event), type: "callEvent", isLogLine: true)

        case .fileAdded(let file):
            // Fire the file entry on add, and again (updated) once its transfer is terminal - like a
            // tool call - so per-tick progress does not spam the entry channel.
            let terminal = file.transferStatus == .completed || file.transferStatus == .failed || file.transferStatus == .cancelled
            receive(.file(file), type: "file", hasEntry: { isNew in isNew || terminal })

        case .fileProgress(let itemID, let progress, let transferStatus):
            let terminal = transferStatus == .completed || transferStatus == .failed || transferStatus == .cancelled
            mutateFile(itemID, fireEntry: terminal) {
                $0.progress = progress
                $0.transferStatus = transferStatus
            }

        case .typingChanged(let isTyping, let senderID, let senderName):
            updateTypingIndicator(isTyping: isTyping, senderID: senderID, senderName: senderName)

        case .participantsChanged(let roster):
            participants = roster
            fireEntry(type: "participants", id: nil, data: roster)

        case .historyPage(let older, let hasMore):
            prependHistory(older, hasMore: hasMore)

        case .connectionStateChanged(let state):
            connectionState = state
            if state == .reconnecting || state == .offline {
                isLoadingEarlier = false   // the answer went with the connection
            }
            loadEarlierIfNearTop()
        }
    }

    /// True for the values the content channel uses to mean "nothing here" - worth distinguishing
    /// from a malformed transcript, which is worth a warning.
    private static func isEmptyContent(_ value: Any?) -> Bool {
        guard let value else { return true }
        if ChatHostValue.isNull(value) { return true }
        if let string = value as? String {
            return string.trimmingWhitespaceAndNewlines().isEmpty
        }
        if let data = value as? Data { return data.isEmpty }
        return false
    }

    /// Appends ONE host-supplied item to the live transcript. Internal so tests can drive it
    /// directly, exactly as the append subscription does.
    ///
    /// It fires no entry (the host already has this item - see `observeChatAppend`) and does not
    /// re-prime. It is NOT otherwise a shortcut: it replays the same id and read-mark bookkeeping
    /// the other three ways into `items` perform.
    ///
    /// An item that adds no wire entry leaves the context indicator alone - a session marker, and
    /// equally a message the prime would drop anyway (empty text, or a display-only role). A
    /// message carrying conversational text does not: it moves `wireEntries` ahead of what the
    /// agent was told, so the context is marked pending and the next send re-primes.
    func reconcileAppendedItem(_ value: Any?) {
        guard let item = ChatItem.decode(from: value) else {
            // Warn ONCE per distinct bad value. The host bridge re-delivers this channel on every
            // change to the whole state dictionary, so an unchanged rejected value would otherwise
            // log once per keystroke and bury the diagnostic it exists to provide.
            let description = String(describing: value)
            if !Self.isEmptyContent(value), description != lastRejectedAppend {
                lastRejectedAppend = description
                logger.log("Chat append channel delivered a value that is not a decodable item; "
                           + "it was ignored", .warning)
            }
            return
        }
        lastRejectedAppend = nil
        // The channel delivers its current value on subscription, so a reappearance re-delivers the
        // last item appended. Dedup on id rather than on the item, so a host that re-sends a
        // corrected version of the same marker is also a no-op rather than a duplicate line.
        guard !appendedItemIDs.contains(item.id), !items.contains(where: { $0.id == item.id }) else {
            return
        }
        appendedItemIDs.insert(item.id)
        items.append(item)
        // This is the fourth way items enter the store, and the other three replay these invariants.
        // Skipping them is how an appended item collides with one the store is about to mint: the
        // ids handed to a host by fireEntry are the store's own (`user-N`), so a host replaying one
        // of its saved items through this channel reuses that shape by construction, and every
        // mutation path looks items up with `firstIndex`.
        advanceLocalCounter(past: [item])
        transport?.reserveIDs(seen: [item.id])
        maybeScheduleReadMark()
        // AND THE CONTEXT MAY NOW BE STALE - but only if THIS item is one the agent was never
        // told about, which is a question about the item's OWN wire contribution (asked through
        // `wireEntries`, so the two stay in step if that filter ever changes). It cannot be asked
        // of the whole transcript against `wireContext`: that snapshot advances only at prime,
        // restore and turn end, so mid-turn it is stale by construction - it does not yet hold the
        // optimistic message send() appended. Measured against it, a session marker that moves no
        // wire entry at all reads as a divergence: the indicator goes orange in a brand-new chat,
        // and trackContextAfterTurn then nils the snapshot at that turn's end, so the next send
        // re-primes the whole conversation for nothing.
        // The limit of asking it this way, worth knowing rather than discovering: `wireEntries` is
        // the ACP prime's filter exactly (role local/agent, non-empty text), but the OpenAI
        // transport maps `.remote` and `.system` to real wire roles too - so a host appending one
        // of those DOES change what the next prime sends there, and neither this test nor the
        // snapshot it compares against can represent it. That blindness is older than this line:
        // the whole-transcript comparison could not see those items either.
        //
        // A MESSAGE CARRYING TEXT is the case this really guards: left unsaid, the model answers
        // without ever seeing a line the user is reading, the indicator keeps claiming synced, and
        // trackContextAfterTurn adopts the unsent message as held at the end of the next turn -
        // after which nothing can tell it was ever wrong. Saying `pending` costs one re-prime on
        // the next send, which is exactly what the deferred path already does.
        //
        // Except from .fresh, which syncDeferredContext never re-primes and this must not turn into
        // a state it does: the empty context behind a "prime": false restore is the user's choice,
        // and a line the host adds to the display joins the displayed-but-unsent transcript rather
        // than priming all of it into an agent the user deliberately left empty.
        if transport != nil, contextState != .fresh, !Self.wireEntries(from: [item]).isEmpty,
           Self.wireEntries(from: items) != wireContext {
            contextState = .pending
        }
    }

    /// Takes the host's waiting list from the lead channel: the items to place in front of the
    /// next message the user sends. Internal so tests can drive it as the subscription does.
    ///
    /// The value is the WHOLE list, so this replaces rather than accumulates - a host that shows a
    /// second marker before the first has been placed writes both lines again. Empty means nothing
    /// is waiting, which is also how a host takes back a line it no longer wants shown (the
    /// conversation it belonged to was replaced), so an empty value clears rather than being
    /// ignored the way an empty restore is.
    ///
    /// One item per line, split on "\n" ALONE. `components(separatedBy: .newlines)` also breaks on
    /// U+0085, U+2028 and U+2029 - the three separators a JSON encoder leaves unescaped when it is
    /// not escaping non-ASCII - so a model label carrying one would be split into two unparseable
    /// halves and the marker would vanish. A dictionary or an array is accepted too, for a host
    /// whose bridge hands over structure rather than text.
    func reconcileLeadItems(_ value: Any?) {
        if Self.isEmptyContent(value) {
            leadItems = []
            lastRejectedLead = nil
            return
        }
        let (decoded, rejected) = Self.decodeLeadItems(value)
        if rejected > 0 {
            // Warn ONCE per distinct bad value, for the reason the append channel does: this
            // channel is re-delivered on every change to the whole state dictionary.
            let description = String(describing: value)
            if description != lastRejectedLead {
                lastRejectedLead = description
                logger.log("Chat lead channel delivered \(rejected) value(s) that are not "
                           + "decodable items; they were ignored", .warning)
            }
        } else {
            lastRejectedLead = nil
        }
        // A value with nothing READABLE in it is not a statement about the list, so it does not
        // replace one: a host that meant to withdraw has ways to say so, and obeying garbage as a
        // withdrawal drops the line with nothing to show for it. A value that simply carries no
        // items - an empty array, or text that is only separators - IS a statement, and says the
        // same thing the empty value above says. The two are told apart by whether anything was
        // rejected, not by the count that survived.
        guard !decoded.isEmpty || rejected == 0 else { return }
        // A line already placed stays placed: see promotedLeadIDs. An id already in the transcript
        // is dropped for the same reason it is on the append channel - a restore that carried the
        // marker itself wins over a channel still describing it.
        leadItems = decoded.filter { item in
            !promotedLeadIDs.contains(item.id) && !items.contains(where: { $0.id == item.id })
        }
    }

    /// Decodes the lead channel's value into items, with the count it could not read. A line that
    /// will not decode costs that line and nothing else: the rest of the list still leads the
    /// message, which is the same trade the transcript decoder makes item by item.
    private static func decodeLeadItems(_ value: Any?) -> (items: [ChatItem], rejected: Int) {
        var raw: [Any] = []
        switch value {
        case let string as String:
            raw = string.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        case let data as Data:
            // Undecodable bytes are REJECTED rather than read as an empty list: an empty list is
            // what a host writes to withdraw, and silently agreeing with a value that says nothing
            // of the kind is how a line disappears with no diagnostic anywhere.
            guard let text = String(data: data, encoding: .utf8) else { return ([], 1) }
            raw = text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        case let array as [Any]:
            raw = array
        case let object as [String: Any]:
            raw = [object]
        default:
            raw = value.map { [$0] } ?? []
        }
        var items: [ChatItem] = []
        var rejected = 0
        for element in raw {
            if let string = element as? String,
               string.trimmingWhitespaceAndNewlines().isEmpty {
                continue
            }
            if let item = ChatItem.decode(from: element) {
                items.append(item)
            } else {
                rejected += 1
            }
        }
        return (items, rejected)
    }

    /// Places what the lead channel is holding in front of the message about to be appended, and
    /// returns what it placed - as placed, for the message's entry to report. Called at the TOP of
    /// send(), before the deferred context sync, so an item that does move the wire is part of the
    /// conversation that sync primes rather than a line the agent is never told about. (Every item
    /// this channel was built for - session markers - moves nothing.)
    ///
    /// AN ITEM THAT ARRIVES WITHOUT A TIME IS STAMPED WITH THIS MOMENT. The host handed it over
    /// when it learned the line would be needed - for a session marker, when the conversation was
    /// displayed or the engine loaded - and the user may not type for an hour after that. The line
    /// says what happened when the message was sent, and this is the only place that knows when
    /// that was. One stamp for the whole batch: lines placed in front of one message share its
    /// moment. A host that stamped the item keeps its stamp.
    private func promoteLeadItems(at stamp: String) -> [ChatItem] {
        guard !leadItems.isEmpty else { return [] }
        let waiting = leadItems
        leadItems = []
        var placed: [ChatItem] = []
        for held in waiting {
            // Marked promoted even when it is not placed: either way this window is done with it,
            // and the host's resting value must stop re-arming it.
            promotedLeadIDs.insert(held.id)
            guard !items.contains(where: { $0.id == held.id }) else { continue }
            let item = held.stamped(ifUnstamped: stamp)
            items.append(item)
            placed.append(item)
            // The bookkeeping every other way into `items` performs - see reconcileAppendedItem,
            // where skipping it lets a host-supplied id collide with one the store is about to mint.
            advanceLocalCounter(past: [item])
            transport?.reserveIDs(seen: [item.id])
            // A marker adds no wire entry and leaves the context alone. Anything that does add one
            // is a line the agent has not been told about, and saying so here is what gets it into
            // the prime syncDeferredContext is about to run - unless the context is .fresh, which
            // that sync never re-primes and this must not turn into one it does (see
            // reconcileAppendedItem for the same rule on the append channel).
            if transport != nil, contextState != .fresh, !Self.wireEntries(from: [item]).isEmpty {
                contextState = .pending
            }
        }
        return placed
    }

    // MARK: - Session transcript seam: restore-in + incremental per-entry persistence

    /// Handles a transcript a host restored through the content channel (in an ActionUI host:
    /// states["content"]). Ignores content already loaded (the subscription's immediate
    /// current-value delivery, or a repeated identical restore); a new transcript replaces the
    /// session. Internal so tests can drive a restore directly (as the content subscription does).
    func reconcileRestoredContent(_ newContent: Any?) {
        guard let transcript = ChatTranscript.decode(from: newContent) else {
            // A restore that will not decode is indistinguishable from no restore at all without
            // this line, and that silence is expensive: ChatItem's decoder throws on an item whose
            // `type` it does not recognize, ChatTranscript decodes `items` as a single array, and
            // `decode(from:)` swallows the throw with `try?`. ONE bad item therefore drops a whole
            // conversation, and the window just keeps showing whatever it had - no error, no
            // change, nothing to search for. Nil is the ordinary empty channel and stays quiet.
            let description = String(describing: newContent)
            if !Self.isEmptyContent(newContent), description != lastRejectedContent {
                lastRejectedContent = description
                logger.log("Chat content channel delivered a value that is not a decodable "
                           + "transcript; the restore was ignored", .warning)
            }
            return
        }
        // The transient "prime" directive rides on the raw injected JSON (Codable drops the
        // unknown key from ChatTranscript, so it never reaches persistence). It participates
        // in the dedup: the same transcript re-injected with a flipped flag must re-apply
        // (e.g. the user reopens a conversation Read Only after having resumed it).
        let prime = Self.parsePrimeDirective(newContent)
        // Same reasoning as `prime`: a re-injection that only changes how the context should be
        // built still has to re-apply, or asking to summarize a conversation already on screen
        // would be silently ignored.
        let condense = Self.parseCondenseRequest(newContent)
        guard transcript != lastLoadedContent || prime != lastPrimeDirective
                || condense != lastCondenseRequest else {
            return
        }
        lastPrimeDirective = prime
        lastCondenseRequest = condense
        applyLoadedTranscript(transcript)
        lastLoadedContent = transcript
    }

    /// Reads the transient `condense` object off the same raw content value.
    ///
    /// Absent means "replay everything", which is the documented default and the safe one. An
    /// EMPTY object is a real request - "summarize, your defaults" - so presence of the key, not
    /// its contents, is what decides.
    /// Test seam for the parser above. Internal, and named for what it is, so nobody mistakes it
    /// for API: the parser is private because hosts never call it, but it decides whether a
    /// user's choice reaches the agent at all, which is worth asserting directly.
    static func parseCondenseRequestForTests(_ raw: Any?) -> PrimeCondense? {
        parseCondenseRequest(raw)
    }

    private static func parseCondenseRequest(_ raw: Any?) -> PrimeCondense? {
        guard let dict = Self.contentDictionary(raw), let ask = dict["condense"] else {
            return nil
        }
        guard let body = ask as? [String: Any] else {
            // `"condense": true` is a reasonable thing for a host to write, and refusing it over
            // a type mismatch would be pedantry: it means the same as an empty object.
            return ChatHostValue.flag(ask) == true ? PrimeCondense() : nil
        }
        // Trimmed, and empty means ABSENT rather than a request for a summarizer named "". A host
        // that stores the user's choice as a string has an empty one before they have chosen, and
        // forwarding that would ask the agent for a summarizer nobody named - which agents are
        // entitled to refuse, turning "no preference" into a conversation that primes whole.
        var backend = (body["backend"] as? String)?
            .trimmingWhitespaceAndNewlines()
        if backend?.isEmpty == true { backend = nil }
        return PrimeCondense(keepRecentTurns: ChatHostValue.int(body["keepRecentTurns"]),
                             maxDigestTokens: ChatHostValue.int(body["maxDigestTokens"]),
                             backend: backend)
    }

    /// Reads the transient `prime` directive off a raw states["content"] value, accepting the
    /// same three shapes ChatTranscript.decode does (dict / JSON string / Data). true / absent /
    /// unparseable -> resume (context follows display, the documented default); false -> fresh;
    /// "defer" -> deferred (display now, prime lazily on the next send).
    /// The three shapes a host can inject content as, reduced to a dictionary. Shared by both
    /// transient-directive readers so they cannot come to disagree about what counts as content.
    private static func contentDictionary(_ raw: Any?) -> [String: Any]? {
        ChatHostValue.object(from: raw, keys: ["prime", "condense"])
    }

    private static func parsePrimeDirective(_ raw: Any?) -> ChatPrimeDirective {
        let prime = Self.contentDictionary(raw)?["prime"]
        if let flag = ChatHostValue.flag(prime) {
            return flag ? .resume : .fresh
        }
        return prime as? String == "defer" ? .deferred : .resume
    }

    /// Replaces the session state with a loaded transcript: items render in their final states
    /// (no live continuations), the streaming / permission / buffer state is cleared, and the
    /// status surfaces are restored. Appended turns (if a transport runs) land after the loaded items.
    private func applyLoadedTranscript(_ transcript: ChatTranscript) {
        // A conversation replaced wholesale: rendered bodies of the old one are dead weight.
        findTextCache.removeAll()
        // Both restore paths funnel through here, so this is the one place that sees every decode.
        // The placeholder rows make the loss visible to the READER of the conversation; this makes
        // it searchable for whoever has to work out why an entry is unreadable.
        if transcript.unreadableItemCount > 0 {
            logger.log("Chat restored a transcript with \(transcript.unreadableItemCount) "
                       + "unreadable item(s); each is shown in place as an error row", .warning)
        }
        let turnWasInFlight = isStreaming || awaitingReply
        askedToolCalls.removeAll()
        items = transcript.items
        confirmedIDs.removeAll()
        transcriptGeneration &+= 1
        usage = transcript.usage
        plan = transcript.plan
        title = transcript.title
        participants = transcript.participants ?? []
        isStreaming = false
        awaitingReply = false
        pendingPermissions.removeAll()
        discardStreamedText()
        // What was asked and learned about earlier history belongs to the replaced conversation.
        isLoadingEarlier = false
        hasEarlier = true
        itemEarlierWasAskedWith = nil
        isNearTop = false   // the view shows the end of the new one
        // A restored session supersedes any read-mark / typing state.
        lastReadMarkItemID = nil
        typingParticipants.removeAll()
        // The append dedup describes the items that were just replaced, so it stops describing
        // anything. Left in place it outlives them forever and silently swallows a legitimate
        // re-append of the same id into the new transcript.
        appendedItemIDs.removeAll()
        // `leadItems` and `promotedLeadIDs` deliberately survive this. What is WAITING belongs to
        // the host, which replaces the channel when the conversation it was minted for goes away -
        // and one restore does not mean that, since the Summarize re-inject replaces the display
        // with the same conversation and its marker must still lead the message that follows.
        // What was already PLACED must stay remembered for the opposite reason: the channel goes
        // on resting on it, so forgetting would let the next re-delivery arm it a second time.
        // Advance the id counter past any store-generated ids in the loaded transcript, so a
        // subsequent user/system/error item cannot collide with a loaded one.
        advanceLocalCounter(past: transcript.items)
        // A restore mid-turn supersedes the turn: its terminal messageEnd must not re-run
        // the turn-end context bookkeeping (see supersededTurnPending).
        if turnWasInFlight {
            supersededTurnPending = true
        }
        // A deferred restore arriving mid-turn still cancels the in-flight turn - its stream
        // has nowhere to render now that the items were replaced. (The immediate directives
        // cancel inside the transport's primeHistory.) The agent is left holding a partial
        // exchange, so the context becomes unknown and the next send re-primes.
        if lastPrimeDirective == .deferred, turnWasInFlight {
            wireContext = nil
            commands?.send(.cancel)
        }
        // Seed the transport's wire history from the loaded transcript so typing continues the
        // conversation WITH its prior turns as context (continue-in seam). An empty transcript
        // (New Chat clear) resets the wire; a deferred directive only marks the context pending.
        // No-op if the transport is not built yet.
        primeTransportFromItems()
    }

    /// The envelope carried by the `.entry` host event: a monotonic sequence, the finalized entry's type
    /// and id (for idempotent upsert on the app side), and the entry's JSON. `updated` is set
    /// only on a POST-finalization re-fire of an already-seen id (a status change, reaction,
    /// edit, delete, or terminal file transfer); it is omitted otherwise, so a v1 entry's
    /// envelope is byte-identical to before. `lead` is present only on a message that held items
    /// were placed in front of (see observeChatLead): those items, as placed and in order, with
    /// the timestamp the store stamped on any that arrived without one. Omitted otherwise, for the
    /// same reason `updated` is.
    private struct EntryEnvelope<Payload: Encodable>: Encodable {
        let sequence: Int
        let type: String
        let id: String?
        let data: Payload
        let updated: Bool?
        let lead: [ChatItem]?
    }

    /// Emits `.entry` (when the host enabled entry events) with a JSON envelope for one finalized
    /// transcript entry, so the host can persist incrementally without polling. Never called on streaming deltas.
    /// `updated` marks a re-fire for an id the host already has (upsert-and-mark-updated). `lead` is
    /// what the store placed in front of a message from the lead channel, for that message's entry.
    private func fireEntry<Payload: Encodable>(type: String, id: String?, data: Payload, updated: Bool = false,
                                               lead: [ChatItem]? = nil) {
        guard config.emitsEntryEvents, hostEvents != nil else {
            return
        }
        // Compute the next sequence but commit it only if the payload encodes, so an encode failure
        // does not burn a number (a host detecting dropped events by a sequence gap would false-positive).
        let next = entrySequence + 1
        let envelope = EntryEnvelope(sequence: next, type: type, id: id, data: data, updated: updated ? true : nil,
                                     lead: lead)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let jsonData = try? encoder.encode(envelope), let json = String(data: jsonData, encoding: .utf8) else {
            logger.log("Chat: could not encode entry payload for '\(type)'; skipping", .warning)
            return
        }
        entrySequence = next
        emit(.entry(json: json))
    }

    /// The `{"afterSeq":N,"sessionId":"..."}` payload of a `.resumeCheckpoint` host event.
    /// `sessionId` (lowercase d) matches the wire spelling the bridge uses, not Swift's `sessionID`.
    private struct ResumeCheckpoint: Encodable {
        let sessionId: String
        let afterSeq: Int
    }

    /// Hands the host the resume cursor for the transcript it has stored so far.
    ///
    /// Gated on `emitsEntryEvents` deliberately: a host that is not persisting entries has no
    /// transcript for this cursor to pair with, and a cursor stored WITHOUT its transcript is the
    /// worse of the two failure modes - it silently skips the history before it on the next
    /// attach. No entries out, no cursor out.
    private func fireResumeCheckpoint(sessionID: String, afterSeq: Int) {
        guard config.emitsEntryEvents, hostEvents != nil else {
            // Say so once rather than dropping silently: a host that wired a checkpoint store
            // but left emitsEntryEvents false would otherwise see cold-launch replay from zero
            // forever with nothing to explain it.
            logger.log("Chat: dropping a resume checkpoint; the host is not persisting entries "
                       + "(set emitsEntryEvents to receive it)", .verbose)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = ResumeCheckpoint(sessionId: sessionID, afterSeq: afterSeq)
        guard let jsonData = try? encoder.encode(payload), let json = String(data: jsonData, encoding: .utf8) else {
            logger.log("Chat: could not encode resume checkpoint for session '\(sessionID)'; skipping", .warning)
            return
        }
        emit(.resumeCheckpoint(json: json))
    }

    /// Fires the "toolCall" entry whenever a tool call is in (or reaches) a terminal (completed /
    /// failed) state. It re-fires if a terminal call receives further updates - some transports deliver
    /// the terminal status and the final output/diff in SEPARATE updates - so the LAST entry always
    /// carries the final content. The host upserts by type+id, so the re-fires collapse to the latest.
    private func fireEntryForCompletedToolCall(_ call: ToolCallModel) {
        guard call.status == .completed || call.status == .failed else {
            return
        }
        fireEntry(type: "toolCall", id: call.id, data: ChatItem.toolCall(call))
    }

    // MARK: - Coalescing

    /// Ensures one flush is scheduled ~50 ms out (≈20 Hz). Repeated deltas within the window do not
    /// stack up - they all land in `streamBuffers` and are applied by the single pending flush.
    private func scheduleFlush() {
        if flushTask != nil {
            return
        }
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 50_000_000)
            guard !Task.isCancelled else { return }
            self?.applyBufferedText()
        }
    }

    /// Drops the buffered text and the flush scheduled for it. Left scheduled, the flush would run on
    /// what the next session has buffered by then: a message that has just started, still empty, would
    /// empty a finished one with the same id.
    private func discardStreamedText() {
        streamBuffers.removeAll()
        toolCallCards.removeAll()
        thoughtsOfThisTurn.removeAll()
        flushTask?.cancel()
        flushTask = nil
    }

    private func applyBufferedText() {
        flushTask = nil
        for (itemID, text) in streamBuffers {
            guard let index = messageIndex(itemID) else {
                continue
            }
            // Empty: its message has started again, and the old text stays until the new one comes.
            if !text.isEmpty, streamingText(at: index) != text {
                mutateStreamingText(at: index) { $0.text = text }
            }
        }
    }

    /// Context bookkeeping at turn end. A cleanly ended turn grew the agent's context and the
    /// display together, so a synced context stays synced and the tracked snapshot advances.
    /// A cancelled / errored turn leaves the agent holding a partial exchange the display may
    /// not mirror: the context becomes unknown, and a synced state drops to pending so the
    /// next send re-primes from the display (a wasted re-prime is safe; a silently divergent
    /// context is not). A .fresh context diverges further with every turn, so its snapshot
    /// goes unknown too (a later deferred restore of that conversation then re-primes).
    private func trackContextAfterTurn(stopReason: String) {
        // The terminal event of a turn a restore already superseded: the restore path set
        // the truthful state; running the bookkeeping below would wrongly discard it.
        if supersededTurnPending {
            supersededTurnPending = false
            return
        }
        if stopReason == "cancelled" || stopReason == "error" {
            wireContext = nil
            if contextState == .synced {
                contextState = .pending
            }
        } else if contextState == .synced {
            wireContext = Self.wireEntries(from: items)
        } else {
            wireContext = nil
        }
    }

    /// Closes every item a turn left open, for a turn nobody will ever end: the agent that was
    /// writing it is being stopped (a re-configuration, or teardown), so no terminal event is
    /// coming. Streaming thoughts and messages are finalized with their buffered text and their
    /// entries; unfinished tool calls are failed with `reason`, so the card stops spinning and the
    /// journal has the call that did happen. Pending permissions need nothing: a
    /// `.permissionRequest` appends no item, and both callers clear the list.
    ///
    /// IN TRANSCRIPT ORDER, one pass, because a persisting host folds entries in first-seen order
    /// (Cadabra's history_store.py does) - closing all the thoughts and then all the tool calls
    /// would reopen the conversation with a tool card underneath the answer it preceded on screen.
    ///
    /// The work is COLLECTED BY ID first, and each item is re-found AND RE-CHECKED before it is
    /// closed. `fireEntry` calls into host code synchronously, and a host that answers by
    /// re-injecting states can replace `items` underneath this loop: a saved index would then name
    /// a different item or none at all, and a saved verdict would close an item that has since
    /// arrived finished - writing "failed" over a tool call the restore brought back completed,
    /// with its output, and telling the host so.
    ///
    /// Messages are closed with a nil stopReason: each entry has to fire, but the turn-end
    /// bookkeeping must run once, not once per item. The callers' own clears and `attach()`'s
    /// reset (wireContext, supersededTurnPending) are that end.
    private func closeInterruptedTurn(reason: String) {
        enum OpenItem {
            case thought(String)
            case message(String)
            case toolCall(String)
        }
        let open: [OpenItem] = items.compactMap { item in
            switch item {
            case .thought(let thought):
                return thought.isStreaming ? .thought(thought.id) : nil
            case .message(let message):
                // A message can be open without the flag: the coalescing tick applies
                // streamBuffers into items ~50 ms behind the deltas, so the buffer can hold
                // exactly the text this exists to save.
                return message.isStreaming || streamBuffers[message.id] != nil ? .message(message.id) : nil
            case .toolCall(let call):
                return call.status == .pending || call.status == .inProgress ? .toolCall(call.id) : nil
            default:
                return nil
            }
        }
        for entry in open {
            switch entry {
            case .thought(let id):
                guard let index = messageIndex(id) else {
                    streamBuffers[id] = nil
                    continue
                }
                closeThought(at: index)
            case .message(let id):
                guard let index = messageIndex(id), case .message(let current) = items[index],
                      current.isStreaming || streamBuffers[id] != nil else {
                    streamBuffers[id] = nil
                    continue
                }
                closeStreamingItem(at: index, id: id)
                emit(.messageFinalized)
            case .toolCall(let id):
                guard let index = toolCallIndex(id), case .toolCall(var call) = items[index],
                      call.status == .pending || call.status == .inProgress else {
                    continue
                }
                call.status = .failed
                if call.contentText.isEmpty {
                    call.contentText = reason
                }
                items[index] = .toolCall(call)
                fireEntryForCompletedToolCall(call)
            }
        }
    }

    /// Closes one streaming message: applies its buffered text, clears the streaming flag and
    /// fires its "message" entry - the transport's `.messageEnd`, and the same closing a
    /// re-configuration performs for a turn nobody will ever end (see reconcileConfig).
    ///
    /// A nil stopReason closes only this message (a segmented transport - ACP - interleaves tool
    /// calls mid-turn). A non-nil one ends the whole TURN: streaming state clears, a permission
    /// request the turn abandoned is moot, and the context bookkeeping runs once.
    private func finalizeMessage(_ itemID: String, stopReason: String?) {
        // Final flush is immediate (do not wait for the coalescing tick), then finalize.
        let generation = transportGeneration
        finalizeOpenThoughts()
        guard generation == transportGeneration else { return }   // the switch has closed this message too
        if let index = messageIndex(itemID) {
            closeStreamingItem(at: index, id: itemID)
        } else {
            streamBuffers[itemID] = nil
        }
        emit(.messageFinalized)
        if let stopReason, generation == transportGeneration {
            isStreaming = false
            thoughtsOfThisTurn.removeAll()
            awaitingReply = false
            pendingPermissions.removeAll()
            trackContextAfterTurn(stopReason: stopReason)
        }
    }

    /// Applies one streaming item's buffered text, clears its streaming flag and fires its
    /// "message" entry if it is a message (a thought is closed by closeThought, which fires the
    /// "thought" type). The half of finalizeMessage that touches the item, so a
    /// turn closed item by item does exactly what a `.messageEnd` does.
    private func closeStreamingItem(at index: Int, id itemID: String) {
        guard index < items.count else {
            streamBuffers[itemID] = nil
            return
        }
        let finalText = streamBuffers.removeValue(forKey: itemID)
        mutateStreamingText(at: index) {
            if let finalText, !finalText.isEmpty {
                $0.text = finalText
            }
            $0.isStreaming = false
        }
        if case .message(let finalized) = items[index] {
            fireEntry(type: "message", id: itemID, data: ChatItem.message(finalized))
        }
    }

    /// Closes every still-streaming thought: applies its buffered text and clears the
    /// streaming flag. A thought has no explicit end event - it ends when the next
    /// item (message, tool call, permission request) begins, or when the turn does.
    private func finalizeOpenThoughts() {
        for index in items.indices {
            closeThought(at: index)
        }
    }

    /// Closes ONE streaming thought: applies its buffered text, clears the flag, fires its entry.
    /// A no-op for any other item, and for an index the transcript no longer has - `fireEntry`
    /// reaches host code that can replace `items` while a sweep is walking it.
    private func closeThought(at index: Int) {
        guard index < items.count, case .thought(var thought) = items[index], thought.isStreaming else {
            return
        }
        if let buffered = streamBuffers.removeValue(forKey: thought.id) {
            thought.text = buffered
        }
        thought.isStreaming = false
        items[index] = .thought(thought)
        fireEntry(type: "thought", id: thought.id, data: ChatItem.thought(thought))
    }

    // MARK: - Helpers

    /// Index of the message or thought with this id (the two item kinds that stream text).
    private func messageIndex(_ id: String) -> Int? {
        items.firstIndex {
            switch $0 {
            case .message(let message):  return message.id == id
            case .thought(let thought):  return thought.id == id
            default:                     return false
            }
        }
    }

    /// Adds the card of a tool call. A call with an id that is there takes the place of the one that has it
    /// while that one is open. When it has ended, this is another call: a transport whose server gives no ids
    /// counts them anew in every turn. It gets a card with an id of its own, which what the transport says
    /// about its id then goes to.
    private func showToolCall(_ call: ToolCallModel) {
        var card = call
        let id = toolCallCards[call.id] ?? call.id
        if let index = anyItemIndex(id) {
            guard case .toolCall(let existing) = items[index] else {
                logger.log("Chat: a tool call has the id '\(call.id)' of another kind of item; ignoring", .verbose)
                return
            }
            // The store may have given this id to another call of the transport.
            let isOfAnotherCall = toolCallCards[call.id] == nil && toolCallCards.values.contains(id)
            if !isOfAnotherCall, existing.status == .pending || existing.status == .inProgress {
                card = call.withID(existing.id)
                items[index] = .toolCall(card)
            } else {
                var number = 2
                while anyItemIndex("\(call.id)-\(number)") != nil {
                    number += 1
                }
                card = call.withID("\(call.id)-\(number)")
                toolCallCards[call.id] = card.id
                items.append(.toolCall(card))
            }
        } else {
            items.append(.toolCall(card))
        }
        isStreaming = true
        fireEntryForCompletedToolCall(card)
    }

    private func toolCallIndex(_ id: String) -> Int? {
        items.firstIndex {
            if case .toolCall(let call) = $0 {
                return call.id == id
            }
            return false
        }
    }

    private func streamingText(at index: Int) -> String? {
        switch items[index] {
        case .message(let message):  return message.text
        case .thought(let thought):  return thought.text
        default:                     return nil
        }
    }

    private func mutateStreamingText(at index: Int, _ transform: (inout ChatMessage) -> Void) {
        switch items[index] {
        case .message(var message):
            transform(&message)
            items[index] = .message(message)
        case .thought(var thought):
            transform(&thought)
            items[index] = .thought(thought)
        default:
            break
        }
    }

    // MARK: - Person-to-person (v2) routing helpers

    /// Adds a complete item, or puts it in the place of the one with its id (a correction by the server).
    /// The same item again, as after a lost connection, changes nothing and is not told to the host a
    /// second time. An item with the id of another kind of item is dropped, entry included: the host
    /// must not store what the transcript does not show.
    private func receive(_ item: ChatItem, type: String, isLogLine: Bool = false,
                         hasEntry: (_ isNew: Bool) -> Bool = { _ in true }) {
        let index = anyItemIndex(item.id)
        var item = item
        if let index {
            if case .message(let message) = item, message.role == .local, case .message(let before) = items[index],
               let time = before.timestamp {
                item = item.stamped(ifUnstamped: time)   // the time of sending stays until the server gives one
            }
            guard items[index].isSameKind(as: item) else {
                logger.log("Chat: a received \(type) has the id '\(item.id)' of another kind of item; ignoring", .verbose)
                return
            }
            guard items[index] != item else { return }
            items[index] = item
        } else {
            items.append(item)
            advanceLocalCounter(past: [item])
        }
        if case .message = item {
            // What had arrived in pieces under this id must not replace the whole message.
            streamBuffers[item.id] = nil
        }
        let (generation, transcript) = (transportGeneration, transcriptGeneration)
        if !isLogLine {
            emit(.messageFinalized)
        }
        // The host may have loaded another conversation, which does not have the item, and must not save it there.
        if transcript == transcriptGeneration, hasEntry(index == nil) {
            fireEntry(type: type, id: item.id, data: item, updated: index != nil)
        }
        if generation == transportGeneration { maybeScheduleReadMark() }
    }

    /// Re-keys the optimistic message `localID` to the server-assigned `serverID` in place, so every
    /// later server-keyed event (status, reactions, edit, delete) targets the right item. The transport
    /// MUST emit `.messageIDConfirmed` BEFORE any event keyed by `serverID`. Tolerant: an unknown /
    /// already-reconciled `localID` is a logged no-op; a `serverID` that already names a different item
    /// means the server also delivered the message as its own item, so the optimistic duplicate is dropped
    /// (the confirmation entry still fires, so a persisting host renames the localID row rather than orphaning it).
    ///
    /// The optimistic entry was already emitted as an `.entry` event under `localID` and the confirmed row is
    /// now `serverID`; the `messageIdConfirmed` entry lets a persisting host reconcile the two as a rename.
    private func reconcileMessageID(localID: String, serverID: String) {
        guard localID != serverID else { return }
        guard let index = anyItemIndex(localID), case .message(let message) = items[index] else {
            logger.log("Chat messageIDConfirmed for unknown/optimistic id '\(localID)'; ignoring", .verbose)
            return
        }
        confirmedIDs[localID] = serverID
        // The text that is still arriving goes with the message, or away with it.
        let buffered = streamBuffers.removeValue(forKey: localID)
        var changed: [String] = []
        if let delivered = anyItemIndex(serverID) {
            // The server already delivered this as its own item: drop the optimistic duplicate, but keep its time when
            // the server has given none.
            if case .message(let other) = items[delivered], other.timestamp == nil, let time = message.timestamp {
                items[delivered] = items[delivered].stamped(ifUnstamped: time)
                changed.append(serverID)
            }
            items.remove(at: index)
            logger.log("Chat messageIDConfirmed serverID '\(serverID)' already present; dropped optimistic '\(localID)'", .verbose)
        } else {
            items[index] = .message(message.reidentified(serverID))
            streamBuffers[serverID] = buffered
            advanceLocalCounter(past: [items[index]])   // a server may count "user-2" too
        }
        changed += renameQuotes(of: localID, to: serverID)

        // In both cases, so a persisting host renames its optimistic `localID` row onto the server one (idempotent
        // upsert by id) rather than orphaning it.
        let transcript = transcriptGeneration
        fireEntry(type: "messageIdConfirmed", id: serverID, data: MessageIDConfirmation(localID: localID, serverID: serverID))
        for id in changed {
            guard transcript == transcriptGeneration else { return }   // the host has loaded another one
            guard let index = anyItemIndex(id), case .message(let message) = items[index] else { continue }
            fireEntry(type: "message", id: id, data: ChatItem.message(message.finalized), updated: true)
        }
    }

    /// The replies to a message whose id has changed quote it by the new one, so that their quotes still lead to it.
    /// Returns their ids.
    private func renameQuotes(of localID: String, to serverID: String) -> [String] {
        var replies: [String] = []
        for index in items.indices {
            guard case .message(var message) = items[index], let quote = message.replyTo, quote.itemID == localID else {
                continue
            }
            message.replyTo = ReplyRef(itemID: serverID, excerpt: quote.excerpt, senderName: quote.senderName)
            items[index] = .message(message)
            replies.append(message.id)
        }
        return replies
    }

    /// What an item is called now, for what was begun under its first id: a menu, a question, a reply, an edit. An id
    /// that is in use again means the item that has it.
    public func currentID(_ id: String) -> String {
        anyItemIndex(id) == nil ? confirmedIDs[id] ?? id : id
    }

    /// Mutates a message by id in place and re-fires its entry as an update. Unknown id is a logged
    /// no-op (the v1 tolerant posture).
    private func mutateMessage(_ id: String, kind: String, _ transform: (inout ChatMessage) -> Void) {
        guard let index = anyItemIndex(id), case .message(var message) = items[index] else {
            logger.log("Chat \(kind) for unknown message '\(id)'; ignoring", .verbose)
            return
        }
        transform(&message)
        items[index] = .message(message)
        fireEntry(type: "message", id: id, data: ChatItem.message(message.finalized), updated: true)
    }

    /// Mutates a file by id in place; re-fires its entry only when asked (a terminal transfer state, a
    /// reactions change), so per-tick progress does not spam the entry channel.
    private func mutateFile(_ id: String, fireEntry fireOnTerminal: Bool, _ transform: (inout ChatFile) -> Void) {
        guard let index = anyItemIndex(id), case .file(var file) = items[index] else {
            logger.log("Chat file update for unknown file '\(id)'; ignoring", .verbose)
            return
        }
        transform(&file)
        items[index] = .file(file)
        if fireOnTerminal {
            fireEntry(type: "file", id: id, data: ChatItem.file(file), updated: true)
        }
    }

    /// Mutates an image item by id in place and re-fires its entry (an image has no per-tick updates).
    private func mutateImage(_ id: String, _ transform: (inout ChatImageItem) -> Void) {
        guard let index = anyItemIndex(id), case .image(var item) = items[index] else {
            logger.log("Chat image update for unknown image '\(id)'; ignoring", .verbose)
            return
        }
        transform(&item)
        items[index] = .image(item)
        fireEntry(type: "image", id: id, data: ChatItem.image(item), updated: true)
    }

    /// Applies a delivery/read watermark: every OWN message at or before `upToItemID` that carries a
    /// LOWER ladder status advances to `status`. A message with no status or a `failed` status is
    /// skipped (both have a nil watermarkRank), so the watermark never overwrites a failure and never
    /// invents a status. Unknown target id is a logged no-op.
    private func applyStatusWatermark(status: MessageStatus, upTo upToItemID: String) {
        guard let targetIndex = anyItemIndex(upToItemID) else {
            logger.log("Chat status watermark for unknown item '\(upToItemID)'; ignoring", .verbose)
            return
        }
        guard let newRank = status.watermarkRank else {
            return   // a watermark to `failed` is not a ladder move
        }
        func isBelowWatermark(_ item: ChatItem) -> Bool {
            // A nil rank is no status, or failed.
            guard case .message(let message) = item, let currentRank = message.status?.watermarkRank else {
                return false
            }
            return currentRank < newRank && isSelfMessage(message)
        }
        // By id, and found again each time: an entry reaches the host, which can replace the items.
        let generation = transportGeneration
        for id in items[...targetIndex].filter(isBelowWatermark).map(\.id) {
            guard generation == transportGeneration else { return }
            guard let index = items.firstIndex(where: { $0.id == id && isBelowWatermark($0) }),
                  case .message(var message) = items[index] else {
                continue
            }
            message.status = status
            items[index] = .message(message)
            fireEntry(type: "message", id: message.id, data: ChatItem.message(message.finalized), updated: true)
        }
    }

    /// Maintains the typing indicator for one sender, with a per-sender expiry failsafe so a lost
    /// "stopped typing" signal cannot pin the indicator forever.
    private func updateTypingIndicator(isTyping: Bool, senderID: String?, senderName: String?) {
        let key = senderID ?? "anon"
        if isTyping {
            if let index = typingParticipants.firstIndex(where: { $0.id == key }) {
                typingParticipants[index] = TypingParticipant(id: key, name: senderName)
            } else {
                typingParticipants.append(TypingParticipant(id: key, name: senderName))
            }
            scheduler.schedule(Self.typingExpiryKey(key), after: typingExpiry) { [weak self] in
                self?.removeTypingParticipant(key)
            }
        } else {
            removeTypingParticipant(key)
            scheduler.cancel(Self.typingExpiryKey(key))
        }
    }

    /// Ends the typing state of a session, both ways: who was typing, and that this user was, which the
    /// next transport has not been told.
    private func forgetTyping() {
        for participant in typingParticipants {
            scheduler.cancel(Self.typingExpiryKey(participant.id))
        }
        typingParticipants.removeAll()
        isTypingActive = false
        lastTypingSentAt = nil
    }

    private func removeTypingParticipant(_ key: String) {
        typingParticipants.removeAll { $0.id == key }
    }

    /// Prepends an older history page (chronological order) to the top, updates the paging flags,
    /// and advances the id counter past any generated ids in the page (collision safety).
    private func prependHistory(_ older: [ChatItem], hasMore: Bool) {
        // Pages can overlap what is there, for example after a lost connection, and one can name an item twice.
        var known = Set(items.map(\.id))
        let older = older.filter { known.insert($0.id).inserted }
        if !older.isEmpty {
            items.insert(contentsOf: older, at: 0)
            advanceLocalCounter(past: older)
        }
        hasEarlier = hasMore
        isLoadingEarlier = false
    }

    /// Schedules a debounced markRead when pinned to the bottom and active and the last incoming item
    /// advanced past what was last marked. Only when the transport backs read receipts.
    private func maybeScheduleReadMark() {
        guard capabilities.readReceipts, pinnedToBottom, sceneActive else {
            return
        }
        guard let target = lastIncomingItemID(), target != lastReadMarkItemID else {
            return
        }
        scheduler.schedule(Self.readMarkKey, after: readMarkDebounce) { [weak self] in
            self?.emitReadMark(upTo: target)
        }
    }

    private func emitReadMark(upTo target: String) {
        // Re-assert the guard at FIRE time, not just at schedule time: during the debounce window the
        // user may have scrolled away or the scene may have backgrounded, in which case the message
        // must NOT be marked read (a receipt-privacy bug otherwise).
        guard capabilities.readReceipts, pinnedToBottom, sceneActive else {
            return
        }
        guard anyItemIndex(target) != nil, target != lastReadMarkItemID else {
            return
        }
        lastReadMarkItemID = target
        commands?.send(.markRead(upToItemID: target))
    }

    /// The last transcript item from someone else (a message or file not authored by the local user);
    /// the target a read mark advances up to. Member / call events are not "read" targets.
    private func lastIncomingItemID() -> String? {
        for item in items.reversed() {
            switch item {
            case .message(let message) where !isSelfMessage(message): return message.id
            case .file(let file) where !isSelfFile(file):             return file.id
            case .image(let image) where !isSelfImage(image):         return image.id
            default:                                                  continue
            }
        }
        return nil
    }

    /// Advances `localCounter` past any store-generated ids (user- / system- / error-N) in `items`,
    /// so a later generated item cannot collide with one already present (which would break
    /// ForEach identity and index lookups).
    private func advanceLocalCounter(past items: [ChatItem]) {
        let generatedPrefixes = ["user-", "system-", "error-"]
        let maxSuffix = items.compactMap { item -> Int? in
            let id = item.id
            for prefix in generatedPrefixes where id.hasPrefix(prefix) {
                // A longer number is no count of a store, and the largest one could not be counted past.
                let digits = id.dropFirst(prefix.count)
                return digits.count <= 15 ? Int(digits) : nil
            }
            return nil
        }.max()
        if let maxSuffix {
            localCounter = max(localCounter, maxSuffix)
        }
    }

    // Self-authorship: role `.local`, or a senderID that resolves to a participant marked isSelf.
    private func isSelfMessage(_ message: ChatMessage) -> Bool {
        if message.role == .local {
            return true
        }
        if let senderID = message.senderID {
            return participants.first(where: { $0.id == senderID })?.isSelf == true
        }
        return false
    }

    private func isSelfImage(_ item: ChatImageItem) -> Bool {
        if item.role == .local {
            return true
        }
        if let senderID = item.senderID {
            return participants.first(where: { $0.id == senderID })?.isSelf == true
        }
        return false
    }

    private func isSelfFile(_ file: ChatFile) -> Bool {
        if file.role == .local {
            return true
        }
        if let senderID = file.senderID {
            return participants.first(where: { $0.id == senderID })?.isSelf == true
        }
        return false
    }

    private func anyItemIndex(_ id: String) -> Int? {
        items.firstIndex { $0.id == id }
    }

    private func item(_ id: String) -> ChatItem? {
        items.first { $0.id == id }
    }

    private func reactions(of id: String) -> [Reaction]? {
        switch item(id) {
        case .message(let message)?: return message.reactions
        case .file(let file)?:       return file.reactions
        case .image(let item)?:      return item.reactions
        default:                     return nil
        }
    }

    /// Builds the reply reference for an optimistic reply: the original's id, a pre-truncated plain
    /// excerpt, and the resolved sender name.
    private func makeReplyRef(_ itemID: String) -> ReplyRef? {
        switch item(itemID) {
        case .message(let message):
            return ReplyRef(itemID: itemID, excerpt: replyExcerpt(message.text), senderName: resolvedSenderName(message))
        case .file(let file):
            return ReplyRef(itemID: itemID, excerpt: ChatItemExcerpt.file(file, excerpt: replyExcerpt),
                            senderName: resolvedSenderName(senderName: file.senderName, senderID: file.senderID))
        case .image(let item):
            return ReplyRef(itemID: itemID, excerpt: ChatItemExcerpt.image(item, excerpt: replyExcerpt),
                            senderName: resolvedSenderName(senderName: item.senderName, senderID: item.senderID))
        default:
            return nil
        }
    }

    private func replyExcerpt(_ text: String) -> String {
        let oneLine = text.replacingScalar("\n", with: " ").trimmingWhitespaceAndNewlines()
        return oneLine.count > 200 ? String(oneLine.prefix(200)) : oneLine
    }

    private func resolvedSenderName(_ message: ChatMessage) -> String? {
        resolvedSenderName(senderName: message.senderName, senderID: message.senderID)
    }

    /// The item's own sender name when it carries one, else the roster's name for its sender id.
    private func resolvedSenderName(senderName: String?, senderID: String?) -> String? {
        if let senderName {
            return senderName
        }
        if let senderID {
            return participants.first(where: { $0.id == senderID })?.name
        }
        return nil
    }

    private func emit(_ event: ChatHostEvent) {
        hostEvents?(event)
    }

    deinit {
        eventTask?.cancel()
    }
}

private extension ChatItem {
    /// Whether both are, say, messages. Only for the kinds `receive` adds.
    func isSameKind(as other: ChatItem) -> Bool {
        switch (self, other) {
        case (.message, .message), (.image, .image), (.file, .file),
             (.memberEvent, .memberEvent), (.callEvent, .callEvent): return true
        default:                                                     return false
        }
    }
}

private extension ChatMessage {
    /// A copy guaranteed non-streaming, for persistence / upsert (a P2P message arrives complete,
    /// but normalize defensively so a stored message is never marked streaming).
    var finalized: ChatMessage {
        guard isStreaming else {
            return self
        }
        var copy = self
        copy.isStreaming = false
        return copy
    }

    /// A copy with a new id (ChatMessage.id is a let). Used to re-key an optimistic message to its
    /// server-assigned id on `.messageIDConfirmed`.
    func reidentified(_ newID: String) -> ChatMessage {
        ChatMessage(id: newID, role: role, text: text, isStreaming: isStreaming,
                    senderID: senderID, senderName: senderName, avatarURL: avatarURL,
                    timestamp: timestamp, status: status, reactions: reactions,
                    editedAt: editedAt, replyTo: replyTo, deleted: deleted)
    }
}

/// The `messageIdConfirmed` entry payload: lets a persisting host (the `.entry` events) rename its stored
/// row from the optimistic `localID` to the server-assigned `serverID`.
private struct MessageIDConfirmation: Encodable {
    let localID: String
    let serverID: String
}

// MARK: - Find (transcript search)

/// The transcript find bar's state. The store owns and recomputes it; the view renders it and hands
/// each row the ranges that belong to it. `hits` are in transcript order, so next / previous walk the
/// conversation top to bottom regardless of which item a hit is in.
@_spi(ChatViewHost) public struct ChatFindState: Equatable {
    public internal(set) var query: String = ""
    public internal(set) var options: RichTextSearchOptions = .default
    public internal(set) var scope: ChatSearchScope = .default
    /// Whether the bar is shown. Independent of `query`: a host-injected query with the bar disabled
    /// highlights without presenting.
    public internal(set) var isPresented = false
    /// Bumped by every `presentFind(focus: true)`, so a repeat Cmd-F while the bar is open still puts
    /// focus back in its field (a Bool that is already true would publish nothing). The bar records the
    /// request it honored in `focusHonored`, so a bar re-created later does not honor it twice.
    public internal(set) var focusRequests = 0
    public internal(set) var focusHonored = 0
    public internal(set) var hits: [ChatSearchHit] = []
    /// Index into `hits` of the hit the reader is on; nil when there are none.
    public internal(set) var currentIndex: Int?
    /// Hit indices grouped by item, for the rows.
    public internal(set) var hitIndicesByItem: [String: [Int]] = [:]

    public var current: ChatSearchHit? {
        guard let currentIndex, hits.indices.contains(currentIndex) else {
            return nil
        }
        return hits[currentIndex]
    }

    /// "3 of 12", "No matches", or "" for an empty (or blank) query; "Invalid expression" for a regular
    /// expression that does not compile, which is not the same as the conversation lacking it.
    public var summary: String {
        if query.trimmingWhitespaceAndNewlines().isEmpty {
            return ""
        }
        if !RichTextSearch.isValidQuery(query, options: options) {
            return "Invalid expression"
        }
        guard let currentIndex, !hits.isEmpty else {
            return "No matches"
        }
        return "\(currentIndex + 1) of \(hits.count)"
    }

    /// The ranges to paint in one field of one item, and which of them is the current hit (an index
    /// into the returned ranges, not into `hits`). nil when the item has no hit in that field.
    public func ranges(for itemID: String, field: ChatSearchField) -> (ranges: [ChatTextRange], current: Int?)? {
        guard let indices = hitIndicesByItem[itemID] else {
            return nil
        }
        var ranges: [ChatTextRange] = []
        var current: Int?
        for index in indices where hits[index].field == field {
            if index == currentIndex {
                current = ranges.count
            }
            ranges.append(hits[index].range)
        }
        return ranges.isEmpty ? nil : (ranges, current)
    }

    /// Replace the hits, keeping the reader on the hit they were on when it survived (the same item,
    /// field and range), or on the same place when only the item's id changed (the server confirming
    /// an optimistic message's id), and otherwise going back to the first.
    mutating func setHits(_ newHits: [ChatSearchHit]) {
        let previous = current
        let previousIndex = currentIndex
        hits = newHits
        var byItem: [String: [Int]] = [:]
        for (index, hit) in newHits.enumerated() {
            byItem[hit.itemID, default: []].append(index)
        }
        hitIndicesByItem = byItem
        if newHits.isEmpty {
            currentIndex = nil
        } else if let previous, let kept = newHits.firstIndex(of: previous) {
            currentIndex = kept
        } else if let previous, let previousIndex, newHits.indices.contains(previousIndex),
                  newHits[previousIndex].field == previous.field, newHits[previousIndex].range == previous.range {
            currentIndex = previousIndex
        } else {
            currentIndex = 0
        }
    }

    mutating func step(by delta: Int) {
        guard !hits.isEmpty else {
            return
        }
        let count = hits.count
        let base = currentIndex ?? (delta > 0 ? -1 : 0)
        currentIndex = ((base + delta) % count + count) % count
    }
}

extension ChatStore {

    /// Set the query. With `debounce` > 0 (the bar, per keystroke) the query is published at once so
    /// the field stays responsive, and the search itself runs once typing pauses; a host's channel
    /// and the tests pass 0 and get the hits immediately.
    public func setFindQuery(_ query: String, debounce: TimeInterval = 0) {
        guard find.query != query else {
            return
        }
        find.query = query
        if debounce > 0 {
            scheduler.schedule(Self.findQueryDebounceKey, after: debounce) { [weak self] in
                self?.recomputeFind()
            }
        } else {
            scheduler.cancel(Self.findQueryDebounceKey)
            recomputeFind()
        }
    }

    public func setFindOptions(_ options: RichTextSearchOptions) {
        guard find.options != options else {
            return
        }
        find.options = options
        recomputeFind()
    }

    public func setFindScope(_ scope: ChatSearchScope) {
        guard find.scope != scope else {
            return
        }
        find.scope = scope
        recomputeFind()
    }

    public func findNext() {
        find.step(by: 1)
    }

    public func findPrevious() {
        find.step(by: -1)
    }

    /// Show the bar. With `focus` (the reader's Cmd-F) its field takes focus, again if the bar is
    /// already open; without it (a host's search channel) the bar appears and focus stays where the
    /// reader is typing - in the host's own search field, which is what drove this.
    public func presentFind(focus: Bool = true) {
        find.isPresented = true
        if focus {
            find.focusRequests += 1
        }
    }

    /// The bar took the focus `focusRequests` asked for.
    public func markFindFocusHonored() {
        find.focusHonored = find.focusRequests
    }

    /// Hide the bar and clear the query, so nothing stays painted.
    public func dismissFind() {
        find.isPresented = false
        setFindQuery("")
    }

    /// The search channel's value: a query String ("" dismisses; nil is no opinion). A non-empty
    /// query runs and presents the bar when the configuration has one; with `find` off it only
    /// highlights. A value equal to the last one applied is ignored - the channel re-delivers on
    /// every states change, and the reader's own close must stick.
    private func reconcileSearchQuery(_ value: Any?) {
        guard let value else {
            return
        }
        guard let query = value as? String else {
            // Said once per distinct bad value, not once per states change (the channel re-delivers).
            let description = String(describing: value)
            if description != lastRejectedSearchValue {
                lastRejectedSearchValue = description
                logger.log("Chat search value is not a String; ignoring", .warning)
            }
            return
        }
        guard query != lastAppliedSearchQuery else {
            return
        }
        lastAppliedSearchQuery = query
        if query.trimmingWhitespaceAndNewlines().isEmpty {
            if find.isPresented || !find.query.isEmpty {
                dismissFind()
            }
            return
        }
        setFindQuery(query)
        if config.showFindBar {
            presentFind(focus: false)
        }
    }

    private func recomputeFind() {
        findTextCache.retain(ids: Set(items.map(\.id)))
        let hits = ChatSearch.matches(in: items, query: find.query, options: find.options,
                                      scope: find.scope, cache: findTextCache, askedToolCalls: askedToolCalls)
        find.setHits(hits)
    }

    /// Called on every `items` change. Re-searches only when the text the search looks at changed. Most
    /// items are untouched between two values of `items` and compare equal by storage identity, so the
    /// common streaming delta costs one pass of pointer compares; a changed item is asked for its
    /// searchable fields, and a streaming message or a running tool call has none, so a delta on one
    /// never re-runs the search - the item is searched when it settles.
    private func refreshFindIfNeeded(previous: [ChatItem]) {
        guard !find.query.isEmpty else {
            return
        }
        guard findableTextChanged(from: previous, to: items) else {
            return
        }
        recomputeFind()
    }

    private func findableTextChanged(from old: [ChatItem], to new: [ChatItem]) -> Bool {
        guard old.count == new.count else {
            return true
        }
        let scope = find.scope
        for (before, after) in zip(old, new) where before != after {
            // A re-keyed item (the server confirming an optimistic message's id) keeps its text and
            // loses its hits, which are stored by id.
            if before.id != after.id {
                return true
            }
            let limits: ToolDetailLimits = askedToolCalls.contains(after.id) ? .asked : .preview
            let fieldsBefore = ChatSearch.searchableFields(of: before, scope: scope, limits: limits)
            let fieldsAfter = ChatSearch.searchableFields(of: after, scope: scope, limits: limits)
            if fieldsBefore.count != fieldsAfter.count {
                return true
            }
            for (left, right) in zip(fieldsBefore, fieldsAfter) where left.0 != right.0 || left.1 != right.1 {
                return true
            }
        }
        return false
    }
}
