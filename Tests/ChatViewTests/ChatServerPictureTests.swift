// Tests/ChatViewTests/ChatServerPictureTests.swift
//
// A picture whose address is a file on another computer. Windows connects to that computer as soon as anything asks about
// the file.

#if os(Windows)
import AsyncImageCache
import FoundationEssentials
import XCTest
@testable @_spi(ChatViewHost) import ChatView

@MainActor
final class ChatServerPictureTests: XCTestCase {
    /// The cache reads the date of a file, which connects to its computer. So the policy does not ask it before a click.
    func testTheCacheIsNotAskedAboutAFileOnAnotherComputer() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).png")
        try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        // This computer's file, by a path of the kind that can name another computer.
        let url = try XCTUnwrap(URL(string: "file:////." + file.path(percentEncoded: true)))
        let loaded = expectation(description: "loaded")
        ImageStore.shared.load(ImageRequest(url: url, targetWidth: 10)) { _ in loaded.fulfill() }
        await fulfillment(of: [loaded], timeout: 10)
        XCTAssertNotNil(ImageStore.shared.cachedOriginalBytes(for: url), "it is in the cache: \(url)")
        XCTAssertFalse(ChatPicturePolicy(remoteImages: .onClick).showsAtOnce(url))
        XCTAssertFalse(ChatPicturePolicy(remoteImages: .never).showsAtOnce(url))
    }
}
#endif
