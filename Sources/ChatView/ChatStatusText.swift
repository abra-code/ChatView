// Sources/ChatView/ChatStatusText.swift
//
// The words of the parts around the transcript: the agent's plan over it, and the status line under the composer. No
// view code and no Apple-only import, so that each platform's view says the same.

enum ChatStatusText {
    /// The caption of a plan: how many of its steps are done.
    static func plan(_ entries: [PlanEntry]) -> String {
        "Plan (\(entries.count { $0.status == .completed })/\(entries.count))"
    }

    /// An option of the session with its current choice, such as "Mode: build".
    static func option(_ option: SessionConfigOption) -> String {
        "\(option.name): \(option.currentChoiceName ?? option.currentValue)"
    }

    /// Whether the model knows the conversation shown, in a few words.
    static func context(_ state: ChatContextState) -> String {
        switch state {
        case .synced: "Context loaded"
        case .pending: "Context on next message"
        case .fresh: "Fresh context"
        }
    }

    /// The same in a sentence.
    static func contextHelp(_ state: ChatContextState) -> String {
        switch state {
        case .synced: "The model remembers the conversation shown."
        case .pending: "The conversation shown will load into the model with your next message."
        case .fresh: "The transcript is shown for reference; the model starts with a fresh context."
        }
    }

    /// The tokens used, of how many, and the cost when there is one: "2.4k / 200.0k tokens \u{00B7} $0.0123".
    static func usage(_ usage: UsageInfo) -> String {
        var text = compact(usage.used)
        if let size = usage.size, size > 0 {
            text += " / \(compact(size))"
        }
        text += " tokens"
        guard let amount = usage.costAmount, amount > 0 else {
            return text
        }
        let currency = usage.costCurrency ?? ""
        if currency == "USD" {
            return text + " \u{00B7} $\(fourDecimals(amount))"
        }
        return text + " \u{00B7} \(fourDecimals(amount))" + (currency.isEmpty ? "" : " \(currency)")
    }

    /// Thousands with one decimal: "2.4k".
    private static func compact(_ count: Int) -> String {
        guard count >= 1000 else {
            return "\(count)"
        }
        let tenths = count / 100 + (count % 100 >= 50 ? 1 : 0)
        return "\(tenths / 10).\(tenths % 10)k"
    }

    /// FoundationEssentials has no String(format:).
    private static func fourDecimals(_ amount: Double) -> String {
        // An agent can send any number. One this large has no such decimals, or is no cost.
        guard amount < 1e11 else {
            return "\(amount)"
        }
        let parts = Int((amount * 10_000).rounded())
        let decimals = String(parts % 10_000)
        return "\(parts / 10_000)." + String(repeating: "0", count: 4 - decimals.count) + decimals
    }
}
