// Tests/ChatViewTests/ChatObservationTests.swift
//
// The store's change reporting: the stand-ins used where there is no Combine (tested on every platform), and
// what must stay true on Apple platforms, where the store is an ObservableObject with @Published properties.

import Foundation
import Observation
import XCTest
#if canImport(Combine)
import Combine
#endif
@_spi(ChatViewHost) @testable import ChatView

@MainActor
final class ChatObservationTests: XCTestCase {

    // MARK: - The stand-in for ObservableObject and @Published

    private struct Find: Equatable {
        var query = ""
        var current = 0
    }

    /// Main-actor isolated like the store: a nested class does not take the test class's isolation.
    @MainActor
    private final class Model: ChatObservableObject {
        @ChatPublished private(set) var items: [String] = [] {
            didSet { previousCounts.append(oldValue.count) }
        }
        @ChatPublished var draft = ""
        @ChatPublished var usage: Int?
        @ChatPublished var find = Find()
        var previousCounts: [Int] = []

        func append(_ item: String) {
            items.append(item)
        }
    }

    private final class Recorder {
        var values: [String] = []
    }

    /// Tracks `read` once and records what `value` gives at the moment the change is reported.
    private func track(_ recorder: Recorder, value: @escaping @MainActor () -> String, read: () -> Void) {
        nonisolated(unsafe) let recorder = recorder
        withObservationTracking(read) {
            MainActor.assumeIsolated { recorder.values.append(value()) }
        }
    }

    func testAChangeIsReportedBeforeTheNewValueIsStored() {
        let model = Model()
        let recorder = Recorder()
        model.draft = "old"
        track(recorder, value: { model.draft }, read: { _ = model.draft })
        model.draft = "new"
        XCTAssertEqual(recorder.values, ["old"])
        XCTAssertEqual(model.draft, "new")
    }

    func testAChangeInPlaceIsReportedAndRunsDidSet() {
        let model = Model()
        let recorder = Recorder()
        track(recorder, value: { "\(model.items.count)" }, read: { _ = model.items })
        model.append("a")
        XCTAssertEqual(recorder.values, ["0"])
        XCTAssertEqual(model.items, ["a"])
        model.append("b")
        XCTAssertEqual(model.previousCounts, [0, 1])
    }

    func testAChangeToAFieldOfAStructIsReported() {
        let model = Model()
        let recorder = Recorder()
        track(recorder, value: { model.find.query }, read: { _ = model.find.current })
        model.find.query = "word"
        XCTAssertEqual(recorder.values, [""])
        XCTAssertEqual(model.find, Find(query: "word", current: 0))
    }

    func testAChangeToAnotherPropertyIsNotReported() {
        let model = Model()
        let recorder = Recorder()
        track(recorder, value: { "changed" }, read: { _ = model.draft })
        model.usage = 1
        model.append("a")
        XCTAssertEqual(recorder.values, [])
        model.draft = "x"
        XCTAssertEqual(recorder.values, ["changed"])
    }

    func testTwoModelsAreTrackedApart() {
        let first = Model()
        let second = Model()
        let recorder = Recorder()
        track(recorder, value: { "first" }, read: { _ = first.draft })
        second.draft = "x"
        XCTAssertEqual(recorder.values, [])
        first.draft = "x"
        XCTAssertEqual(recorder.values, ["first"])
    }

    // MARK: - ChatObservation (AnyCancellable on Apple platforms, the stand-in elsewhere)

    func testAnObservationIsCancelledOnce() {
        var count = 0
        let observation = ChatObservation { count += 1 }
        observation.cancel()
        observation.cancel()
        XCTAssertEqual(count, 1)
    }

    func testAReleasedObservationIsCancelled() {
        var count = 0
        var observation: ChatObservation? = ChatObservation { count += 1 }
        XCTAssertNotNil(observation)
        observation = nil
        XCTAssertEqual(count, 1)
    }

    func testObservationsAreKeptInASetOrAnArray() {
        var cancelled: [String] = []
        var set: Set<ChatObservation> = []
        var array: [ChatObservation] = []
        ChatObservation { cancelled.append("set") }.store(in: &set)
        ChatObservation { cancelled.append("array") }.store(in: &array)
        XCTAssertEqual(set.count, 1)
        XCTAssertEqual(array.count, 1)
        XCTAssertNotEqual(set.first, array.first)
        XCTAssertEqual(cancelled, [])
        array.removeAll()
        XCTAssertEqual(cancelled, ["array"])
        set.removeAll()
        XCTAssertEqual(cancelled, ["array", "set"])
    }

    // MARK: - Apple platforms: Combine, as before

    #if canImport(Combine)
    /// A host written before ChatObservation existed: it names AnyCancellable and imports only Combine for it.
    private final class CombineHost: ChatContentSource {
        let states = CurrentValueSubject<[String: Any], Never>([:])
        var kept: Set<AnyCancellable> = []

        func observeChatContent(_ handler: @escaping (Any?) -> Void) -> AnyCancellable {
            states.sink { handler($0["content"]) }
        }
        func observeChatConfig(_ handler: @escaping (Any?) -> Void) -> AnyCancellable {
            states.sink { handler($0["config"]) }
        }
        func observeChatSearch(_ handler: @escaping (Any?) -> Void) -> AnyCancellable {
            states.sink { handler($0["search"]) }
        }
    }

    func testAHostThatReturnsAnyCancellableStillWorks() {
        let host = CombineHost()
        let source: any ChatContentSource = host
        var received: [String] = []
        source.observeChatSearch { received.append($0 as? String ?? "none") }.store(in: &host.kept)
        source.observeChatAppend { _ in }.store(in: &host.kept)   // the default channel
        host.states.send(["search": "word"])
        XCTAssertEqual(received, ["none", "word"])
    }

    func testTheStoreIsAnObservableObjectThatPublishesBeforeItChanges() {
        let store = ChatStore(config: ChatConfiguration(), logger: ConsoleChatLogger())
        var seenByObject: [String] = []
        var publishedValues: [String] = []
        let object = store.objectWillChange.sink { seenByObject.append(store.draft) }
        let property = store.$draft.dropFirst().sink { publishedValues.append("\($0), stored: \(store.draft)") }
        store.draft = "a"
        store.draft = "b"
        XCTAssertEqual(seenByObject, ["", "a"])
        XCTAssertEqual(publishedValues, ["a, stored: ", "b, stored: a"])
        object.cancel()
        property.cancel()
    }
    #endif
}
