package com.abracode.chatview.ui

// A6/A7 Compose chat view - the public entry point. Owns the ChatStore lifecycle, derives the per-item layout
// (run grouping + day separators + row contexts, dual alignment only), renders the keyed LazyColumn (paging
// sentinel, load-earlier header, item rows, typing / awaiting indicators, bottom sentinel), and runs the direct-signal scroll-pin
// sampler (deliberately different from the Swift version): a bottom-sentinel + drag-interaction detector decides pinning, pinned follow
// chases new content non-animated, prepends hold position, a generation bump resets, near-top requests paging,
// and a jump-to-latest pill + reply-jump highlight round it out. The composer (A7) sits below, unless readOnly.

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.animateScrollBy
import androidx.compose.material.icons.filled.Search
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onPlaced
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowDownward
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.mutableStateSetOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.unit.dp
import com.abracode.chatview.AskedPermission
import com.abracode.chatview.ChatConfiguration
import com.abracode.chatview.ChatContentSource
import com.abracode.chatview.ChatContextState
import com.abracode.chatview.ChatHostEventSink
import com.abracode.chatview.ChatItem
import com.abracode.chatview.ChatItemExcerpt
import com.abracode.chatview.ChatLogger
import com.abracode.chatview.ChatPermissionText
import com.abracode.chatview.ChatSearchHit
import com.abracode.chatview.ChatStore
import com.abracode.chatview.ChatTranscriptLayout
import com.abracode.chatview.ConsoleChatLogger
import com.abracode.chatview.ToolCallModel
import com.abracode.chatview.ToolDetailLimits
import com.abracode.chatview.hasDetail
import com.abracode.chatview.isShownWhole
import com.abracode.chatview.withoutOutput
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

// The reply-excerpt ellipsis (U+2026), kept as a code point so the source stays ASCII (matches ChatView.swift).
internal val ELLIPSIS = String(Character.toChars(0x2026))

/**
 * The Chat component's view. Constructs and owns a ChatStore for the given configuration, renders its transcript,
 * follows / pins the scroll like a messaging app, and (unless readOnly) hosts the composer below - input, attach,
 * and a Send button that swaps to Stop while a turn is in flight, with reply / edit banners driven by the row menu.
 *
 * With [enabled] false nothing can be pressed or written, and no link opens; one can still scroll and select.
 *
 * [remoteImageRule] answers for single pictures from the web in the place of the configuration's `remoteImages`; null from
 * it leaves a picture to that setting. Avatars do not ask it. Pass a remembered function.
 * [allowsLocalImage] is asked before a picture from a local file is shown, wherever the conversation names one. Without it
 * none is refused. Either way such a picture loads when the configuration's `remoteImages` says so, an avatar when `remoteAvatars` does.
 * It gets `content:` addresses of picture messages too. Pass the same function each time, such as a remembered one.
 *
 * [allowsLocalAudio] is asked, at each tap, before the local file (`file:`, `content:`) of a voice message is played. Without it
 * none is refused.
 */
