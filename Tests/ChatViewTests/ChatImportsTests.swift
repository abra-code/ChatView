// Tests/ChatViewTests/ChatImportsTests.swift
//
// Full Foundation stays out of the builds for Linux and Windows. One import of it links it whole, with 30 MB of Unicode
// data, and nothing else would show it.

#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import XCTest

final class ChatImportsTests: XCTestCase {
    func testFoundationIsImportedForAppleOnly() throws {
        var folder = #filePath
        for _ in 0..<3 {
            folder = String(folder[..<(try XCTUnwrap(folder.lastIndex { $0 == "/" || $0 == "\\" }))])
        }
        var seen = 0
        // The rest of Sources is for macOS.
        for target in ["ChatView", "ACP", "OpenAI", "Network"] {
            let root = "\(folder)/Sources/\(target)"
            for path in try FileManager.default.subpathsOfDirectory(atPath: root) where path.hasSuffix(".swift") {
                seen += 1
                let text = String(decoding: try XCTUnwrap(FileManager.default.contents(atPath: "\(root)/\(path)")), as: UTF8.self)
                for line in Self.unguarded(text) {
                    XCTFail("\(target)/\(path) has \"\(line)\" for every system")
                }
            }
        }
        XCTAssertGreaterThan(seen, 40)
    }

    func testAnUnguardedImportIsFound() {
        XCTAssertEqual(Self.unguarded("import Dispatch\nimport Foundation\n"), ["import Foundation"])
        XCTAssertEqual(Self.unguarded("#if canImport(Combine)\nimport Combine\n#endif\r\nimport FoundationNetworking"), ["import FoundationNetworking"])
        XCTAssertEqual(Self.unguarded("#if os(Linux)\nimport Foundation\n#endif"), ["import Foundation"])
        XCTAssertEqual(Self.unguarded("#if canImport(FoundationEssentials)\nimport FoundationEssentials\n#else\nimport Foundation\n#endif"), [])
        XCTAssertEqual(Self.unguarded("#if canImport(Darwin)\n// For Apple.\nimport Foundation\n#endif"), [])
    }

    /// The imports of a part of Foundation that is not FoundationEssentials, unless the nearest condition over it makes
    /// it one for Apple.
    private static func unguarded(_ text: String) -> [String] {
        let forApple = ["#if canImport(Darwin)", "#if os(macOS)"]
        var conditions: [String] = []
        var found: [String] = []
        for line in text.split(whereSeparator: \.isNewline).map(String.init) {
            if line.hasPrefix("#if") {
                conditions.append(line)
            } else if line == "#endif" {
                _ = conditions.popLast()
            } else if line == "#else", let last = conditions.popLast() {
                conditions.append(last == "#if canImport(FoundationEssentials)" ? forApple[0] : "#else")
            } else if line.hasPrefix("import Foundation"), line != "import FoundationEssentials",
                      !conditions.contains(where: forApple.contains) {
                found.append(line)
            }
        }
        return found
    }
}
