// Sources/ChatView/ChatPermissionText.swift
//
// What a permission request says, and whether all of it is said. The question, the names of the options and the call
// are the agent's words, so nothing in them may hide: a character without a look of its own is shown by its number, two
// options that read the same are told apart, and the card tells what is not to be seen. Pure functions, no views.

#if canImport(DiffView)
import DiffView
#endif
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif
import RichText

// MARK: - Characters without a look of their own

enum ChatVisibleText {
    /// A text in which the reader sees every character, with "<U+202E>" for one that has no look of its own. A command or
    /// a path could look like another one with them, and the user is asked whether it may run.
    static func visible(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: isUnseen) else {
            return text
        }
        let scalars = Array(text.unicodeScalars)
        var out = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            if scalar == "\r", index + 1 < scalars.count, scalars[index + 1] == "\n" {
                out.append(contentsOf: scalars[index...index + 1])
                index += 2
            } else if let length = flagLength(scalars[index...]) {
                out.append(contentsOf: scalars[index..<index + length])
                index += length
            } else {
                if isUnseen(scalar) {
                    out.append(contentsOf: number(of: scalar).unicodeScalars)
                } else {
                    out.append(scalar)
                }
                index += 1
            }
        }
        return String(out)
    }

    /// The document of a call's Markdown, where "&#x202E;" has become a character by now.
    static func document(markdown: String) -> RichTextDocument {
        RichTextDocument(blocks: RichTextMarkdownParser.parse(visible(markdown)).map(visible))
    }

    private static func number(of scalar: Unicode.Scalar) -> String {
        let digits = String(scalar.value, radix: 16, uppercase: true)
        return "<U+" + String(repeating: "0", count: max(0, 4 - digits.count)) + digits + ">"
    }

    /// Control characters, those that change the direction of the text after them, those that take no room, and those drawn
    /// as empty space that is no space (the Hangul fillers, the blank Braille pattern). Also the tags and the variation
    /// selectors that a text can hide words in. Without the line feed and the tab. A joiner stays, as emoji and some
    /// scripts need it, and so do the selectors of emoji (U+FE0E, U+FE0F).
    private static func isUnseen(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x08, 0x0B...0x1F, 0x7F...0x9F, 0xAD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180E,
             0x200B, 0x200E, 0x200F, 0x2028...0x202E, 0x2060...0x206F, 0x2800, 0x3164, 0xFE00...0xFE0D, 0xFEFF, 0xFFA0,
             0xFFF9...0xFFFB, 0x1D173...0x1D17A, 0xE0000...0xE007F, 0xE0100...0xE01EF:
            return true
        default:
            return false
        }
    }

    /// The length of a flag such as that of Scotland, which is a black flag, two to six tags, and an end tag.
    private static func flagLength(_ scalars: ArraySlice<Unicode.Scalar>) -> Int? {
        guard scalars.first?.value == 0x1F3F4 else {
            return nil
        }
        let tags = scalars.dropFirst().prefix(7).prefix {
            (0xE0030...0xE0039).contains($0.value) || (0xE0061...0xE007A).contains($0.value)
        }
        let end = tags.endIndex
        guard (2...6).contains(tags.count), end < scalars.endIndex, scalars[end].value == 0xE007F else {
            return nil
        }
        return tags.count + 2
    }

    private static func visible(_ block: RichTextBlock) -> RichTextBlock {
        switch block {
        case .heading(let level, let inlines):
            return .heading(level: level, inlines.map(visible))
        case .paragraph(let inlines):
            return .paragraph(inlines.map(visible))
        case .codeBlock(let language, let code):
            return .codeBlock(language: language, code: visible(code))
        case .blockQuote(let blocks):
            return .blockQuote(blocks.map(visible))
        case .list(let ordered, let start, let tight, let items):
            return .list(ordered: ordered, start: start, tight: tight, items: items.map { $0.map(visible) })
        case .thematicBreak:
            return block
        case .table(let headers, let alignments, let rows):
            return .table(headers: headers.map { $0.map(visible) }, alignments: alignments,
                          rows: rows.map { $0.map { $0.map(visible) } })
        }
    }

    private static func visible(_ inline: RichTextInline) -> RichTextInline {
        switch inline {
        case .text(let text):              return .text(visible(text))
        case .code(let code):              return .code(visible(code))
        case .emphasis(let children):      return .emphasis(children.map(visible))
        case .strong(let children):        return .strong(children.map(visible))
        case .strikethrough(let children): return .strikethrough(children.map(visible))
        case .link(let text, let url):     return .link(text: text.map(visible), url: url)
        case .image(let alt, let url):     return .image(alt: visible(alt), url: url)
        case .lineBreak:                   return inline
        }
    }
}

