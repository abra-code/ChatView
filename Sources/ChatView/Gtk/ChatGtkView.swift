// Sources/ChatView/Gtk/ChatGtkView.swift
//
// The Linux view, over the same store as the SwiftUI ChatView. A GTK program places `widget` in its widget tree and
// keeps the object as long as the widget is in use. It takes the space it is given and scrolls inside it.
//
// It shows the transcript (messages, thoughts, tool calls, notices and errors, and one quiet line for each item of another
// kind). Over it is the plan of an agent, while there is one. Under it are the question of an agent that waits for a
// permission, the slash commands that a draft may become, and the composer, unless the configuration says readOnly. The
// last line has the options of the session, the use of its context, and the state of that. With alignment "dual" the
// transcript is drawn as a chat between people.
//
// The session starts when the widget first shows in a window and stops when it leaves the window. A hidden page of a
// stack keeps it.
//
// The store reports its changes through Swift Observation. A change marks the part that read the value, and one idle
// source, ahead of GTK's layout, brings the marked parts up to date, so many changes in one turn cost one update.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import CChatViewGtk
import Observation

@MainActor
public final class ChatGtkView {
    /// The view (a `GtkWidget *`).
    public let widget: OpaquePointer

    /// The configuration. Setting it later changes how the rows look (roles, role labels, remote images, surfaces) and the
    /// composer (placeholder, submitOn, inputEnabled, attachEnabled). What the store reads (readOnly, the initial
    /// content) is taken from the first one, as in the SwiftUI view.
    public var configuration: ChatConfiguration {
        didSet {
            transcript.look = ChatGtkRowLook(configuration)
            if isObserving {
                mark(.items)
                mark(.earlier)
                mark(.typing)
                mark(.plan)
                mark(.find)
            }
            if let composer {
                composer.configuration = configuration
                if isObserving {
                    mark(.composer)
                    mark(.commands)
                }
            }
        }
    }

    /// Whether a clicked link in a message may open. The default opens every link RichText made one.
    public var allowsLink: @MainActor (URL) -> Bool {
        get { transcript.allowsLink }
        set { transcript.allowsLink = newValue }
    }

    /// Opens a clicked link that `allowsLink` let pass, in the place of the system's handler for the address
    /// (GtkUriLauncher), which is the way without it. For a host that starts the app for a link itself, for example
    /// with an environment of its choice.
    public var openLink: (@MainActor (URL) -> Void)? {
        get { transcript.openLink }
        set { transcript.openLink = newValue }
    }

    /// Whether a picture from a local file may be shown. Without it none is refused. Either way such a picture loads when the
    /// configuration's `remoteImages` says so, an avatar when `remoteAvatars` does. Set it before there is a conversation: it is not asked again for what is shown.
    public var allowsLocalImage: (@MainActor (URL) -> Bool)? {
        get { transcript.allowsLocalImage }
        set { transcript.allowsLocalImage = newValue }
    }

    /// The host's answer for single pictures from the web, in the place of the configuration's `remoteImages`; nil from it
    /// leaves a picture to that setting. Avatars do not ask it. Set it before there is a conversation: it is not asked
    /// again for what is shown.
    public var remoteImageRule: (@MainActor (URL) -> ChatConfiguration.RemoteImages?)? {
        get { transcript.remoteImageRule }
        set { transcript.remoteImageRule = newValue }
    }

    let store: ChatStore
    let transcript: ChatGtkTranscript
    /// The first line of the view, while the user searches.
    let findBar: ChatGtkFindBar
    private var shownHit: ChatSearchHit?
    /// Over the transcript, while there is a plan.
    private(set) var plan: ChatGtkPlanPanel?
    /// The oldest permission request that waits, between the transcript and the composer.
    private(set) var permission: ChatGtkPermissionCard?
    private var callCoverage = ToolCallCoverage()
    /// None in a viewer (readOnly).
    let composer: ChatGtkComposer?
    /// Over the composer.
    let commands = ChatGtkCommandMenu()
    /// Of a message, a picture or a file, over the transcript.
    let menu: ChatGtkItemMenu
    /// Asks before a message is deleted.
    var askToDelete: @MainActor (@escaping @MainActor () -> Void) -> Void = { _ in }
    /// The last line of the view.
    let status = ChatGtkStatusLine()

    private let logger: any ChatLogger

    private enum Part: Hashable {
        case items
        case earlier
        case typing
        case generation
        case composer
        case waiting
        case permission
        case plan
        case commands
        case status
        case find
    }

    /// How long nothing has come of an answer before the transcript says so, in milliseconds. Most begin sooner, and a
    /// spinner that flashes is a distraction.
    var waitingDelay: guint = 2000
    private var waitingTimer: guint = 0

