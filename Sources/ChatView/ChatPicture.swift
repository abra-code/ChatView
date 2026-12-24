// Sources/ChatView/ChatPicture.swift
//
// A picture that is a message of its own, drawn with CachedImage (the AsyncImageCache view) once it may load. Before that
// a placeholder says what RichText's says for a picture in Markdown.

import SwiftUI
import AsyncImageCache
import RichText

extension EnvironmentValues {
    /// When the pictures of the chat load. In the environment, as nearly every row has some.
    @Entry var chatPictures = ChatPicturePolicy()
    /// The host's say before the local file of a voice message is played.
    @Entry var chatAllowsLocalAudio: (@MainActor (URL) -> Bool)?
}

extension RichText {
    func chatPictures(_ policy: ChatPicturePolicy) -> RichText {
        let images = remoteImages(policy.remoteImages.richText)
        // Nothing to ask then, so RichText need not look for local images in each text.
        let showsAll = policy.remoteImages == .automatic && policy.allowsLocalImage == nil
        return showsAll ? images : images.localImages { policy.mode(for: $0) }
    }
}

extension ChatPicturePolicy {
    /// Whether the picture shows without a click: it may load, or it is in the cache, which sends nothing. A local file
    /// under `.never` does not show from the cache either, as in RichText.
    @MainActor
    func showsAtOnce(_ url: URL) -> Bool {
        switch mode(for: url) {
        case .automatic: true
        case .never where RichTextURLPolicy.isLocalImage(url): false
        case .onClick, .never: ImageStore.shared.cachedOriginalBytes(for: url) != nil
        }
    }
}

struct ChatPicture: View {
    let image: ChatImage
    let cornerRadius: CGFloat
    let maxPixelWidth: CGFloat
    @Environment(\.chatPictures) private var policy
    @State private var approved: URL?   // clicked; it does not hold for another picture or another setting

    #if os(macOS)
    private static let action = "Click"
    #else
    private static let action = "Tap"
    #endif

    var body: some View {
        let isClickable = policy.mode(for: image.url) == .onClick
        if (isClickable && approved == image.url) || policy.showsAtOnce(image.url) {
            picture
        } else if isClickable {
            Button { approved = image.url } label: { placeholder(hold: .awaitingClick) }
                .buttonStyle(.plain)
        } else {
            placeholder(hold: .off)
        }
    }

    private var picture: some View {
        CachedImage(url: image.url, intrinsicSize: image.pixelSize, cornerRadius: cornerRadius, maxPixelWidth: maxPixelWidth)
            .accessibilityLabel(image.alt.isEmpty ? Text("Image") : Text(image.alt))
    }

    private func placeholder(hold: RichTextImageHold) -> some View {
        Text(RichTextImagePlaceholder.label(alt: image.alt, url: image.url, failed: false, hold: hold, action: Self.action))
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 100)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: cornerRadius))
            .contentShape(Rectangle())
    }
}