// MARK: - Markdown that leaves something out

#if canImport(DiffView)   // regular expressions of the full Foundation, for isShownWhole

/// Markdown does not draw everything: where a link leads, the title of one, the definition of a reference.
enum ChatMarkdownCoverage {
    /// Whether `blocks`, which the parser has made of `source`, show all of its words, and the address of every link. The
    /// words of both are compared, and not the rules of the parser repeated here, so that nothing it leaves out is missed.
    /// It can say no to a text that is all there, such as one with an unusual entity.
    static func isAllDrawn(_ source: String, _ blocks: [RichTextBlock]) -> Bool {
        var drawn = Drawn()
        blocks.forEach { drawn.add($0) }
        guard drawn.isAll else {
            return false
        }
        // "[https://a.example](https://a.example)" has the address twice, and it is drawn once. The longer ones first, as
        // one can be the beginning of another.
        let addresses = drawn.addresses.sorted { ($0.utf16.count, $0) > ($1.utf16.count, $1) }
        return words(source, without: addresses) == words(drawn.texts.joined(separator: "\n"), without: addresses)
    }

    private struct Drawn {
        var isAll = true
        var addresses: Set<String> = []
        var texts: [String] = []

        mutating func add(_ block: RichTextBlock) {
            switch block {
            case .heading(_, let inlines), .paragraph(let inlines):
                texts.append(text(of: inlines))
            case .codeBlock(_, let code):
                texts.append(code)
            case .blockQuote(let blocks):
                blocks.forEach { add($0) }
            case .list(_, _, _, let items):
                items.joined().forEach { add($0) }
            case .thematicBreak:
                break
            case .table(let headers, _, let rows):
                for cell in [headers] + rows {
                    cell.forEach { texts.append(text(of: $0)) }
                }
            }
        }

        mutating func text(of inlines: [RichTextInline]) -> String {
            var out = ""
            for inline in inlines {
                switch inline {
                case .text(let text), .code(let text):
                    out += text
                case .lineBreak:
                    out += "\n"
                case .emphasis(let children), .strong(let children), .strikethrough(let children):
                    out += text(of: children)
                case .image(let alt, _):
                    isAll = false   // its address is not to be seen
                    out += alt
                case .link(let children, let url):
                    let name = text(of: children)
                    if [name, "http://" + name, "https://" + name, "mailto:" + name].contains(url) {
                        addresses.formUnion([url, name])
                    } else {
                        isAll = false
                    }
                    out += name
                }
            }
            return out
        }
    }

    /// Without what Markdown takes for itself: the punctuation, the number of a list item, the language of a code block,
    /// and the entities of punctuation.
    private static func words(_ text: String, without addresses: [String]) -> String {
        var rest = text
        for address in addresses where !address.isEmpty {
            rest = rest.replacingOccurrences(of: address, with: " ", options: .literal)
        }
        for (pattern, template) in patterns {
            rest = pattern.stringByReplacingMatches(in: rest, range: NSRange(location: 0, length: rest.utf16.count),
                                                    withTemplate: template)
        }
        return rest
    }

