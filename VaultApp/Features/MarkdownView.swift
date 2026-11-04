import Foundation
import ImageIO
import SwiftUI
import UIKit

enum MarkdownAlignment: Sendable {
    case leading, center, trailing
}

enum MarkdownCallout: String, Sendable {
    case note = "NOTE"
    case tip = "TIP"
    case important = "IMPORTANT"
    case warning = "WARNING"
    case caution = "CAUTION"

    var title: String {
        switch self {
        case .note: "Note"
        case .tip: "Tip"
        case .important: "Important"
        case .warning: "Warning"
        case .caution: "Caution"
        }
    }

    var symbol: String {
        switch self {
        case .note: "info.circle.fill"
        case .tip: "lightbulb.fill"
        case .important: "exclamationmark.bubble.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .caution: "flame.fill"
        }
    }

    var tint: Color {
        switch self {
        case .note: .blue
        case .tip: .green
        case .important: .purple
        case .warning: .orange
        case .caution: .red
        }
    }
}

struct MarkdownTask: Sendable {
    let line: Int
    let isChecked: Bool
}

struct MarkdownListItem: Sendable {
    let blocks: [MarkdownBlock]
    let task: MarkdownTask?
}

struct MarkdownTable: Sendable {
    let alignments: [MarkdownAlignment]
    let header: [AttributedString]
    let rows: [[AttributedString]]
}

enum MarkdownBlock: Sendable {
    case heading(level: Int, text: AttributedString)
    case paragraph(AttributedString)
    case list(ordered: Bool, start: Int, items: [MarkdownListItem])
    case quote([MarkdownBlock])
    case callout(MarkdownCallout, [MarkdownBlock])
    case code(language: String, text: String)
    case rule
    case table(MarkdownTable)
    case image(alt: String, source: String, title: String?)
}

struct MarkdownSourceLine: Sendable {
    let text: String
    let index: Int
}

struct MarkdownListMarker: Sendable {
    let ordered: Bool
    let number: Int
    let indent: Int
    let contentIndent: Int
    let content: String
}

enum MarkdownSegment: Sendable {
    case text(String)
    case image(alt: String, source: String, title: String?)
}

struct MarkdownParser: Sendable {
    private let links: [String: String]

    nonisolated static func parse(_ source: String) -> [MarkdownBlock] {
        var links: [String: String] = [:]
        var lines: [MarkdownSourceLine] = []
        for (index, raw) in source.components(separatedBy: "\n").enumerated() {
            var text = raw
            if text.hasSuffix("\r") { text.removeLast() }
            text = expandLeadingTabs(text)
            if let definition = linkDefinition(text) {
                links[definition.label] = definition.url
            } else {
                lines.append(MarkdownSourceLine(text: text, index: index))
            }
        }
        return MarkdownParser(links: links).parseBlocks(lines)
    }

    private static func expandLeadingTabs(_ line: String) -> String {
        guard line.contains("\t") else { return line }
        var prefix = ""
        var rest = Substring(line)
        while let character = rest.first, character == " " || character == "\t" {
            prefix += character == "\t" ? "    " : " "
            rest = rest.dropFirst()
        }
        return prefix + rest
    }

    private static func linkDefinition(_ line: String) -> (label: String, url: String)? {
        guard leadingSpaces(line) < 4 else { return nil }
        let text = trimmedText(line)
        guard text.hasPrefix("["), let close = text.range(of: "]:") else { return nil }
        let label = text[text.index(after: text.startIndex)..<close.lowerBound]
        guard !label.isEmpty else { return nil }
        let rest = trimmedText(String(text[close.upperBound...]))
        guard let urlPart = rest.split(separator: " ").first else { return nil }
        var url = String(urlPart)
        if url.hasPrefix("<") && url.hasSuffix(">") && url.count >= 2 {
            url = String(url.dropFirst().dropLast())
        }
        return (label.lowercased(), url)
    }