    private var marked: Set<Part> = []
    private var updatePending = false
    private var isRunning = false
    private var isObserving = false
    private var wasNearTop = false

    public convenience init(configuration: ChatConfiguration, logger: any ChatLogger = ConsoleChatLogger(),
                            contentSource: (any ChatContentSource)? = nil, hostEvents: ChatHostEventSink? = nil) {
        self.init(configuration: configuration,
                  store: ChatStore(config: configuration, logger: logger, contentSource: contentSource,
                                   hostEvents: hostEvents), logger: logger)
    }

    init(configuration: ChatConfiguration, store: ChatStore, logger: any ChatLogger) {
        self.configuration = configuration
        self.store = store
        self.logger = logger
        transcript = ChatGtkTranscript(look: ChatGtkRowLook(configuration))
        menu = ChatGtkItemMenu(over: transcript.widget)
        findBar = ChatGtkFindBar(store: store)
        composer = configuration.readOnly ? nil : ChatGtkComposer(store: store, configuration: configuration)
        let column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        widget = OpaquePointer(column)
        g_object_ref_sink(UnsafeMutableRawPointer(widget))
        gtk_box_append(column.cast(to: GtkBox.self), findBar.widget)
        gtk_box_append(column.cast(to: GtkBox.self), transcript.widget)
        if let composer {
            commands.onChoose = { [weak composer] in composer?.replaceText(SlashCommandMenu.draft($0)) }
            commands.parkFocus = { [weak self] in self?.parkFocus() }
            gtk_box_append(column.cast(to: GtkBox.self), commands.widget)
            gtk_box_append(column.cast(to: GtkBox.self), composer.widget)
            composer.parkFocus = { [weak transcript] in transcript?.takeFocus() }
            composer.isFocusParked = { [weak transcript] in transcript?.hasFocus ?? false }
        }
        let keys = gtk_event_controller_key_new()!
        ChatGtkSignals.onKey(UnsafeMutableRawPointer(keys)) { [weak self] key, _ in
            key == guint(GDK_KEY_Escape) && self?.escapePressed() == true
        }
        gtk_widget_add_controller(column, keys)
        status.onChoose = { [store] in store.setConfigOption($0, value: $1) }
        status.parkFocus = { [weak self] in self?.parkFocus() }
        gtk_box_append(column.cast(to: GtkBox.self), status.widget)
        transcript.onViewChanged = { [weak self] in
            if let self, permission != nil {
                mark(.permission)
            }
            self?.reportPlace()
            if let self {
                plan?.limit = planLimit
                commands.list.limit = commandLimit
            }
        }
        transcript.onResend = { [store] id in
            store.resendMessage(itemID: id)
        }
        transcript.onCancel = { [store] id in
            store.cancelFileTransfer(itemID: id)
        }
        transcript.onReact = { [store] id, emoji in
            store.toggleReaction(itemID: id, emoji: emoji)
        }
        transcript.onOpenQuote = { [weak transcript, store] id in
            transcript?.showItem(store.currentID(id))
        }
        connectMenu()
        connectFind(column)
        transcript.onFollowingChanged = { [store] following in
            store.setPinnedToBottom(following)
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(widget), "realize") { [weak self] in
            self?.startSoon()
        }
        ChatGtkSignals.on(UnsafeMutableRawPointer(widget), "unrealize") { [weak self, store] in
            if let self {
                stopUnlessMoved()
            } else {
                // The view was released first.
                store.teardown()
            }
        }
    }

    isolated deinit {
        g_object_unref(UnsafeMutableRawPointer(widget))
    }

    // MARK: - Session

    /// The store starts on the next turn. A widget put into a window that shows already is realized inside the host's
    /// call, often an update of its own, and the start tells the host things and runs its handlers. The turn comes
    /// before GTK's layout, so the first frame has the rows.
    private func startSoon() {
        ChatGtkSignals.whenIdle(priority: G_PRIORITY_DEFAULT) { [weak self] in
            // It may have left the window again.
            guard let self, gtk_widget_get_realized(UnsafeMutablePointer<GtkWidget>(widget)) != 0 else {
                return
            }
            start()
        }
    }

    private func start() {
        if !isRunning {
            isRunning = true
            store.start()
        }
        guard !isObserving else {
            return
        }
        isObserving = true
        // At once, so the first frame has the rows.
        marked = [.items, .earlier, .typing, .generation, .composer, .waiting, .permission, .plan, .commands, .status, .find]
        update()
    }