// The store is `remember`ed with NO keys, deliberately: it owns the transport, the transcript, and the host-event
// sink for the element's whole lifetime, and re-creating it on an argument change would drop a live session. The
// consequence for a HOST is that a changed `configuration` / `contentSource` / `hostEvents` is ignored once the
// view is composed - to swap any of them, rebuild the view under `key(...)` (as the demo's Agent screen does with
// its generation counter), or inject the change through the content source's config channel, which is the seam
// built for exactly this.
@Composable
fun ChatView(
    configuration: ChatConfiguration,
    logger: ChatLogger = ConsoleChatLogger(),
    contentSource: ChatContentSource? = null,
    hostEvents: ChatHostEventSink? = null,
    modifier: Modifier = Modifier,
    enabled: Boolean = true,
    remoteImageRule: ((url: String) -> ChatConfiguration.RemoteImages?)? = null,
    allowsLocalImage: ((url: String) -> Boolean)? = null,
    allowsLocalAudio: ((url: String) -> Boolean)? = null,
) = CompositionLocalProvider(
    LocalChatEnabled provides enabled,
    LocalChatPictures provides ChatPicturePolicy(configuration.remoteImages, configuration.remoteAvatars, remoteImageRule, allowsLocalImage),
    LocalChatDates provides rememberChatDates(),
    LocalChatAudio provides rememberChatAudio(allowsLocalAudio),
) {
    // A composition-scoped launcher for the view's OWN scroll animations (jump pill, reply-jump). The STORE is given
    // its own default scope (SupervisorJob + Main.immediate), NOT this one: teardown()'s `transport.stop()` launches
    // on the store scope and must survive the view leaving composition - a rememberCoroutineScope would be cancelled
    // on dispose before the stop runs, leaking the transport (connection / subprocess).
    val uiScope = rememberCoroutineScope()
    val store = remember {
        ChatStore(
            config = configuration,
            logger = logger,
            contentSource = contentSource,
            hostEvents = hostEvents,
        )
    }
    DisposableEffect(store) {
        store.start()
        onDispose { store.teardown() }
    }

    val listState = rememberLazyListState()
    val density = LocalDensity.current
    val thresholdPx = with(density) { 24.dp.toPx() }
    val nearTopPx = with(density) { 200.dp.toPx() }

    var isPinnedToBottom by remember { mutableStateOf(true) }
    // A scroll by the reader may RELEASE the pin; one by this view never does. The view marks its own, so that all others
    // count as the reader's: a drag and its fling, a mouse wheel, the keyboard, a screen reader.
    var ownScrolls by remember { mutableStateOf(0) }
    suspend fun scrollByView(scroll: suspend () -> Unit) {
        ownScrolls += 1
        try {
            scroll()
        } finally {
            ownScrolls -= 1
        }
    }
    var highlightedItemID by remember { mutableStateOf<String?>(null) }
    // Find: where the current match lies in its row, and the coordinates of the list and of its rows by item id.
    var findMatch by remember { mutableStateOf<FindMatch?>(null) }
    var listCoordinates by remember { mutableStateOf<LayoutCoordinates?>(null) }
    val rowCoordinates = remember { mutableMapOf<String, LayoutCoordinates>() }
    var awaitingLong by remember { mutableStateOf(false) }
    // Composer reply / edit state (view-local, dual alignment). Reply / edit put a banner above the composer; the row
    // context menu sets them, the composer's cancel / submit clear them. Mirrors ChatView.swift's replyTarget /
    // editTargetID @State.
    var replyTarget by remember { mutableStateOf<ReplyTarget?>(null) }
    var editTargetID by remember { mutableStateOf<String?>(null) }
    // Kept here and not in the row, as a message that gets another id gets another row.
    val menuTargetID = remember(store.transcriptGeneration) { mutableStateOf<String?>(null) }
    // Its id now, looked up once here and not in each row. The rows change only when it does.
    val openMenuID = remember(menuTargetID) { derivedStateOf { menuTargetID.value?.let(store::currentID) } }
    CloseWhenDisabled { menuTargetID.value = null }

    // The calls that permission requests are about.
    val askedCalls = remember { AskedCalls(store) }
    var chatHeight by remember { mutableStateOf(0) }

    // Dual alignment has bubbles on two sides, paging and a typing indicator; single (the default) has none of them.
    val isDual = configuration.alignment == ChatConfiguration.Alignment.DUAL

    // The LazyColumn's layout in indices, for the code that scrolls to the bottom sentinel or to an item's row.
    fun currentSlots(rowCount: Int) = TranscriptSlots(
        isDual = isDual,
        isLoadingEarlier = store.isLoadingEarlier,
        rowCount = rowCount,
        isTyping = store.typingParticipants.isNotEmpty(),
        isAwaiting = awaitingLong,
    )
    // Read in composition so the effects below capture a fresh value.
    val itemsSnapshot = store.items.toList()
    val rowItems = remember(itemsSnapshot, isDual) { drawnItems(itemsSnapshot, isDual) }
    val slots = currentSlots(rowItems.size)
    val typingVisible = slots.showsTyping
    val bottomIndex = slots.bottomIndex

    // -1 for an item that has no row.
    fun lazyIndexOfItem(id: String): Int {
        val rows = drawnItems(store.items, isDual)
        val rowIndex = rows.indexOfFirst { it.id == id }
        return if (rowIndex < 0) -1 else currentSlots(rows.size).firstRowIndex + rowIndex
    }

    // --- Scroll-pin sampler (direct-signal). ---

    // null = an unmeasured / zero-height sample: IGNORE it - never re-pin a scrolled-up reader on a transient 0,
    // matching Swift's ChatScrollPin `.ignore` on a zero container (ChatScrollPin.swift:60).
    val lastRowID by rememberUpdatedState(rowItems.lastOrNull()?.id)
    val atBottom by remember {
        derivedStateOf {
            val info = listState.layoutInfo
            if (info.viewportEndOffset == 0) return@derivedStateOf null
            val last = info.visibleItemsInfo.lastOrNull() ?: return@derivedStateOf false
            // The end is that of the last item, not of the typing or waiting row or the sentinel below it. The keyboard gets
            // no further: it moves the focus, which those do not take, and brings into view what has it.
            val lastRow = info.visibleItemsInfo.lastOrNull { it.key == lastRowID }
            if (lastRow == null) {
                last.index == info.totalItemsCount - 1
            } else {
                lastRow.offset + lastRow.size <= info.viewportEndOffset + thresholdPx
            }
        }
    }

    LaunchedEffect(listState) {
        var wasByReader = false   // a short scroll may be over when its layout is seen
        snapshotFlow { (listState.isScrollInProgress && ownScrolls == 0) to atBottom }.collect { (isByReader, isAtBottom) ->
            when (isAtBottom) {
                true -> isPinnedToBottom = true
                false -> if (isByReader || wasByReader) isPinnedToBottom = false
                null -> {}
            }
            wasByReader = isByReader
        }
    }
    LaunchedEffect(isPinnedToBottom) { store.setPinnedToBottom(isPinnedToBottom) }

    // Awaiting-reply spinner: only after the prompt has been outstanding 2s with nothing streaming.
    LaunchedEffect(store.awaitingReply, store.isStreaming) {
        awaitingLong = false
        if (store.awaitingReply && !store.isStreaming) {
            kotlinx.coroutines.delay(2000)
            awaitingLong = true
        }
    }

    // Follows the end while pinned, from the measured layout. The transcript itself changes too early for this: the list
    // does not have the new row yet, and a scroll then stops at the old end. The layout also tells of what has no change
    // in the transcript: a picture that gets its height, an indicator row, less room (the plan panel, the keyboard).
    LaunchedEffect(listState) {
        var isAfterScroll = false
        // With the number of rows, as the distance is the same for every end that is not laid out.
        snapshotFlow {
            if (listState.isScrollInProgress) null else listState.distanceToEnd() to listState.layoutInfo.totalItemsCount
        }.collect { end ->
            if (end == null) {
                isAfterScroll = true
            } else {
                // Where a scroll has stopped is where the reader wants to be, also a little above the end.
                if (!isAfterScroll && end.first > 0 && isPinnedToBottom) scrollByView { listState.scrollToEnd() }
                isAfterScroll = false
            }
        }
    }

    // Generation reset: a wholesale transcript replacement re-pins to the bottom.
    LaunchedEffect(store.transcriptGeneration) {
        isPinnedToBottom = true
        scrollByView { listState.scrollToItem(bottomIndex) }
    }

    // Near-top paging, in dual alignment: only when scrolled back (not pinned) and hovering the very top.
    val nearTop by remember {
        derivedStateOf {
            listState.firstVisibleItemIndex == 0 &&
                listState.firstVisibleItemScrollOffset < nearTopPx &&
                !isPinnedToBottom
        }
    }
    LaunchedEffect(nearTop) { store.setNearTop(isDual && nearTop) }

    // When older items arrive, the list keeps its place by the first thing in view. At the top that is the sentinel or the
    // header, which are still the first then, and the rows would move down by a page. So the item that was the first is
    // put back where it is on the screen, before the list is laid out anew.
    val firstRowID = rowItems.firstOrNull()?.id
    val firstRowBefore = remember { arrayOfNulls<String>(1) }
    SideEffect {
        val before = firstRowBefore[0]
        firstRowBefore[0] = firstRowID
        if (before != null && before != firstRowID) {
            val visible = listState.layoutInfo.visibleItemsInfo
            val row = visible.firstOrNull { it.key == before }
            val index = lazyIndexOfItem(before)
            if (row != null && row != visible.first() && index >= 0) listState.requestScrollToItem(index, -row.offset)
        }
    }

    // Reply-jump highlight fades after 1s.
    LaunchedEffect(highlightedItemID) {
        val id = highlightedItemID
        if (id != null) {
            kotlinx.coroutines.delay(1000)
            if (highlightedItemID == id) highlightedItemID = null
        }
    }

    // Scrolls to something in the transcript and releases the bottom pin, so a live turn does not pull the reader back
    // down. When the target leaves the list at its end - it all fits, or the target is near the end - the pin returns.
    // The effect on `atBottom` cannot do that: the value was true before and has not changed.
    suspend fun scrollOffLatest(scroll: suspend () -> Unit) {
        isPinnedToBottom = false
        scrollByView(scroll)
        if (atBottom == true) isPinnedToBottom = true
    }

    fun jumpTo(id: String) {
        highlightedItemID = id
        uiScope.launch {
            scrollOffLatest {
                val idx = lazyIndexOfItem(id)
                if (idx >= 0) listState.animateScrollToItem(idx)
            }
        }
    }

    // "Show" on the permission card: from the beginning of the call. The row is as high as it will be only after it has
    // been built and has unfolded.
    LaunchedEffect(askedCalls.showCount) {
        if (askedCalls.showCount == 0) return@LaunchedEffect
        scrollOffLatest {
            repeat(3) {
                val index = askedCalls.current()?.let { lazyIndexOfItem(it.id) } ?: -1
                if (index >= 0) listState.scrollToItem(index)
                withFrameNanos { }
            }
        }
    }
    val isAskedCallInView by remember {
        derivedStateOf {
            val id = store.pendingPermissions.firstOrNull()?.toolCallID
            val info = listState.layoutInfo
            val row = info.visibleItemsInfo.firstOrNull { it.key == id }
            row != null && row.offset >= info.viewportStartOffset && row.offset + row.size <= info.viewportEndOffset
        }
    }

    // Composer reply / edit entry points (invoked from the row context menu). A reply quotes the message (one-line
    // excerpt, capped); an edit prefills the draft with the message text. Each clears the other, mirroring
    // ChatView.swift beginReply / beginEdit.
    fun replyExcerpt(text: String): String {
        val oneLine = text.replace("\n", " ").trim()
        return if (oneLine.length > 120) oneLine.take(120) + ELLIPSIS else oneLine
    }
    // A reply to a message, a photo or a file: the banner quotes the body, the caption, or the item's name in that
    // order (ChatItemExcerpt), attributed to the resolved sender.
    fun beginReply(id: String) {
        val target = when (val item = store.items.firstOrNull { it.id == id }) {
            is ChatItem.Message -> ReplyTarget(
                id = id, excerpt = replyExcerpt(item.message.text),
                sender = resolveName(item.message.senderName, item.message.senderID, item.message.role, store.participants, configuration),
            )
            is ChatItem.File -> ReplyTarget(
                id = id, excerpt = ChatItemExcerpt.file(item.file, ::replyExcerpt),
                sender = resolveName(item.file.senderName, item.file.senderID, item.file.role, store.participants, configuration),
            )
            is ChatItem.Image -> ReplyTarget(
                id = id, excerpt = ChatItemExcerpt.image(item.item, ::replyExcerpt),
                sender = resolveName(item.item.senderName, item.item.senderID, item.item.role, store.participants, configuration),
            )
            else -> return
        }
        editTargetID = null
        replyTarget = target
    }
    fun beginEdit(id: String) {
        val message = (store.items.firstOrNull { it.id == id } as? ChatItem.Message)?.message ?: return
        replyTarget = null
        editTargetID = id
        store.draft = message.text
    }

    // --- Layout Info derivation + row contexts (dual alignment; a single-alignment row needs only its item). ---

    val participantsSnapshot = store.participants.toList()
    // Key the run/day layout on the text-independent grouping signature so a streaming text delta reuses the cached
    // layout instead of re-parsing timestamps + re-grouping the whole transcript each frame.
    val signatures = if (isDual) itemsSnapshot.map { groupingSignature(it, participantsSnapshot) } else emptyList()
    val zone = LocalChatDates.current.zone
    val infos = remember(signatures, zone) {
        ChatTranscriptLayout.layout(signatures.map { it.toLayoutInput() }, zone = zone)
    }
    val contexts = remember(itemsSnapshot, participantsSnapshot, infos, isDual) {
        if (!isDual) return@remember emptyList()
        itemsSnapshot.mapIndexed { index, item ->
            val info = infos.getOrElse(index) { ChatTranscriptLayout.Info(true, true, false) }
            buildRowContext(item, info, participantsSnapshot, configuration)
        }
    }
    val showsSenderNames = configuration.showRoleLabels || participantsSnapshot.count { it.isSelf != true } > 1

    // --- Render. ---

    Column(modifier = modifier.fillMaxSize().onSizeChanged { chatHeight = it.height }) {
      if (store.find.isPresented) {
          ChatFindBar(store)
      }
      if (store.plan.isNotEmpty() && configuration.surfaces.plan != ChatConfiguration.SurfaceMode.HIDDEN) {
          PlanPanel(store.plan, initiallyExpanded = configuration.surfaces.plan != ChatConfiguration.SurfaceMode.COLLAPSED)
          HorizontalDivider()
      }
      Box(modifier = Modifier.weight(1f).fillMaxWidth()) {
        BoxWithConstraints(modifier = Modifier.fillMaxSize()) {
            val maxBubbleWidth = maxOf(120.dp, (maxWidth - 24.dp) * 0.75f)
            // Remembered on the gates + width so its identity is stable across streaming flushes; an unstable actions
            // bundle would force every visible row to recompose each frame even when its own ctx is unchanged.
            val actions = remember(
                configuration, showsSenderNames, maxBubbleWidth, menuTargetID,
                store.canReact, store.canReply, store.canEditMessages, store.canDeleteMessages,
            ) {
                DualRowActions(
                    config = configuration,
                    askedCalls = askedCalls,
                    showsSenderNames = showsSenderNames,
                    maxBubbleWidth = maxBubbleWidth,
                    canReact = store.canReact,
                    canReply = store.canReply,
                    canEdit = store.canEditMessages,
                    canDelete = store.canDeleteMessages,
                    toggleReaction = { id, emoji -> store.toggleReaction(id, emoji) },
                    reply = { id -> beginReply(id) },
                    edit = { id -> beginEdit(id) },
                    delete = { id -> store.deleteMessage(id) },
                    jumpTo = { id -> jumpTo(id) },
                    cancelTransfer = { id -> store.cancelFileTransfer(id) },
                    resend = { id -> store.resendMessage(id) },
                    isMenuOpen = { id -> openMenuID.value == id },
                    openMenu = { id -> menuTargetID.value = id },
                    onCurrentMatchBounds = { bounds ->
                        // Reported once, in window coordinates, and maybe in the middle of a scroll. So it is kept
                        // relative to the row, and with its hit, as the next hit may have been chosen by now.
                        val hit = store.find.current
                        val row = rowCoordinates[hit?.itemID]?.takeIf { it.isAttached }
                        if (bounds != null && hit != null && row != null) {
                            findMatch = FindMatch(hit, Rect(row.windowToLocal(bounds.topLeft), bounds.size))
                        }
                    },
                )
            }

            // A new current hit: bring its row into view, which also builds a row far away. Then, if the match is still
            // out of view because the message is long, scroll on until it is a third of the way down.
            LaunchedEffect(store.find.current) {
                val hit = store.find.current ?: return@LaunchedEffect
                scrollOffLatest {
                    val idx = lazyIndexOfItem(hit.itemID)
                    if (idx >= 0) listState.animateScrollToItem(idx)
                }
                val match = snapshotFlow { findMatch }.filterNotNull().first { it.hit == hit }
                withFrameNanos { }   // the scroll above is placed
                val list = listCoordinates?.takeIf { it.isAttached } ?: return@LaunchedEffect
                val row = rowCoordinates[hit.itemID]?.takeIf { it.isAttached } ?: return@LaunchedEffect
                val bounds = match.boundsInRow.translate(list.localPositionOf(row, Offset.Zero))
                if (bounds.top < 0f || bounds.bottom > list.size.height) {
                    scrollOffLatest { listState.animateScrollBy(bounds.top - list.size.height / 3f) }
                }
            }

            LazyColumn(
                state = listState,
                modifier = Modifier.fillMaxSize().onGloballyPositioned { listCoordinates = it }.testTag("chat.transcript"),
                contentPadding = PaddingValues(12.dp),
                // Dual rows carry their own top gap, which is tighter inside a run of one sender.
                verticalArrangement = if (isDual) Arrangement.Top else Arrangement.spacedBy(10.dp),
            ) {
                // What is added here must match TranscriptSlots, item for item.
                if (isDual) {
                    item(key = "chat.topSentinel") { Spacer(Modifier.height(1.dp)) }
                    if (slots.showsLoadEarlier) {
                        item(key = "chat.loadEarlier") { LoadEarlierHeader() }
                    }
                    items(count = contexts.size, key = { contexts[it].id }) { index ->
                        val ctx = contexts[index]
                        PlacedRow(ctx.id, rowCoordinates) {
                            DualTranscriptRow(ctx, actions, highlighted = ctx.id == highlightedItemID, find = RowFind.of(store.find, ctx.id))
                        }
                    }
                } else {
                    items(count = rowItems.size, key = { rowItems[it].id }) { index ->
                        val item = rowItems[index]
                        PlacedRow(item.id, rowCoordinates) {
                            SingleTranscriptRow(item, actions, find = RowFind.of(store.find, item.id))
                        }
                    }
                }
                if (typingVisible) {
                    item(key = "chat.typing") { TypingIndicatorRow(store.typingParticipants) }
                }
                if (awaitingLong) {
                    item(key = "chat.awaiting") {
                        if (isDual) AwaitingIndicatorRow() else SingleAwaitingIndicatorRow(configuration)
                    }
                }
                item(key = "chat.bottomSentinel") { Spacer(Modifier.height(1.dp)) }
            }
        }

        // Find in conversation: Android's Cmd-F is a button floated at the transcript's top edge while the bar is
        // not shown. A host's search channel presents the bar without it.
        if (configuration.showFindBar && !store.find.isPresented) {
            Surface(
                shape = CircleShape,
                color = MaterialTheme.colorScheme.secondaryContainer,
                shadowElevation = 2.dp,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(8.dp)
                    .clip(CircleShape)
                    .clickable(enabled = enabled) { store.presentFind() }
                    .testTag("chat.findButton"),
            ) {
                Icon(
                    Icons.Filled.Search,
                    contentDescription = "Find in conversation",
                    tint = MaterialTheme.colorScheme.onSecondaryContainer,
                    modifier = Modifier.padding(8.dp),
                )
            }
        }

        if (!isPinnedToBottom) {
            Surface(
                shape = CircleShape,
                color = MaterialTheme.colorScheme.secondaryContainer,
                shadowElevation = 4.dp,
                modifier = Modifier
                    .align(Alignment.BottomEnd)
                    .padding(12.dp)
                    .clip(CircleShape)
                    .clickable(enabled = enabled) {
                        uiScope.launch {
                            isPinnedToBottom = true
                            scrollByView {
                                listState.animateScrollToItem(bottomIndex)
                                listState.scrollToEnd()   // what was added during the animation
                            }
                        }
                    },
            ) {
                Icon(
                    Icons.Filled.ArrowDownward,
                    contentDescription = "Jump to latest",
                    tint = MaterialTheme.colorScheme.onSecondaryContainer,
                    modifier = Modifier.padding(12.dp),
                )
            }
        }
      }

      // The agent's blocking question sits between the transcript and the composer (ChatView.swift:90), whose
      // input pauses while it is up. Shown even in readOnly: a restored transcript never carries one, and a live
      // session that asks must be answerable - an unanswered request stalls the agent, not just this view.
      store.pendingPermissions.firstOrNull()?.let { request ->
          val call = askedCalls.current()
          val asked = AskedPermission(request, call)
          val showsDiff = configuration.surfaces.diffs != ChatConfiguration.SurfaceMode.HIDDEN
          val isWhole = remember(call?.withoutOutput(), showsDiff) { call?.isShownWhole(showsDiff) ?: false }
          // Another node for another request, so that neither a press nor the focus goes on to it.
          key(request.id) {
              PermissionCard(
                  asked = asked,
                  shownCall = call?.takeIf { it.hasDetail(showsDiff) }?.let {
                      ChatPermissionText.Call(isOpen = it.id in askedCalls.openCards, isWhole = isWhole, isInView = isAskedCallInView)
                  },
                  maxPartHeight = with(density) { maxOf(60.dp, (chatHeight * 0.2f).toDp()) },
                  show = { askedCalls.showCount += 1 },
              ) { optionID ->
                  // A press can end before the card is drawn anew after a change. It was meant for what was on screen.
                  val current = store.pendingPermissions.firstOrNull()
                  if (current != null && AskedPermission(current, askedCalls.current()) == asked) {
                      store.respondToPermission(request.id, optionID)
                  }
              }
          }
      }

      // readOnly is the history-viewer mode: no composer (ChatView.swift:82). Otherwise the composer sits below the
      // transcript, gating its own enablement on config / connectivity.
      if (!configuration.readOnly) {
          Composer(
              store = store,
              config = configuration,
              replyTarget = replyTarget,
              editTargetID = editTargetID,
              onCancelReply = { replyTarget = null },
              onCancelEdit = { editTargetID = null; store.draft = "" },
              onReplySubmitted = { replyTarget = null },
              onEditSubmitted = { editTargetID = null },
          )
      }

      // A state other than "loaded" is always shown, so that the reader knows what the next message brings along. In
      // readOnly mode only a restored usage is left, as there is no session.
      val contextState = store.contextState.takeIf { !configuration.readOnly && store.isConfigured }
      if (store.usage != null || store.configOptions.isNotEmpty() || (contextState ?: ChatContextState.SYNCED) != ChatContextState.SYNCED) {
          HorizontalDivider()
          StatusLine(store.usage, store.configOptions, contextState) { optionID, value -> store.setConfigOption(optionID, value) }
      }
    }
}