    private func parseBlocks(_ lines: [MarkdownSourceLine]) -> [MarkdownBlock] {
        var result: [MarkdownBlock] = []
        let count = lines.count
        var i = 0
        while i < count {
            let line = lines[i].text
            if MarkdownParser.isBlank(line) {
                i += 1
                continue
            }
            let indent = MarkdownParser.leadingSpaces(line)
            let text = MarkdownParser.trimmedText(line)

            if indent < 4, let fence = MarkdownParser.fenceOpening(text) {
                var body: [String] = []
                var j = i + 1
                while j < count {
                    let candidate = lines[j].text
                    if MarkdownParser.isClosingFence(MarkdownParser.trimmedText(candidate), fence.character, fence.count) { break }
                    body.append(MarkdownParser.removingIndent(candidate, upTo: indent))
                    j += 1
                }
                let language = fence.info.split(separator: " ").first.map(String.init) ?? ""
                result.append(.code(language: language, text: body.joined(separator: "\n")))
                i = j + 1
                continue
            }

            if indent < 4, let heading = MarkdownParser.atxHeading(text) {
                result.append(.heading(level: heading.level, text: inline(heading.text)))
                i += 1
                continue
            }

            if indent < 4, MarkdownParser.isThematicBreak(text) {
                result.append(.rule)
                i += 1
                continue
            }

            if indent >= 4 {
                var collected: [String] = []
                var end = i
                var j = i
                while j < count {
                    let candidate = lines[j].text
                    if MarkdownParser.isBlank(candidate) {
                        collected.append("")
                        j += 1
                        continue
                    }
                    guard MarkdownParser.leadingSpaces(candidate) >= 4 else { break }
                    collected.append(MarkdownParser.removingIndent(candidate, upTo: 4))
                    j += 1
                    end = j
                }
                result.append(.code(language: "", text: collected.prefix(end - i).joined(separator: "\n")))
                i = end
                continue
            }

            if text.hasPrefix(">") {
                var inner: [MarkdownSourceLine] = []
                var j = i
                while j < count {
                    let candidate = lines[j].text
                    if MarkdownParser.isBlank(candidate) { break }
                    if MarkdownParser.leadingSpaces(candidate) < 4, MarkdownParser.trimmedText(candidate).hasPrefix(">") {
                        inner.append(MarkdownSourceLine(text: MarkdownParser.quoteContent(candidate), index: lines[j].index))
                    } else if !inner.isEmpty, !MarkdownParser.startsBlock(candidate) {
                        inner.append(MarkdownSourceLine(text: MarkdownParser.trimmedText(candidate), index: lines[j].index))
                    } else {
                        break
                    }
                    j += 1
                }
                i = j
                if let first = inner.first, let callout = MarkdownParser.calloutKind(first.text) {
                    result.append(.callout(callout, parseBlocks(Array(inner.dropFirst()))))
                } else {
                    result.append(.quote(parseBlocks(inner)))
                }
                continue
            }

            if indent < 4, let marker = MarkdownParser.listMarker(line) {
                let (items, next) = parseList(lines, start: i, first: marker)
                result.append(.list(ordered: marker.ordered, start: marker.number, items: items))
                i = next
                continue
            }

            if indent < 4, text.contains("|"), i + 1 < count, let alignments = MarkdownParser.tableAlignments(lines[i + 1].text) {
                let headerCells = MarkdownParser.splitTableRow(text)
                if headerCells.count == alignments.count {
                    let header = headerCells.map { inline($0) }
                    var rows: [[AttributedString]] = []
                    var j = i + 2
                    while j < count, !MarkdownParser.isBlank(lines[j].text), lines[j].text.contains("|") {
                        var cells = MarkdownParser.splitTableRow(lines[j].text).map { inline($0) }
                        while cells.count < alignments.count { cells.append(AttributedString()) }
                        rows.append(Array(cells.prefix(alignments.count)))
                        j += 1
                    }
                    result.append(.table(MarkdownTable(alignments: alignments, header: header, rows: rows)))
                    i = j
                    continue
                }
            }

            var paragraphLines: [String] = []
            var hardBreaks: [Bool] = []
            var setextLevel: Int?
            var j = i
            while j < count {
                let candidate = lines[j].text
                if MarkdownParser.isBlank(candidate) { break }
                let candidateText = MarkdownParser.trimmedText(candidate)
                if !paragraphLines.isEmpty, let level = MarkdownParser.setextUnderlineLevel(candidateText) {
                    setextLevel = level
                    j += 1
                    break
                }
                if !paragraphLines.isEmpty, MarkdownParser.startsBlock(candidate) { break }
                let hard = candidate.hasSuffix("  ") || candidate.hasSuffix("\\")
                var piece = candidateText
                if piece.hasSuffix("\\") { piece.removeLast() }
                paragraphLines.append(piece)
                hardBreaks.append(hard)
                j += 1
            }
            let joined = MarkdownParser.joinParagraph(paragraphLines, hardBreaks)
            if let level = setextLevel {
                result.append(.heading(level: level, text: inline(joined)))
            } else {
                result.append(contentsOf: paragraphBlocks(joined))
            }
            i = j
        }
        return result
    }