    /// A widget that moves to another parent leaves the window and comes back in the same turn: only one that is
    /// still out on the next turn has left. The store is kept until then, as the view may be gone.
    private func stopUnlessMoved() {
        ChatGtkSignals.whenIdle(priority: G_PRIORITY_DEFAULT) { [weak self, store, widget] in
            guard let self else {
                store.teardown()
                return
            }
            guard isRunning, gtk_widget_get_realized(UnsafeMutablePointer<GtkWidget>(widget)) == 0 else {
                return
            }
            isRunning = false
            store.teardown()
        }
    }

    // MARK: - Following the store

    private func mark(_ part: Part) {
        marked.insert(part)
        guard !updatePending else {
            return
        }
        updatePending = true
        // Ahead of GTK's layout (G_PRIORITY_HIGH_IDLE + 10) and drawing, so the next frame has the change.
        ChatGtkSignals.whenIdle(priority: G_PRIORITY_HIGH_IDLE) { [weak self] in
            self?.updatePending = false
            self?.update()
        }
    }

    private func update() {
        let parts = marked
        marked = []
        // The generation first: a new conversation is followed from its first layout on.
        if parts.contains(.generation) {
            _ = read(.generation) { store.transcriptGeneration }
            shownHit = nil
            transcript.follow()
        }
        if parts.contains(.items) {
            transcript.show(entries: read(.items) {
                configuration.alignment == .dual ? ChatGtkPlace.entries(store.items, store.participants, configuration, showsReactions: store.canReact,
                                                                             hasFileMenu: store.canReact || canAnswer)
                    : store.items.map { ChatGtkEntry(item: $0) }
            })
            menu.update()
            checkTask()
        }
        // After the rows, which it marks.
        if parts.contains(.find) {
            showFind(read(.find) { store.find })
        }
        if parts.contains(.earlier) {
            transcript.isLoadingEarlier = read(.earlier) { configuration.alignment == .dual && store.isLoadingEarlier }
        }
        if parts.contains(.typing) {
            transcript.typing = read(.typing) { configuration.alignment == .dual ? store.typingParticipants.map(\.name) : [] }
        }
        // These before the composer, which gives the keyboard back.
        if parts.contains(.plan) {
            showPlan(read(.plan) { store.plan })
        }
        if parts.contains(.permission) {
            showPermission()
        }
        if composer != nil, parts.contains(.commands) {
            commands.list.limit = commandLimit
            commands.show(read(.commands) {
                let now = ChatGtkComposer.State(store, configuration)
                // The new text of a message is no command.
                if case .edit = composer?.task {
                    return []
                }
                return now.isPaused ? [] : SlashCommandMenu.matches(draft: now.draft, commands: store.availableCommands)
            })
        }
        if parts.contains(.status) {
            status.show(read(.status) { ChatGtkStatusLine.State(store, configuration) })
        }
        if let composer, parts.contains(.composer) {
            composer.show(read(.composer) { ChatGtkComposer.State(store, configuration) })
        }
        if parts.contains(.waiting) {
            showWaiting(read(.waiting) { store.awaitingReply && !store.isStreaming })
        }
    }

    /// The store asks for earlier messages when the reader comes near the beginning.
    private func reportPlace() {
        let isNear = configuration.alignment == .dual && transcript.isNearTop
        if isNear != wasNearTop {
            wasNearTop = isNear
            store.setNearTop(isNear)
        }
    }

    /// Takes the keyboard from a part that goes. GTK would give it to the next widget it finds. The composer gets it when it
    /// can take text.
    private func parkFocus() {
        composer?.willParkFocus()
        transcript.takeFocus()
        mark(.composer)
    }

    // MARK: - What the user does with a message

    private func connectMenu() {
        transcript.onMenu = { [weak self] id, place, isPoint in
            self?.menu.show(id, at: place, isPoint: isPoint) ?? false
        }
        menu.entries = { [weak self] id in self?.menuEntries(id) ?? .init() }
        menu.onReact = { [store] id, emoji in store.toggleReaction(itemID: id, emoji: emoji) }
        menu.onChoose = { [weak self] id, choice in self?.choose(choice, id) }
        menu.restoreFocus = { [weak self] focus in
            guard let self else {
                return
            }
            // What had the keyboard was in view, and stays where it is.
            transcript.keepPlaceForClick()
            if let focus, gtk_widget_grab_focus(focus) != 0 {
                return
            }
            transcript.takeFocus()
        }
        askToDelete = { [widget] delete in
            ChatGtkQuestion.ask("Delete this message?", action: "Delete", over: UnsafeMutablePointer<GtkWidget>(widget), onYes: delete)
        }
    }

