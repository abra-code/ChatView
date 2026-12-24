// Sources/ChatView/ChatPermissionCard.swift
//
// The question of an agent that waits for a permission, pinned between the transcript and the composer: the oldest
// request, with one button per option the agent offers (allow variants prominent, reject variants bordered). An inline
// gate rather than a window-modal sheet, so an embedded Chat element never takes over the host window; the composer input
// pauses while a request is pending.
//
// The card is made not to be answered by accident, or without knowing what it is about:
//   - It says so when what would be allowed is not all to be seen: cut, folded, scrolled away, or not there at all.
//   - The options do nothing in the first moment, nor when the call has just changed or the user has just come back to
//     the window or the app. A double click would allow the next request too, and one meant for something else would
//     land on a card that has just come in under the pointer.
//   - The keyboard never comes to an option by itself: the card of the next request is another view.

import SwiftUI

struct PermissionCard: View {
    let request: PermissionRequest
    /// The call that is asked about, to see when it changes.
    let toolCall: ToolCallModel?
    /// What there is to see of it.
    let shownCall: ChatPermissionText.Call?
    /// The height the question and the options may take, each.
    let maxPartHeight: CGFloat
    let show: () -> Void
    let respond: (String?) -> Void

    static let settling: Duration = .milliseconds(600)

    @State private var settled: Asked?
    /// How often the user has come back to the card.
    @State private var returns = 0
    @State private var isQuestionCut = false
    @State private var areOptionsCut = false

    /// What the user is asked about. Output that streams is no part of it.
    struct Asked: Equatable {
        let request: PermissionRequest
        let title, contentText, rawInput: String?
        let kind: ToolCallModel.Kind?
        let diff: ToolCallDiff?

        init(_ request: PermissionRequest, _ call: ToolCallModel?) {
            self.request = request
            title = call?.title
            contentText = call?.contentText
            rawInput = call?.rawInput
            kind = call?.kind
            diff = call?.diff
        }
    }

    private struct Wait: Equatable {
        let asked: Asked
        let returns: Int
    }

    var body: some View {
        let asked = Asked(request, toolCall)
        let notice = ChatPermissionText.notice(isQuestionCut: isQuestionCut, areOptionsCut: areOptionsCut, call: shownCall)
        VStack(alignment: .leading, spacing: 8) {
            BoundedHeight(limit: maxPartHeight, isCut: $isQuestionCut) {
                Label(ChatVisibleText.visible(request.title), systemImage: "lock.shield")
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !notice.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(notice)
                        .foregroundStyle(.secondary)
                    if shownCall?.canBeShown == true {
                        Button("Show", action: show)
                            .buttonStyle(.borderless)
                    }
                }
                .font(.caption)
                // Before the others, which can scroll. Not a fixed size: a window would grow to hold it at any width.
                .layoutPriority(1)
            }
            BoundedHeight(limit: maxPartHeight, isCut: $areOptionsCut) {
                options(asked)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.secondary.opacity(0.08))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Permission")
        .onAppear {
            settled = nil   // it can come back too, with a tab of the host
            AccessibilityNotification.Announcement(ChatVisibleText.visible(request.title)).post()
        }
        .background(ReturnObserver {
            settled = nil
            returns += 1
        })
        .task(id: Wait(asked: asked, returns: returns)) {
            // The first sleep is over only after the frame that shows the card: a busy app draws it later than it is made.
            // Both are on a clock that no change of the date moves.
            for time in [.milliseconds(20), Self.settling] {
                try? await Task.sleep(for: time, clock: .continuous)
            }
            if !Task.isCancelled {
                settled = asked
            }
        }
    }

    private func options(_ asked: Asked) -> some View {
        FlowLayout(spacing: 8) {
            ForEach(Array(zip(request.options, ChatPermissionText.labels(of: request.options)).enumerated()), id: \.offset) { _, pair in
                let (option, label) = pair
                Group {
                    if option.kind.allows {
                        Button { answer(option, asked) } label: { name(label) }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button(role: .destructive) { answer(option, asked) } label: { name(label) }
                            .buttonStyle(.bordered)
                    }
                }
                .help(option.kind.effect)
                .accessibilityHint(option.kind.effect)
            }
        }
        .controlSize(.small)
    }

    private func name(_ label: String) -> some View {
        Text(label)
            .lineLimit(nil)   // a button on the Mac has one line otherwise
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func answer(_ option: PermissionRequest.Option, _ asked: Asked) {
        if settled == asked {
            respond(option.id)
        }
    }
}

/// As high as its content, and no higher than `limit`: then the content scrolls, and `isCut` says so.
private struct BoundedHeight<Content: View>: View {
    let limit: CGFloat
    @Binding var isCut: Bool
    @ViewBuilder let content: Content