    private func parseList(_ lines: [MarkdownSourceLine], start: Int, first: MarkdownListMarker) -> (items: [MarkdownListItem], next: Int) {
        var items: [MarkdownListItem] = []
        var current = first
        var j = start
        var consumed = start
        while true {
            var itemLines = [MarkdownSourceLine(text: current.content, index: lines[j].index)]
            var k = j + 1
            consumed = k
            while k < lines.count {
                let candidate = lines[k].text
                if MarkdownParser.isBlank(candidate) {
                    itemLines.append(MarkdownSourceLine(text: "", index: lines[k].index))
                    k += 1
                    continue
                }
                if MarkdownParser.leadingSpaces(candidate) >= current.contentIndent {
                    itemLines.append(MarkdownSourceLine(text: MarkdownParser.removingIndent(candidate, upTo: current.contentIndent), index: lines[k].index))
                } else if MarkdownParser.startsBlock(candidate) || MarkdownParser.isBlank(itemLines[itemLines.count - 1].text) {
                    break
                } else {
                    itemLines.append(MarkdownSourceLine(text: MarkdownParser.trimmedText(candidate), index: lines[k].index))
                }
                k += 1
                consumed = k
            }
            while itemLines.count > 1, MarkdownParser.isBlank(itemLines[itemLines.count - 1].text) {
                itemLines.removeLast()
            }
            var task: MarkdownTask?
            if let head = itemLines.first, let state = MarkdownParser.taskState(head.text) {
                task = MarkdownTask(line: head.index, isChecked: state.checked)
                itemLines[0] = MarkdownSourceLine(text: state.rest, index: head.index)
            }
            items.append(MarkdownListItem(blocks: parseBlocks(itemLines), task: task))

            var probe = consumed
            while probe < lines.count, MarkdownParser.isBlank(lines[probe].text) { probe += 1 }
            guard probe < lines.count,
                  let next = MarkdownParser.listMarker(lines[probe].text),
                  next.ordered == first.ordered,
                  next.indent <= first.indent + 3 else {
                return (items, consumed)
            }
            current = next
            j = probe
        }
    }

