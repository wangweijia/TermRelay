import AppKit
import SwiftUI
import XCTest
@testable import TermRelay

private final class FlippedTranscriptDocument: NSView {
    override var isFlipped: Bool { true }
}

private struct ScrollTestMessage: Identifiable {
    let id: Int
    var text: String
    var isCommand = false
}

private struct ScrollTestTranscript: View {
    var messages: [ScrollTestMessage]
    let sessionID: UUID
    let interaction: AgentTextInteraction
    var showsLoading = false
    var autoScroll = true

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    AgentTranscriptHistory(items: messages) { message in
                        if message.isCommand {
                            AgentCommandOutputView(text: message.text)
                        } else {
                            AgentMarkdownView(text: message.text)
                        }
                    }
                    if showsLoading { AgentTurnLoadingBubble().id("loading") }
                    AgentTranscriptBottomMarker().frame(height: 1).id("bottom")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
                .background {
                    AgentTranscriptScrollObserver(sessionID: sessionID, interaction: interaction, autoScroll: autoScroll) {
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            proxy.scrollTo("bottom", anchor: .bottom)
                        }
                    }
                }
            }
            .id(sessionID)
        }
        .environment(\.agentTextInteraction, interaction)
    }
}

final class AgentChatScrollingTests: XCTestCase {
    @MainActor
    func testPeerTranscriptShowsNewPromptWhenSnapshotDropsOlderRows() async throws {
        let sessionID = UUID()
        var messages = (0..<32).map { index in
            ScrollTestMessage(id: index, text: "History \(index)\n" + String(
                repeating: "- wrapped command and response text 中文😀\n", count: index % 4 == 0 ? 50 : 2
            ))
        }
        func transcript(running: Bool) -> some View {
            AgentTranscript(sessionID: sessionID, isRunning: running) {
                ForEach(messages) { message in
                    AgentMessageBubble(
                        message: AgentMessageViewState(id: String(message.id), role: message.id < 32 ? .assistant : .user,
                                                       text: message.text, isStreaming: false,
                                                       sourceID: String(message.id), turnID: nil),
                        sessionID: sessionID, allowsFileLinks: false
                    )
                }
            }
        }
        let host = NSHostingView(rootView: transcript(running: false))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 600, height: 420),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        await settle(host)
        let anchor = try XCTUnwrap(descendants(host).compactMap { $0 as? AgentTranscriptScrollAnchor }.first)
        let scroll = try XCTUnwrap(anchor.enclosingScrollView)

        func assertVisible(_ expected: String, prefixMatch: Bool = false, line: UInt = #line) {
            let texts = descendants(host).compactMap { $0 as? AgentSelectableTextView }
            let visible = texts.filter { $0.convert($0.bounds, to: scroll.documentView).intersects(scroll.documentVisibleRect) }
            XCTAssertTrue(visible.contains { prefixMatch ? $0.string.hasPrefix(expected) : $0.string == expected }, """
                \(expected) must be visible after replacing the snapshot, without manual scrolling.
                viewport=\(scroll.documentVisibleRect), document=\(String(describing: scroll.documentView?.bounds)), \
                realized=\(texts.map { $0.string.prefix(20) }), \
                visible=\(visible.map { $0.string.prefix(20) })
                """, line: line)
        }

