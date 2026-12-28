import AppKit
import SwiftUI

enum AgentMarkdown {
    static func containsMarkup(_ text: String) -> Bool {
        let block = #"^ {0,3}(#{1,6}\s+\S|[`~]{3,}|>\s+\S|[-*+]\s+\S|\d+[.)]\s+\S|([-*_]\s*){3,}$)"#
        let inline = #"\[[^\]\n]+\]\([^)\n]+\)|\*\*[^*\n]+\*\*|~~[^~\n]+~~|`[^`\n]+`|(?<!\w)\*[^*\n]+\*(?!\w)|(?<!\w)_{1,2}[^_\n]+_{1,2}(?!\w)"#
        let lines = text.components(separatedBy: "\n")
        return lines.contains { $0.range(of: block, options: .regularExpression) != nil }
            || text.range(of: inline, options: .regularExpression) != nil
            || lines.indices.dropLast().contains { index in
                (lines[index].contains("|") &&
                lines[index + 1].range(
                    of: #"^ {0,3}\|? *:?-{3,}:? *(\| *:?-{3,}:? *)+\|?$"#,
                    options: .regularExpression
                ) != nil) ||
                (!lines[index].isEmpty &&
                 lines[index + 1].range(of: #"^ {0,3}={3,}\s*$"#, options: .regularExpression) != nil)
            }
    }
}

enum AgentLink {
    enum OpenError: LocalizedError {
        case unsupported, remoteLink, missingDirectory, invalidFile, missingFile, openFailed

        var errorDescription: String? {
            switch self {
            case .unsupported: "仅支持打开 HTTP / HTTPS 网页和本地文件。"
            case .remoteLink: "远端会话只可打开 HTTP / HTTPS 链接。"
            case .missingDirectory: "无法解析相对路径：当前会话的工作目录未知。"
            case .invalidFile: "本地文件链接无效。"
            case .missingFile: "文件不存在或无法访问。"
            case .openFailed: "系统无法打开此链接，请检查默认浏览器或文件关联应用。"
            }
        }
    }

    static func resolve(_ link: URL, directory: URL?) throws -> URL {
        if let scheme = link.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            guard let host = link.host, !host.isEmpty else { throw OpenError.unsupported }
            return link
        }
        guard link.scheme == nil || link.isFileURL else { throw OpenError.unsupported }
        guard let components = URLComponents(url: link, resolvingAgainstBaseURL: false),
              components.host == nil || components.host == "" || components.host?.lowercased() == "localhost",
              components.user == nil, components.password == nil, components.port == nil,
              components.query == nil else { throw OpenError.invalidFile }
        guard link.isFileURL || components.host == nil else { throw OpenError.invalidFile }
        let path = components.path
        guard !path.isEmpty, !path.contains("\0") else { throw OpenError.invalidFile }
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path).standardizedFileURL
        }
        guard !link.isFileURL else { throw OpenError.invalidFile }
        guard let directory else { throw OpenError.missingDirectory }
        return directory.appendingPathComponent(path).standardizedFileURL
    }

    @MainActor
    static func open(_ link: URL, directory: URL?, using opener: (URL) -> Bool) throws {
        let url = try resolve(link, directory: directory)
        if url.isFileURL, !FileManager.default.fileExists(atPath: url.path) {
            throw OpenError.missingFile
        }
        guard opener(url) else { throw OpenError.openFailed }
    }
}

enum AgentMarkdownSection: Equatable {
    case text(String)
    case code(String)

    static func split(_ text: String) -> [Self] {
        guard text.contains("```") || text.contains("~~~") else { return [.text(text)] }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var sections: [Self] = []
        var start = 0
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let indent = line.prefix { $0 == " " }.count
            let opening = line.dropFirst(indent)
            guard indent <= 3, let marker = opening.first, marker == "`" || marker == "~" else {
                index += 1
                continue
            }
            let length = opening.prefix { $0 == marker }.count
            guard length >= 3, marker != "`" || !opening.dropFirst(length).contains("`") else {
                index += 1
                continue
            }
            if start < index {
                sections.append(.text(lines[start..<index].joined(separator: "\n")))
            }

            index += 1
            var code: [String] = []
            while index < lines.count {
                let line = lines[index]
                let spaces = line.prefix { $0 == " " }.count
                let candidate = line.dropFirst(spaces)
                let closingLength = candidate.prefix { $0 == marker }.count
                index += 1
                if spaces <= 3, closingLength >= length, candidate.dropFirst(closingLength).allSatisfy(\.isWhitespace) {
                    break
                }
                code.append(String(line.dropFirst(min(indent, spaces))))
            }
            sections.append(.code(code.joined(separator: "\n")))
            start = index
        }
        if sections.isEmpty { return [.text(text)] }
        if start < lines.count { sections.append(.text(lines[start...].joined(separator: "\n"))) }
        return sections
    }
}