    private func paragraphBlocks(_ text: String) -> [MarkdownBlock] {
        guard text.contains("![") || text.contains("http") else { return [.paragraph(inline(text))] }
        var result: [MarkdownBlock] = []
        for segment in MarkdownParser.splitImages(text) {
            switch segment {
            case .text(let value):
                let bare = MarkdownParser.extractBareImageURLs(value)
                let trimmed = bare.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(.paragraph(inline(trimmed))) }
                for url in bare.urls {
                    result.append(.image(alt: "", source: url, title: nil))
                }
            case .image(let alt, let source, let title):
                result.append(.image(alt: alt, source: source, title: title))
            }
        }
        return result
    }

    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "avif"]
    private static let imageLabels: Set<String> = ["image", "img", "photo", "picture", "pic"]

    // Lists often carry "Image: https://…/x.jpg"; show the picture instead of the raw URL.
    private static func extractBareImageURLs(_ text: String) -> (text: String, urls: [String]) {
        guard text.contains("http") else { return (text, []) }
        var urls: [String] = []
        var kept: [Substring] = []
        for token in text.split(separator: " ", omittingEmptySubsequences: false) {
            var candidate = token
            while let last = candidate.last, ".,;)".contains(last) { candidate = candidate.dropLast() }
            if candidate.hasPrefix("https://") || candidate.hasPrefix("http://"),
               !candidate.contains("]("),
               imageExtensions.contains(pathExtension(of: candidate)) {
                urls.append(String(candidate))
            } else {
                kept.append(token)
            }
        }
        guard !urls.isEmpty else { return (text, []) }
        var remainder = kept.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let label = remainder.trimmingCharacters(in: CharacterSet(charactersIn: ":-–— ")).lowercased()
        if imageLabels.contains(label) || imageLabels.contains(where: { label == $0 + "s" }) { remainder = "" }
        return (remainder, urls)
    }

    private static func pathExtension(of url: Substring) -> String {
        var path = url
        if let cut = path.firstIndex(where: { $0 == "?" || $0 == "#" }) { path = path[..<cut] }
        guard let dot = path.lastIndex(of: "."), let slash = path.lastIndex(of: "/"), dot > slash else { return "" }
        return path[path.index(after: dot)...].lowercased()
    }

    private func inline(_ raw: String) -> AttributedString {
        var source = raw
        if source.range(of: "<br", options: .caseInsensitive) != nil {
            source = source.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: [.regularExpression, .caseInsensitive])
        }
        if !links.isEmpty { source = resolveReferenceLinks(source) }
        source = wrapBareURLs(source)
        var attributed: AttributedString
        do {
            attributed = try AttributedString(markdown: source, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        } catch {
            attributed = AttributedString(source)
        }
        styleInlineRuns(&attributed)
        return attributed
    }

    private func styleInlineRuns(_ attributed: inout AttributedString) {
        for run in attributed.runs {
            guard let intent = run.inlinePresentationIntent else { continue }
            if intent.contains(.code) {
                attributed[run.range].font = .system(.callout, design: .monospaced)
                attributed[run.range].backgroundColor = UIColor.secondarySystemFill
            }
            if intent.contains(.strikethrough) {
                attributed[run.range].strikethroughStyle = .single
            }
        }
    }

    private func resolveReferenceLinks(_ text: String) -> String {
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "[",
               let close = text[text.index(after: index)...].firstIndex(of: "]") {
                let label = text[text.index(after: index)..<close]
                let afterClose = text.index(after: close)
                var key = String(label)
                var resume = afterClose
                if afterClose < text.endIndex, text[afterClose] == "[",
                   let idClose = text[text.index(after: afterClose)...].firstIndex(of: "]") {
                    let id = text[text.index(after: afterClose)..<idClose]
                    if !id.isEmpty { key = String(id) }
                    resume = text.index(after: idClose)
                }
                let followedByParen = afterClose < text.endIndex && text[afterClose] == "("
                if !label.isEmpty, !followedByParen, let url = links[key.lowercased()] {
                    result += "[\(label)](\(url))"
                    index = resume
                    continue
                }
            }
            result.append(text[index])
            index = text.index(after: index)
        }
        return result
    }

    private func wrapBareURLs(_ text: String) -> String {
        guard text.contains("http") else { return text }
        var result = ""
        var index = text.startIndex
        while index < text.endIndex {
            if MarkdownParser.isURLStart(in: text, at: index) {
                var end = index
                while end < text.endIndex, !text[end].isWhitespace, text[end] != "<", text[end] != ">" {
                    end = text.index(after: end)
                }
                while end > index, ".,;:!?)*_~\"'".contains(text[text.index(before: end)]) {
                    end = text.index(before: end)
                }
                if end > index {
                    result += "<" + String(text[index..<end]) + ">"
                    index = end
                    continue
                }
            }
            result.append(text[index])
            index = text.index(after: index)
        }
        return result
    }

    private static func isURLStart(in text: String, at index: String.Index) -> Bool {
        let rest = text[index...]
        guard rest.hasPrefix("https://") || rest.hasPrefix("http://") else { return false }
        guard index > text.startIndex else { return true }
        let previous = text[text.index(before: index)]
        return previous.isWhitespace || previous == "*" || previous == "_" || previous == "~"
    }

    private static func splitImages(_ text: String) -> [MarkdownSegment] {
        var segments: [MarkdownSegment] = []
        var buffer = ""
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "!", let image = parseImage(in: text, at: index) {
                if !buffer.isEmpty {
                    segments.append(.text(buffer))
                    buffer = ""
                }
                segments.append(.image(alt: image.alt, source: image.source, title: image.title))
                index = image.end
                continue
            }
            buffer.append(text[index])
            index = text.index(after: index)
        }
        if !buffer.isEmpty { segments.append(.text(buffer)) }
        return segments
    }

    private static func parseImage(in text: String, at start: String.Index) -> (alt: String, source: String, title: String?, end: String.Index)? {
        let openBracket = text.index(after: start)
        guard openBracket < text.endIndex, text[openBracket] == "[" else { return nil }
        let altStart = text.index(after: openBracket)
        guard let altEnd = text[altStart...].firstIndex(of: "]") else { return nil }
        let openParen = text.index(after: altEnd)
        guard openParen < text.endIndex, text[openParen] == "(" else { return nil }
        let destStart = text.index(after: openParen)
        guard let destEnd = text[destStart...].firstIndex(of: ")") else { return nil }
        let destination = String(text[destStart..<destEnd]).trimmingCharacters(in: .whitespaces)
        let parts = splitDestination(destination)
        guard !parts.source.isEmpty else { return nil }
        return (String(text[altStart..<altEnd]), parts.source, parts.title, text.index(after: destEnd))
    }

    private static func splitDestination(_ destination: String) -> (source: String, title: String?) {
        let pieces = destination.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard let first = pieces.first else { return ("", nil) }
        var source = String(first)
        if source.hasPrefix("<") && source.hasSuffix(">") && source.count >= 2 {
            source = String(source.dropFirst().dropLast())
        }
        var title: String?
        if pieces.count > 1 {
            let raw = pieces[1].trimmingCharacters(in: .whitespaces)
            if raw.count >= 2, let quote = raw.first, quote == "\"" || quote == "'", raw.last == quote {
                title = String(raw.dropFirst().dropLast())
            }
        }
        return (source, title)
    }

    private static func joinParagraph(_ lines: [String], _ hardBreaks: [Bool]) -> String {
        var result = ""
        for (index, line) in lines.enumerated() {
            result += line
            if index < lines.count - 1 {
                result += hardBreaks[index] ? "\n" : " "
            }
        }
        return result
    }

    private static func startsBlock(_ line: String) -> Bool {
        guard leadingSpaces(line) < 4 else { return false }
        let text = trimmedText(line)
        if text.hasPrefix(">") { return true }
        if fenceOpening(text) != nil { return true }
        if atxHeading(text) != nil { return true }
        if isThematicBreak(text) { return true }
        return listMarker(line) != nil
    }

    private static func quoteContent(_ line: String) -> String {
        var rest = line.drop(while: { $0 == " " }).dropFirst()
        if rest.first == " " { rest = rest.dropFirst() }
        return String(rest)
    }

    private static func calloutKind(_ text: String) -> MarkdownCallout? {
        let trimmed = trimmedText(text)
        guard trimmed.hasPrefix("[!"), trimmed.hasSuffix("]"), trimmed.count > 3 else { return nil }
        return MarkdownCallout(rawValue: trimmed.dropFirst(2).dropLast().uppercased())
    }

    private static func taskState(_ text: String) -> (checked: Bool, rest: String)? {
        guard text.count >= 3 else { return nil }
        let marker = String(text.prefix(3))
        let checked: Bool
        switch marker {
        case "[ ]": checked = false
        case "[x]", "[X]": checked = true
        default: return nil
        }
        let after = text.dropFirst(3)
        guard after.isEmpty || after.first == " " else { return nil }
        return (checked, trimmedText(String(after)))
    }

    private static func listMarker(_ line: String) -> MarkdownListMarker? {
        let indent = leadingSpaces(line)
        let body = line.dropFirst(indent)
        guard let first = body.first else { return nil }
        var markerLength: Int
        var ordered = false
        var number = 1
        if first == "-" || first == "*" || first == "+" {
            guard body.count == 1 || body.dropFirst().first == " " else { return nil }
            markerLength = 1
        } else {
            let digits = body.prefix(while: { $0.isASCII && $0.isNumber })
            guard (1...9).contains(digits.count) else { return nil }
            let afterDigits = body.dropFirst(digits.count)
            guard let delimiter = afterDigits.first, delimiter == "." || delimiter == ")" else { return nil }
            let afterDelimiter = afterDigits.dropFirst()
            guard afterDelimiter.isEmpty || afterDelimiter.first == " " else { return nil }
            ordered = true
            number = Int(digits) ?? 1
            markerLength = digits.count + 1
        }
        let rest = body.dropFirst(markerLength)
        let spaces = rest.prefix(while: { $0 == " " }).count
        let padding = (rest.isEmpty || spaces > 4) ? 1 : spaces
        return MarkdownListMarker(
            ordered: ordered,
            number: number,
            indent: indent,
            contentIndent: indent + markerLength + padding,
            content: String(rest.dropFirst(padding))
        )
    }

    private static func atxHeading(_ text: String) -> (level: Int, text: String)? {
        let hashes = text.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return nil }
        let rest = text.dropFirst(hashes)
        guard rest.isEmpty || rest.first == " " else { return nil }
        var content = trimmedText(String(rest))
        let closing = content.reversed().prefix(while: { $0 == "#" }).count
        if closing > 0 {
            let head = content.dropLast(closing)
            if head.isEmpty || head.last == " " {
                content = trimmedText(String(head))
            }
        }
        return (hashes, content)
    }

    private static func setextUnderlineLevel(_ text: String) -> Int? {
        guard let first = text.first, first == "=" || first == "-", text.allSatisfy({ $0 == first }) else { return nil }
        return first == "=" ? 1 : 2
    }

    private static func isThematicBreak(_ text: String) -> Bool {
        let compact = text.filter { $0 != " " }
        guard compact.count >= 3, let first = compact.first, first == "-" || first == "*" || first == "_" else { return false }
        return compact.allSatisfy { $0 == first }
    }

    private static func fenceOpening(_ text: String) -> (character: Character, count: Int, info: String)? {
        guard let first = text.first, first == "`" || first == "~" else { return nil }
        let count = text.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        let info = trimmedText(String(text.dropFirst(count)))
        if first == "`" && info.contains("`") { return nil }
        return (first, count, info)
    }

    private static func isClosingFence(_ text: String, _ character: Character, _ minimum: Int) -> Bool {
        !text.isEmpty && text.count >= minimum && text.allSatisfy { $0 == character }
    }

    private static func tableAlignments(_ text: String) -> [MarkdownAlignment]? {
        guard text.contains("-"), text.contains("|") else { return nil }
        var alignments: [MarkdownAlignment] = []
        for cell in splitTableRow(text) {
            guard cell.contains("-"), cell.allSatisfy({ $0 == "-" || $0 == ":" }) else { return nil }
            let leading = cell.hasPrefix(":")
            let trailing = cell.hasSuffix(":")
            if leading && trailing {
                alignments.append(.center)
            } else if trailing {
                alignments.append(.trailing)
            } else {
                alignments.append(.leading)
            }
        }
        return alignments.isEmpty ? nil : alignments
    }

    private static func splitTableRow(_ text: String) -> [String] {
        var row = trimmedText(text)
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|") && !row.hasSuffix("\\|") { row.removeLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for character in row {
            if escaped {
                current.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
                current.append(character)
            } else if character == "|" {
                cells.append(trimmedText(current))
                current = ""
            } else {
                current.append(character)
            }
        }
        cells.append(trimmedText(current))
        return cells
    }

    private static func leadingSpaces(_ line: String) -> Int {
        line.prefix(while: { $0 == " " }).count
    }

    private static func removingIndent(_ line: String, upTo width: Int) -> String {
        String(line.dropFirst(min(leadingSpaces(line), width)))
    }

    private static func isBlank(_ line: String) -> Bool {
        line.allSatisfy { $0 == " " || $0 == "\t" }
    }

    private static func trimmedText(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces)
    }
}