/** The calls that permission requests are about: what their rows need to know, and what the permission card does. */
@Stable
internal class AskedCalls(private val store: ChatStore) {
    /** Counts the presses of "Show" on the permission card. */
    var showCount by mutableIntStateOf(0)

    /** The calls with a waiting request whose cards are built and unfolded. */
    val openCards = mutableStateSetOf<String>()

    /** The call of the oldest request, when the transcript shows one. */
    fun current(): ToolCallModel? {
        val id = store.pendingPermissions.firstOrNull()?.toolCallID ?: return null
        return (store.items.lastOrNull { it is ChatItem.ToolCall && it.id == id } as? ChatItem.ToolCall)?.call
    }

    fun isAwaiting(id: String): Boolean = store.pendingPermissions.any { it.toolCallID == id }

    fun limits(id: String): ToolDetailLimits =
        if (id in store.askedToolCalls) ToolDetailLimits.ASKED else ToolDetailLimits.PREVIEW
}

/** The bounds of a find hit, relative to its row, so they hold while the list scrolls. */
private class FindMatch(val hit: ChatSearchHit, val boundsInRow: Rect)

/** A row that keeps its coordinates in [coordinates] while it is in the list. */
@Composable
private fun PlacedRow(id: String, coordinates: MutableMap<String, LayoutCoordinates>, content: @Composable () -> Unit) {
    DisposableEffect(id) { onDispose { coordinates.remove(id) } }
    Box(Modifier.onPlaced { coordinates[id] = it }) { content() }
}

