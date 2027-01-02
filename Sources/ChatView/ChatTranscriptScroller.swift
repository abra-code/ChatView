// Sources/ChatView/ChatTranscriptScroller.swift
//
// Owns the transcript's backing NSScrollView: keeps the vertical scroller from destabilizing the
// layout (`stabilizeScrollerWidth`, which is the fix for the crash), and moves the viewport to the
// bottom in AppKit rather than through ScrollViewProxy (`scrollToBottom`).
//
// CORRECTING THE ORIGINAL HEADER, which claimed ScrollViewProxy was the crash. It was not.
//
// The crash is `-[NSWindow _postWindowNeedsUpdateConstraints]` throwing from inside the window's
// layout pass, with `ScrollActionDispatcher.updateValue` on the stack. That framing put three releases
// (0.2.1 and 0.2.3 deferring the call, 0.2.5 bypassing the proxy) onto the question of WHO ISSUES THE
// SCROLL. A traced Cadabra crash on 2026-07-27 settled it: during the 77,994-sample storm that ends in
// the kill, ChatView issues ZERO scrolls of any kind, and the scroll offset stays at exactly 0.0 for
// 78,057 of 78,099 samples. The dispatcher is on the stack only because a ScrollViewReader exists in
// the graph and gets re-dispatched on every pass of a layout that never converges.
//
// What actually fails to converge is the scroller-toggle loop described on `stabilizeScrollerWidth`.
//
// Moving the clip view directly is still worth keeping, on its own smaller merits: it takes the
// streaming follow off the view graph entirely (74-79 pending proxy actions per session -> 0), and it
// lands on the true maximum offset, where `scrollTo(anchor: .bottom)` was settling 67pt short. The
// pin's geometry samples still arrive, because SwiftUI observes the clip view's bounds.
//
// Only the STREAMING follows switch - the geometry chase and the items follow, which fire many times a
// second while an answer arrives. Everything one-shot stays on ScrollViewProxy: the animated
// jump-to-latest, the two item-targeted scrolls (paging restore, reply-quote jump), and the two that
// run before the transcript has laid out (appear, a conversation loaded in place), where only SwiftUI
// can resolve "the bottom" because the clip view's document is still empty.

import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

#if os(macOS)

/// Holds the transcript's backing NSScrollView (captured by `ChatScrollViewFinder` from inside the
/// scroll content) and scrolls it directly. A reference type in `@State` for the same reason as
/// ChatScrollPinTracker: it is written from geometry callbacks and must never invalidate the view.
@MainActor
final class ChatTranscriptScroller {
    /// Weak: the scroll view belongs to the hosting view's AppKit tree, which outlives nothing here.
    weak var scrollView: NSScrollView?

    /// Stops the vertical scroller from changing the content's width, which is what makes the
    /// transcript's layout fail to converge and eventually kills the app.
    ///
    /// With LEGACY (non-overlay) scrollers, a shown scroller takes width from the content - 17pt at the
    /// regular control size, 13pt at `.small`. So when the transcript's height lands within a line's
    /// worth of the viewport's, AppKit oscillates:
    ///
    ///     content 465 > container 460  ->  scroller needed, shown  ->  rows rewrap at 511pt wide
    ///       ->  content 440 < container 460  ->  scroller not needed, hidden  ->  rows at 528pt
    ///       ->  content 465  ->  ...
    ///
    /// Measured in Cadabra 2026-07-27: 25,360 round trips of exactly that cycle inside a single display
    /// cycle, until `-[NSWindow _postWindowNeedsUpdateConstraints]` threw and AppKit killed the process.
    /// The row diagnostics show every row's width alternating 528 <-> 511 an equal number of times, and
    /// the pin trace shows the content height alternating 465 <-> 440 against a container fixed at 460.
    ///
    /// Reserving the scroller permanently makes the content width constant, so the height it produces is
    /// a fixed point and THIS loop cannot start. (It does not make the transcript's layout convergent in
    /// general - it removes one feedback edge.)
    ///
    /// The `== .overlay` test is load-bearing, not defensive. Overlay scrollers float above the content
    /// and take no width, so they need no reservation; forcing `autohidesScrollers = false` on them
    /// instead leaves the floating scroller permanently visible even when the content fits, which is a
    /// visible regression on the majority of Macs.
    ///
    /// Two properties of this call worth knowing before touching it:
    ///
    /// - **Writing the same values is free.** An NSScrollView only re-tiles when a value actually
    ///   changes (measured: five rounds of identical writes produce zero `tile()` calls and leave
    ///   `needsLayout` false). That is what makes it safe to call from `updateNSView` - it cannot
    ///   invalidate layout, so it cannot become the very kind of loop it exists to prevent.
    /// - **`autohidesScrollers` is scroll-view-wide**, so on a scroll view that also has a horizontal
    ///   scroller this would pin that one too and steal height. Harmless here (SwiftUI's vertical
    ///   ScrollView creates no horizontal scroller), but do not lift this onto a bidirectional one.
    ///
    /// This is why deferring the scroll (0.2.1, 0.2.3) and bypassing ScrollViewProxy (0.2.5) all failed:
    /// the loop runs with no scroll of any kind in flight - during the storm ChatView issued zero.
    func stabilizeScrollerWidth() {
        guard let scrollView else { return }
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = (scrollView.scrollerStyle == .overlay)
    }