enum MarkdownDocumentCache {
    nonisolated(unsafe) private static let cache: NSCache<NSString, MarkdownBlocksBox> = {
        let cache = NSCache<NSString, MarkdownBlocksBox>()
        cache.countLimit = 32
        return cache
    }()

    nonisolated static func blocks(for markdown: String) -> [MarkdownBlock] {
        let key = NSString(string: markdown)
        if let hit = cache.object(forKey: key) { return hit.blocks }
        let blocks = MarkdownParser.parse(markdown)
        cache.setObject(MarkdownBlocksBox(blocks: blocks), forKey: key)
        return blocks
    }
}

private final class MarkdownBlocksBox {
    let blocks: [MarkdownBlock]

    init(blocks: [MarkdownBlock]) {
        self.blocks = blocks
    }
}

struct MarkdownLoadedImage: @unchecked Sendable {
    let image: UIImage
}

enum MarkdownImageLoader {
    nonisolated(unsafe) private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 160 * 1024 * 1024
        return cache
    }()

    nonisolated static func cached(_ source: String) -> MarkdownLoadedImage? {
        cache.object(forKey: NSString(string: source)).map(MarkdownLoadedImage.init(image:))
    }

    nonisolated static func load(_ source: String) async -> MarkdownLoadedImage? {
        let key = NSString(string: source)
        if let cached = cache.object(forKey: key) {
            return MarkdownLoadedImage(image: cached)
        }
        let loaded = await Task.detached(priority: .utility) { () -> MarkdownLoadedImage? in
            guard let data = await MarkdownImageLoader.imageData(for: source),
                  let image = MarkdownImageLoader.downsampled(data) else { return nil }
            return MarkdownLoadedImage(image: image)
        }.value
        if let loaded {
            let pixels = Int(loaded.image.size.width * loaded.image.scale * loaded.image.size.height * loaded.image.scale)
            cache.setObject(loaded.image, forKey: key, cost: pixels * 4)
        }
        return loaded
    }

    nonisolated private static func downsampled(_ data: Data, maxPixels: Int = 1400) -> UIImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options) else { return UIImage(data: data) }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) else { return UIImage(data: data) }
        return UIImage(cgImage: cgImage)
    }

    nonisolated static func imageData(for source: String) async -> Data? {
        if source.hasPrefix("data:") {
            guard source.hasPrefix("data:image/"), let range = source.range(of: ";base64,") else { return nil }
            return Data(base64Encoded: String(source[range.upperBound...]), options: .ignoreUnknownCharacters)
        }
        guard let url = URL(string: source), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 30
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        request.setValue("image/avif,image/webp,image/apng,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
            return data
        } catch {
            return nil
        }
    }
}