private enum MarkdownBlock {
    case paragraph(String)
    case heading(Int, String)
    case quote(String)
    case list(String, String)
    case code(String)
    case table([[String]])
    case rule

    static func parse(_ text: String) -> [MarkdownBlock] {
        AgentMarkdownSection.split(text).flatMap { section -> [MarkdownBlock] in
            switch section {
            case .text(let value): parseText(value)
            case .code(let value): [.code(value)]
            }
        }
    }

    private static func parseText(_ text: String) -> [MarkdownBlock] {
        let lines = text.components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = []
        var paragraph: [String] = []

        func flushParagraph() {
            if !paragraph.isEmpty {
                blocks.append(.paragraph(paragraph.joined(separator: "\n")))
                paragraph.removeAll()
            }
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if line.contains("|"), index < lines.count,
                      lines[index].range(
                        of: #"^ {0,3}\|? *:?-{3,}:? *(\| *:?-{3,}:? *)+\|?$"#,
                        options: .regularExpression
                      ) != nil {
                flushParagraph()
                var rows = [tableCells(line)]
                index += 1
                while index < lines.count, lines[index].contains("|"),
                      !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                    rows.append(tableCells(lines[index]))
                    index += 1
                }
                blocks.append(.table(rows))
            } else if !trimmed.isEmpty, index < lines.count,
                      lines[index].range(of: #"^ {0,3}(={3,}|-{3,})\s*$"#, options: .regularExpression) != nil {
                flushParagraph()
                blocks.append(.heading(lines[index].contains("=") ? 1 : 2, trimmed))
                index += 1
            } else if trimmed.range(of: #"^([-*_]\s*){3,}$"#, options: .regularExpression) != nil {
                flushParagraph()
                blocks.append(.rule)
            } else if trimmed.isEmpty {
                flushParagraph()
            } else if let match = line.range(of: #"^ {0,3}#{1,6} "#, options: .regularExpression) {
                flushParagraph()
                blocks.append(.heading(line[match].filter { $0 == "#" }.count, String(line[match.upperBound...])))
            } else if let match = line.range(of: #"^ {0,3}> ?"#, options: .regularExpression) {
                flushParagraph()
                blocks.append(.quote(String(line[match.upperBound...])))
            } else if let match = line.range(of: #"^ {0,3}([-*+]|\d+[.)]) "#, options: .regularExpression) {
                flushParagraph()
                let marker = line[match].trimmingCharacters(in: .whitespaces)
                blocks.append(.list(marker.first?.isNumber == true ? marker : "•", String(line[match.upperBound...])))
            } else {
                paragraph.append(line)
            }
        }
        flushParagraph()
        return blocks
    }

    private static func tableCells(_ line: String) -> [String] {
        line.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "|"))
            .split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }
}

enum AgentTextStyle {
    case body, reasoning, command, output, codeBlock

    var font: NSFont {
        switch self {
        case .body: .systemFont(ofSize: NSFont.systemFontSize)
        case .reasoning: .systemFont(ofSize: 12)
        case .command, .codeBlock: .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        case .output: .monospacedSystemFont(ofSize: 11, weight: .regular)
        }
    }

    var color: NSColor { self == .reasoning ? .secondaryLabelColor : .labelColor }
}

