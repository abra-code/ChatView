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

@_spi(ChatViewHost) public enum ChatVisibleText {
    /// A text in which the reader sees every character, with "<U+202E>" for one that has no look of its own. A command or
    /// a path could look like another one with them, and the user is asked whether it may run.
    public static func visible(_ text: String) -> String {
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
    public static func document(markdown: String) -> RichTextDocument {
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
        return ChatMarkdownWords.words(source, without: addresses)
            == ChatMarkdownWords.words(drawn.texts.joined(separator: "\n"), without: addresses)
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
}

/// Takes out of a Markdown text what Markdown takes for itself. A few passes over the text, each in the time of its
/// length: a text can be 100,000 empty lines or marks, and the view asks while the user waits.
struct ChatMarkdownWords {
    private var scalars: [Unicode.Scalar]

    /// What is left of `text`: without `addresses`, each taken out in this order, without the punctuation, the number of a
    /// list item, the language of a code block, and the entities of punctuation.
    static func words(_ text: String, without addresses: [String]) -> String {
        var words = ChatMarkdownWords(scalars: Array(removing(addresses, from: text).unicodeScalars))
        words.dropLineStarts { $0.numberEnd(at: $1) }
        words.dropLineStarts { $0.fenceEnd(at: $1) }
        words.dropEntities()
        words.scalars.removeAll { isSpace($0) || isPunctuation($0) }
        var rest = String.UnicodeScalarView()
        rest.append(contentsOf: words.scalars)
        return String(rest)
    }

    /// Bytes, as there can be thousands of addresses.
    private static func removing(_ addresses: [String], from text: String) -> String {
        var rest = Array(text.utf8)
        for address in addresses where !address.isEmpty {
            let address = Array(address.utf8)
            var kept: [UInt8] = []
            var copied = 0
            var index = 0
            rest.withUnsafeBufferPointer { rest in
                while index + address.count <= rest.count {
                    if rest[index] == address[0], rest[index..<index + address.count].elementsEqual(address) {
                        kept.append(contentsOf: rest[copied..<index])
                        kept.append(0x20)
                        index += address.count
                        copied = index
                    } else {
                        index += 1
                    }
                }
                if copied > 0 {
                    kept.append(contentsOf: rest[copied...])
                }
            }
            if copied > 0 {
                rest = kept
            }
        }
        return String(decoding: rest, as: UTF8.self)
    }

    // MARK: - The beginning of a line

    /// What to do at the beginning of a line.
    private enum Found {
        /// Leaves out these scalars and goes on after them.
        case drop(Range<Int>)
        /// Nothing, nor at the beginning of a line before this index.
        case nothing(before: Int)
    }

    private mutating func dropLineStarts(_ find: (ChatMarkdownWords, Int) -> Found) {
        var kept: [Unicode.Scalar] = []
        kept.reserveCapacity(scalars.count)
        var index = 0
        var searched = 0
        while index < scalars.count {
            if index >= searched, isLineStart(index) {
                switch find(self, index) {
                case .drop(let range):
                    kept.append(contentsOf: scalars[index..<range.lowerBound])
                    index = range.upperBound
                    searched = index
                    continue
                case .nothing(let before):
                    searched = before
                }
            }
            kept.append(scalars[index])
            index += 1
        }
        scalars = kept
    }

    /// Space and quote marks, then list marks with space after each, one to nine digits, "." or ")", and a space, which
    /// stays.
    private func numberEnd(at start: Int) -> Found {
        var index = end(from: start) { Self.isSpaceInLine($0) || $0 == ">" }
        while index < scalars.count, ["-", "*", "+"].contains(scalars[index]) {
            let next = end(from: index + 1, while: Self.isSpaceInLine)
            guard next > index + 1 else {
                break
            }
            index = next
        }
        var after = index
        while after < scalars.count, after - index < 9, Self.isDigit(scalars[after]) {
            after += 1
        }
        guard after > index, after + 1 < scalars.count, [".", ")"].contains(scalars[after]), Self.isSpace(scalars[after + 1]) else {
            return .nothing(before: index)
        }
        return .drop(start..<after + 1)
    }

    /// Space and quote marks and a fence, which stay, and then the language alone on the line.
    private func fenceEnd(at start: Int) -> Found {
        let fence = end(from: start) { Self.isSpaceInLine($0) || $0 == ">" }
        guard fence < scalars.count, ["`", "~"].contains(scalars[fence]) else {
            return .nothing(before: fence)
        }
        let mark = scalars[fence]
        let info = end(from: fence) { $0 == mark }
        let language = end(from: info, while: Self.isBlank)
        let languageEnd = end(from: language, while: Self.isLanguage)
        let line = end(from: languageEnd, while: Self.isBlank)
        guard info - fence >= 3, languageEnd > language, line == scalars.count || Self.isLineEnd(scalars[line]) else {
            return .nothing(before: fence)
        }
        return .drop(info..<line)
    }

    private func end(from start: Int, while isPart: (Unicode.Scalar) -> Bool) -> Int {
        var index = start
        while index < scalars.count, isPart(scalars[index]) {
            index += 1
        }
        return index
    }

    private func isLineStart(_ index: Int) -> Bool {
        index == 0 || (Self.isLineEnd(scalars[index - 1]) && !(scalars[index - 1] == "\r" && scalars[index] == "\n"))
    }

    // MARK: - Entities

    private static let entities = ["&amp;", "&lt;", "&gt;", "&quot;", "&apos;", "&nbsp;", "&#39;"].map { Array($0.unicodeScalars) }

    private mutating func dropEntities() {
        var kept: [Unicode.Scalar] = []
        kept.reserveCapacity(scalars.count)
        var index = 0
        while index < scalars.count {
            if scalars[index] == "&", let entity = Self.entities.first(where: { scalars[index...].starts(with: $0) }) {
                index += entity.count
            } else {
                kept.append(scalars[index])
                index += 1
            }
        }
        scalars = kept
    }

    // MARK: - Scalars

    private static func isSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace
    }

    private static func isSpaceInLine(_ scalar: Unicode.Scalar) -> Bool {
        isSpace(scalar) && scalar != "\r" && scalar != "\n"
    }

    private static func isBlank(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t"
    }

    private static func isLineEnd(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0A...0x0D, 0x85, 0x2028, 0x2029: true
        default: false
        }
    }

