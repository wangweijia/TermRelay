import AppKit
import SwiftUI
import XCTest
@testable import TermRelay

final class AgentMarkdownTests: XCTestCase {
    @MainActor
    func testFlowchartSupportsChineseLabelsChainedAndLabeledEdgesAndTrailingProse() throws {
        let graph = """
        flowchart TD
            A["手机 H5 / 快捷指令 / 分享菜单"]
            B["ai-t 公网服务 8015"]
            C["个人兴趣档案"]
            A --> B --> C

            B -->|用户开启记录| D["搜索兴趣事件"]
            D --> C
        """
        for message in [graph + "\n现有 PC 流程保持独立", "```mermaid\n\(graph)\n```\n现有 PC 流程保持独立"] {
            let sections = try XCTUnwrap(AgentFlowchart.split(message))
            guard sections.count == 2, case .chart(let chart) = sections[0], case .text(let prose) = sections[1] else {
                return XCTFail("Expected a chart followed by prose")
            }
            XCTAssertEqual(chart.rows, [["A"], ["B"], ["D"], ["C"]])
            XCTAssertEqual(chart.edges.count, 4)
            XCTAssertEqual(chart.edges[2].label, "用户开启记录")
            XCTAssertEqual(chart.labels["A"], "手机 H5 / 快捷指令 / 分享菜单")
            XCTAssertEqual(prose, "现有 PC 流程保持独立")
        }
        XCTAssertNil(AgentFlowchart.split("```mermaid\nsequenceDiagram\nA->>B: test\n```"))
        XCTAssertNil(AgentFlowchart.split("~~~text\n\(graph)\n~~~"))
    }

    func testDetectsStructuredMarkdownButNotPlainOutput() {
        for value in [
            "# Heading", "Heading\n===", "- first\n- second", "```swift\nlet x = 1\n```",
            "| A | B |\n| --- | --- |", "**bold**", "*italic*", "_italic_", "[site](https://example.com)",
            "[file](docs/guide.md)", "[file](./guide.md)", "[file](../guide.md)",
            "[file](file:///Users/test/guide.md)", "[file](/Users/test/guide.md)"
        ] {
            XCTAssertTrue(AgentMarkdown.containsMarkup(value), value)
        }
        for value in ["普通回答", "result: 42\nnext line", "a * b = c", "https://example.com"] {
            XCTAssertFalse(AgentMarkdown.containsMarkup(value), value)
        }
    }

    func testFencedReplyKeepsProseSeparateAndPreservesLiteralCode() {
        let reply = "说明 `note`\r\n\r\n  ````text\r\n  中文第一行\r\n\r\n  ```\r\n   **原文**\r\n  ````\r\n\r\n后续说明"
        XCTAssertEqual(AgentMarkdownSection.split(reply), [
            .text("说明 `note`\n"),
            .code("中文第一行\n\n```\n **原文**"),
            .text("\n后续说明")
        ])
    }

    @MainActor
    func testFormattedReplyKeepsLongCodeLinesInASeparateScrollableBlock() throws {
        let line = String(repeating: "这是一行可复制的文案。", count: 40)
        let code = "\(line)\n\n**保留原文**"
        let host = NSHostingView(rootView: AgentFormattedReply(text: "设置为 `note`。\n\n```text\n\(code)\n```\n\n后续说明")
            .frame(width: 360))
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()

        func textViews(in view: NSView) -> [AgentSelectableTextView] {
            if let text = view as? AgentSelectableTextView { return [text] }
            return view.subviews.flatMap { textViews(in: $0) }
        }
        let views = textViews(in: host)
        let block = try XCTUnwrap(views.first { $0.string == code })
        let intro = try XCTUnwrap(views.first { $0.string == "设置为 note。" })
        XCTAssertTrue(views.contains { $0.string == "后续说明" })
        XCTAssertNotNil(intro.textStorage?.attribute(.backgroundColor, at: (intro.string as NSString).range(of: "note").location,
                                                     effectiveRange: nil))
        XCTAssertGreaterThan(block.frame.width, host.frame.width)
        XCTAssertLessThan(block.frame.height, block.contentSize(for: host.frame.width).height)
        XCTAssertTrue(block.isSelectable)
    }