@MainActor
enum AgentRichText {
    static func render(_ text: String, markdown: Bool = true, style: AgentTextStyle = .body) -> NSAttributedString {
        guard markdown, AgentMarkdown.containsMarkup(text) else {
            return NSAttributedString(string: text, attributes: [.font: style.font, .foregroundColor: style.color])
        }
        let result = NSMutableAttributedString(string: "")
        for block in MarkdownBlock.parse(text) {
            if result.length > 0, result.mutableString.character(at: result.length - 1) != 10 {
                result.append(NSAttributedString(string: "\n"))
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.paragraphSpacing = 8
            let content: NSMutableAttributedString
            switch block {
            case .paragraph(let value):
                content = inline(value, style: style)
            case .heading(let level, let value):
                content = inline(value, style: style, font: .systemFont(
                    ofSize: level == 1 ? 22 : level == 2 ? 18 : 15, weight: .bold
                ))
            case .quote(let value):
                content = inline(value, style: style)
                content.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor,
                                     range: NSRange(location: 0, length: content.length))
                paragraph.firstLineHeadIndent = 10
                paragraph.headIndent = 10
            case .list(let marker, let value):
                content = inline(value, style: style)
                content.insert(NSAttributedString(string: "\(marker)\t", attributes: [
                    .font: style.font, .foregroundColor: style.color
                ]), at: 0)
                let indent = max(20, (marker as NSString).size(withAttributes: [.font: style.font]).width + 8)
                paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                paragraph.headIndent = indent
                paragraph.paragraphSpacing = 4
            case .code(let value):
                content = NSMutableAttributedString(string: value, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: style.font.pointSize, weight: .regular),
                    .foregroundColor: style.color, .backgroundColor: NSColor.textBackgroundColor
                ])
                paragraph.firstLineHeadIndent = 10
                paragraph.headIndent = 10
            case .table(let rows):
                appendTable(rows, to: result, style: style)
                continue
            case .rule:
                content = NSMutableAttributedString(string: "────────", attributes: [
                    .font: style.font, .foregroundColor: NSColor.separatorColor
                ])
            }
            content.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: content.length))
            result.append(content)
        }
        return result
    }

    private static func inline(_ text: String, style: AgentTextStyle, font: NSFont? = nil) -> NSMutableAttributedString {
        let baseFont = font ?? style.font
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        do {
            let parsed = try AttributedString(markdown: text, options: options)
            let result = NSMutableAttributedString(string: "")
            for run in parsed.runs {
                let intent = run.inlinePresentationIntent ?? []
                var runFont = intent.contains(.code)
                    ? NSFont.monospacedSystemFont(ofSize: baseFont.pointSize, weight: .regular) : baseFont
                if intent.contains(.stronglyEmphasized) {
                    runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .boldFontMask)
                }
                if intent.contains(.emphasized) {
                    runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask)
                }
                var attributes: [NSAttributedString.Key: Any] = [.font: runFont, .foregroundColor: style.color]
                if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if intent.contains(.code) { attributes[.backgroundColor] = NSColor.quaternaryLabelColor }
                if let link = run.link { attributes[.link] = link }
                result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
            }
            return result
        } catch {
            NSLog("[TermRelay] Inline Markdown parsing failed: %@", error.localizedDescription)
            return NSMutableAttributedString(string: text, attributes: [.font: baseFont, .foregroundColor: style.color])
        }
    }

    private static func appendTable(_ rows: [[String]], to result: NSMutableAttributedString, style: AgentTextStyle) {
        let table = NSTextTable()
        table.numberOfColumns = rows.map(\.count).max() ?? 1
        table.layoutAlgorithm = .fixedLayoutAlgorithm
        table.collapsesBorders = true
        table.setValue(100, type: .percentageValueType, for: .width)
        for (rowIndex, row) in rows.enumerated() {
            for column in 0..<table.numberOfColumns {
                let cell = NSTextTableBlock(table: table, startingRow: rowIndex, rowSpan: 1,
                                            startingColumn: column, columnSpan: 1)
                cell.setValue(100 / CGFloat(table.numberOfColumns), type: .percentageValueType, for: .width)
                cell.setWidth(6, type: .absoluteValueType, for: .padding)
                cell.setWidth(0.5, type: .absoluteValueType, for: .border)
                cell.setBorderColor(.separatorColor)
                cell.backgroundColor = rowIndex == 0 ? .controlBackgroundColor : .textBackgroundColor
                let paragraph = NSMutableParagraphStyle()
                paragraph.textBlocks = [cell]
                let value = column < row.count ? row[column] : ""
                let content = inline(value, style: style, font: rowIndex == 0
                    ? NSFontManager.shared.convert(style.font, toHaveTrait: .boldFontMask) : style.font)
                content.append(NSAttributedString(string: "\n"))
                content.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: content.length))
                result.append(content)
            }
        }
    }
}

