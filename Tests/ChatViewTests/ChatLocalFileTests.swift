// Tests/ChatViewTests/ChatLocalFileTests.swift
//
// The host's say about local files: a picture it refuses does not show from the cache, and the sound of a voice message it
// refuses does not play. Without its callbacks both work.

#if canImport(AVFoundation)
import XCTest
import AsyncImageCache
@_spi(ChatViewHost) @testable import ChatView

@MainActor
final class ChatLocalFileTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testARefusedPictureDoesNotShowFromTheCache() async throws {
        let url = folder.appendingPathComponent("a.png")
        try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=")!.write(to: url)
        XCTAssertFalse(ChatPicturePolicy(remoteImages: .onClick).showsAtOnce(url))
        let loaded = expectation(description: "loaded")
        ImageStore.shared.load(ImageRequest(url: url, targetWidth: 10)) { _ in loaded.fulfill() }
        await fulfillment(of: [loaded], timeout: 5)
        XCTAssertNotNil(ImageStore.shared.cachedOriginalBytes(for: url))

        XCTAssertTrue(ChatPicturePolicy(remoteImages: .automatic).showsAtOnce(url), "without a callback nothing is refused")
        XCTAssertTrue(ChatPicturePolicy(remoteImages: .onClick).showsAtOnce(url), "waiting for a click is no refusal")
        XCTAssertFalse(ChatPicturePolicy(remoteImages: .automatic) { _ in false }.showsAtOnce(url))
        XCTAssertFalse(ChatPicturePolicy(remoteImages: .never).showsAtOnce(url))
    }

    func testAVoiceMessagePlaysUnlessTheHostRefusesItsFile() throws {
        let url = folder.appendingPathComponent("voice.wav")
        try silence().write(to: url)
        let audio = ChatAudioController()
        audio.toggle(id: "a", url: url)
        XCTAssertEqual(audio.playingID, "a", "without a callback nothing is refused")
        XCTAssertNil(audio.failedID)

        var asked: [URL] = []
        audio.toggle(id: "b", url: url) { asked.append($0); return false }
        XCTAssertEqual(asked, [url])
        XCTAssertNil(audio.playingID, "the one before stops")
        XCTAssertEqual(audio.failedID, "b")

        audio.toggle(id: "b", url: url) { _ in true }
        XCTAssertEqual(audio.playingID, "b")
        XCTAssertNil(audio.failedID)
        audio.toggle(id: "b", url: url) { _ in XCTFail("stopping asks nothing"); return false }
        XCTAssertNil(audio.playingID)
        XCTAssertNil(audio.failedID)

        audio.toggle(id: "c", url: URL(string: "https://example.invalid/v.wav")) { _ in XCTFail("not a local file"); return true }
        XCTAssertEqual(audio.failedID, "c")
    }

    /// A second of silence: WAV, 8000 samples of 16 bits.
    private func silence() -> Data {
        func bytes(_ value: Int, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(value >> (8 * $0) & 255) } }
        let size = 16000
        let header = Array("RIFF".utf8) + bytes(36 + size, 4) + Array("WAVEfmt ".utf8) + bytes(16, 4) + bytes(1, 2) + bytes(1, 2)
            + bytes(8000, 4) + bytes(16000, 4) + bytes(2, 2) + bytes(16, 2) + Array("data".utf8) + bytes(size, 4)
        return Data(header) + Data(count: size)
    }
}
#endif