/** How many pixels of the content lie below the viewport; Int.MAX_VALUE when the last row is not laid out. */
private fun LazyListState.distanceToEnd(): Int {
    if (!canScrollForward) return 0
    val info = layoutInfo
    val last = info.visibleItemsInfo.lastOrNull()
    if (last == null || last.index != info.totalItemsCount - 1) return Int.MAX_VALUE
    return maxOf(1, last.offset + last.size + info.afterContentPadding - info.viewportEndOffset)
}

private suspend fun LazyListState.scrollToEnd() = scrollToItem(maxOf(0, layoutInfo.totalItemsCount - 1))

@Composable
private fun LoadEarlierHeader() {
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 8.dp),
        horizontalArrangement = Arrangement.spacedBy(8.dp, Alignment.CenterHorizontally),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
        Text("Loading earlier...", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
    }
}

@Composable
private fun TypingIndicatorRow(participants: List<ChatStore.TypingParticipant>) {
    val names = participants.mapNotNull { it.name?.takeIf { n -> n.isNotEmpty() } }
    val label = when {
        names.isEmpty() -> "typing..."
        names.size == 1 -> "${names.first()} is typing..."
        else -> "${names.joinToString(", ")} are typing..."
    }
    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.Start) {
        Text(
            label,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier
                .clip(androidx.compose.foundation.shape.RoundedCornerShape(14.dp))
                .background(MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.14f))
                .padding(horizontal = 10.dp, vertical = 7.dp),
        )
    }
}

@Composable
private fun AwaitingIndicatorRow() {
    Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.Start) {
        Text(
            "...",
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier
                .clip(androidx.compose.foundation.shape.RoundedCornerShape(14.dp))
                .background(MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.14f))
                .padding(horizontal = 10.dp, vertical = 7.dp),
        )
    }
}