    /// A reply and an edit need the field.
    private var canWrite: Bool { composer != nil && configuration.inputEnabled }
    private var canAnswer: Bool { canWrite && store.canReply }

    /// The server can have given a message another id since the menu opened.
    private func item(_ id: String) -> ChatItem? {
        let id = store.currentID(id)
        return store.items.last { $0.id == id }
    }

    private func menuEntries(_ id: String) -> ChatGtkItemMenu.Entries {
        var entries = ChatGtkItemMenu.Entries()
        guard configuration.alignment == .dual, let item = item(id) else {
            return entries
        }
        var message: ChatMessage?
        switch item {
        case .message(let it) where it.deleted != true: message = it
        case .image, .file: break
        default: return entries
        }
        entries.ownReactions = store.canReact ? Set(item.reactions.filter(\.mine).map(\.emoji)) : nil
        if canAnswer {
            entries.choices.append(.reply)
        }
        if let message {
            let isOwn = ChatSenders(store.participants, configuration).isSelf(role: message.role, senderID: message.senderID)
            if isOwn, canWrite, store.canEditMessages {
                entries.choices.append(.edit)
            }
            if !message.text.isEmpty {
                entries.choices.append(.copy)
            }
            if isOwn, store.canDeleteMessages {
                entries.choices.append(.delete)
            }
        }
        return entries
    }

    private func choose(_ choice: ChatGtkItemMenu.Choice, _ id: String) {
        guard let item = item(id), menuEntries(id).choices.contains(choice) else {
            return
        }
        switch choice {
        case .reply:
            if let target = ChatReplyTarget(item, ChatSenders(store.participants, configuration)) {
                // After the menu has given the keyboard back to where it was.
                ChatGtkSignals.whenIdle(priority: G_PRIORITY_DEFAULT) { [weak composer] in composer?.reply(to: target) }
            }
        case .edit:
            if case .message(let message) = item {
                ChatGtkSignals.whenIdle(priority: G_PRIORITY_DEFAULT) { [weak composer] in composer?.edit(message) }
            }
        case .copy:
            if case .message(let message) = item {
                transcript.copy(message)
            }
        case .delete:
            // The question can stay open while the message is deleted, or the conversation changes.
            askToDelete { [weak self] in
                if let self, menuEntries(id).choices.contains(.delete) {
                    store.deleteMessage(itemID: id)
                }
            }
        }
    }

    /// The message that is answered or edited can be deleted meanwhile, and another conversation does not have it.
    private func checkTask() {
        guard let composer else {
            return
        }
        switch composer.task {
        case .reply(let target):
            if canAnswer, let item = item(target.id), ChatReplyTarget(item, ChatSenders(store.participants, configuration)) != nil {
                return
            }
        case .edit(let id):
            if canWrite, store.canEditMessages, case .message(let message) = item(id), message.deleted != true {
                return
            }
        case nil:
            return
        }
        composer.endTask()
    }

    /// All five and the line under them fit in most chats.
    private var commandLimit: Int32 {
        max(60, gtk_widget_get_height(UnsafeMutablePointer<GtkWidget>(widget)) * 2 / 5)
    }

    // MARK: - Find

    /// Escape ends what the composer does first, and then the search.
    func escapePressed() -> Bool {
        if composer?.escapePressed() == true {
            return true
        }
        guard store.find.isPresented else {
            return false
        }
        store.dismissFind()
        return true
    }

    private func showFind(_ find: ChatFindState) {
        findBar.show(find, hasScopes: configuration.alignment != .dual)
        transcript.find = find
        if find.current != shownHit {
            shownHit = find.current
            transcript.showFound()
        }
    }

    /// While the keyboard is anywhere in the view.
    private func connectFind(_ column: UnsafeMutablePointer<GtkWidget>) {
        findBar.parkFocus = { [weak self] in self?.parkFocus() }
        let shortcuts = gtk_shortcut_controller_new()!
        // A key that would do nothing goes on to the window.
        func add(_ keys: String, whenClosed: Bool = false, _ action: @escaping @MainActor (ChatStore) -> Void) {
            ChatGtkSignals.addShortcut(keys, to: shortcuts) { [weak self] in
                guard let self, configuration.showFindBar, whenClosed || store.find.isPresented else {
                    return false
                }
                action(store)
                return true
            }
        }
        add("<Control>f", whenClosed: true) { $0.presentFind() }
        add("<Control>g") { $0.findNext() }
        add("<Shift><Control>g") { $0.findPrevious() }
        gtk_widget_add_controller(column, shortcuts)
    }

    // MARK: - The plan