    private static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        scalar.isASCII ? (0x30...0x39).contains(scalar.value) : scalar.properties.generalCategory == .decimalNumber
    }

    private static func isPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x21...0x2F, 0x3A...0x40, 0x5B...0x60, 0x7B...0x7E: true
        default: false
        }
    }

    /// The name of a language: letters, digits, and "_+#.-".
    private static func isLanguage(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII {
            return "_+#.-".unicodeScalars.contains(scalar) || !isPunctuation(scalar) && scalar.value > 0x20 && scalar.value < 0x7F
        }
        if scalar.properties.isAlphabetic || scalar.value == 0x200C || scalar.value == 0x200D {
            return true
        }
        switch scalar.properties.generalCategory {
        case .decimalNumber, .nonspacingMark, .spacingMark, .enclosingMark, .connectorPunctuation: return true
        default: return false
        }
    }
}

// MARK: - The call that is asked about

/// How much of a call its card shows. One that is asked about is shown at length; more would only make the view slow.
@_spi(ChatViewHost) public struct ToolDetailLimits: Equatable, Sendable {
    public var text: Int
    public var diffLines: Int

    public static let preview = ToolDetailLimits(text: ToolDetailText.cap, diffLines: 300)
    public static let asked = ToolDetailLimits(text: 100_000, diffLines: 2_000)
}

extension ToolCallModel {
    /// Whether the card has more than a title to show.
    @_spi(ChatViewHost) public func hasDetail(showsDiff: Bool) -> Bool {
        !contentText.isEmpty || (showsDiff && diff != nil) || rawInput != nil || rawOutput != nil
    }

    /// Whether the open card of a call that is asked about leaves out nothing of what the call is going to do.
    @_spi(ChatViewHost) public func isShownWhole(showsDiff: Bool) -> Bool {
        let limits = ToolDetailLimits.asked
        let body = ToolDetailText.body(of: self)
        guard [body, rawInput ?? ""].allSatisfy({ ToolDetailText.capped($0, limit: limits.text) == $0 }) else {
            return false
        }
        if let diff {
            #if canImport(DiffView)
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
            #else
            return false   // the card names the file and shows no diff
            #endif
        }
        return body.isEmpty
            || ChatMarkdownCoverage.isAllDrawn(ChatVisibleText.visible(body), ChatVisibleText.document(markdown: body).blocks)
    }
}

/// `isShownWhole` of the last call it was asked for: it reads the Markdown and works out the diff, and the view asks with
/// each change of anything.
@_spi(ChatViewHost) public final class ToolCallCoverage {
    private var last: (call: ToolCallModel, showsDiff: Bool, isWhole: Bool)?

    public init() {}

    public func isWhole(_ call: ToolCallModel, showsDiff: Bool) -> Bool {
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

// MARK: - The permission card

extension PermissionRequest.Option.Kind {
    /// What the option does. Its name may say something else.
    @_spi(ChatViewHost) public var effect: String {
        switch self {
        case .allowOnce:    return "Allows it this time"
        case .allowAlways:  return "Allows it always"
        case .rejectOnce:   return "Rejects it this time"
        case .rejectAlways: return "Rejects it always"
        }
    }
}

@_spi(ChatViewHost) public enum ChatPermissionText {
    /// The names of the options as they are shown: with what an option does where the name is nothing one can see, and
    /// also where two read the same.
    public static func labels(of options: [PermissionRequest.Option]) -> [String] {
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
    public struct Call: Equatable {
        public var isOpen: Bool
        public var isWhole: Bool
        public var isInView: Bool

        public init(isOpen: Bool, isWhole: Bool, isInView: Bool) {
            self.isOpen = isOpen
            self.isWhole = isWhole
            self.isInView = isInView
        }

        public var canBeShown: Bool {
            !isOpen || !isInView
        }
    }

    /// What the card says about what is not to be seen. Empty when all is.
    public static func notice(isQuestionCut: Bool, areOptionsCut: Bool, call: Call?) -> String {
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