private struct AgentLinkDirectoryKey: EnvironmentKey {
    static let defaultValue: URL? = nil
}

private struct PeerFileLinkHandlerKey: EnvironmentKey {
    static let defaultValue: (@MainActor (PeerFileLink) -> Void)? = nil
}

extension EnvironmentValues {
    var openPeerFileLink: (@MainActor (PeerFileLink) -> Void)? {
        get { self[PeerFileLinkHandlerKey.self] }
        set { self[PeerFileLinkHandlerKey.self] = newValue }
    }

    var agentLinkDirectory: URL? {
        get { self[AgentLinkDirectoryKey.self] }
        set { self[AgentLinkDirectoryKey.self] = newValue }
    }
}

struct AgentMarkdownView: NSViewRepresentable {
    let text: String
    var markdown = true
    var style: AgentTextStyle = .body
    var allowsFileLinks = true
    @Environment(\.agentLinkDirectory) private var linkDirectory
    @Environment(\.openPeerFileLink) private var openPeerFileLink

    func makeNSView(context: Context) -> AgentSelectableTextView {
        AgentSelectableTextView(frame: .zero)
    }

    func updateNSView(_ view: AgentSelectableTextView, context: Context) {
        view.linkDirectory = linkDirectory
        view.allowsFileLinks = allowsFileLinks
        view.openPeerFileLink = openPeerFileLink
        view.update(text: text, markdown: markdown, style: style)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AgentSelectableTextView, context: Context) -> CGSize? {
        if style == .codeBlock { return nsView.contentSize(for: .greatestFiniteMagnitude) }
        return nsView.contentSize(for: proposal.width ?? 400)
    }
}