    /// A quarter of the view: a permission card can take two fifths.
    private var planLimit: Int32 {
        max(60, gtk_widget_get_height(UnsafeMutablePointer<GtkWidget>(widget)) / 4)
    }

    private func showPlan(_ entries: [PlanEntry]) {
        guard !entries.isEmpty, configuration.surfaces.plan != .hidden else {
            guard let plan else {
                return
            }
            if plan.hasFocus {
                parkFocus()
            }
            gtk_box_remove(UnsafeMutablePointer<GtkBox>(widget), plan.widget)
            self.plan = nil
            return
        }
        let panel = plan ?? ChatGtkPlanPanel(isOpen: configuration.surfaces.plan != .collapsed, limit: planLimit)
        panel.show(entries)
        if plan == nil {
            gtk_box_insert_child_after(UnsafeMutablePointer<GtkBox>(widget), panel.widget, findBar.widget)
            plan = panel
        }
    }

    // MARK: - The permission card

    private var askedNow: ChatGtkPermissionCard.Asked? {
        store.pendingPermissions.first.map { .init($0, askedCall) }
    }

    private var askedCall: ToolCallModel? {
        guard let id = store.pendingPermissions.first?.toolCallID else {
            return nil
        }
        for case .toolCall(let call) in store.items.reversed() where call.id == id {
            return call
        }
        return nil
    }

    private func showPermission() {
        let (asked, call, requests) = read(.permission) {
            let waiting = Set(store.pendingPermissions.compactMap(\.toolCallID))
            let requests = store.askedToolCalls.union(waiting).map {
                ($0, ChatGtkToolCard.Request(isAtLength: store.askedToolCalls.contains($0), isWaiting: waiting.contains($0)))
            }
            return (askedNow, askedCall, Dictionary(uniqueKeysWithValues: requests))
        }
        transcript.setRequests(requests)
        guard let asked else {
            removePermission()
            return
        }
        if let permission, permission.asked.request.id == asked.request.id {
            permission.update(asked)
        } else {
            // Another card for another request, so that the keyboard does not stay on an option.
            removePermission()
            addPermission(asked)
        }
        let showsDiff = configuration.surfaces.diffs != .hidden
        var shown: ChatPermissionText.Call?
        if let call, call.hasDetail(showsDiff: showsDiff) {
            let place = transcript.place(ofCall: call.id)
            shown = ChatPermissionText.Call(isOpen: place.isOpen, isWhole: callCoverage.isWhole(call, showsDiff: showsDiff),
                                            isInView: place.isInView)
        }
        permission?.show(shown, limit: max(60, gtk_widget_get_height(UnsafeMutablePointer<GtkWidget>(widget)) / 5))
    }

    private func addPermission(_ asked: ChatGtkPermissionCard.Asked) {
        let card = ChatGtkPermissionCard(asked)
        card.onChange = { [weak self] in self?.mark(.permission) }
        card.onShow = { [weak self] in
            guard let self, let id = permission?.asked.request.toolCallID else {
                return
            }
            // The button goes when all is in view, and the arrow keys scroll what it brought there.
            permission?.keepFocus()
            transcript.showCall(id)
            mark(.permission)
        }
        card.onAnswer = { [weak self] option, asked in
            // A change comes to the card on an idle. The press was meant for what was on screen.
            guard let self, askedNow == asked else {
                return
            }
            store.respondToPermission(asked.request.id, optionID: option)
        }
        card.parkFocus = { [weak self] in self?.parkFocus() }
        gtk_box_insert_child_after(UnsafeMutablePointer<GtkBox>(widget), card.widget, transcript.widget)
        permission = card
    }

    private func removePermission() {
        guard let permission else {
            return
        }
        // Else GTK gives the keyboard to the next widget it finds, which can be an option of the next request.
        permission.keepFocus()
        gtk_box_remove(UnsafeMutablePointer<GtkBox>(widget), permission.widget)
        self.permission = nil
    }

    private func showWaiting(_ isWaiting: Bool) {
        if !isWaiting {
            if waitingTimer != 0 {
                g_source_remove(waitingTimer)
                waitingTimer = 0
            }
            transcript.isWaiting = false
        } else if waitingTimer == 0, !transcript.isWaiting {
            waitingTimer = ChatGtkSignals.after(milliseconds: waitingDelay) { [weak self] in
                self?.waitingTimer = 0
                self?.transcript.isWaiting = true
            }
        }
    }

    /// Reads values of the store for one part, which is marked at their next change.
    private func read<Value>(_ part: Part, _ values: () -> Value) -> Value {
        withObservationTracking(values) { [weak self] in
            // The store changes on the main actor only.
            MainActor.assumeIsolated {
                self?.mark(part)
            }
        }
    }
}
