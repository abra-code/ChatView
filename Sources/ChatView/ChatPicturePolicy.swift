// Sources/ChatView/ChatPicturePolicy.swift
//
// When the pictures of a chat load: those in Markdown and those that are messages of their own, and avatars by a rule
// of their own.

import AsyncImageCache
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import RichText

/// Every picture of a message follows the configuration's `remoteImages`, also one from a local file: the other side of
/// the conversation wrote its address. The host can refuse single files besides, those on another computer too. Without
/// `allowsLocalImage` it refuses none. An avatar follows `remoteAvatars` instead, and the host's refusal of a file.
@_spi(ChatViewHost) public struct ChatPicturePolicy: Equatable {
    public var remoteImages: ChatConfiguration.RemoteImages = .automatic
    public var remoteAvatars: ChatConfiguration.RemoteAvatars = .automatic
    /// The host's answer for single pictures from the web, in the place of `remoteImages`; nil leaves one to it.
    public var remoteImageRule: (@MainActor (URL) -> ChatConfiguration.RemoteImages?)?
    public var allowsLocalImage: (@MainActor (URL) -> Bool)?

    public init(remoteImages: ChatConfiguration.RemoteImages = .automatic,
                remoteAvatars: ChatConfiguration.RemoteAvatars = .automatic,
                allowsLocalImage: (@MainActor (URL) -> Bool)? = nil,
                remoteImageRule: (@MainActor (URL) -> ChatConfiguration.RemoteImages?)? = nil) {
        self.remoteImages = remoteImages
        self.remoteAvatars = remoteAvatars
        self.remoteImageRule = remoteImageRule
        self.allowsLocalImage = allowsLocalImage
    }

    @MainActor
    public func mode(for url: URL) -> RichTextRemoteImages {
        if Self.namesFile(url) {
            return allowsLocalImage?(url) == false ? .never : remoteImages.richText
        }
        return RichTextURLPolicy.isRemoteImage(url) ? remoteMode(for: url) ?? remoteImages.richText : .automatic
    }

    /// The host's answer for one picture from the web, as RichText's rule for single remote images wants it. The host is not
    /// asked about a file: on Windows RichText counts one on another computer as remote.
    @MainActor
    public func remoteMode(for url: URL) -> RichTextRemoteImages? {
        Self.namesFile(url) ? nil : remoteImageRule?(url)?.richText
    }

    /// The host's closures are not compared: they cannot be, and they ask the host's rules of the moment.
    public static func == (left: Self, right: Self) -> Bool {
        left.remoteImages == right.remoteImages && left.remoteAvatars == right.remoteAvatars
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

    /// Whether an avatar's picture shows. `remoteImages` is not asked: an avatar has no placeholder to click. A file
    /// shows where avatars load and the host does not refuse it. Under `never` a picture from the web still shows from
    /// the cache, which sends nothing; a file does not, as for the pictures of a message. A file that RichText counts
    /// as remote (on Windows, one on another computer) is never an avatar: opening it signs the user in to that
    /// computer, and there is no click to ask with.
    @MainActor
    public func showsAvatar(_ url: URL) -> Bool {
        if Self.namesFile(url) {
            guard !RichTextURLPolicy.isRemoteImage(url) else { return false }
            return remoteAvatars == .automatic && allowsLocalImage?(url) != false
        }
        guard RichTextURLPolicy.isRemoteImage(url) else { return true }
        return remoteAvatars == .automatic || ImageStore.shared.cachedOriginalBytes(for: url) != nil
    }

    private static func namesFile(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "file"
    }
}