    // Before the number of a list item and the fence of a code block, the space is that of one line,
    // [[\s>]&&[^\r\n]] and not [\s>], and nothing is given back (*+). Spanning lines, each line would begin a search to
    // the end of the text, which takes minutes for 100,000 empty lines. What is removed is the same: a match that spans
    // lines also matches from the start of its last line, and what is given back cannot begin a number or a fence.
    private static let patterns: [(NSRegularExpression, String)] = [
        (#"^[[\s>]&&[^\r\n]]*+(?:[-*+][\s&&[^\r\n]]+)*+\d{1,9}[.)](?=\s)"#, ""),
        (#"^([[\s>]&&[^\r\n]]*+(?:`{3,}|~{3,}))[ \t]*[\w+#.-]+[ \t]*$"#, "$1"),
        (#"&(?:amp|lt|gt|quot|apos|nbsp|#39);"#, ""),
        (#"[\s!-/:-@\[-`{-~]+"#, ""),
    ].map { pattern, template in
        (try! NSRegularExpression(pattern: pattern, options: .anchorsMatchLines), template)
    }
}
#endif

// MARK: - The call that is asked about

/// How much of a call its card shows. One that is asked about is shown at length; more would only make the view slow.
struct ToolDetailLimits: Equatable {
    var text: Int
    var diffLines: Int

    static let preview = ToolDetailLimits(text: ToolDetailText.cap, diffLines: 300)
    static let asked = ToolDetailLimits(text: 100_000, diffLines: 2_000)
}

extension ToolCallModel {
    /// Whether the card has more than a title to show.
    func hasDetail(showsDiff: Bool) -> Bool {
        !contentText.isEmpty || (showsDiff && diff != nil) || rawInput != nil || rawOutput != nil
    }

    #if canImport(DiffView)
    /// Whether the open card of a call that is asked about leaves out nothing of what the call is going to do.
    func isShownWhole(showsDiff: Bool) -> Bool {
        let limits = ToolDetailLimits.asked
        let body = ToolDetailText.body(of: self)
        guard [body, rawInput ?? ""].allSatisfy({ ToolDetailText.capped($0, limit: limits.text) == $0 }) else {
            return false
        }
        if let diff {
            guard showsDiff else {
                return false
            }
            // The same texts as in the card. A diff that finds no change where there is one (line endings) says nothing.
            let result = DiffComputer.compute(oldText: ChatVisibleText.visible(diff.oldText ?? ""),
                                              newText: ChatVisibleText.visible(diff.newText))
            if result.isIdentical || result.exceedsSizeLimit
                || DiffPresentation.visibleLines(of: result, limit: limits.diffLines).truncatedLineCount > 0 {
                return false
            }
        }
        return body.isEmpty
            || ChatMarkdownCoverage.isAllDrawn(ChatVisibleText.visible(body), ChatVisibleText.document(markdown: body).blocks)
    }
    #endif
}

#if canImport(DiffView)
/// `isShownWhole` of the last call it was asked for: it reads the Markdown and works out the diff, and the view asks with
/// each change of anything.
final class ToolCallCoverage {
    private var last: (call: ToolCallModel, showsDiff: Bool, isWhole: Bool)?

    func isWhole(_ call: ToolCallModel, showsDiff: Bool) -> Bool {
        var call = call
        if call.rawOutput != call.contentText {
            call.rawOutput = nil   // does not count, and it can stream
        }
        if let last, last.call == call, last.showsDiff == showsDiff {
            return last.isWhole
        }
        let isWhole = call.isShownWhole(showsDiff: showsDiff)
        last = (call, showsDiff, isWhole)
        return isWhole
    }
}
#endif

// MARK: - The permission card

extension PermissionRequest.Option.Kind {
    /// What the option does. Its name may say something else.
    var effect: String {
        switch self {
        case .allowOnce:    return "Allows it this time"
        case .allowAlways:  return "Allows it always"
        case .rejectOnce:   return "Rejects it this time"
        case .rejectAlways: return "Rejects it always"
        }
    }
}

enum ChatPermissionText {
    /// The names of the options as they are shown: with what an option does where the name is nothing one can see, and
    /// also where two read the same.
    static func labels(of options: [PermissionRequest.Option]) -> [String] {
        let names = options.map { option in
            let name = ChatVisibleText.visible(option.name)
            return look(of: name).isEmpty ? option.kind.effect : name
        }
        let counts = Dictionary(names.map { (look(of: $0), 1) }, uniquingKeysWith: +)
        return zip(options, names).map { option, name in
            counts[look(of: name), default: 0] > 1 ? "\(name) - \(option.kind.effect)" : name
        }
    }

    private static func look(of text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    /// What there is to see of the call: nil without one, or when it has nothing but a title.
    struct Call: Equatable {
        var isOpen: Bool
        var isWhole: Bool
        var isInView: Bool

        var canBeShown: Bool {
            !isOpen || !isInView
        }
    }

    /// What the card says about what is not to be seen. Empty when all is.
    static func notice(isQuestionCut: Bool, areOptionsCut: Bool, call: Call?) -> String {
        var says: [String] = []
        if isQuestionCut {
            says.append("The question is longer than what is in view.")
        }
        if areOptionsCut {
            says.append("Not all of the options are in view.")
        }
        if let call {
            if call.isOpen, !call.isWhole {
                says.append("What this would allow is not shown in full.")
            }
            if call.canBeShown {
                says.append("Not all of what this would allow is in view.")
            }
        } else {
            says.append("This chat has no details of what this would allow.")
        }
        return says.joined(separator: " ")
    }
}