@MainActor
final class AgentSelectableTextView: NSTextView, NSTextViewDelegate {
    var linkDirectory: URL?
    var allowsFileLinks = true
    var openPeerFileLink: (@MainActor (PeerFileLink) -> Void)?
    private var source: String?
    private var markdown = true
    private var style: AgentTextStyle = .body
    private var ownedStorage: NSTextStorage?
    private let measurementLayout = NSLayoutManager()
    private let measurementContainer = NSTextContainer()
    private var cachedMeasurements: [(width: CGFloat, limit: CGFloat, size: CGSize)] = []

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer? = nil) {
        let textContainer: NSTextContainer
        if let container {
            textContainer = container
        } else {
            // TextKit 1 provides native table layout and predictable width-based measurement.
            let storage = NSTextStorage()
            let layout = NSLayoutManager()
            textContainer = NSTextContainer(size: CGSize(width: 400, height: CGFloat.greatestFiniteMagnitude))
            storage.addLayoutManager(layout)
            layout.addTextContainer(textContainer)
            ownedStorage = storage
        }
        super.init(frame: frameRect, textContainer: textContainer)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        delegate = self
        isEditable = false
        isSelectable = true
        isRichText = true
        drawsBackground = false
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        textContainer?.widthTracksTextView = true
        textContainer?.heightTracksTextView = false
        isHorizontallyResizable = false
        isVerticallyResizable = false
        minSize = .zero
        maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        measurementContainer.lineFragmentPadding = 0
        measurementContainer.widthTracksTextView = false
        measurementContainer.heightTracksTextView = false
        measurementLayout.addTextContainer(measurementContainer)
        textStorage?.addLayoutManager(measurementLayout)
    }

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        do {
            let url: URL
            if let value = link as? URL {
                url = value
            } else if let value = link as? String, let parsed = URL(string: value) {
                url = parsed
            } else {
                throw AgentLink.OpenError.unsupported
            }
            let scheme = url.scheme?.lowercased()
            if !allowsFileLinks, scheme != "http", scheme != "https" {
                if let openPeerFileLink, let file = PeerFileLink(url) {
                    openPeerFileLink(file)
                    return true
                }
                throw AgentLink.OpenError.remoteLink
            }
            try AgentLink.open(url, directory: linkDirectory, using: { NSWorkspace.shared.open($0) })
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法打开链接"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            if let window {
                alert.beginSheetModal(for: window)
            } else {
                alert.runModal()
            }
        }
        return true
    }

    @discardableResult
    func update(text: String, markdown: Bool, style: AgentTextStyle) -> Bool {
        guard source != text || self.markdown != markdown || self.style != style else { return false }
        if let source, !markdown, !self.markdown, self.style == style,
           text.utf8.starts(with: source.utf8), let storage = textStorage {
            let selection = selectedRange()
            let suffix = String(decoding: text.utf8.dropFirst(source.utf8.count), as: UTF8.self)
            storage.append(AgentRichText.render(suffix, markdown: false, style: style))
            self.source = text
            setSelectedRange(selection)
            cachedMeasurements.removeAll(keepingCapacity: true)
            invalidateIntrinsicContentSize()
            return true
        }
        source = text
        self.markdown = markdown
        self.style = style
        replaceContent(with: AgentRichText.render(text, markdown: markdown, style: style))
        return true
    }

    func replaceContent(with content: NSAttributedString) {
        guard let storage = textStorage, !storage.isEqual(to: content) else { return }
        if storage.length == 0 {
            storage.setAttributedString(content)
            cachedMeasurements.removeAll(keepingCapacity: true)
            invalidateIntrinsicContentSize()
            return
        }
        let selection = selectedRange()
        let old = storage.string as NSString
        let new = content.string as NSString
        var prefix = 0
        while prefix < min(old.length, new.length), old.character(at: prefix) == new.character(at: prefix) {
            prefix += 1
        }
        var suffix = 0
        while suffix < min(old.length, new.length) - prefix,
              old.character(at: old.length - suffix - 1) == new.character(at: new.length - suffix - 1) {
            suffix += 1
        }
        let replaced = NSRange(location: prefix, length: old.length - prefix - suffix)
        let inserted = NSRange(location: prefix, length: new.length - prefix - suffix)
        storage.beginEditing()
        storage.replaceCharacters(in: replaced, with: content.attributedSubstring(from: inserted))
        content.enumerateAttributes(in: NSRange(location: 0, length: content.length)) { attributes, range, _ in
            storage.setAttributes(attributes, range: range)
        }
        storage.endEditing()
        let preserved = Self.preservedSelection(selection, replacing: replaced, insertedLength: inserted.length)
        setSelectedRange(NSRange(location: min(preserved.location, new.length),
                                 length: min(preserved.length, max(0, new.length - preserved.location))))
        cachedMeasurements.removeAll(keepingCapacity: true)
        invalidateIntrinsicContentSize()
    }

    static func preservedSelection(_ selection: NSRange, replacing range: NSRange, insertedLength: Int) -> NSRange {
        if NSMaxRange(selection) <= range.location { return selection }
        if selection.location >= NSMaxRange(range) {
            return NSRange(location: selection.location + insertedLength - range.length, length: selection.length)
        }
        // A rewritten selection must not silently start pointing at different text.
        return NSRange(location: range.location, length: 0)
    }

    func contentSize(for proposedWidth: CGFloat, maximumHeight: CGFloat = .greatestFiniteMagnitude) -> CGSize {
        let width = proposedWidth.isFinite ? max(0, proposedWidth) : (bounds.width > 0 ? bounds.width : 400)
        guard width > 0 else { return .zero }
        if let cached = cachedMeasurements.first(where: { $0.width == width && $0.limit == maximumHeight }) {
            return cached.size
        }
        // SwiftUI probes multiple sizes. Measuring must not resize the live text view or its container.
        measurementContainer.containerSize = CGSize(width: width, height: maximumHeight)
        measurementLayout.ensureLayout(for: measurementContainer)
        let glyphs = measurementLayout.glyphRange(for: measurementContainer)
        let characters = measurementLayout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let overflows = NSMaxRange(characters) < (textStorage?.length ?? 0)
        let used = measurementLayout.usedRect(for: measurementContainer)
        let height = overflows ? maximumHeight : min(maximumHeight, ceil(used.height))
        let size = CGSize(width: width == .greatestFiniteMagnitude ? ceil(used.width) : width, height: height)
        if cachedMeasurements.count == 4 { cachedMeasurements.removeFirst() }
        cachedMeasurements.append((width, maximumHeight, size))
        return size
    }
}
