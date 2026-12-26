// Tests/ChatViewTests/ChatHostValueTests.swift
//
// Reading a host's untyped values. ChatHostValue is what the store uses; ChatPlainHostValue is its form outside
// Apple platforms, run here on plain Swift values and compared with Foundation.

import XCTest
@_spi(ChatViewHost) @testable import ChatView

private final class WarningLogger: ChatLogger, @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var warnings: [String] {
        lock.withLock { lines }
    }

    func log(_ message: String, _ level: ChatLogLevel) {
        if level == .warning {
            lock.withLock { lines.append(message) }
        }
    }
}

final class ChatHostValueTests: XCTestCase {

    private struct Sample: Decodable, Equatable {
        var count: Int?
        var ratio: Double?
        var isOn: Bool?
        var name: String?
        var parts: [Int?]?
    }

    private let null = Optional<Int>.none as Any
    private let object: [String: Any] = ["count": 3.0, "ratio": 1, "isOn": true, "name": "\u{e9} \"/\"", "parts": [1, Optional<Int>.none as Any, UInt8(3)]]
    private let expected = Sample(count: 3, ratio: 1, isOn: true, name: "\u{e9} \"/\"", parts: [1, nil, 3])

    func testDecodesTextDataAndDictionary() {
        let text = #"{"count": 3.0, "ratio": 1, "isOn": true, "name": "\u00e9 \"/\"", "parts": [1, null, 3]}"#
        XCTAssertEqual(ChatHostValue.decode(Sample.self, from: text), expected)
        XCTAssertEqual(ChatHostValue.decode(Sample.self, from: Data(text.utf8)), expected)
        XCTAssertEqual(ChatHostValue.decode(Sample.self, from: object), expected)
        for value in [nil, 5, "", "[1]", Data(), ["count": true], [1]] as [Any?] {
            XCTAssertNil(ChatHostValue.decode(Sample.self, from: value), "\(String(describing: value))")
        }
    }

    func testObject() throws {
        let keys = ["prime"]
        for value in [#"{"prime": "defer", "items": []}"#, Data(#"{"prime": "defer"}"#.utf8), ["prime": "defer"]] as [Any] {
            XCTAssertEqual(try XCTUnwrap(ChatHostValue.object(from: value, keys: keys))["prime"] as? String, "defer")
        }
        for value in [nil, 5, "", "[]", "null", [1]] as [Any?] {
            XCTAssertNil(ChatHostValue.object(from: value, keys: keys), "\(String(describing: value))")
        }
    }

    // MARK: JSON messages

    /// Both forms, as closures, so each check runs on the platform's own and on the plain one.
    private let writers: [(Any, ChatHostValue.JSONStyle) -> Data?] = [
        { ChatHostValue.json($0, $1) }, { ChatPlainHostValue.json($0, $1) },
    ]
    private let parsers: [(Data) -> Any?] = [{ ChatHostValue.parse($0) }, { ChatPlainHostValue.parse($0) }]