    @MainActor
    func testFileLinksRenderAsClickableLinks() async throws {
        for target in [
            "docs/guide.md", "./guide.md", "../guide.md", "/Users/test/guide.md",
            "file:///Users/test/guide.md", "docs/%E4%B8%AD%E6%96%87%20guide.md#L12"
        ] {
            let rendered = AgentRichText.render("[document](\(target))")
            XCTAssertEqual(rendered.string, "document")
            let link = try XCTUnwrap(rendered.attribute(.link, at: 0, effectiveRange: nil) as? URL)
            XCTAssertEqual(link, URL(string: target))
        }
    }

    func testResolvesWebAndLocalFileLinks() throws {
        let directory = URL(fileURLWithPath: "/Users/test/project", isDirectory: true)
        for value in ["https://example.com/docs?q=hello#section", "http://localhost:3000/"] {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertEqual(try AgentLink.resolve(url, directory: nil), url)
        }
        for (value, path) in [
            ("/Users/test/guide.md#L12", "/Users/test/guide.md"),
            ("file:///Users/test/guide.md", "/Users/test/guide.md"),
            ("file://localhost/Users/test/guide.md", "/Users/test/guide.md"),
            ("docs/guide.md", "/Users/test/project/docs/guide.md"),
            ("./docs/../guide.md", "/Users/test/project/guide.md"),
            ("../guide.md", "/Users/test/guide.md"),
            ("docs/%E4%B8%AD%E6%96%87%20guide.md#section", "/Users/test/project/docs/中文 guide.md"),
            ("docs/percent%2520.md", "/Users/test/project/docs/percent%20.md")
        ] {
            let resolved = try AgentLink.resolve(XCTUnwrap(URL(string: value)), directory: directory)
            XCTAssertTrue(resolved.isFileURL)
            XCTAssertEqual(resolved.path, path)
            XCTAssertNil(resolved.fragment)
        }
    }

    func testRejectsUnsupportedAndMalformedLinks() throws {
        for value in [
            "javascript:alert(1)", "data:text/plain,hello", "mailto:test@example.com",
            "ftp://example.com/file", "vscode://file/Users/test/file",
            "file://remote-server/share/file.md", "//example.com/file.md",
            "//localhost/file.md", "file://user@localhost/file.md",
            "docs/file.md?download=1", "docs/%00file.md", "#section", "https:/missing-host"
        ] {
            XCTAssertThrowsError(
                try AgentLink.resolve(XCTUnwrap(URL(string: value)), directory: URL(fileURLWithPath: "/tmp")),
                value
            )
        }
        XCTAssertThrowsError(try AgentLink.resolve(XCTUnwrap(URL(string: "docs/file.md")), directory: nil)) {
            XCTAssertEqual($0 as? AgentLink.OpenError, .missingDirectory)
        }
    }