        assertVisible("History 31\n", prefixMatch: true)
        for index in 32..<44 {
            messages.removeFirst(index.isMultiple(of: 3) ? 3 : 1)
            let prompt = "New prompt \(index)"
            messages.append(ScrollTestMessage(id: index, text: prompt))
            host.rootView = transcript(running: true)
            await settle(host)
            assertVisible(prompt)
            host.rootView = transcript(running: false)
            await settle(host)
            assertVisible(prompt)
        }
    }

    @MainActor
    func testDisablingAutoScrollCancelsPendingDeferredFollow() async {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        scroll.documentView = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 4_000))
        let anchor = AgentTranscriptScrollAnchor(frame: .zero)
        let interaction = AgentTextInteraction()
        let sessionID = UUID()
        var requests = 0
        anchor.configure(sessionID: sessionID, interaction: interaction) {
            requests += 1
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 100))
            anchor.configure(sessionID: sessionID, interaction: interaction, autoScroll: false) {
                XCTFail("Disabling auto-scroll must stop the pending retry.")
            }
        }
        anchor.attach(to: scroll)
        defer { anchor.stopObserving() }
        await settle(scroll)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(scroll.contentView.bounds.minY, 100, accuracy: 1)
    }

    @MainActor
    func testJumpToEndIsOneShotWhileAutoScrollIsOff() async {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 4_000))
        scroll.documentView = document
        let anchor = AgentTranscriptScrollAnchor(frame: .zero)
        let interaction = AgentTextInteraction()
        let sessionID = UUID()
        let jumpID = UUID()
        var requests = 0
        func scrollToEnd() {
            requests += 1
            // Simulate SwiftUI deferring the first attempt while laying out the lazy rows.
            if requests > 1 {
                scroll.contentView.scroll(to: CGPoint(x: 0, y: document.bounds.maxY - scroll.contentSize.height))
            }
        }
        anchor.configure(sessionID: sessionID, interaction: interaction, autoScroll: false, scrollToEnd: scrollToEnd)
        anchor.attach(to: scroll)
        defer { anchor.stopObserving() }
        await settle(scroll)
        XCTAssertEqual(scroll.contentView.bounds.minY, 0, accuracy: 1)
        XCTAssertEqual(requests, 0)

        anchor.configure(sessionID: sessionID, interaction: interaction, autoScroll: false,
                         jumpID: jumpID, scrollToEnd: scrollToEnd)
        await settle(scroll)
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 4_000, accuracy: 1)

        document.setFrameSize(CGSize(width: 400, height: 6_000))
        anchor.configure(sessionID: sessionID, interaction: interaction, autoScroll: false,
                         jumpID: jumpID, scrollToEnd: scrollToEnd)
        await settle(scroll)
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 4_000, accuracy: 1)

        anchor.configure(sessionID: sessionID, interaction: interaction, autoScroll: true,
                         jumpID: jumpID, scrollToEnd: scrollToEnd)
        await settle(scroll)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 6_000, accuracy: 1)
    }

    @MainActor
    func testDeferredScrollRetriesAreBoundedAndResumeWhenContentChanges() async {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 4_000))
        scroll.documentView = document
        let anchor = AgentTranscriptScrollAnchor(frame: .zero)
        let interaction = AgentTextInteraction()
        var requests = 0
        var acceptsScroll = false
        anchor.configure(sessionID: UUID(), interaction: interaction) {
            requests += 1
            if acceptsScroll {
                scroll.contentView.scroll(to: CGPoint(x: 0, y: document.bounds.maxY - scroll.contentSize.height))
            }
        }
        anchor.attach(to: scroll)
        defer { anchor.stopObserving() }
        await settle(scroll)
        XCTAssertEqual(requests, 3, "An unchanged estimated layout must not cause an unlimited retry loop.")
        await settle(scroll)
        XCTAssertEqual(requests, 3)

        acceptsScroll = true
        document.setFrameSize(CGSize(width: 400, height: 8_000))
        await settle(scroll)
        XCTAssertEqual(requests, 4)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 8_000, accuracy: 1)
    }

    @MainActor
    func testTranscriptRetriesDeferredScrollBeforeRecordingLayoutAsFollowed() async {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        scroll.documentView = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 4_000))
        let anchor = AgentTranscriptScrollAnchor(frame: .zero)
        let interaction = AgentTextInteraction()
        var requests = 0
        anchor.configure(sessionID: UUID(), interaction: interaction) {
            requests += 1
            if requests > 1 { scroll.contentView.scroll(to: CGPoint(x: 0, y: 3_600)) }
        }
        anchor.attach(to: scroll)
        await settle(scroll)
        XCTAssertEqual(requests, 2, "A deferred scroll must be retried even if the estimated layout is unchanged.")
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 4_000, accuracy: 1)
        anchor.scrollToEndIfNeeded()
        XCTAssertEqual(requests, 2, "A confirmed scroll must not be repeated.")
        anchor.stopObserving()
    }

    @MainActor
    func testRapidUpdatesInLongTranscriptKeepRealizedTextVisibleWithoutManualScroll() async throws {
        let sessionID = UUID()
        let interaction = AgentTextInteraction()
        var messages = (0..<600).map {
            ScrollTestMessage(id: $0, text: "Message \($0)\n" + String(repeating: "- wrapped 中文😀 line\n", count: $0 % 12 + 1))
        }
        let host = NSHostingView(rootView: ScrollTestTranscript(
            messages: messages, sessionID: sessionID, interaction: interaction, showsLoading: true
        ))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 420, height: 360),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        await settle(host)
        let anchor = try XCTUnwrap(descendants(host).compactMap { $0 as? AgentTranscriptScrollAnchor }.first)
        let scroll = try XCTUnwrap(anchor.enclosingScrollView)
        for round in 0..<12 {
            messages.append(ScrollTestMessage(id: 1_000 + round, text: "Round \(round)\n"))
            for chunk in 0..<8 {
                messages[messages.count - 1].text += String(repeating: "New content \(chunk) 中文😀\n", count: 10)
                host.rootView = ScrollTestTranscript(
                    messages: messages, sessionID: sessionID, interaction: interaction, showsLoading: true
                )
                host.layoutSubtreeIfNeeded()
                await Task.yield()
            }
            for showsLoading in [true, false] {
                host.rootView = ScrollTestTranscript(
                    messages: messages, sessionID: sessionID, interaction: interaction, showsLoading: showsLoading
                )
                await settle(host)
                let realized = descendants(host).compactMap { $0 as? AgentSelectableTextView }
                XCTAssertLessThan(realized.count, messages.count, "The history should still render lazily.")
                let answer = try XCTUnwrap(realized.first { $0.string.hasPrefix("Round \(round)\n") })
                let manager = try XCTUnwrap(answer.layoutManager)
                let container = try XCTUnwrap(answer.textContainer)
                manager.ensureLayout(for: container)
                let characters = NSRange(location: (answer.string as NSString).length - 1, length: 1)
                let glyphs = manager.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
                let line = manager.boundingRect(forGlyphRange: glyphs, in: container)
                XCTAssertTrue(answer.convert(line, to: scroll.documentView).intersects(scroll.documentVisibleRect),
                              "The latest streamed line must be visible, round \(round), loading: \(showsLoading).")
                assertAtBottom(scroll, interaction: interaction)
            }
        }
    }

    @MainActor
    func testLargeCommandOutputHasBoundedViewportAndCopiesMultipleLines() async throws {
        let scroll = AgentCommandOutputScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 220))
        let text = String(repeating: "命令输出😀: long output line\n", count: 5_000)
        scroll.update(text: text, interaction: AgentTextInteraction())
        let size = scroll.outputView.contentSize(for: 300, maximumHeight: 220)
        XCTAssertEqual(size.height, 220)
        scroll.layoutOutput()
        XCTAssertEqual(scroll.frame.height, 220)
        XCTAssertGreaterThan(scroll.outputView.frame.height, 220)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, scroll.outputView.frame.maxY, accuracy: 1)
        XCTAssertEqual(scroll.outputView.string, text)
        let range = (text as NSString).range(of: "命令输出😀: long output line\n命令输出😀: long output line")
        scroll.outputView.setSelectedRange(range)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        XCTAssertTrue(scroll.outputView.writeSelection(to: pasteboard, types: scroll.outputView.writablePasteboardTypes))
        XCTAssertEqual(pasteboard.string(forType: .string), (text as NSString).substring(with: range))
    }

    @MainActor
    func testCommandOutputFollowsAppendButPreservesReadingPositionAndSelection() async {
        let interaction = AgentTextInteraction()
        let scroll = AgentCommandOutputScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 220))
        let initial = String(repeating: "output line\n", count: 200)
        scroll.update(text: initial, interaction: interaction)
        scroll.layoutOutput()
        scroll.update(text: initial + "new line\n", interaction: interaction)
        scroll.layoutOutput()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, scroll.outputView.frame.maxY, accuracy: 1)

        scroll.contentView.scroll(to: CGPoint(x: 0, y: 100))
        scroll.recordUserScroll()
        XCTAssertTrue(interaction.preventsAutomaticScroll)
        scroll.isHidden = true
        XCTAssertFalse(interaction.preventsAutomaticScroll)
        scroll.isHidden = false
        scroll.update(text: initial + String(repeating: "new line\n", count: 30), interaction: interaction)
        scroll.layoutOutput()
        XCTAssertEqual(scroll.contentView.bounds.minY, 100, accuracy: 1)

        let selection = NSRange(location: 0, length: 20)
        scroll.outputView.setSelectedRange(selection)
        scroll.update(text: initial + String(repeating: "new line\n", count: 60), interaction: interaction)
        scroll.layoutOutput()
        XCTAssertEqual(scroll.outputView.selectedRange(), selection)
        XCTAssertEqual(scroll.contentView.bounds.minY, 100, accuracy: 1)

        scroll.outputView.setSelectedRange(NSRange(location: 0, length: 0))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: scroll.outputView.frame.height - 220))
        scroll.recordUserScroll()
        XCTAssertFalse(interaction.preventsAutomaticScroll)
        scroll.update(text: initial + String(repeating: "new line\n", count: 70), interaction: interaction)
        scroll.layoutOutput()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, scroll.outputView.frame.maxY, accuracy: 1)
    }

    @MainActor
    func testCommandOutputMeasurementIsShortForSmallOutputAndDoesNotChangeLiveFrame() async {
        let scroll = AgentCommandOutputScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 220))
        scroll.update(text: "short output", interaction: nil)
        scroll.layoutOutput()
        let frame = scroll.outputView.frame
        let short = scroll.outputView.contentSize(for: 300, maximumHeight: 220)
        XCTAssertGreaterThan(short.height, 0)
        XCTAssertLessThan(short.height, 220)
        XCTAssertEqual(scroll.outputView.contentSize(for: 0, maximumHeight: 220), .zero)
        _ = scroll.outputView.contentSize(for: 30, maximumHeight: 220)
        XCTAssertEqual(scroll.outputView.frame, frame)
    }

    @MainActor
    func testTranscriptFollowsActualDocumentAfterGrowthAndShrink() async {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 4_000))
        scroll.documentView = document
        let anchor = AgentTranscriptScrollAnchor(frame: .zero)
        let interaction = AgentTextInteraction()
        configure(anchor, scroll: scroll, interaction: interaction)
        anchor.attach(to: scroll)
        anchor.scrollToEndIfNeeded()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 4_000, accuracy: 1)
        document.setFrameSize(CGSize(width: 400, height: 8_000))
        anchor.scrollToEndIfNeeded()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 8_000, accuracy: 1)
        document.setFrameSize(CGSize(width: 400, height: 600))
        anchor.scrollToEndIfNeeded()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 600, accuracy: 1)
        XCTAssertLessThanOrEqual(scroll.contentView.bounds.maxY, document.frame.maxY + 1)
    }

    @MainActor
    func testAutoScrollPreservesTextSelection() async {
        let interaction = AgentTextInteraction()
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 4_000))
        scroll.documentView = document
        let anchor = AgentTranscriptScrollAnchor(frame: .zero)
        configure(anchor, scroll: scroll, interaction: interaction)
        anchor.attach(to: scroll)
        anchor.scrollToEndIfNeeded()
        document.setFrameSize(CGSize(width: 400, height: 5_000))
        anchor.scrollToEndIfNeeded()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 5_000, accuracy: 1)

        let text = AgentSelectableTextView(frame: .zero)
        text.interaction = interaction
        text.update(text: "selected text", markdown: false, style: .body)
        text.setSelectedRange(NSRange(location: 0, length: 8))
        document.setFrameSize(CGSize(width: 400, height: 6_000))
        anchor.scrollToEndIfNeeded()
        XCTAssertEqual(scroll.contentView.bounds.minY, 4_600, accuracy: 1)
        text.setSelectedRange(NSRange(location: 0, length: 0))
        anchor.scrollToEndIfNeeded()
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 6_000, accuracy: 1)
    }

    @MainActor
    func testAutoScrollResumesOnNewContentAfterReadingEarlierMessages() async {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 4_000))
        scroll.documentView = document
        let interaction = AgentTextInteraction()
        let anchor = AgentTranscriptScrollAnchor(frame: .zero)
        configure(anchor, scroll: scroll, interaction: interaction)
        anchor.attach(to: scroll)
        defer { anchor.stopObserving() }
        await settle(scroll)
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 3_000))
        anchor.scrollToEndIfNeeded()
        XCTAssertEqual(scroll.contentView.bounds.minY, 3_000, accuracy: 1)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        await settle(scroll)
        XCTAssertEqual(scroll.contentView.bounds.minY, 3_000, accuracy: 1)

        document.setFrameSize(CGSize(width: 400, height: 5_000))
        await settle(scroll)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 5_000, accuracy: 1)
    }

    @MainActor
    func testTranscriptDoesNotCorrectElasticScrollingOrUnchangedLayout() async {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        scroll.documentView = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 4_000))
        let interaction = AgentTextInteraction()
        let anchor = AgentTranscriptScrollAnchor(frame: .zero)
        let sessionID = UUID()
        var corrections = 0
        let follow = {
            corrections += 1
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 3_600))
        }
        anchor.configure(sessionID: sessionID, interaction: interaction, scrollToEnd: follow)
        anchor.attach(to: scroll)
        await settle(scroll)
        XCTAssertEqual(corrections, 1)

        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        scroll.contentView.setBoundsOrigin(CGPoint(x: 0, y: 3_640))
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        await settle(scroll)
        XCTAssertEqual(corrections, 1, "Native rubber-banding must not trigger another scrollTo.")

        scroll.contentView.setBoundsOrigin(CGPoint(x: 0, y: 3_580))
        anchor.configure(sessionID: sessionID, interaction: interaction, scrollToEnd: follow)
        NotificationCenter.default.post(name: NSView.frameDidChangeNotification, object: scroll.documentView)
        await settle(scroll)
        XCTAssertEqual(corrections, 1, "An unchanged layout must not snap a near-bottom reader back.")
        XCTAssertEqual(scroll.contentView.bounds.minY, 3_580, accuracy: 1)
        anchor.stopObserving()
    }

    @MainActor
    func testTranscriptFollowsGrowthAfterLiveScrollEndsAndViewportResizes() async {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 400))
        let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 4_000))
        scroll.documentView = document
        let anchor = AgentTranscriptScrollAnchor(frame: .zero)
        let interaction = AgentTextInteraction()
        configure(anchor, scroll: scroll, interaction: interaction)
        anchor.attach(to: scroll)
        await settle(scroll)

        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        document.setFrameSize(CGSize(width: 400, height: 4_020))
        await settle(scroll)
        XCTAssertEqual(scroll.contentView.bounds.minY, 3_600, accuracy: 1)
        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        await settle(scroll)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 4_020, accuracy: 1)

        scroll.setFrameSize(CGSize(width: 400, height: 300))
        await settle(scroll)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, 4_020, accuracy: 1)
        anchor.stopObserving()
    }

    @MainActor
    func testLazyTranscriptSwitchesSessionsAndStreamsTallMessagesWithoutBlankViewport() async throws {
        let interaction = AgentTextInteraction()
        var sessionID = UUID()
        var messages: [ScrollTestMessage] = []
        let host = NSHostingView(rootView: ScrollTestTranscript(messages: messages, sessionID: sessionID, interaction: interaction))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 600, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        await settle(host)
        for round in 0..<3 {
            sessionID = UUID()
            messages = (0..<80).map {
                ScrollTestMessage(id: $0, text: "Message \($0)\n" + String(repeating: "- wrapped line of text\n", count: $0 % 10 + 1))
            }
            host.rootView = ScrollTestTranscript(messages: messages, sessionID: sessionID, interaction: interaction)
            await settle(host)
            let anchor = try XCTUnwrap(descendants(host).compactMap { $0 as? AgentTranscriptScrollAnchor }.first)
            let scroll = try XCTUnwrap(anchor.enclosingScrollView)
            assertAtBottom(scroll, interaction: interaction)
            XCTAssertLessThan(descendants(host).compactMap { $0 as? AgentSelectableTextView }.count, messages.count,
                              "Keeping the bottom marker attached must not eagerly render the whole transcript.")
            messages.append(ScrollTestMessage(id: 100, text: "Starting answer"))
            for lines in [1, 100, 1_000, 3_000, 30] {
                messages[messages.count - 1].text = "Round \(round)\n" + String(repeating: "- a very long streaming answer with wrapped words 中文😀\n", count: lines)
                host.rootView = ScrollTestTranscript(messages: messages, sessionID: sessionID, interaction: interaction)
                await settle(host)
                assertAtBottom(scroll, interaction: interaction)
                let answer = try XCTUnwrap(descendants(host).compactMap { $0 as? AgentSelectableTextView }.first {
                    $0.string.hasPrefix("Round \(round)\n")
                })
                let manager = try XCTUnwrap(answer.layoutManager)
                let container = try XCTUnwrap(answer.textContainer)
                let characters = NSRange(location: (answer.string as NSString).length - 1, length: 1)
                let glyphs = manager.glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
                let lastLine = manager.boundingRect(forGlyphRange: glyphs, in: container)
                XCTAssertTrue(answer.convert(lastLine, to: scroll.documentView).intersects(scroll.documentVisibleRect),
                              "Streaming \(lines) lines must show the end of the answer, not an empty estimated region.")
            }
        }
    }

    @MainActor
    func testLazyTranscriptKeepsVisibleTextAfterLargeAnswerShrinksWhileReading() async throws {
        let sessionID = UUID()
        let interaction = AgentTextInteraction()
        var messages = (0..<70).map {
            ScrollTestMessage(id: $0, text: "Message \($0)\n" + String(repeating: "- wrapped line of text\n", count: 8))
        }
        messages.append(ScrollTestMessage(id: 100, text: String(repeating: "- Long final answer\n", count: 500)))
        let host = NSHostingView(rootView: ScrollTestTranscript(messages: messages, sessionID: sessionID, interaction: interaction))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 600, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        await settle(host)
        let anchor = try XCTUnwrap(descendants(host).compactMap { $0 as? AgentTranscriptScrollAnchor }.first)
        let scroll = try XCTUnwrap(anchor.enclosingScrollView)
        host.rootView = ScrollTestTranscript(
            messages: messages, sessionID: sessionID, interaction: interaction, autoScroll: false
        )
        await settle(host)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: scroll.contentView.bounds.minY - 600))
        await settle(host)

        messages[messages.count - 1].text = "Short final answer"
        host.rootView = ScrollTestTranscript(
            messages: messages, sessionID: sessionID, interaction: interaction, autoScroll: false
        )
        await settle(host)
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertLessThanOrEqual(scroll.contentView.bounds.maxY, document.bounds.maxY + 1)
        let visibleTexts = descendants(host).compactMap { $0 as? AgentSelectableTextView }.filter {
            !$0.visibleRect.isEmpty && !$0.string.isEmpty
        }
        XCTAssertFalse(visibleTexts.isEmpty, "Shrinking content while reading must not leave an empty viewport.")
    }

    @MainActor
    func testLazyTranscriptRemainsAtRealBottomDuringLongCommandUpdatesAndReordering() async throws {
        let sessionID = UUID()
        let interaction = AgentTextInteraction()
        var messages = (0..<70).map {
            ScrollTestMessage(id: $0, text: "Message \($0)\n" + String(repeating: "- wrapped line of text\n", count: $0 % 5 + 1))
        }
        let host = NSHostingView(rootView: ScrollTestTranscript(messages: messages, sessionID: sessionID, interaction: interaction))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 600, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        await settle(host)
        let anchor = try XCTUnwrap(descendants(host).compactMap { $0 as? AgentTranscriptScrollAnchor }.first)
        let scroll = try XCTUnwrap(anchor.enclosingScrollView)
        assertAtBottom(scroll, interaction: interaction)

        for index in 0..<6 {
            messages.append(ScrollTestMessage(
                id: 100 + index, text: String(repeating: "command output 中文😀\n", count: 3_000 + index * 100),
                isCommand: true
            ))
            host.rootView = ScrollTestTranscript(messages: messages, sessionID: sessionID, interaction: interaction)
            await settle(host)
            assertAtBottom(scroll, interaction: interaction)
            let outputs = descendants(host).compactMap { $0 as? AgentCommandOutputScrollView }
            XCTAssertFalse(outputs.isEmpty)
            XCTAssertTrue(outputs.allSatisfy { $0.frame.height <= 220 })
        }

        messages.append(ScrollTestMessage(id: 200, text: String(repeating: "- Long final answer\n", count: 100)))
        host.rootView = ScrollTestTranscript(messages: messages, sessionID: sessionID, interaction: interaction)
        await settle(host)
        assertAtBottom(scroll, interaction: interaction)
        let answer = messages.removeLast()
        messages.append(ScrollTestMessage(id: 201, text: "Completed"))
        messages.append(answer)
        host.rootView = ScrollTestTranscript(messages: messages, sessionID: sessionID, interaction: interaction)
        await settle(host)
        assertAtBottom(scroll, interaction: interaction)
        messages[messages.count - 1].text = "Short final answer"
        host.rootView = ScrollTestTranscript(messages: messages, sessionID: sessionID, interaction: interaction)
        await settle(host)
        assertAtBottom(scroll, interaction: interaction)
        window.setContentSize(CGSize(width: 360, height: 400))
        await settle(host)
        assertAtBottom(scroll, interaction: interaction)

        let document = try XCTUnwrap(scroll.documentView)
        let texts = descendants(host).compactMap { $0 as? AgentSelectableTextView }
        let visibleTexts = texts.filter {
            $0.convert($0.bounds, to: document).intersects(scroll.documentVisibleRect)
        }
        XCTAssertFalse(visibleTexts.isEmpty, """
        The viewport must contain message text, not an empty estimated region.
        document=\(document.frame) visible=\(scroll.documentVisibleRect)
        \(texts.map { "\($0.string.prefix(25)): \($0.convert($0.bounds, to: document)) visibleRect=\($0.visibleRect)" }.joined(separator: "\n"))
        """)
        XCTAssertTrue(visibleTexts.contains { $0.string == "Short final answer" })
    }

    @MainActor
    private func settle(_ host: NSView) async {
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    @MainActor
    private func configure(_ anchor: AgentTranscriptScrollAnchor, scroll: NSScrollView, interaction: AgentTextInteraction) {
        anchor.configure(sessionID: UUID(), interaction: interaction) {
            guard let document = scroll.documentView else { return }
            scroll.contentView.scroll(to: CGPoint(x: 0, y: max(0, document.frame.height - scroll.contentView.bounds.height)))
        }
    }

    @MainActor
    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap { descendants($0) }
    }

    @MainActor
    private func assertAtBottom(
        _ scroll: NSScrollView, interaction: AgentTextInteraction, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard let document = scroll.documentView, let end = interaction.timelineEnd else {
            XCTFail("Missing transcript document or bottom marker", file: file, line: line)
            return
        }
        XCTAssertTrue(scroll.contentView.bounds.minY.isFinite, file: file, line: line)
        XCTAssertTrue(end.enclosingScrollView === scroll, "The bottom marker must remain attached to this transcript.",
                      file: file, line: line)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, end.convert(end.bounds, to: document).maxY, accuracy: 1, file: file, line: line)
    }
}
