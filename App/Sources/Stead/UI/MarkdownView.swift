import SwiftUI
import UIKit

// Лёгкий рендер описания образа Docker Hub: markdown (заголовки, абзацы,
// списки, цитаты, код, ссылки, жирный/курсив) + чистка простого HTML
// (`<p>`, `<a>`, `<img>`, `<br>`, сущности). Сырые `[![…]]`, `[]()` и теги
// на экран не попадают.

struct MarkdownDocumentView: View {
    let blocks: [MarkdownBlock]

    init(_ text: String) {
        blocks = MarkdownParser.parse(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                blockView(block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.openURL, OpenURLAction { url in
            let scheme = url.scheme?.lowercased() ?? ""
            guard scheme == "http" || scheme == "https" || scheme == "mailto" else {
                return .discarded
            }
            UIApplication.shared.open(url)
            return .handled
        })
    }

    @ViewBuilder
    private func blockView(_ block: MarkdownBlock) -> some View {
        switch block {
        case .heading(let level, let text):
            let size: CGFloat = level <= 1 ? 20 : (level == 2 ? 17 : (level == 3 ? 15.5 : 14.5))
            Text(MarkdownParser.inline(text))
                .font(.system(size: size, weight: .bold))
                .foregroundStyle(SteadColors.label)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, level <= 2 ? 6 : 2)
        case .paragraph(let text):
            Text(MarkdownParser.inline(text))
                .font(SteadFont.body)
                .foregroundStyle(SteadColors.label)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        case .bullet(let text, let indent):
            HStack(alignment: .top, spacing: 7) {
                Text("•")
                    .font(SteadFont.body)
                    .foregroundStyle(SteadColors.label2)
                Text(MarkdownParser.inline(text))
                    .font(SteadFont.body)
                    .foregroundStyle(SteadColors.label)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(.leading, CGFloat(indent) * 12)
        case .numbered(let marker, let text, let indent):
            HStack(alignment: .top, spacing: 7) {
                Text("\(marker).")
                    .font(SteadFont.body.monospacedDigit())
                    .foregroundStyle(SteadColors.label2)
                    .frame(minWidth: 18, alignment: .trailing)
                Text(MarkdownParser.inline(text))
                    .font(SteadFont.body)
                    .foregroundStyle(SteadColors.label)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .padding(.leading, CGFloat(indent) * 12)
        case .quote(let text):
            HStack(alignment: .top, spacing: 9) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(SteadColors.blue.opacity(0.55))
                    .frame(width: 3)
                Text(MarkdownParser.inline(text))
                    .font(SteadFont.body)
                    .foregroundStyle(SteadColors.label2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .code(let text):
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(SteadColors.label)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .blocksPageSwipe(in: "mainPager")
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SteadColors.bg3, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        case .divider:
            Rectangle()
                .fill(SteadColors.sep)
                .frame(height: 0.6)
                .padding(.vertical, 3)
        case .image(let url, let maxHeight):
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .frame(maxHeight: maxHeight)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                case .failure:
                    EmptyView()
                default:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

enum MarkdownBlock {
    case heading(Int, String)
    case paragraph(String)
    case bullet(String, Int)
    case numbered(String, String, Int)
    case quote(String)
    case code(String)
    case divider
    case image(URL, CGFloat)
}

enum MarkdownParser {
    static func parse(_ raw: String) -> [MarkdownBlock] {
        let prepared = prepare(raw)
        var blocks: [MarkdownBlock] = []
        var paragraphLines: [String] = []
        var codeLines: [String] = []
        var inCode = false

        func flushParagraph() {
            guard !paragraphLines.isEmpty else { return }
            let text = paragraphLines.joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            paragraphLines.removeAll()
            if !text.isEmpty { blocks.append(.paragraph(text)) }
        }

        for line in prepared.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if inCode {
                if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                    blocks.append(.code(codeLines.joined(separator: "\n")))
                    codeLines.removeAll()
                    inCode = false
                } else {
                    codeLines.append(line)
                }
                continue
            }
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flushParagraph()
                inCode = true
                continue
            }
            if trimmed.isEmpty {
                flushParagraph()
                continue
            }
            if let heading = headingText(trimmed) {
                flushParagraph()
                blocks.append(.heading(heading.0, heading.1))
                continue
            }
            if isDivider(trimmed) {
                flushParagraph()
                blocks.append(.divider)
                continue
            }
            if let images = imageLine(trimmed) {
                flushParagraph()
                blocks.append(contentsOf: images)
                continue
            }
            if trimmed.hasPrefix(">") {
                flushParagraph()
                let text = String(trimmed.dropFirst())
                    .trimmingCharacters(in: CharacterSet(charactersIn: " >"))
                if !text.isEmpty { blocks.append(.quote(text)) }
                continue
            }
            if let bullet = bulletText(line) {
                flushParagraph()
                blocks.append(bullet)
                continue
            }
            if let numbered = numberedText(line) {
                flushParagraph()
                blocks.append(numbered)
                continue
            }
            if trimmed.hasPrefix("|") || trimmed.hasSuffix("|") {
                // Таблицы markdown: строку-разделитель пропускаем, остальные
                // показываем ячейками через « · ».
                if trimmed.contains("---") { continue }
                let cells = trimmed.split(separator: "|", omittingEmptySubsequences: true)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                if cells.isEmpty { continue }
                flushParagraph()
                blocks.append(.paragraph(cells.joined(separator: " · ")))
                continue
            }
            paragraphLines.append(trimmed)
        }
        if inCode {
            blocks.append(.code(codeLines.joined(separator: "\n")))
        }
        flushParagraph()
        return blocks
    }

    private static func headingText(_ line: String) -> (Int, String)? {
        var level = 0
        var index = line.startIndex
        while index < line.endIndex, line[index] == "#", level < 6 {
            level += 1
            index = line.index(after: index)
        }
        guard level > 0, index < line.endIndex else { return nil }
        guard line[index] == " " else { return nil }
        var body = String(line[line.index(after: index)...])
            .trimmingCharacters(in: .whitespaces)
        while body.hasSuffix("#") { body.removeLast() }
        body = body.trimmingCharacters(in: .whitespaces)
        return body.isEmpty ? nil : (level, body)
    }

    private static func isDivider(_ line: String) -> Bool {
        let compact = line.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3 else { return false }
        return compact.allSatisfy { $0 == "-" } || compact.allSatisfy { $0 == "*" } || compact.allSatisfy { $0 == "_" }
    }

    private static func bulletText(_ line: String) -> MarkdownBlock? {
        let indent = leadingSpaces(line) / 2
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        for prefix in ["- ", "* ", "+ "] where trimmed.hasPrefix(prefix) {
            let text = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            if text.isEmpty { return nil }
            return .bullet(stripMarkdownImageTokens(text), min(indent, 3))
        }
        return nil
    }

    private static func numberedText(_ line: String) -> MarkdownBlock? {
        let indent = leadingSpaces(line) / 2
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        var digits = ""
        var index = trimmed.startIndex
        while index < trimmed.endIndex, trimmed[index].isNumber, digits.count < 4 {
            digits.append(trimmed[index])
            index = trimmed.index(after: index)
        }
        guard !digits.isEmpty, index < trimmed.endIndex else { return nil }
        guard trimmed[index] == "." || trimmed[index] == ")" else { return nil }
        let after = trimmed.index(after: index)
        guard after < trimmed.endIndex, trimmed[after] == " " else { return nil }
        let text = String(trimmed[trimmed.index(after: after)...]).trimmingCharacters(in: .whitespaces)
        if text.isEmpty { return nil }
        return .numbered(digits, stripMarkdownImageTokens(text), min(indent, 3))
    }

    private static func leadingSpaces(_ line: String) -> Int {
        var count = 0
        for ch in line {
            if ch == " " { count += 1 } else if ch == "\t" { count += 4 } else { break }
        }
        return count
    }

    /// Строка только из markdown-картинок → блоки изображений (только растровые
    /// http(s); SVG-бейджи shields.io не показываем).
    private static func imageLine(_ line: String) -> [MarkdownBlock]? {
        let pattern = #"^(!\[[^\]]*\]\([^)]+\)\s*)+$"#
        guard line.range(of: pattern, options: .regularExpression) != nil else { return nil }
        let imgPattern = #"!\[[^\]]*\]\(([^)\s]+)(?:\s+"[^"]*")?\)"#
        guard let regex = try? NSRegularExpression(pattern: imgPattern) else { return [] }
        let ns = line as NSString
        var result: [MarkdownBlock] = []
        for match in regex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
            guard match.numberOfRanges > 1 else { continue }
            let rawURL = ns.substring(with: match.range(at: 1))
            guard let url = rasterImageURL(rawURL) else { continue }
            let height: CGFloat = rawURL.contains("shields.io") || rawURL.contains("badge") ? 24 : 220
            result.append(.image(url, height))
        }
        return result
    }

    private static func rasterImageURL(_ raw: String) -> URL? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("//") { value = "https:" + value }
        guard value.lowercased().hasPrefix("http://") || value.lowercased().hasPrefix("https://") else {
            return nil
        }
        let path = value.components(separatedBy: "?").first?.lowercased() ?? value.lowercased()
        if path.hasSuffix(".svg") || path.contains("shields.io") || path.contains("badge") {
            return nil
        }
        let raster = [".png", ".jpg", ".jpeg", ".gif", ".webp"]
        guard raster.contains(where: { path.hasSuffix($0) }) else { return nil }
        return URL(string: value)
    }

    private static func stripMarkdownImageTokens(_ text: String) -> String {
        let pattern = #"!\[[^\]]*\]\([^)]*\)"#
        return text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Готовит текст: HTML → markdown, ссылки с картинками → картинки,
    /// комментарии/теги убираем, сущности декодируем.
    static func prepare(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")

        text = removeMatches(#"<!--[\s\S]*?-->"#, in: text)
        text = replaceMatches(#"\[!\[([^\]]*)\]\(([^)]+)\)\]\([^)]*\)"#, in: text, with: "![$1]($2)")
        text = replaceMatches(#"<a\b[^>]*>\s*(<img\b[^>]*>)\s*</a>"#, in: text, with: "$1", options: [.caseInsensitive])
        text = replaceMatches(#"<a\b[^>]*href=["']([^"']+)["'][^>]*>([^<]+)</a>"#, in: text, with: "[$2]($1)", options: [.caseInsensitive])
        text = replaceImgTags(in: text)
        text = replaceMatches(#"<h([1-6])[^>]*>"#, in: text, with: "\n# ")
        text = replaceMatches(#"</h[1-6]>"#, in: text, with: "\n")
        text = replaceMatches(#"<br\s*/?>"#, in: text, with: "\n")
        text = replaceMatches(#"</(p|div|tr|table|ul|ol|section|center)>"#, in: text, with: "\n")
        text = replaceMatches(#"<(p|div|tr|table|ul|ol|section|center)\b[^>]*>"#, in: text, with: "\n")
        text = replaceMatches(#"<li\b[^>]*>"#, in: text, with: "\n- ")
        text = replaceMatches(#"</li>"#, in: text, with: "\n")
        text = replaceMatches(#"<code\b[^>]*>"#, in: text, with: "`")
        text = replaceMatches(#"</code>"#, in: text, with: "`")
        text = replaceMatches(#"<strong\b[^>]*>"#, in: text, with: "**")
        text = replaceMatches(#"</strong>"#, in: text, with: "**")
        text = replaceMatches(#"<b\b[^>]*>"#, in: text, with: "**")
        text = replaceMatches(#"</b>"#, in: text, with: "**")
        text = replaceMatches(#"<em\b[^>]*>"#, in: text, with: "_")
        text = replaceMatches(#"</em>"#, in: text, with: "_")
        text = replaceMatches(#"<i\b[^>]*>"#, in: text, with: "_")
        text = replaceMatches(#"</i>"#, in: text, with: "_")
        text = replaceMatches(#"<https?://[^ >]+>"#, in: text, with: { value in
            String(value.dropFirst().dropLast())
        })
        text = removeMatches(#"<[^>]+>"#, in: text)
        text = removeMatches(#"\[\]\([^)]*\)"#, in: text)
        text = fixMarkdownLinks(in: text)
        text = decodeEntities(text)
        return text
    }

    private static func replaceImgTags(in text: String) -> String {
        let pattern = #"<img\b[^>]*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        let ns = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let tag = ns.substring(with: match.range)
            let src = attribute("src", in: tag) ?? ""
            let alt = attribute("alt", in: tag) ?? ""
            result += "\n![\(alt)](\(src))\n"
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    private static func attribute(_ name: String, in tag: String) -> String? {
        let pattern = #"\b\#(name)\s*=\s*["']([^"']*)["']"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = tag as NSString
        guard let match = regex.firstMatch(in: tag, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    /// Markdown-ссылки: protocol-relative `//` → `https://`, невалидные
    /// (относительные) ссылки оставляем текстом, чтобы не было сырых `[]()`.
    private static func fixMarkdownLinks(in text: String) -> String {
        let pattern = #"(?<!!)\[([^\]\n]+)\]\(([^)\s]+)(?:\s+"[^"]*")?\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let label = ns.substring(with: match.range(at: 1))
            var url = ns.substring(with: match.range(at: 2))
            if url.hasPrefix("//") { url = "https:" + url }
            let lower = url.lowercased()
            if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") {
                result += "[\(label)](\(url))"
            } else {
                result += label
            }
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    private static func replaceMatches(
        _ pattern: String,
        in text: String,
        with template: String,
        options: NSRegularExpression.Options = [.caseInsensitive]
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return text }
        let ns = text as NSString
        return regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: template)
    }

    private static func replaceMatches(
        _ pattern: String,
        in text: String,
        with transform: (String) -> String
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let ns = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += transform(ns.substring(with: match.range))
            cursor = match.range.location + match.range.length
        }
        result += ns.substring(from: cursor)
        return result
    }

    private static func removeMatches(_ pattern: String, in text: String) -> String {
        replaceMatches(pattern, in: text, with: "")
    }

    static func decodeEntities(_ input: String) -> String {
        var text = input
        let named: [(String, String)] = [
            ("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&hellip;", "…"),
            ("&mdash;", "—"), ("&ndash;", "–"), ("&copy;", "©"), ("&middot;", "·"),
        ]
        for (entity, replacement) in named {
            text = text.replacingOccurrences(of: entity, with: replacement, options: .caseInsensitive)
        }
        if text.contains("&#") {
            let pattern = #"&#(x?[0-9A-Fa-f]+);"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let ns = text as NSString
                var result = ""
                var cursor = 0
                for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                    result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
                    let raw = ns.substring(with: match.range(at: 1))
                    let value: UInt32?
                    if raw.lowercased().hasPrefix("x") {
                        value = UInt32(raw.dropFirst(), radix: 16)
                    } else {
                        value = UInt32(raw, radix: 10)
                    }
                    if let value, let scalar = UnicodeScalar(value) {
                        result.append(Character(scalar))
                    }
                    cursor = match.range.location + match.range.length
                }
                result += ns.substring(from: cursor)
                text = result
            }
        }
        return text
    }

    static func inline(_ raw: String) -> AttributedString {
        var text = stripMarkdownImageTokens(raw)
        text = fixMarkdownLinks(in: text)
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        options.failurePolicy = .returnPartiallyParsedIfPossible
        var attributed = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
        let runs = Array(attributed.runs)
        for run in runs {
            if let intent = run.inlinePresentationIntent, intent.contains(.code) {
                attributed[run.range].font = .system(size: 14, design: .monospaced)
                attributed[run.range].foregroundColor = SteadColors.label
                attributed[run.range].backgroundColor = SteadColors.bg3
            }
            if run.link != nil {
                attributed[run.range].foregroundColor = SteadColors.blue
            }
            if let intent = run.inlinePresentationIntent, intent.contains(.strikethrough) {
                attributed[run.range].strikethroughStyle = .single
            }
        }
        return attributed
    }
}