struct MarkdownView: View {
    private let blocks: [MarkdownBlock]
    private let onToggleTask: ((Int) -> Void)?

    init(_ markdown: String, onToggleTask: ((Int) -> Void)? = nil) {
        blocks = MarkdownDocumentCache.blocks(for: markdown)
        self.onToggleTask = onToggleTask
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            ForEach(blocks.indices, id: \.self) { index in
                MarkdownBlockView(block: blocks[index], onToggleTask: onToggleTask)
                    .id(index)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MarkdownSearchQueryKey: EnvironmentKey {
    static let defaultValue = ""
}

extension EnvironmentValues {
    var markdownSearchQuery: String {
        get { self[MarkdownSearchQueryKey.self] }
        set { self[MarkdownSearchQueryKey.self] = newValue }
    }
}

enum MarkdownSearch {
    static func matchBlocks(in blocks: [MarkdownBlock], query: String) -> [Int] {
        guard !query.isEmpty else { return [] }
        var matches: [Int] = []
        for (index, block) in blocks.enumerated() {
            let text = plainText(block)
            var searchStart = text.startIndex
            while let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<text.endIndex) {
                matches.append(index)
                searchStart = range.upperBound
            }
        }
        return matches
    }

    static func highlighted(_ text: AttributedString, query: String) -> AttributedString {
        guard !query.isEmpty else { return text }
        var result = text
        var searchStart = result.startIndex
        while let range = result[searchStart..<result.endIndex].range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) {
            result[range].backgroundColor = UIColor.systemYellow.withAlphaComponent(0.45)
            searchStart = range.upperBound
        }
        return result
    }

    private static func plainText(_ block: MarkdownBlock) -> String {
        switch block {
        case .heading(_, let text), .paragraph(let text):
            String(text.characters)
        case .list(_, _, let items):
            items.flatMap(\.blocks).map(plainText).joined(separator: "\n")
        case .quote(let children), .callout(_, let children):
            children.map(plainText).joined(separator: "\n")
        case .code(_, let text):
            text
        case .table(let table):
            (table.header + table.rows.flatMap { $0 }).map { String($0.characters) }.joined(separator: "\n")
        case .rule, .image:
            ""
        }
    }
}

private struct MarkdownBlocksView: View {
    let blocks: [MarkdownBlock]
    let onToggleTask: ((Int) -> Void)?
    var isLazy = false