    /// Runs `scroll`, with whether it had to wait. Only on iOS it may have to.
    func whenSafe(_ scroll: @escaping (_ hasWaited: Bool) -> Void) { scroll(false) }

    /// The scroll view's own geometry, for the pin trace only (CHATVIEW_PIN_TRACE): document height and
    /// the clip view's origin and height. Beside the transcript stack's own numbers it shows which of the
    /// two a blank area below the content comes from. Nil before the finder has attached.
    func traceGeometry() -> String? {
        guard let scrollView, let document = scrollView.documentView else { return nil }
        let clip = scrollView.contentView.bounds
        return String(format: "doc=%.1f clipY=%.1f clipH=%.1f",
                      document.frame.height, clip.origin.y, clip.height)
    }

    /// Scrolls the viewport to the bottom of the content. Returns false when there is no scroll view to
    /// move, or when it is not the shape this assumes - before the finder has attached, or if a future
    /// SwiftUI stops backing ScrollView with a flipped-document NSScrollView - so the caller can fall
    /// back to ScrollViewProxy rather than silently not following.
    @discardableResult
    func scrollToBottom() -> Bool {
        guard let scrollView, let document = scrollView.documentView else { return false }
        let clip = scrollView.contentView
        // A non-flipped document puts the bottom at the LOW end of y, so the arithmetic below would
        // scroll to the top and report success - the follow would silently stop with no fallback.
        // SwiftUI's document view is flipped today; this is the same class of bet as the nil check.
        guard clip.isFlipped else { return false }
        // Ask the clip view for its own legal maximum rather than computing `document.height -
        // clip.height`: that ignores content insets and lands short by the bottom inset (measured: 600
        // vs a true 620 under a 20pt bottom inset), which is the very defect this function exists to
        // avoid in `scrollTo(anchor: .bottom)`. NSClipView.scroll(to:) does NOT clamp - it will happily
        // take an out-of-range origin - so the constraining has to happen here.
        //
        // PROPOSE AN ORIGIN JUST PAST THE DOCUMENT'S END, NOT A SENTINEL. This asked with
        // `y: .greatestFiniteMagnitude` until 2026-08-15, on the reasoning that any absurdly large value
        // would clamp to the maximum. It does not: the call returns the proposed SIZE with the origin
        // zeroed (measured: `origin=(0,0) size=(400x862)`), so `maxY` came back 0.0 on EVERY sample, the
        // "already there" guard below saw no difference from an offset of 0, and this returned TRUE
        // without moving anything - which also suppressed the caller's ScrollViewProxy fallback, since
        // true means "handled". The transcript sat at the very top for a whole streaming answer while
        // the pin trace showed a healthy pinned=true and one issued follow per delta.
        //
        // The rule is NOT "any finite value is safe". Measured on macOS 26.6.1 (Darwin 25.6.0) against a
        // 1084pt document in an 862pt viewport, where the true maximum is 222:
        //
        //     1e6 -> 222     1e10 -> 222     1e15 -> 222     1e16 -> 222    .infinity -> 222
        //     1e17 -> 224    1e18 -> 128     1e20 -> 0.0     1e300 -> 0.0   .greatestFiniteMagnitude -> 0.0
        //
        // Note the middle row: it is not a cliff to zero. Between 1e16 and 1e20 the call returns
        // PLAUSIBLE-BUT-WRONG maxima, and 224 would sail straight through the lower-bound guard below
        // (which only demands >= 221.5 here) and scroll 2pt past the end with no fallback. So there is
        // no "large but safe" value to reach for; `.infinity` working is a coincidence, not a rule. The
        // property that actually holds is "stay within a few orders of magnitude of the document", which
        // is what proposing the document's own end does. Adding the bottom inset keeps the proposal at
        // or past the true maximum, so constrainBoundsRect still does the clamping and still accounts
        // for insets that `document.height - clip.height` would miss.
        let proposedY = document.frame.maxY + scrollView.contentInsets.bottom
        let maxY = clip.constrainBoundsRect(
            CGRect(origin: CGPoint(x: clip.bounds.origin.x, y: proposedY),
                   size: clip.bounds.size)).origin.y
        // A LOWER BOUND on the legal maximum, so an implausible answer falls back to the proxy instead
        // of silently reporting success - the failure above was survivable as a wrong number and fatal
        // as a silent one, and "follows 67pt short through the proxy" beats "does not follow at all".
        //
        // Deliberately looser than the true maximum, and in the clip's OWN coordinate space:
        //
        // - No content-inset term. Insets are in scroll-view points while `document.frame` and
        //   `clip.bounds` are in the clip's magnified bounds space, so adding one mixes units (under
        //   magnification 2 a 20pt bottom inset is worth 10 in bounds space). Dropping it only makes
        //   this bound looser by the bottom inset, which is the right direction for a guard.
        // - No floor at zero. A TOP inset makes the legal maximum NEGATIVE - with a 40pt top inset and
        //   a document shorter than the viewport the entire legal range is [-40, -40] - and a floor of
        //   0 rejects AppKit's correct answer for exactly as long as the transcript is shorter than the
        //   viewport, i.e. the opening of every conversation. SwiftUI writes `contentInsets` from the
        //   safe area even with `automaticallyAdjustsContentInsets` false, so any host that puts
        //   ChatView under a toolbar or in a full-size-content window reaches this.
        //
        // It keeps its teeth where the bug was: on a document taller than the viewport this is the
        // honest maximum, so the sentinel's 0.0 is refused (1084 - 862 = 222 > 0). On a document
        // shorter than the viewport it is vacuous, which is harmless - there is nothing to scroll.
        let expectedMaxY = document.frame.maxY - clip.bounds.height
        guard maxY >= expectedMaxY - 0.5 else { return false }
        // Already there: report success without touching bounds, so a settled transcript does not emit
        // a pointless bounds-change (and with it a geometry sample) on every streaming delta.
        guard abs(clip.bounds.origin.y - maxY) > 0.5 else { return true }
        clip.scroll(to: CGPoint(x: clip.bounds.origin.x, y: maxY))
        scrollView.reflectScrolledClipView(clip)
        return true
    }
}

