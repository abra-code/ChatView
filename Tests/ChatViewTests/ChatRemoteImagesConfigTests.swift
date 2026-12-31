// Tests/ChatViewTests/ChatRemoteImagesConfigTests.swift
//
// The remoteImages setting: when images in message Markdown are fetched from the network. The default keeps
// the old behavior (automatic); "on-click" and "never" are what a host sets for a model or an agent, whose
// Markdown can use an image URL to send data out, and an unrecognized value fails closed to on-click. What
// each policy does to a rendered image is RichText's to test (RichTextRemoteImagesTests); here, that the
// setting parses, defaults and maps onto it.

import XCTest
import RichText
@_spi(ChatViewHost) @testable import ChatView

private final class RemoteImagesLogger: ChatLogger, @unchecked Sendable {
    private let lock = NSLock()
    private var logged: [(String, ChatLogLevel)] = []

    var messages: [(String, ChatLogLevel)] {
        lock.lock()
        defer { lock.unlock() }
        return logged
    }

    func log(_ message: String, _ level: ChatLogLevel) {
        lock.lock()
        logged.append((message, level))
        lock.unlock()
    }
}

final class ChatRemoteImagesConfigTests: XCTestCase {

    private func config(_ properties: [String: Any], logger: RemoteImagesLogger = RemoteImagesLogger()) -> ChatConfiguration {
        ChatConfiguration(dictionary: properties, logger: logger)
    }

    func testTheDefaultIsAutomatic() {
        XCTAssertEqual(config([:]).remoteImages, .automatic, "an existing document keeps fetching as before")
        XCTAssertEqual(ChatConfiguration().remoteImages, .automatic, "and so does a programmatic host")
    }

    func testEachValueParses() {
        XCTAssertEqual(config(["remoteImages": "automatic"]).remoteImages, .automatic)
        XCTAssertEqual(config(["remoteImages": "on-click"]).remoteImages, .onClick)
        XCTAssertEqual(config(["remoteImages": "never"]).remoteImages, .never)
    }

    func testAnUnknownValueFailsClosedAndSaysSo() {
        // Whoever set the key meant to restrict fetching; a typo must not turn the protection off.
        let logger = RemoteImagesLogger()
        XCTAssertEqual(config(["remoteImages": "onClick"], logger: logger).remoteImages, .onClick)
        XCTAssertEqual(logger.messages.count, 1)
        XCTAssertEqual(logger.messages.first?.1, .warning)
        XCTAssertTrue(logger.messages.first?.0.contains("on-click") == true, "the warning names the accepted spelling")
        XCTAssertEqual(config(["remoteImages": "off"]).remoteImages, .onClick)
    }

    func testAWrongTypeFailsClosed() {
        XCTAssertEqual(config(["remoteImages": true]).remoteImages, .onClick)
        XCTAssertEqual(config(["remoteImages": false]).remoteImages, .onClick)
    }

    func testEachSettingMapsToTheRichTextPolicy() {
        XCTAssertEqual(ChatConfiguration.RemoteImages.automatic.richText, RichTextRemoteImages.automatic)
        XCTAssertEqual(ChatConfiguration.RemoteImages.onClick.richText, RichTextRemoteImages.onClick)
        XCTAssertEqual(ChatConfiguration.RemoteImages.never.richText, RichTextRemoteImages.never)
    }

    func testTheMemberwiseInitializerTakesIt() {
        XCTAssertEqual(ChatConfiguration(remoteImages: .onClick).remoteImages, .onClick)
    }

    // Local pictures follow the setting too, and a host can refuse single files.

    private let local = URL(string: "file:///tmp/a.png")!
    private let remote = URL(string: "https://example.test/a.png")!
    private let data = URL(string: "data:image/png;base64,AAAA")!

    @MainActor
    func testLocalPicturesFollowTheSettingWithoutARuleOfTheHost() {
        for setting in [ChatConfiguration.RemoteImages.automatic, .onClick, .never] {
            let policy = ChatPicturePolicy(remoteImages: setting)
            XCTAssertEqual(policy.mode(for: local), setting.richText)
            XCTAssertEqual(policy.mode(for: remote), setting.richText)
            XCTAssertEqual(policy.mode(for: data), .automatic, "a data: picture always shows")
        }
    }

    @MainActor
    func testTheHostCanRefuseAFileButNotAllowMoreThanTheSetting() {
        var asked: [URL] = []
        let refusing = ChatPicturePolicy(remoteImages: .automatic) { asked.append($0); return false }
        XCTAssertEqual(refusing.mode(for: local), .never)
        XCTAssertEqual(refusing.mode(for: remote), .automatic)
        XCTAssertEqual(asked, [local], "asked about local files only")
        XCTAssertEqual(ChatPicturePolicy(remoteImages: .onClick) { _ in true }.mode(for: local), .onClick)
        XCTAssertEqual(ChatPicturePolicy(remoteImages: .never) { _ in true }.mode(for: local), .never)
    }

