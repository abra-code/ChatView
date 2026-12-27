// Sources/ChatView/ChatPicturePolicy.swift
//
// When the pictures of a chat load: those in Markdown, those that are messages of their own, and avatars.

import AsyncImageCache
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import RichText

/// Every picture follows the configuration's `remoteImages`, also one from a local file: the other side of the
/// conversation wrote its address. The host can refuse single files besides, those on another computer too. Without
/// `allowsLocalImage` it refuses none.
@_spi(ChatViewHost) public struct ChatPicturePolicy: Equatable {
    public var remoteImages: ChatConfiguration.RemoteImages = .automatic
    public var allowsLocalImage: (@MainActor (URL) -> Bool)?

    public init(remoteImages: ChatConfiguration.RemoteImages = .automatic, allowsLocalImage: (@MainActor (URL) -> Bool)? = nil) {
        self.remoteImages = remoteImages
        self.allowsLocalImage = allowsLocalImage
    }

    @MainActor
    public func mode(for url: URL) -> RichTextRemoteImages {
        if Self.namesFile(url) {
            return allowsLocalImage?(url) == false ? .never : remoteImages.richText
        }
        return RichTextURLPolicy.isRemoteImage(url) ? remoteImages.richText : .automatic
    }

    /// The host's closure is not compared: it cannot be, and it asks the host's rule of the moment.
    public static func == (left: Self, right: Self) -> Bool {
        left.remoteImages == right.remoteImages
    }
}

extension ChatPicturePolicy {
    /// Whether the picture shows without a click: it may load, or it is in the cache, which sends nothing. A local file
    /// under `.never` does not show from the cache either, as in RichText. The cache is not asked about a file that RichText
    /// counts as remote (on Windows, one on another computer): it reads the file's date, which connects to that computer.
    @MainActor
    public func showsAtOnce(_ url: URL) -> Bool {
        switch mode(for: url) {
        case .automatic: true
        case .never where Self.namesFile(url): false
        case .onClick where Self.namesFile(url) && RichTextURLPolicy.isRemoteImage(url): false
        case .onClick, .never: ImageStore.shared.cachedOriginalBytes(for: url) != nil
        }
    }

    private static func namesFile(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "file"
    }
}