    @MainActor
    func testOpeningUsesResolvedURLAndReportsFailuresWithoutLaunchingApplications() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("guide.md")
        try Data("# Guide".utf8).write(to: file)
        var opened: [URL] = []
        let opener: (URL) -> Bool = { opened.append($0); return true }
        try AgentLink.open(XCTUnwrap(URL(string: "guide.md#L1")), directory: directory, using: opener)
        let web = try XCTUnwrap(URL(string: "https://example.com"))
        try AgentLink.open(web, directory: nil, using: opener)
        XCTAssertEqual(opened, [file, web])
        XCTAssertThrowsError(try AgentLink.open(
            XCTUnwrap(URL(string: "missing.md")), directory: directory, using: opener
        )) {
            XCTAssertEqual($0 as? AgentLink.OpenError, .missingFile)
        }
        XCTAssertEqual(opened.count, 2)
        XCTAssertThrowsError(try AgentLink.open(file, directory: nil, using: { _ in false })) {
            XCTAssertEqual($0 as? AgentLink.OpenError, .openFailed)
        }
    }

    @MainActor
    func testMarkdownIsOneSelectableDocumentWithReadableBlocks() async throws {
        let rendered = AgentRichText.render("""
        # Heading

        Paragraph with **bold**, *italic*, ~~removed~~ and [site](https://example.com).

        - first
        - second
        > quote one
        > quote two

        ```swift
        let first = 1
        let second = 2
        ```
        """)
        XCTAssertEqual(rendered.string, """
        Heading
        Paragraph with bold, italic, removed and site.
        •\tfirst
        •\tsecond
        quote one
        quote two
        let first = 1
        let second = 2
        """)
        let plain = rendered.string as NSString
        let heading = try XCTUnwrap(rendered.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        XCTAssertEqual(heading.pointSize, 22)
        let bold = try XCTUnwrap(rendered.attribute(.font, at: plain.range(of: "bold").location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: bold).contains(.boldFontMask))
        let italic = try XCTUnwrap(rendered.attribute(.font, at: plain.range(of: "italic").location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: italic).contains(.italicFontMask))
        XCTAssertEqual(rendered.attribute(.link, at: plain.range(of: "site").location, effectiveRange: nil) as? URL,
                       URL(string: "https://example.com"))
        XCTAssertNotNil(rendered.attribute(.strikethroughStyle, at: plain.range(of: "removed").location, effectiveRange: nil))
        let code = try XCTUnwrap(rendered.attribute(.font, at: plain.range(of: "let first").location, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(code.isFixedPitch)
    }

    @MainActor
    func testTableUsesNativeCellsInTheSameDocument() async throws {
        let rendered = AgentRichText.render("Before\n\n| A | B |\n| --- | --- |\n| 中文 | 😀 |\n\nAfter")
        XCTAssertEqual(rendered.string, "Before\nA\nB\n中文\n😀\nAfter")
        let text = rendered.string as NSString
        let first = try XCTUnwrap(rendered.attribute(
            .paragraphStyle, at: text.range(of: "A\n").location, effectiveRange: nil
        ) as? NSParagraphStyle)
        let second = try XCTUnwrap(rendered.attribute(
            .paragraphStyle, at: text.range(of: "😀").location, effectiveRange: nil
        ) as? NSParagraphStyle)
        let firstCell = try XCTUnwrap(first.textBlocks.first as? NSTextTableBlock)
        let secondCell = try XCTUnwrap(second.textBlocks.first as? NSTextTableBlock)
        XCTAssertTrue(firstCell.table === secondCell.table)
        XCTAssertEqual(firstCell.table.numberOfColumns, 2)
        XCTAssertEqual(secondCell.startingRow, 1)
        XCTAssertEqual(secondCell.startingColumn, 1)
    }

    @MainActor
    func testCopySpansParagraphListCodeAndTableWithUnicode() async {
        let view = AgentSelectableTextView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.update(text: "中文😀\n\n- one\n- two\n```\nline 1\nline 2\n```\n| A | B |\n| --- | --- |\n| C | D |",
                    markdown: true, style: .body)
        let expected = "中文😀\n•\tone\n•\ttwo\nline 1\nline 2\nA\nB\nC\nD\n"
        XCTAssertEqual(view.string, expected)
        view.setSelectedRange(NSRange(location: 0, length: (expected as NSString).length))
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: (expected as NSString).length))
        XCTAssertTrue(view.writeSelection(to: pasteboard, types: view.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), expected)
    }

    @MainActor
    func testStreamingAppendPreservesSelection() async {
        let view = AgentSelectableTextView(frame: .zero)
        view.update(text: "中文😀\n- first\n- second", markdown: true, style: .body)
        let selection = (view.string as NSString).range(of: "中文😀\n•\tfirst")
        view.setSelectedRange(selection)
        view.update(text: "中文😀\n- first\n- second\n- third", markdown: true, style: .body)
        XCTAssertEqual(view.selectedRange(), selection)
        XCTAssertEqual((view.string as NSString).substring(with: view.selectedRange()), "中文😀\n•\tfirst")
    }

    @MainActor
    func testSelectionTracksEarlierEditsAndClearsWhenSelectedTextIsRewritten() async {
        let view = AgentSelectableTextView(frame: .zero)
        view.update(text: "before\nselected😀\nafter", markdown: false, style: .body)
        view.setSelectedRange((view.string as NSString).range(of: "selected😀"))
        view.update(text: "longer before\nselected😀\nafter", markdown: false, style: .body)
        XCTAssertEqual((view.string as NSString).substring(with: view.selectedRange()), "selected😀")
        view.update(text: "longer before\nrewritten\nafter", markdown: false, style: .body)
        XCTAssertEqual(view.selectedRange().length, 0)
        view.update(text: "", markdown: false, style: .body)
        XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 0))
    }

    @MainActor
    func testPlainTextRemainsLiteralAndNarrowLayoutGrowsVertically() async {
        let text = "**literal**\n中文😀 " + String(repeating: "long output ", count: 40)
        let view = AgentSelectableTextView(frame: .zero)
        view.update(text: text, markdown: false, style: .output)
        XCTAssertEqual(view.string, text)
        let wide = view.contentSize(for: 600)
        let narrow = view.contentSize(for: 160)
        XCTAssertEqual(narrow.width, 160)
        XCTAssertGreaterThan(narrow.height, wide.height)
        XCTAssertGreaterThan(wide.height, 0)
    }

    @MainActor
    func testNativeTableWrapsWithinChatWidth() async throws {
        let view = AgentSelectableTextView(frame: .zero)
        view.update(
            text: "| Name | Description |\n| --- | --- |\n| 中文😀 | \(String(repeating: "long description ", count: 20)) |",
            markdown: true, style: .body
        )
        let wide = view.contentSize(for: 600)
        let narrow = view.contentSize(for: 240)
        XCTAssertGreaterThan(narrow.height, wide.height)
        let container = try XCTUnwrap(view.textContainer)
        let layout = try XCTUnwrap(view.layoutManager)
        view.setFrameSize(narrow)
        layout.ensureLayout(for: container)
        XCTAssertLessThanOrEqual(layout.usedRect(for: container).width, 241)
    }

    @MainActor
    func testSwiftUIHostSizesAndUpdatesTheSameNativeTextView() async throws {
        let directory = URL(fileURLWithPath: "/Users/test/project")
        let host = NSHostingView(rootView: AgentMarkdownView(text: "- first\n- second")
            .environment(\.agentLinkDirectory, directory).frame(width: 280))
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        func textView(in view: NSView) -> AgentSelectableTextView? {
            if let text = view as? AgentSelectableTextView { return text }
            return view.subviews.lazy.compactMap { textView(in: $0) }.first
        }
        let native = try XCTUnwrap(textView(in: host))
        XCTAssertFalse(native.isEditable)
        XCTAssertTrue(native.isSelectable)
        XCTAssertTrue(native.delegate === native)
        XCTAssertEqual(native.linkDirectory, directory)
        XCTAssertGreaterThan(native.frame.height, 0)
        XCTAssertEqual(native.textContainer?.containerSize.width, 280)
        let selected = (native.string as NSString).range(of: "first\n•\tsecond")
        native.setSelectedRange(selected)
        host.rootView = AgentMarkdownView(text: "- first\n- second\n- third")
            .environment(\.agentLinkDirectory, directory).frame(width: 280)
        host.setFrameSize(host.fittingSize)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(textView(in: host) === native)
        XCTAssertEqual(native.string, "•\tfirst\n•\tsecond\n•\tthird")
        XCTAssertEqual(native.selectedRange(), selected)
    }

    @MainActor
    func testUnicodeReplacementDoesNotSplitSurrogatesOrCombiningCharacters() async {
        let view = AgentSelectableTextView(frame: .zero)
        view.update(text: "😀 e\u{301}\nselected", markdown: false, style: .body)
        view.setSelectedRange((view.string as NSString).range(of: "selected"))
        view.update(text: "😁 e\u{300}\nselected", markdown: false, style: .body)
        XCTAssertEqual(view.string, "😁 e\u{300}\nselected")
        XCTAssertEqual((view.string as NSString).substring(with: view.selectedRange()), "selected")
    }

    @MainActor
    func testMeasuringDifferentProposalsDoesNotMutateVisibleTextLayout() async throws {
        let view = AgentSelectableTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 200))
        view.update(text: String(repeating: "Long paragraph of text that wraps.\n", count: 100),
                    markdown: false, style: .body)
        let container = try XCTUnwrap(view.textContainer)
        let frame = view.frame
        let containerSize = container.containerSize
        let selection = NSRange(location: 3, length: 20)
        view.setSelectedRange(selection)
        let wide = view.contentSize(for: 500)
        XCTAssertEqual(view.contentSize(for: 0), .zero)
        XCTAssertGreaterThan(view.contentSize(for: 20).height, wide.height)
        XCTAssertEqual(view.contentSize(for: 500), wide)
        XCTAssertTrue(view.contentSize(for: .infinity).height.isFinite)
        XCTAssertEqual(view.frame, frame)
        XCTAssertEqual(container.containerSize, containerSize)
        XCTAssertEqual(view.selectedRange(), selection)
    }
}