/// An invisible AppKit view planted in the scroll content purely to hand its `enclosingScrollView` to
/// the scroller. It lives as a background of the LazyVStack rather than as a row: the vstack is always
/// materialized, so the reference cannot be lost when the reader scrolls a lazy row off screen. As a
/// background it is proposed the vstack's full size, but it draws nothing and takes no hits, so it has
/// no layout or interaction effect.
struct ChatScrollViewFinder: NSViewRepresentable {
    let scroller: ChatTranscriptScroller

    func makeNSView(context: Context) -> NSView {
        FinderView(scroller: scroller)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Re-read on every update: the view can be re-parented (a window move, a split-view change)
        // and a stale reference would silently stop the transcript following. Free when nothing
        // changed - see the note on stabilizeScrollerWidth.
        (nsView as? FinderView)?.adoptEnclosingScrollView()
    }

    private final class FinderView: NSView {
        private let scroller: ChatTranscriptScroller

        init(scroller: ChatTranscriptScroller) {
            self.scroller = scroller
            super.init(frame: .zero)
            // The system scroller style flips under a running app - plugging in a mouse switches every
            // app from overlay to legacy. SwiftUI does NOT re-run updateNSView for that (measured: zero
            // update calls in the 1.5s after a flip, while the content width changed by the scroller's
            // width), so without this the scroll view would sit in the stale, loop-prone configuration.
            // That matters more than a missed update usually would: the flip's own width change is
            // itself what can push the transcript across the boundary, so a heal that only arrived with
            // the next SwiftUI update would arrive after the loop had already run.
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(scrollerStyleChanged),
                name: NSScroller.preferredScrollerStyleDidChangeNotification,
                object: nil)
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
            NSObject.cancelPreviousPerformRequests(withTarget: self)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used from a nib") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            adoptEnclosingScrollView()
        }

        /// Points the scroller at the transcript's scroll view and stabilizes it.
        ///
        /// The descendant check keeps this off scroll views that are not ours. `enclosingScrollView`
        /// walks superviews until it finds ANY NSScrollView, so if a future SwiftUI stops backing
        /// ScrollView with one, it would walk past and return the HOST's scroll view - AppKit hosts
        /// commonly have one - and we would force an always-visible scroller onto someone else's view.
        /// Refusing leaves `scrollToBottom` returning false, which the caller already handles by
        /// falling back to ScrollViewProxy.
        @objc func adoptEnclosingScrollView() {
            let found = enclosingScrollView
            if let found, let document = found.documentView, isDescendant(of: document) {
                scroller.scrollView = found
                scroller.stabilizeScrollerWidth()
            } else {
                scroller.scrollView = nil
            }
        }

