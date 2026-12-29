import AppKit
import SwiftUI
import XCTest
@testable import TermRelay

private struct CaptureJumpButton: PrimitiveButtonStyle {
    let capture: (@escaping () -> Void) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.onAppear { capture { configuration.trigger() } }
    }
}

private struct PagedTranscript: View {
    let sessionID: UUID
    let extraLines: Int
    @State private var latest = false

    var body: some View {
        AgentTranscript(sessionID: sessionID, isRunning: false, onJumpToEnd: { latest = true }) {
            ForEach(0..<(latest ? 48 + extraLines : 30), id: \.self) { index in
                AgentMarkdownView(text: String(repeating: "消息 \(index)\n", count: index % 5 + 1), markdown: false)
            }
        }
    }
}

final class AgentChatScrollingTests: XCTestCase {
    @MainActor
    func testAppendedAndStreamingMessagesOnlyFollowWhileAlreadyAtBottom() async throws {
        let sessionID = UUID()
        var jumps = 0
        func transcript(count: Int, lines: Int) -> some View {
            let latest = AgentTimelineItem.message(.init(id: "last-\(count)", role: .assistant,
                text: String(repeating: "新消息\n", count: lines), isStreaming: true, sourceID: "last", turnID: nil))
            return AgentTranscript(sessionID: sessionID, isRunning: false, latestItem: latest,
                                   onJumpToEnd: { jumps += 1 }) {
                ForEach(0..<count, id: \.self) { index in
                    Text("消息 \(index)").frame(height: 32)
                }
                Text(String(repeating: "新消息\n", count: lines))
            }
        }
        let host = NSHostingView(rootView: transcript(count: 30, lines: 1))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 420, height: 360),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func settle() async throws {
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        func findScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            return view.subviews.lazy.compactMap { findScroll(in: $0) }.first
        }
        try await settle()
        let scroll = try XCTUnwrap(findScroll(in: host))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)

        host.rootView = transcript(count: 31, lines: 4)
        try await settle()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        XCTAssertEqual(jumps, 1)

        host.rootView = transcript(count: 31, lines: 12)
        try await settle()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        XCTAssertEqual(jumps, 2)

        scroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await settle()
        let readingY = scroll.documentVisibleRect.minY
        XCTAssertLessThan(scroll.documentVisibleRect.maxY, document.bounds.maxY)
        host.rootView = transcript(count: 32, lines: 16)
        try await settle()
        XCTAssertEqual(scroll.documentVisibleRect.minY, readingY, accuracy: 1)
        XCTAssertEqual(jumps, 2)

        for _ in 0..<3 {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: document.bounds.maxY - scroll.documentVisibleRect.height))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await settle()
            if abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) <= 1 { break }
        }
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        host.rootView = transcript(count: 33, lines: 18)
        try await settle()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        XCTAssertEqual(jumps, 3)

        host.rootView = transcript(count: 45, lines: 90)
        try await settle()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        XCTAssertEqual(jumps, 4)
    }

    @MainActor
    func testJumpLoadsLatestPageOnceAndNewOutputDoesNotMoveViewport() async throws {
        let id = UUID()
        var jump: (() -> Void)?
        func transcript(extraLines: Int = 0) -> some View {
            PagedTranscript(sessionID: id, extraLines: extraLines)
                .buttonStyle(CaptureJumpButton { jump = $0 })
        }
        let host = NSHostingView(rootView: transcript())
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 420, height: 360),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func settle() async throws {
            for _ in 0..<5 {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        func findScroll(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let scroll = findScroll(in: child) { return scroll }
            }
            return nil
        }
        try await settle()
        let scroll = try XCTUnwrap(findScroll(in: host))
        let document = try XCTUnwrap(scroll.documentView)
        let initialHeight = document.bounds.height
        XCTAssertGreaterThan(initialHeight, scroll.documentVisibleRect.height)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
        try XCTUnwrap(jump)()
        try await settle()
        XCTAssertGreaterThan(document.bounds.height, initialHeight)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        let position = scroll.documentVisibleRect.minY
        host.rootView = transcript(extraLines: 12)
        try await settle()
        XCTAssertEqual(scroll.documentVisibleRect.minY, position, accuracy: 1)
        XCTAssertLessThan(scroll.documentVisibleRect.maxY, document.bounds.maxY)
        try XCTUnwrap(jump)()
        try await settle()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
    }

    @MainActor
    func testCommandOutputKeepsManualPositionAndSelectionOnAppend() async {
        let scroll = AgentCommandOutputScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 220))
        let initial = String(repeating: "output line\n", count: 200)
        scroll.update(text: initial)
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 100))
        let selection = NSRange(location: 100, length: 20)
        scroll.outputView.setSelectedRange(selection)
        scroll.update(text: initial + String(repeating: "new line\n", count: 60))
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.outputView.selectedRange(), selection)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 100, accuracy: 1)
    }

    @MainActor
    func testLargeCommandOutputHasBoundedViewportAndCopiesMultipleLines() async throws {
        let scroll = AgentCommandOutputScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 220))
        let text = String(repeating: "命令输出😀: long output line\n", count: 5_000)
        scroll.update(text: text)
        let size = scroll.outputView.contentSize(for: 300, maximumHeight: 220)
        XCTAssertEqual(size.height, 220)
        scroll.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.frame.height, 220)
        XCTAssertGreaterThan(scroll.outputView.frame.height, 220)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
        XCTAssertEqual(scroll.outputView.string, text)
        let range = (text as NSString).range(of: "命令输出😀: long output line\n命令输出😀: long output line")
        scroll.outputView.setSelectedRange(range)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(scroll.outputView.writeSelection(to: pasteboard, types: scroll.outputView.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), (text as NSString).substring(with: range))
    }

    @MainActor
    func testCommandOutputMeasurementIsShortForSmallOutputAndDoesNotChangeLiveFrame() async {
        let scroll = AgentCommandOutputScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 220))
        scroll.update(text: "short output")
        scroll.layoutSubtreeIfNeeded()
        let frame = scroll.outputView.frame
        let short = scroll.outputView.contentSize(for: 300, maximumHeight: 220)
        XCTAssertGreaterThan(short.height, 0)
        XCTAssertLessThan(short.height, 220)
        XCTAssertEqual(scroll.outputView.contentSize(for: 0, maximumHeight: 220), .zero)
        _ = scroll.outputView.contentSize(for: 30, maximumHeight: 220)
        XCTAssertEqual(scroll.outputView.frame, frame)
    }
}