    var body: some View {
        Group {
            if isLazy {
                LazyVStack(alignment: .leading, spacing: 12) { rows }
            } else {
                VStack(alignment: .leading, spacing: 12) { rows }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var rows: some View {
        ForEach(blocks.indices, id: \.self) { index in
            MarkdownBlockView(block: blocks[index], onToggleTask: onToggleTask)
        }
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let onToggleTask: ((Int) -> Void)?
    @Environment(\.markdownSearchQuery) private var searchQuery

    var body: some View {
        switch block {
        case .heading(let level, let text):
            Text(MarkdownSearch.highlighted(text, query: searchQuery))
                .font(headingFont(level))
                .fontWeight(level <= 3 ? .bold : .semibold)
                .textSelection(.enabled)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, level <= 2 ? 6 : 2)
        case .paragraph(let text):
            Text(MarkdownSearch.highlighted(text, query: searchQuery))
                .lineSpacing(3)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .list(let ordered, let start, let items):
            MarkdownListView(ordered: ordered, start: start, items: items, onToggleTask: onToggleTask)
        case .quote(let children):
            HStack(alignment: .top, spacing: 12) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 4)
                MarkdownBlocksView(blocks: children, onToggleTask: onToggleTask)
                    .foregroundStyle(.secondary)
            }
        case .callout(let kind, let children):
            VStack(alignment: .leading, spacing: 8) {
                Label(kind.title, systemImage: kind.symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(kind.tint)
                MarkdownBlocksView(blocks: children, onToggleTask: onToggleTask)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(kind.tint.opacity(0.10))
            )
        case .code(let language, let text):
            MarkdownCodeView(language: language, text: text)
        case .rule:
            Divider().padding(.vertical, 4)
        case .table(let table):
            MarkdownTableView(table: table)
        case .image(let alt, let source, let title):
            MarkdownImageView(alt: alt, source: source, title: title)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: Font.largeTitle
        case 2: Font.title
        case 3: Font.title2
        case 4: Font.title3
        case 5: Font.headline
        default: Font.subheadline
        }
    }
}

private struct MarkdownListView: View {
    let ordered: Bool
    let start: Int
    let items: [MarkdownListItem]
    let onToggleTask: ((Int) -> Void)?

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 6) {
            ForEach(items.indices, id: \.self) { index in
                let item = items[index]
                let checked = item.task?.isChecked ?? false
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    markerView(for: item, number: start + index)
                    MarkdownBlocksView(blocks: item.blocks, onToggleTask: onToggleTask)
                        .foregroundStyle(checked ? Color.secondary : Color.primary)
                        .strikethrough(checked)
                }
            }
        }
    }

    @ViewBuilder
    private func markerView(for item: MarkdownListItem, number: Int) -> some View {
        if let task = item.task {
            checkbox(task)
        } else if !ordered, !item.blocks.isEmpty, item.blocks.allSatisfy({ if case .image = $0 { true } else { false } }) {
            Color.clear.frame(width: 22, height: 1)
        } else if ordered {
            Text("\(number).")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 22, alignment: .trailing)
        } else {
            Text("•")
                .foregroundStyle(.secondary)
                .frame(width: 22, alignment: .trailing)
        }
    }

    @ViewBuilder
    private func checkbox(_ task: MarkdownTask) -> some View {
        let icon = Image(systemName: task.isChecked ? "checkmark.circle.fill" : "circle")
            .font(.body)
            .foregroundStyle(task.isChecked ? Color.accentColor : Color.secondary)
            .frame(width: 22)
        if let onToggleTask {
            Button {
                onToggleTask(task.line)
            } label: {
                icon
            }
            .buttonStyle(.plain)
            .accessibilityLabel(task.isChecked ? "Completed task" : "Open task")
        } else {
            icon
        }
    }
}

private struct MarkdownCodeView: View {
    let language: String
    let text: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language.lowercased())
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button {
                    UIPasteboard.general.string = text
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(.system(.callout, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: false)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
    }
}

private struct MarkdownTableView: View {
    let table: MarkdownTable