    var body: some View {
        HeightLimit(limit: limit) {
            ViewThatFits(in: .vertical) {
                content
                    .preference(key: IsCutKey.self, value: false)
                ScrollView {
                    content.frame(maxWidth: .infinity, alignment: .leading)
                }
                .preference(key: IsCutKey.self, value: true)
            }
        }
        .onPreferenceChange(IsCutKey.self) { [$isCut] in $isCut.wrappedValue = $0 }
    }
}

private struct IsCutKey: PreferenceKey {
    static var defaultValue: Bool { false }

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// Offers its view no more than `limit`, and is as high as that view. A frame with a maxHeight would be that high.
private struct HeightLimit: Layout {
    let limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(limited(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: limited(proposal))
    }

    private func limited(_ proposal: ProposedViewSize) -> ProposedViewSize {
        // A stack can offer 27.999999999999996 to what is 28 high, which would then scroll.
        ProposedViewSize(width: proposal.width, height: min((proposal.height ?? .infinity) + 0.5, limit))
    }
}

/// Its views in rows from the leading edge, each as wide as it likes, but no wider than the row.
private struct FlowLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let places = place(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: places.map(\.maxX).max() ?? 0, height: places.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, place) in zip(subviews, place(subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + place.minX, y: bounds.minY + place.minY),
                          proposal: ProposedViewSize(place.size))
        }
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var origin = CGPoint.zero
        var rowHeight: CGFloat = 0
        return subviews.map { subview in
            var size = subview.sizeThatFits(.unspecified)
            if size.width > width {
                size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            }
            if origin.x > 0, origin.x + size.width > width {
                origin = CGPoint(x: 0, y: origin.y + rowHeight + spacing)
                rowHeight = 0
            }
            defer {
                origin.x += size.width + spacing
                rowHeight = max(rowHeight, size.height)
            }
            return CGRect(origin: origin, size: size)
        }
    }
}

// MARK: - What is in view of the call

/// The card of the call that the oldest request is about: whether it is unfolded, and its frame, published by its row and
/// resolved against the transcript in the same layout pass. Nil also when its row is far away, as the rows are lazy.
struct ChatAskedCallKey: PreferenceKey {
    struct Card {
        let isOpen: Bool
        let bounds: Anchor<CGRect>
    }

    static var defaultValue: Card? { nil }

    static func reduce(value: inout Card?, nextValue: () -> Card?) {
        value = value ?? nextValue()
    }
}

// MARK: - Coming back to the card

/// Calls `onReturn` when the app becomes active, and when its window comes into view. The card may have come in meanwhile,
/// and its time has passed without anybody seeing it. A window that goes out of view counts as well, which does no harm.
@MainActor
private final class ReturnObservingView: PlatformView {
    var onReturn: () -> Void = {}

    // By selector, so that nothing is to be taken back when the view goes.
    private func observe(_ name: Notification.Name, of object: Any?) {
        NotificationCenter.default.removeObserver(self, name: name, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(comeBack), name: name, object: object)
    }

    @objc private func comeBack() {
        onReturn()
    }

    #if os(macOS)
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observe(NSApplication.didBecomeActiveNotification, of: nil)
        // Of this window only: a menu or a tooltip is a window too.
        if let window {
            observe(NSWindow.didChangeOcclusionStateNotification, of: window)
        }
    }
    #else
    override func didMoveToWindow() {
        super.didMoveToWindow()
        observe(UIApplication.didBecomeActiveNotification, of: nil)
        if let scene = window?.windowScene {
            observe(UIScene.didActivateNotification, of: scene)
        }
    }
    #endif
}

#if os(macOS)
private typealias PlatformView = NSView

private struct ReturnObserver: NSViewRepresentable {
    let onReturn: () -> Void

    func makeNSView(context: Context) -> ReturnObservingView { ReturnObservingView() }
    func updateNSView(_ view: ReturnObservingView, context: Context) { view.onReturn = onReturn }
}
#else
private typealias PlatformView = UIView

private struct ReturnObserver: UIViewRepresentable {
    let onReturn: () -> Void

    func makeUIView(context: Context) -> ReturnObservingView { ReturnObservingView() }
    func updateUIView(_ view: ReturnObservingView, context: Context) { view.onReturn = onReturn }
}
#endif