        @objc private func scrollerStyleChanged(_ notification: Notification) {
            // Next runloop turn: NSScrollView adopts the new style from its own observer of this same
            // notification, and the order between that observer and ours is not contractual - reading
            // scrollerStyle now could read the old one. Coalesced, since the notification is per-app
            // broadcast and several views may answer it.
            NSObject.cancelPreviousPerformRequests(
                withTarget: self, selector: #selector(adoptEnclosingScrollView), object: nil)
            perform(#selector(adoptEnclosingScrollView), with: nil, afterDelay: 0)
        }

        /// Invisible to the mouse. As a background it spans the whole transcript, and it exists only to
        /// answer one question - it must never take a click, a drag or a selection off a row.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

#elseif canImport(UIKit)

/// Knows when the transcript may be scrolled. The scrolling itself goes through ScrollViewProxy here: the crash above is
/// AppKit's, and there is no scroller that takes width.
///
/// iOS freezes when a scroll view moves from its top while its screen is still sliding in, if the content fits under the
/// small title and not under the large one. The offset folds the title, so the content fits and the offset goes back, so the
/// title unfolds, and all of that is one layout pass which never ends. A bare ScrollView with a `scrollTo` in `onAppear`
/// does it, and so does setting the offset of the UIScrollView. Once the screen has arrived, the same scroll is harmless.
@MainActor
final class ChatTranscriptScroller {
    /// More than a large title is high, at any text size.
    private static let titleAllowance: CGFloat = 130

    /// Inside the content of the scroll view.
    fileprivate weak var finder: UIView?
    private var waiting: ((_ hasWaited: Bool) -> Void)?
    private var waitsForScreen = false

    /// Runs `scroll` now, or once it is safe, with whether it had to wait. Only the last one that waits runs.
    func whenSafe(_ scroll: @escaping (_ hasWaited: Bool) -> Void) {
        guard let finder, finder.window != nil || finder.enclosingController != nil else {
            waiting = scroll   // for `didMoveToWindow`
            return
        }
        guard let transition = foldingTransition, !isClearlyTallerThanScreen else {
            waiting = nil
            scroll(false)
            return
        }
        // A chat that was just loaded may still have its old height here. After its layout the pin asks again.
        waiting = scroll
        guard !waitsForScreen else { return }
        waitsForScreen = true
        let isQueued = transition.animate(alongsideTransition: nil) { [weak self] _ in
            self?.waitsForScreen = false
            self?.runWaiting()
        }
        // A coordinator that does not take it never calls back. The scroll must not wait forever then.
        if !isQueued {
            waitsForScreen = false
            runWaiting()
        }
    }

    fileprivate func finderDidMoveToWindow() {
        Task { @MainActor [weak self] in   // after the layout
            guard let self, let scroll = self.waiting else { return }
            self.whenSafe { _ in scroll(true) }
        }
    }

    private func runWaiting() {
        let scroll = waiting
        waiting = nil
        scroll?(true)
    }

    /// The screen's way in or out, when it has a title that folds.
    private var foldingTransition: (any UIViewControllerTransitionCoordinator)? {
        guard let screen = finder?.enclosingController, let transition = screen.transitionCoordinator,
              let navigation = screen.navigationController, navigation.navigationBar.prefersLargeTitles else {
            return nil
        }
        // The title of this screen, not of the one on top: a screen with an inline title that is swiped away or covered
        // scrolls when it did before.
        let page = sequence(first: screen, next: \.parent).first { $0.parent === navigation } ?? navigation.topViewController
        guard page?.navigationItem.largeTitleDisplayMode != .never else {
            return nil
        }
        return transition
    }

    /// So tall that it does not fit with the title folded either.
    private var isClearlyTallerThanScreen: Bool {
        guard let scrollView = finder?.enclosingScrollView else {
            return false
        }
        let insets = scrollView.adjustedContentInset
        return scrollView.contentSize.height + insets.top + insets.bottom - scrollView.bounds.height > Self.titleAllowance
    }

    @discardableResult
    func scrollToBottom() -> Bool { false }

    func traceGeometry() -> String? { nil }
}

/// An invisible view in the background of the transcript's content, by which the scroller finds the scroll view.
struct ChatScrollViewFinder: UIViewRepresentable {
    let scroller: ChatTranscriptScroller

    func makeUIView(context: Context) -> UIView {
        let view = FinderView()
        view.scroller = scroller
        view.isUserInteractionEnabled = false
        scroller.finder = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    private final class FinderView: UIView {
        weak var scroller: ChatTranscriptScroller?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                scroller?.finderDidMoveToWindow()
            }
        }
    }
}

private extension UIView {
    var enclosingScrollView: UIScrollView? {
        sequence(first: self, next: \.superview).lazy.compactMap { $0 as? UIScrollView }.first
    }

    var enclosingController: UIViewController? {
        sequence(first: self as UIResponder, next: \.next).lazy.compactMap { $0 as? UIViewController }.first
    }
}

#endif
