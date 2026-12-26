// Tests/ChatViewTests/ChatStatusTextTests.swift
//
// The words of the plan's caption and of the status line.

import XCTest
@_spi(ChatViewHost) @testable import ChatView

final class ChatStatusTextTests: XCTestCase {
    private func usage(_ used: Int, of size: Int? = nil, cost: Double? = nil, _ currency: String? = nil) -> String {
        ChatStatusText.usage(UsageInfo(used: used, size: size, costAmount: cost, costCurrency: currency))
    }

    func testTokens() {
        XCTAssertEqual(usage(0), "0 tokens")
        XCTAssertEqual(usage(999), "999 tokens")
        XCTAssertEqual(usage(1000), "1.0k tokens")
        XCTAssertEqual(usage(2350, of: 200_000), "2.4k / 200.0k tokens")
        XCTAssertEqual(usage(99_950, of: 0), "100.0k tokens", "a size of 0 is none")
        XCTAssertEqual(usage(-5), "-5 tokens")
        XCTAssertEqual(usage(.max), "9223372036854775.8k tokens")
    }

    func testCost() {
        XCTAssertEqual(usage(1, cost: 0, "USD"), "1 tokens")
        XCTAssertEqual(usage(1, cost: .nan, "USD"), "1 tokens")
        XCTAssertEqual(usage(1, cost: 0.01234, "USD"), "1 tokens \u{00B7} $0.0123")
        XCTAssertEqual(usage(1, cost: 12.00005, "EUR"), "1 tokens \u{00B7} 12.0001 EUR")
        XCTAssertEqual(usage(1, cost: 1.5), "1 tokens \u{00B7} 1.5000")
        XCTAssertEqual(usage(1, cost: 0.00001, "USD"), "1 tokens \u{00B7} $0.0000")
        XCTAssertEqual(usage(1, cost: 1e300, "USD"), "1 tokens \u{00B7} $1e+300")
        XCTAssertEqual(usage(1, cost: .infinity, "USD"), "1 tokens \u{00B7} $inf")
    }

    func testThePlanCountsWhatIsDone() {
        let entries = [PlanEntry.Status.completed, .inProgress, .pending].enumerated().map {
            PlanEntry(id: $0.offset, content: "Step", priority: nil, status: $0.element)
        }
        XCTAssertEqual(ChatStatusText.plan(entries), "Plan (1/3)")
    }

    func testAnOptionSaysItsChoice() {
        var option = SessionConfigOption(id: "mode", name: "Mode", category: nil, currentValue: "b",
                                         options: [.init(value: "a", name: "Ask", description: nil), .init(value: "b", name: "Build", description: nil)])
        XCTAssertEqual(ChatStatusText.option(option), "Mode: Build")
        option.currentValue = "other"
        XCTAssertEqual(ChatStatusText.option(option), "Mode: other", "one that is not in the list")
    }

    func testTheMenuSaysHowManyMoreThereAre() {
        XCTAssertNil(SlashCommandMenu.more(5))
        XCTAssertEqual(SlashCommandMenu.more(7), "2 more\u{2026} keep typing to narrow")
        XCTAssertEqual(SlashCommandMenu.draft(SlashCommand(name: "review", description: "")), "/review ")
    }
}