    private var columnCount: Int { table.alignments.count }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            grid
            ScrollView(.horizontal, showsIndicators: false) { grid }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.secondary.opacity(0.25), lineWidth: 0.5)
        )
    }

    private var grid: some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            cellRow(table.header, isHeader: true)
            ForEach(table.rows.indices, id: \.self) { index in
                separatorRow()
                cellRow(table.rows[index], isHeader: false)
            }
        }
    }

    private func cellRow(_ cells: [AttributedString], isHeader: Bool) -> some View {
        GridRow {
            ForEach(0..<columnCount, id: \.self) { column in
                Text(cells[column])
                    .font(isHeader ? Font.body.weight(.semibold) : Font.body)
                    .multilineTextAlignment(textAlignment(table.alignments[column]))
                    .frame(minWidth: 96, maxWidth: .infinity, alignment: frameAlignment(table.alignments[column]))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .textSelection(.enabled)
            }
        }
    }

    private func separatorRow() -> some View {
        GridRow {
            Rectangle()
                .fill(Color.secondary.opacity(0.3))
                .frame(height: 0.5)
                .gridCellColumns(columnCount)
        }
    }

    private func frameAlignment(_ value: MarkdownAlignment) -> Alignment {
        switch value {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    private func textAlignment(_ value: MarkdownAlignment) -> TextAlignment {
        switch value {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }
}

private enum MarkdownImagePhase {
    case loading
    case loaded(MarkdownLoadedImage)
    case failed
}

private struct MarkdownImageView: View {
    let alt: String
    let source: String
    let title: String?
    @State private var phase: MarkdownImagePhase
    @State private var isViewerPresented = false

    init(alt: String, source: String, title: String?) {
        self.alt = alt
        self.source = source
        self.title = title
        _phase = State(initialValue: MarkdownImageLoader.cached(source).map(MarkdownImagePhase.loaded) ?? .loading)
    }

    private var displayAlt: String { alt.isEmpty ? "Image" : alt }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch phase {
            case .loading:
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(.secondarySystemBackground))
                    .frame(height: 160)
                    .overlay { ProgressView() }
            case .loaded(let loaded):
                Image(uiImage: loaded.image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 520)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(Rectangle())
                    .onTapGesture { isViewerPresented = true }
                    .accessibilityLabel(displayAlt)
            case .failed:
                HStack(spacing: 8) {
                    Image(systemName: "photo")
                        .foregroundStyle(.secondary)
                    Text(displayAlt)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(.secondarySystemBackground))
                )
            }
            if let title, !title.isEmpty {
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: source) {
            if case .loaded = phase { return }
            if let loaded = await MarkdownImageLoader.load(source) {
                phase = .loaded(loaded)
            } else {
                phase = .failed
            }
        }
        .fullScreenCover(isPresented: $isViewerPresented) {
            if case .loaded(let loaded) = phase {
                MarkdownImageViewer(image: loaded.image, label: displayAlt)
            }
        }
    }
}

private struct MarkdownImageViewer: View {
    let image: UIImage
    let label: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale)
                .padding()
                .gesture(magnification)
                .onTapGesture(count: 2) {
                    withAnimation(reduceMotion ? nil : .snappy) {
                        scale = scale > 1 ? 1 : 2.5
                        baseScale = scale
                    }
                }
                .accessibilityLabel(label)
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .colorScheme(.dark)
            .padding(16)
            .accessibilityLabel("Close")
        }
    }

    private var magnification: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                scale = min(max(baseScale * value.magnification, 1), 6)
            }
            .onEnded { _ in
                baseScale = scale
            }
    }
}

#Preview("Markdown") {
    ScrollView {
        MarkdownView(markdownPreviewSample, onToggleTask: { _ in })
            .padding()
    }
}

private let markdownPreviewSample = """
# Heading 1
## Heading 2
### Heading 3

Setext Heading
==============

Paragraph with **bold**, *italic*, ~~strike~~, `inline code`, a [link](https://apple.com), an <https://swift.org> autolink, and a bare https://developer.apple.com URL.
Soft line continues here.  
Hard break above, an escaped \\*asterisk\\* and \\# hash.<br>HTML break.

Reference link to [Docs][docs] and [Swift].

- Bullet one
- Bullet two
  - Nested bullet
    - Deeper bullet

1. First
2. Second
   1. Nested ordered

- [ ] Open task
- [x] Finished task

> Quoted text with **emphasis**.
> > Nested quote

> [!NOTE]
> Helpful note.

> [!WARNING]
> Be careful.

```swift
let greeting = "Hello, Markdown"
print(greeting)
```

    indented code block

---

| Left | Center | Right |
| :--- | :---: | ---: |
| a | b | c |
| longer cell | `code` | 1 |

![Placeholder](https://picsum.photos/seed/markdown/600/300 "A remote photo")

![Inline data](data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=)

[docs]: https://developer.apple.com/documentation
[swift]: https://swift.org
"""