    // The host can answer for single pictures from the web.

    @MainActor
    func testTheHostAnswersForSinglePicturesFromTheWeb() {
        let known = URL(string: "https://img.example.test/a.png")!
        var asked: [URL] = []
        let policy = ChatPicturePolicy(remoteImages: .onClick, remoteImageRule: { url in
            asked.append(url)
            return url.host == "img.example.test" ? .automatic : url.host == "bad.example.test" ? .never : nil
        })
        XCTAssertEqual(policy.mode(for: known), .automatic)
        XCTAssertTrue(policy.showsAtOnce(known))
        XCTAssertEqual(policy.mode(for: URL(string: "https://bad.example.test/a.png")!), .never)
        XCTAssertEqual(policy.mode(for: remote), .onClick, "no answer leaves the picture to the setting")
        XCTAssertEqual(policy.mode(for: local), .onClick, "a file is not its business")
        XCTAssertEqual(policy.mode(for: data), .automatic)
        XCTAssertEqual(asked.count, 4, "asked about pictures from the web only (one of them twice)")
        XCTAssertNil(ChatPicturePolicy(remoteImages: .never).remoteMode(for: known))
        XCTAssertFalse(ChatPicturePolicy(remoteAvatars: .never, remoteImageRule: { _ in .automatic })
            .showsAvatar(URL(string: "https://example.test/avatar-\(UUID().uuidString).png")!), "avatars do not ask it")
    }

    // Avatars have a setting of their own.

    func testAvatarsLoadByDefaultAndAnUnknownValueMeansNever() {
        XCTAssertEqual(config([:]).remoteAvatars, .automatic)
        XCTAssertEqual(ChatConfiguration().remoteAvatars, .automatic)
        XCTAssertEqual(config(["remoteAvatars": "automatic"]).remoteAvatars, .automatic)
        XCTAssertEqual(config(["remoteAvatars": "never"]).remoteAvatars, .never)
        XCTAssertEqual(config(["remoteImages": "never"]).remoteAvatars, .automatic, "the two settings do not follow each other")

        let logger = RemoteImagesLogger()
        XCTAssertEqual(config(["remoteAvatars": "on-click"], logger: logger).remoteAvatars, .never, "there is nothing to click")
        XCTAssertEqual(config(["remoteAvatars": false], logger: logger).remoteAvatars, .never)
        XCTAssertEqual(logger.messages.count, 2)
        XCTAssertTrue(logger.messages.allSatisfy { $0.0.contains("remoteAvatars") && $0.1 == .warning })
    }

    @MainActor
    func testAnAvatarDoesNotFollowTheRuleForThePicturesOfAMessage() {
        let uncached = URL(string: "https://example.test/avatar-\(UUID().uuidString).png")!
        for setting in [ChatConfiguration.RemoteImages.automatic, .onClick, .never] {
            XCTAssertTrue(ChatPicturePolicy(remoteImages: setting).showsAvatar(uncached))
            XCTAssertFalse(ChatPicturePolicy(remoteImages: setting, remoteAvatars: .never).showsAvatar(uncached))
            XCTAssertTrue(ChatPicturePolicy(remoteImages: setting, remoteAvatars: .never).showsAvatar(data), "a data: picture always shows")
        }
        XCTAssertTrue(ChatPicturePolicy(remoteImages: .never).showsAvatar(local))
        XCTAssertFalse(ChatPicturePolicy(remoteAvatars: .never).showsAvatar(local))
        XCTAssertFalse(ChatPicturePolicy { _ in false }.showsAvatar(local), "a host's refusal of a file holds for an avatar too")
        XCTAssertTrue(ChatPicturePolicy { _ in false }.showsAvatar(uncached), "the host is asked about files only")
        XCTAssertNotEqual(ChatPicturePolicy(), ChatPicturePolicy(remoteAvatars: .never))
    }

    @MainActor
    func testAFileOnAnotherComputerIsNeverAnAvatar() {
        // Only Windows counts such a file as remote; elsewhere the address names a local path.
        let shared = URL(string: "file://server/share/avatar.png")!
        if RichTextURLPolicy.isRemoteImage(shared) {
            XCTAssertFalse(ChatPicturePolicy().showsAvatar(shared))
            XCTAssertFalse(ChatPicturePolicy { _ in true }.showsAvatar(shared), "the host's yes for a file does not change it")
        } else {
            XCTAssertTrue(ChatPicturePolicy().showsAvatar(shared))
        }
    }
}