    func testJSONStyles() throws {
        let message: [String: Any] = ["method": "session/new"]
        for write in writers {
            func text(_ value: Any, _ style: ChatHostValue.JSONStyle) throws -> String {
                String(decoding: try XCTUnwrap(write(value, style)), as: UTF8.self)
            }
            XCTAssertEqual(try text(message, .compact), #"{"method":"session\/new"}"#)
            XCTAssertEqual(try text(message, .plainSlashes), #"{"method":"session/new"}"#)
            XCTAssertEqual(try text(["b": "/", "a": 1] as [String: Any], .sortedKeys), #"{"a":1,"b":"/"}"#)
            XCTAssertEqual(try text([1, true, "a", null] as [Any], .compact), #"[1,true,"a",null]"#)
            // The spacing around ":" is the platform's.
            let lines = try text(["b": 1, "a": "x/y"] as [String: Any], .readable)
                .split(separator: "\n").map { $0.filter { $0 != " " } }
            XCTAssertEqual(lines, ["{", #""a":"x/y","#, #""b":1"#, "}"])
        }
    }

    func testJSONIsOnlyWrittenForArraysAndDictionaries() {
        for write in writers {
            for value in ["a", 1, true, null, ["a": Double.nan], [Date(timeIntervalSince1970: 0)]] as [Any] {
                XCTAssertNil(write(value, .compact), "\(value)")
            }
        }
    }

    func testParse() throws {
        for parse in parsers {
            let object = try XCTUnwrap(parse(Data(#"{"id": 7, "result": {"turns": [1, 2.5], "none": null}}"#.utf8)) as? [String: Any])
            XCTAssertEqual(object["id"] as? Int, 7)
            let result = try XCTUnwrap(object["result"] as? [String: Any])
            XCTAssertEqual((result["turns"] as? [Any])?.map { ChatHostValue.double($0) }, [1, 2.5])
            XCTAssertEqual(result["none"].map { ChatHostValue.isNull($0) || ChatPlainHostValue.isNull($0) }, true)
            XCTAssertEqual((parse(Data(#"[{"a": 1}]"#.utf8)) as? [[String: Any]])?.count, 1)
            for text in ["", "5", #""a""#, "null", "{", "{} {}"] {
                XCTAssertNil(parse(Data(text.utf8)), text)
            }
        }
    }

    /// The message ids, sequence numbers and flags of the transports are read this way, and give the same everywhere.
    func testWholeNumbersAndFlagsOfAMessage() throws {
        let text = #"{"values": [0, 1, -7, 1.0, 1.5, 9007199254740993, 9223372036854775807, 1e30, true, false, "1", null, []]}"#
        let numbers: [Int?] = [0, 1, -7, 1, nil, 9007199254740993, .max, nil, 1, 0, nil, nil, nil]
        let flags: [Bool?] = [false, true, nil, true, nil, nil, nil, nil, true, false, nil, nil, nil]
        let values = try XCTUnwrap((ChatHostValue.parse(Data(text.utf8)) as? [String: Any])?["values"] as? [Any])
        XCTAssertEqual(values.map { ChatHostValue.wholeNumber($0) }, numbers)
        XCTAssertEqual(values.map { ChatHostValue.flag($0) }, flags)
        let plain = try XCTUnwrap((ChatPlainHostValue.parse(Data(text.utf8)) as? [String: Any])?["values"] as? [Any])
        XCTAssertEqual(plain.map { ChatPlainHostValue.wholeNumber($0) }, numbers)
        XCTAssertEqual(plain.map { ChatPlainHostValue.flag($0) }, flags)
        XCTAssertNil(ChatHostValue.wholeNumber(nil))
    }

    // MARK: Values JSON cannot hold

    /// On Apple platforms JSONSerialization raises an exception for these, which ends the app if nothing asks first.
    private let unwritable: [Any] = [Double.nan, Double.infinity, Date(timeIntervalSince1970: 0), [1: 2]]

    func testUnwritableValuesAreRefused() {
        for value in unwritable {
            XCTAssertNil(ChatHostValue.decode(Sample.self, from: ["count": 1, "other": value]), "\(value)")
            XCTAssertNil(ChatHostValue.decode(Sample.self, from: ["count": 1, "other": [["inside": value]]]), "\(value)")
        }
    }

    @MainActor
    func testUnwritableChannelValuesAreIgnoredWithAWarning() {
        for value in unwritable {
            let logger = WarningLogger()
            let store = ChatStore(config: ChatConfiguration(dictionary: [:], logger: logger), logger: logger)
            store.reconcileAppendedItem(["type": "message", "message": ["id": "m1", "role": "agent", "text": "kept"]] as [String: Any])
            XCTAssertEqual(logger.warnings, [])

            let message: [String: Any] = ["type": "message", "message": ["id": "m2", "role": "agent", "text": "hi", "other": value] as [String: Any]]
            store.reconcileRestoredContent(["version": 1, "items": [message]] as [String: Any])
            XCTAssertEqual(logger.warnings.count, 1, "content: \(value)")
            store.reconcileAppendedItem(message)
            XCTAssertEqual(logger.warnings.count, 2, "append: \(value)")
            store.reconcileLeadItems([message])
            XCTAssertEqual(logger.warnings.count, 3, "lead: \(value)")
            XCTAssertEqual(store.items.map(\.id), ["m1"], "\(value)")
        }
    }

    // MARK: Outside Apple platforms

    /// `levels` arrays or dictionaries inside each other.
    private func nested(_ levels: Int, inArrays: Bool) -> Any {
        (0..<levels).reduce(1 as Any) { value, _ in inArrays ? [value] as Any : ["a": value] as Any }
    }

    func testPlainNestingHasALimit() throws {
        let limit = ChatPlainHostValue.maximumDepth
        for inArrays in [true, false] {
            // The outer dictionary is a level too.
            let deepest = ["k": nested(limit - 1, inArrays: inArrays)], tooDeep = ["k": nested(limit, inArrays: inArrays)]
            XCTAssertNotNil(ChatPlainHostValue.json(deepest))
            XCTAssertNil(ChatPlainHostValue.json(tooDeep))
            XCTAssertNotNil(ChatPlainHostValue.object(parsing: try JSONEncoder().encode(Tree(deepest)), keys: ["k"]))
            XCTAssertNil(ChatPlainHostValue.object(parsing: try JSONEncoder().encode(Tree(tooDeep)), keys: ["k"]))
        }
    }

    /// Writes nested values without a limit.
    private struct Tree: Encodable {
        let value: Any

        init(_ value: Any) {
            self.value = value
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            if let object = value as? [String: Any] {
                try container.encode(object.mapValues(Tree.init))
            } else if let items = value as? [Any] {
                try container.encode(items.map(Tree.init))
            } else {
                try container.encode(1)
            }
        }
    }

    func testPlainDictionaryToJSON() throws {
        let data = try XCTUnwrap(ChatPlainHostValue.json(object))
        XCTAssertEqual(try JSONDecoder().decode(Sample.self, from: data), expected)
        struct Unknown {}
        for value in [Double.nan, Double.infinity, Date(), Unknown(), [1: 2]] as [Any] {
            XCTAssertNil(ChatPlainHostValue.json(["nested": [value]]), "\(value)")
        }
    }

    func testPlainObjectFromText() throws {
        let text = #"{"skipped": [1], "a": {"n": 1.0, "x": 1.5, "s": "t", "b": false, "z": null, "l": [2]}, "big": 9007199254740993}"#
        let read = try XCTUnwrap(ChatPlainHostValue.object(parsing: Data(text.utf8), keys: ["a", "big", "missing"]))
        XCTAssertEqual(Set(read.keys), ["a", "big"])
        XCTAssertEqual(read["big"] as? Int, 9_007_199_254_740_993)
        let inner = try XCTUnwrap(read["a"] as? [String: Any])
        XCTAssertTrue(inner["n"] is Int, "a whole number is an Int, as NSNumber 1.0 reads as one")
        XCTAssertTrue(ChatPlainHostValue.isEqual(inner, ["n": 1, "x": 1.5, "s": "t", "b": false, "z": null, "l": [2]]))
        XCTAssertNil(ChatPlainHostValue.object(parsing: Data("[1]".utf8), keys: ["a"]))
        XCTAssertNil(ChatPlainHostValue.object(parsing: Data("{".utf8), keys: ["a"]))
    }

    func testPlainFlag() {
        for value in [true, 1, 1.0] as [Any] {
            XCTAssertEqual(ChatPlainHostValue.flag(value), true)
        }
        for value in [false, 0, 0.0] as [Any] {
            XCTAssertEqual(ChatPlainHostValue.flag(value), false)
        }
        for value in [2, 0.5, Double.nan, "true", null, [true]] as [Any] {
            XCTAssertNil(ChatPlainHostValue.flag(value), "\(value)")
        }
    }

    func testPlainNull() {
        struct HostNull: CustomStringConvertible {
            let description = "<null>"
        }
        XCTAssertTrue(ChatPlainHostValue.isNull(null))
        XCTAssertTrue(ChatPlainHostValue.isNull(HostNull()))
        XCTAssertTrue(ChatPlainHostValue.isNull(Optional<Int?>.some(nil) as Any), "a nil Optional wrapped twice")
        XCTAssertTrue(ChatPlainHostValue.isNull(Optional<Any>.some(null) as Any), "a nil Optional in an Any?")
        for value in ["<null>", 0, false, [HostNull()], [String: Any](), Optional(1) as Any] as [Any] {
            XCTAssertFalse(ChatPlainHostValue.isNull(value), "\(value)")
        }
    }

    #if canImport(Darwin)
    /// Every kind of number a Swift host can hand over, with the edges of each.
    private let numbers: [Any] = [
        true, false, 0, 1, -1, 2, Int.max, Int.min, (1 << 53) + 1, UInt64.max, UInt8(1), Int32(-7), Int8.min,
        0.0, -0.0, 1.0, 0.1, 3.9, -3.9, 1e19, -1e19, 1e300, Double(1 << 53), Double.nan, Double.infinity, -Double.infinity,
        Float(0.1), Float(1), CGFloat(2.5),
    ]

    func testAppleReadsNSNumberAsBefore() {
        for value in [NSNumber(value: true), NSNumber(value: 1), NSNumber(value: 1.0)] {
            XCTAssertEqual(ChatHostValue.flag(value), true)
            XCTAssertEqual(ChatHostValue.int(value), 1)
        }
        XCTAssertNil(ChatHostValue.flag(1), "a Swift Int is not a Bool")
        XCTAssertNil(ChatHostValue.flag(NSNumber(value: 2)))
        XCTAssertEqual(ChatHostValue.int(NSNumber(value: 3.9)), 3)
        XCTAssertTrue(ChatHostValue.isNull(NSNull()))
        XCTAssertEqual(ChatHostValue.decode(Sample.self, from: ["name": NSNull(), "count": NSNumber(value: 4)]), Sample(count: 4))
    }

    func testPlainNumbersMatchNSNumber() {
        for value in numbers {
            XCTAssertEqual(ChatPlainHostValue.int(value), ChatHostValue.int(value), "\(type(of: value)) \(value)")
            XCTAssertEqual(ChatPlainHostValue.double(value)?.bitPattern, ChatHostValue.double(value)?.bitPattern, "\(type(of: value)) \(value)")
        }
        XCTAssertNil(ChatPlainHostValue.int("1"))
        XCTAssertNil(ChatPlainHostValue.double(null))
    }

    func testPlainEqualityMatchesNSDictionary() {
        let others: [Any] = ["", "a", "1", "\u{e9}", "e\u{301}", NSNull(), [Any](), [String: Any](), [1, 2], [1.0, 2], [2, 1], ["a": 1],
                             ["a": true], ["a": [1, NSNull()]], ["b": 1], Data([1]), Date(timeIntervalSince1970: 0),
                             Optional<Int?>.some(nil) as Any, Optional<Any>.some(null) as Any, Optional<Int?>.some(1) as Any]
        let values = numbers + others
        for first in values {
            for second in values {
                XCTAssertEqual(ChatPlainHostValue.isEqual(["k": first], ["k": second]), ChatHostValue.isEqual(["k": first], ["k": second]),
                               "\(type(of: first)) \(first), \(type(of: second)) \(second)")
            }
        }
        XCTAssertFalse(ChatPlainHostValue.isEqual(["a": 1], ["a": 1, "b": 2]))
        XCTAssertFalse(ChatPlainHostValue.isEqual(["a": 1], ["b": 1]))
    }
    #endif
}
