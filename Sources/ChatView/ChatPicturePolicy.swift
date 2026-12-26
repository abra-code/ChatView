// Sources/ChatView/ChatPicturePolicy.swift
//
// When the pictures of a chat load: those in Markdown, those that are messages of their own, and avatars.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import RichText
#if canImport(AsyncImageCache)
import AsyncImageCache
#endif

/// Every picture follows the configuration's `remoteImages`, also one from a local file: the other side of the
/// conversation wrote its address. The host can refuse single files besides. Without `allowsLocalImage` it refuses none.
@_spi(ChatViewHost) public struct ChatPicturePolicy: Equatable {
    public var remoteImages: ChatConfiguration.RemoteImages = .automatic
    public var allowsLocalImage: (@MainActor (URL) -> Bool)?

    public init(remoteImages: ChatConfiguration.RemoteImages = .automatic, allowsLocalImage: (@MainActor (URL) -> Bool)? = nil) {
        self.remoteImages = remoteImages
        self.allowsLocalImage = allowsLocalImage
    }

    @MainActor
    public func mode(for url: URL) -> RichTextRemoteImages {
        if RichTextURLPolicy.isLocalImage(url) {
            return allowsLocalImage?(url) == false ? .never : remoteImages.richText
        }
        return RichTextURLPolicy.isRemoteImage(url) ? remoteImages.richText : .automatic
    }

    /// The host's closure is not compared: it cannot be, and it asks the host's rule of the moment.
    public static func == (left: Self, right: Self) -> Bool {
        left.remoteImages == right.remoteImages
    }
}

#if canImport(AsyncImageCache)
extension ChatPicturePolicy {
    /// Whether the picture shows without a click: it may load, or it is in the cache, which sends nothing. A local file
    /// under `.never` does not show from the cache either, as in RichText.
    @MainActor
    public func showsAtOnce(_ url: URL) -> Bool {
        switch mode(for: url) {
        case .automatic: true
        case .never where RichTextURLPolicy.isLocalImage(url): false
        case .onClick, .never: ImageStore.shared.cachedOriginalBytes(for: url) != nil
        }
    }
}
#endif
