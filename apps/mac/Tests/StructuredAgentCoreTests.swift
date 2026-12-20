import Foundation
import SwiftUI
import XCTest
@testable import TermRelay

final class StructuredAgentCoreTests: XCTestCase {
    func testFakeRuntimeCompletesTurnAndApprovalLifecycle() async throws {
        let sessionID = UUID()
        let adapter = FakeAgentAdapter()
        let runtime = try await adapter.makeRuntime(configuration: AgentLaunchConfiguration(
            sessionID: sessionID,
            workspaceURL: URL(fileURLWithPath: "/tmp")
        )) as! FakeAgentRuntime
        let coordinator = StructuredSessionCoordinator(runtime: runtime)
        let request = AgentSessionRequest(
            sessionID: sessionID,
            workspaceURL: URL(fileURLWithPath: "/tmp")
        )

        try await coordinator.start(request: request)
        try await coordinator.send(.startTurn(TurnInput(text: "检查项目"), idempotencyKey: UUID()))
        await runtime.emitTurnStarted("turn-a")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "approval-a")
        await settle()

        var snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.state, .awaitingApproval)
        XCTAssertEqual(snapshot.pendingApprovalIDs, ["approval-a"])

        try await coordinator.send(.resolveApproval(ApprovalResolution(
            approvalID: "approval-a",
            turnID: "turn-a",
            decision: .allowOnce
        )))
        await runtime.emitTurnCompleted("turn-a")
        await settle()

        snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.state, .ready)
        XCTAssertNil(snapshot.activeTurnID)
        let actionCount = await runtime.actions.count
        XCTAssertEqual(actionCount, 2)

        await coordinator.stop()
        await coordinator.stop()
        let stopCount = await runtime.stopCount
        XCTAssertEqual(stopCount, 1)
    }

    func testPeerInterruptCannotStopAReplacementTurn() async throws {
        let sessionID = UUID()
        let runtime = FakeAgentRuntime(sessionID: sessionID)
        let coordinator = StructuredSessionCoordinator(runtime: runtime)
        try await coordinator.start(request: AgentSessionRequest(
            sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp")
        ))
        try await coordinator.send(.startTurn(TurnInput(text: "replacement"), idempotencyKey: UUID()))
        await runtime.emitTurnStarted("current")
        await settle()

        await XCTAssertThrowsErrorAsync {
            try await coordinator.send(.interrupt, expectedTurnID: "previous")
        }
        let actionsAfterStaleRequest = await runtime.actions.count
        XCTAssertEqual(actionsAfterStaleRequest, 1)

        try await coordinator.send(.interrupt, expectedTurnID: "current")
        let actionsAfterCurrentRequest = await runtime.actions.count
        XCTAssertEqual(actionsAfterCurrentRequest, 2)
    }

    func testRejectsApprovalFromAnotherTurn() async throws {
        let sessionID = UUID()
        let runtime = FakeAgentRuntime(sessionID: sessionID)
        let coordinator = StructuredSessionCoordinator(runtime: runtime)
        try await coordinator.start(request: AgentSessionRequest(
            sessionID: sessionID,
            workspaceURL: URL(fileURLWithPath: "/tmp")
        ))
        try await coordinator.send(.startTurn(TurnInput(text: "test"), idempotencyKey: UUID()))
        await runtime.emitTurnStarted("turn-a")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "approval-a")
        await settle()

        await XCTAssertThrowsErrorAsync {
            try await coordinator.send(.resolveApproval(ApprovalResolution(
                approvalID: "approval-a",
                turnID: "turn-b",
                decision: .allowOnce
            )))
        }
    }

    func testFailedApprovalSubmissionRemainsRetryable() async throws {
        let sessionID = UUID()
        let runtime = FakeAgentRuntime(sessionID: sessionID)
        let coordinator = StructuredSessionCoordinator(runtime: runtime)
        try await coordinator.start(request: AgentSessionRequest(
            sessionID: sessionID,
            workspaceURL: URL(fileURLWithPath: "/tmp")
        ))
        try await coordinator.send(.startTurn(TurnInput(text: "test"), idempotencyKey: UUID()))
        await runtime.emitTurnStarted("turn-a")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "approval-a")
        await settle()

        await runtime.failNextSend()
        await XCTAssertThrowsErrorAsync {
            try await coordinator.send(.resolveApproval(ApprovalResolution(
                approvalID: "approval-a",
                turnID: "turn-a",
                decision: .allowOnce
            )))
        }
        var snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.state, .awaitingApproval)
        XCTAssertEqual(snapshot.pendingApprovalIDs, ["approval-a"])

        try await coordinator.send(.resolveApproval(ApprovalResolution(
            approvalID: "approval-a",
            turnID: "turn-a",
            decision: .cancel
        )))
        snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.state, .running)
        XCTAssertTrue(snapshot.pendingApprovalIDs.isEmpty)
    }

    func testResolvingOneOfTwoApprovalsKeepsSecondApprovalActionable() async throws {
        let sessionID = UUID()
        let runtime = FakeAgentRuntime(sessionID: sessionID)
        let coordinator = StructuredSessionCoordinator(runtime: runtime)
        try await coordinator.start(request: AgentSessionRequest(
            sessionID: sessionID,
            workspaceURL: URL(fileURLWithPath: "/tmp")
        ))
        try await coordinator.send(.startTurn(TurnInput(text: "test"), idempotencyKey: UUID()))
        await runtime.emitTurnStarted("turn-a")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "approval-a")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "approval-b")
        await settle()

        try await coordinator.send(.resolveApproval(ApprovalResolution(
            approvalID: "approval-a",
            turnID: "turn-a",
            decision: .allowOnce
        )))
        var snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.state, .awaitingApproval)
        XCTAssertEqual(snapshot.pendingApprovalIDs, ["approval-b"])

        try await coordinator.send(.resolveApproval(ApprovalResolution(
            approvalID: "approval-b",
            turnID: "turn-a",
            decision: .allowOnce
        )))
        snapshot = await coordinator.snapshot()
        XCTAssertEqual(snapshot.state, .running)
        XCTAssertTrue(snapshot.pendingApprovalIDs.isEmpty)
    }

    @MainActor
    func testChatImageRendersActualPNGInsideThumbnail() throws {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 32,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        var pixel = [31, 184, 77, 255]
        for row in 0..<32 {
            for column in 0..<64 {
            bitmap.setPixel(&pixel, atX: column, y: row)
            }
        }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let source = try XCTUnwrap(NSBitmapImageRep(data: png))
        XCTAssertGreaterThan(try XCTUnwrap(source.colorAt(x: 32, y: 16)).alphaComponent, 0.9)
        let image = AgentImage(data: png.base64EncodedString(), mimeType: "image/png")
        let renderer = ImageRenderer(content: AgentMessageImageView(image: image).frame(width: 320, height: 240))
        renderer.scale = 1
        let rendered = try XCTUnwrap(renderer.nsImage)
        let pixels = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(rendered.tiffRepresentation)))
        XCTAssertEqual(pixels.pixelsWide, 320)
        XCTAssertEqual(pixels.pixelsHigh, 240)
        let center = try XCTUnwrap(pixels.colorAt(x: 160, y: 120)?.usingColorSpace(.deviceRGB))
        XCTAssertGreaterThan(center.greenComponent, 0.6)
        XCTAssertLessThan(center.redComponent, 0.3)
        XCTAssertGreaterThan(center.alphaComponent, 0.9)
    }

    func testUserMessageRetainsImagesWhenTextIsUpdated() throws {
        let sessionID = UUID()
        let image = AgentImage(data: "aW1hZ2U=", mimeType: "image/png")
        let attachment = ChatAttachment(id: UUID().uuidString.lowercased(), name: "image.png", mimeType: "image/png", size: 5)
        var items: [AgentTimelineItem] = []
        for (sequence, payload) in [
            ToolEventPayload.userMessage(messageID: "user-a", text: "修改截图", images: [image]),
            .userMessage(messageID: "user-a", text: "修改截图", attachments: [attachment]),
            .userMessage(messageID: "user-a", text: "修改截图中的按钮"),
        ].enumerated() {
            AgentTimelineProjector.apply(ToolEvent(
                sessionID: sessionID, sequence: UInt64(sequence), occurredAt: Date(),
                correlation: AgentCorrelation(turnID: "turn-a", itemID: "user-a", approvalID: nil),
                payload: payload
            ), to: &items)
        }
        XCTAssertEqual(items.count, 1)
        guard case .message(let message) = try XCTUnwrap(items.first) else {
            return XCTFail("Expected a user message")
        }
        XCTAssertEqual(message.images, [image])
        XCTAssertEqual(message.attachments, [attachment])
        XCTAssertEqual(message.text, "修改截图中的按钮")
        XCTAssertEqual(message.turnID, "turn-a")
    }

    func testReasoningChunksWithoutItemIDMergeByTurn() {
        let sessionID = UUID()
        var items: [AgentTimelineItem] = []
        for (sequence, text) in ["正在分析", "项目结构"].enumerated() {
            AgentTimelineProjector.apply(ToolEvent(
                sessionID: sessionID,
                sequence: UInt64(sequence),
                occurredAt: Date(),
                correlation: AgentCorrelation(
                    turnID: "turn-a",
                    itemID: nil,
                    approvalID: nil
                ),
                payload: .reasoningDelta(text: text)
            ), to: &items)
        }

        XCTAssertEqual(items, [.reasoning(id: "turn-a", text: "正在分析项目结构")])
    }

    func testBatchedOutputKeepsMessageBoundariesAndCommandOrder() {
        let sessionID = UUID()
        var events: [ToolEvent] = []
        func append(_ payload: ToolEventPayload, item: String?) {
            events.append(ToolEvent(sessionID: sessionID, sequence: UInt64(events.count), occurredAt: Date(),
                                    correlation: .init(turnID: "turn", itemID: item, approvalID: nil), payload: payload))
        }
        for _ in 0..<300 { append(.assistantTextDelta(text: "中文😀"), item: "reply") }
        for _ in 0..<300 { append(.commandOutput(commandID: "command", text: "line\n"), item: nil) }
        append(.commandOutput(commandID: "other", text: "other"), item: nil)
        append(.assistantTextDelta(text: "继续"), item: "reply")
        append(.assistantTextDelta(text: "回答"), item: "reply")
        append(.assistantTextDelta(text: "新消息"), item: "other")
        append(.assistantTextDelta(text: "无标识"), item: nil)
        append(.assistantTextDelta(text: "另一条"), item: nil)
        var expected: [AgentTimelineItem] = []
        for event in events { AgentTimelineProjector.apply(event, to: &expected) }
        var actual: [AgentTimelineItem] = []
        AgentTimelineProjector.applyBatch(events, to: &actual)
        XCTAssertEqual(actual, expected)
    }

    func testAssistantAnswerFollowsCommandAndCompletionWithoutDuplicatingText() {
        let sessionID = UUID()
        var items: [AgentTimelineItem] = []
        func apply(_ sequence: UInt64, _ payload: ToolEventPayload, itemID: String? = nil) {
            AgentTimelineProjector.apply(ToolEvent(
                sessionID: sessionID,
                sequence: sequence,
                occurredAt: Date(),
                correlation: AgentCorrelation(turnID: "turn-a", itemID: itemID, approvalID: nil),
                payload: payload
            ), to: &items)
        }

        apply(0, .turnStarted(turnID: "turn-a"))
        apply(1, .assistantTextDelta(text: "我先检查"), itemID: "answer")
        apply(2, .commandStarted(commandID: "cmd", command: "ls"), itemID: "cmd")
        apply(3, .commandOutput(commandID: "cmd", text: "files"), itemID: "cmd")
        apply(4, .commandCompleted(commandID: "cmd", exitCode: 0), itemID: "cmd")
        apply(5, .assistantTextDelta(text: "最终答案"), itemID: "answer")
        apply(6, .assistantMessageCompleted(text: "我先检查最终答案"), itemID: "answer")
        apply(7, .turnCompleted(turnID: "turn-a", status: .completed))

        XCTAssertEqual(items.map(\.id), [
            "notice:turn-start-turn-a", "message:answer", "command:cmd",
            "notice:turn-complete-turn-a", "message:answer:segment-5",
        ])
        let messages = items.compactMap { item -> String? in
            if case .message(let value) = item {
                XCTAssertFalse(value.isStreaming)
                return value.text
            }
            return nil
        }
        XCTAssertEqual(messages, ["我先检查", "最终答案"])
    }

    func testCompletedAssistantMovesBelowCommandWhenNoFurtherChunksArrive() {
        let sessionID = UUID()
        var items: [AgentTimelineItem] = []
        for (sequence, payload) in [
            ToolEventPayload.assistantTextDelta(text: "回答"),
            .commandStarted(commandID: "cmd", command: "ls"),
            .commandCompleted(commandID: "cmd", exitCode: 0),
            .assistantMessageCompleted(text: "回答"),
            .turnCompleted(turnID: "turn-a", status: .completed),
        ].enumerated() {
            AgentTimelineProjector.apply(ToolEvent(
                sessionID: sessionID,
                sequence: UInt64(sequence),
                occurredAt: Date(),
                correlation: AgentCorrelation(
                    turnID: "turn-a", itemID: sequence == 1 || sequence == 2 ? "cmd" : "answer",
                    approvalID: nil
                ),
                payload: payload
            ), to: &items)
        }
        XCTAssertEqual(items.last?.id, "message:answer")
        XCTAssertEqual(items.count, 3)
    }

    func testCapabilityIntersectionDoesNotInventSupport() {
        let provider: AgentCapabilities = [.streamingText, .reasoning, .approvals]
        let client: AgentCapabilities = [.streamingText, .approvals, .steering]
        XCTAssertEqual(provider.intersection(client), [.streamingText, .approvals])
    }

    func testSelectedApprovalPolicyRequiresEachCategoryAndSingleApproval() async {
        let sessionID = UUID()
        let runtime = FakeAgentRuntime(sessionID: sessionID)
        let session = await MainActor.run {
            LocalStructuredAgentSession(
                id: sessionID,
                directory: URL(fileURLWithPath: "/tmp"),
                adapter: FixedRuntimeAdapter(runtime: runtime),
                eventHandler: { _ in },
                stateHandler: { _, _ in }
            )
        }

        await session.start()
        _ = await session.startTurn("test", idempotencyKey: UUID())
        await runtime.emitTurnStarted("turn-a")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "permission", kind: "permissions")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "network", kind: "network")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "command", kind: "command")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "combined", kind: "commandWithPermissions")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "policy-only", decisions: [.allowPolicy, .deny])
        await settle()

        await MainActor.run { session.setAutoApprovePolicy(AutoApprovalPolicy.permissions) }
        await settle()
        let permissionsCount = await runtime.approvalActionCount()
        XCTAssertEqual(permissionsCount, 2)

        await MainActor.run { session.setAutoApprovePolicy(AutoApprovalPolicy.permissions | AutoApprovalPolicy.command) }
        await settle()
        let combinedCount = await runtime.approvalActionCount()
        XCTAssertEqual(combinedCount, 4)

        await MainActor.run { session.setAutoApprovePolicy(AutoApprovalPolicy.all) }
        await settle()
        let allCount = await runtime.approvalActionCount()
        XCTAssertEqual(allCount, 4)
        await session.stop()
    }

    func testLocalSessionAutoApprovesEachApprovalOnlyOnce() async throws {
        let sessionID = UUID()
        let runtime = FakeAgentRuntime(sessionID: sessionID)
        let session = await MainActor.run {
            LocalStructuredAgentSession(
                id: sessionID,
                directory: URL(fileURLWithPath: "/tmp"),
                adapter: FixedRuntimeAdapter(runtime: runtime),
                eventHandler: { _ in },
                stateHandler: { _, _ in }
            )
        }

        await session.start()
        _ = await session.startTurn("test", idempotencyKey: UUID())
        await MainActor.run { session.setAutoApprovePolicy(AutoApprovalPolicy.all) }
        await runtime.emitTurnStarted("turn-a")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "approval-a")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "approval-a")
        await settle()

        var approvalCount = await runtime.approvalActionCount()
        XCTAssertEqual(approvalCount, 1)
        await MainActor.run { session.setAutoApprovePolicy(0) }
        await MainActor.run { session.setAutoApprovePolicy(AutoApprovalPolicy.all) }
        await settle()
        approvalCount = await runtime.approvalActionCount()
        XCTAssertEqual(approvalCount, 1)
        await session.stop()
    }

    @MainActor
    func testLocalSessionPublishesApprovalEventsToUnifiedInbox() async {
        let sessionID = UUID()
        let runtime = FakeAgentRuntime(sessionID: sessionID)
        var inbox = PendingApprovalInbox()
        let session = LocalStructuredAgentSession(
            id: sessionID,
            directory: URL(fileURLWithPath: "/tmp"),
            adapter: FixedRuntimeAdapter(runtime: runtime),
            eventHandler: { _ in },
            approvalHandler: { inbox.apply($0) },
            stateHandler: { _, _ in }
        )
        await session.start()
        _ = await session.startTurn("test", idempotencyKey: UUID())
        await runtime.emitTurnStarted("turn-a")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "approval-a")
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(inbox.bySession[sessionID]?.count, 1)

        await runtime.emitTurnCompleted("turn-a")
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(inbox.bySession[sessionID])
        await session.stop()
    }

    @MainActor
    func testAutoApprovalPublishesOnlyRequestsThatStillNeedManualReview() async {
        let sessionID = UUID()
        let runtime = FakeAgentRuntime(sessionID: sessionID)
        var announced: [String] = []
        let session = LocalStructuredAgentSession(
            id: sessionID, directory: URL(fileURLWithPath: "/tmp"), adapter: FixedRuntimeAdapter(runtime: runtime),
            eventHandler: { _ in },
            approvalHandler: {
                if case .approvalRequested(let request) = $0.payload { announced.append(request.approvalID) }
            }, stateHandler: { _, _ in }
        )
        await session.start()
        _ = await session.startTurn("test", idempotencyKey: UUID())
        session.setAutoApprovePolicy(AutoApprovalPolicy.command)
        await runtime.emitTurnStarted("turn-a")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "auto")
        for _ in 0..<50 {
            if await runtime.approvalActionCount() > 0 { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let automaticCount = await runtime.approvalActionCount()
        XCTAssertEqual(automaticCount, 1)
        await runtime.failNextSend()
        await runtime.emitApproval(turnID: "turn-a", approvalID: "retry-manually")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "not-covered", kind: "fileChange")
        for _ in 0..<50 where announced.count < 2 { try? await Task.sleep(for: .milliseconds(10)) }

        XCTAssertEqual(announced, ["retry-manually", "not-covered"])
        XCTAssertEqual(session.events.compactMap { event in
            if case .approvalRequested(let request) = event.payload { return request.approvalID }
            return nil
        }, announced)
        let result = await session.resolveApproval(approvalID: "retry-manually", turnID: "turn-a", decision: .deny)
        XCTAssertTrue(result.succeeded)
        await session.stop()
    }

    @MainActor
    func testLongTranscriptStreamsWithoutInvalidatingTheComposer() async throws {
        let id = UUID()
        let runtime = FakeAgentRuntime(sessionID: id)
        let session = LocalStructuredAgentSession(
            id: id, directory: FileManager.default.temporaryDirectory, adapter: FixedRuntimeAdapter(runtime: runtime),
            eventHandler: { _ in }, stateHandler: { _, _ in }
        )
        await session.start()
        defer { Task { await session.stop() } }
        await runtime.emitTurnStarted("long")
        await runtime.emitHistory(count: 500)
        for _ in 0..<100 {
            if session.timeline.count == 500, session.activeTurnID == "long" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(session.timeline.count, 500)
        let changes = session.objectWillChange.sink { XCTFail("Output invalidated the entire session") }
        defer { changes.cancel() }
        @Bindable var drafts = session.drafts
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id.uuidString))
        defer { defaults.removePersistentDomain(forName: id.uuidString) }
        defaults.set(true, forKey: "agentTranscriptAutoScroll")
        let host = NSHostingView(rootView: VStack {
            LocalAgentTranscript(session: session, isRunning: true)
            AgentPromptEditor(text: $drafts.prompt, shortcut: .commandEnter, send: {})
        }.defaultAppStorage(defaults))
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 640, height: 480),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        func editors(_ view: NSView) -> [NSTextView] {
            if let text = view as? NSTextView { return [text] }
            return view.subviews.flatMap { editors($0) }
        }
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(10))
        let editor = try XCTUnwrap(editors(host).first { $0.isEditable })
        window.makeFirstResponder(editor)
        for character in "连续输入" {
            await runtime.emitHistory(count: 1)
            editor.insertText(String(character), replacementRange: editor.selectedRange())
            try await Task.sleep(for: .milliseconds(50))
            host.layoutSubtreeIfNeeded()
        }
        let rendered = editors(host).compactMap { $0 as? AgentSelectableTextView }
        XCTAssertLessThanOrEqual(rendered.count, 48)
        XCTAssertTrue(rendered.contains { $0.string == "History 504" })
        XCTAssertEqual(session.drafts.prompt, "连续输入")
        XCTAssertTrue(window.firstResponder === editor)

        defaults.set(false, forKey: "agentTranscriptAutoScroll")
        try await Task.sleep(for: .milliseconds(50))
        await runtime.emitHistory(count: 160)
        for _ in 0..<100 {
            if session.timeline.last?.id == "message:seq-664" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        host.layoutSubtreeIfNeeded()
        let manual = editors(host).compactMap { $0 as? AgentSelectableTextView }
        XCTAssertTrue(manual.contains { $0.string == "History 457" })
        XCTAssertLessThanOrEqual(manual.count, 96)
        XCTAssertEqual(session.timeline.last?.id, "message:seq-664")
        XCTAssertTrue(window.firstResponder === editor)
    }

    @MainActor
    func testTodoQueueSkipsRemovedItemsAndContinuesAfterFailure() async throws {
        let id = UUID()
        let runtime = FakeAgentRuntime(sessionID: id)
        let session = LocalStructuredAgentSession(
            id: id, directory: URL(fileURLWithPath: "/tmp"), adapter: FixedRuntimeAdapter(runtime: runtime),
            eventHandler: { _ in }, stateHandler: { _, _ in }
        )
        await session.start()
        defer { Task { await session.stop() } }

        let first = UUID()
        let removed = UUID()
        let second = UUID()
        let third = UUID()
        XCTAssertTrue(session.updateTodo(.add("First"), commandID: first).succeeded)
        let startedFirst = try await waitForTodoStarts(runtime, count: 1)
        XCTAssertEqual(startedFirst, [first])
        await runtime.emitTurnStarted("first")
        XCTAssertTrue(session.updateTodo(.add("Remove me"), commandID: removed).succeeded)
        XCTAssertTrue(session.updateTodo(.add("Second"), commandID: second).succeeded)
        XCTAssertTrue(session.updateTodo(.add("Third"), commandID: third).succeeded)
        XCTAssertFalse(session.updateTodo(.remove(first)).succeeded)
        XCTAssertTrue(session.updateTodo(.remove(removed)).succeeded)
        XCTAssertEqual(session.todo.pending.map(\.id), [second, third])

        await runtime.emitTurnCompleted("first")
        let startedSecond = try await waitForTodoStarts(runtime, count: 2)
        XCTAssertEqual(startedSecond, [first, second])
        await runtime.emitTurnStarted("second")
        await runtime.emitTurnCompleted("second", status: .failed)
        let startedThird = try await waitForTodoStarts(runtime, count: 3)
        XCTAssertEqual(startedThird, [first, second, third])
    }

    @MainActor
    func testTodoQueueStartsNewInputAndContinuesQueuedInputAfterInterruption() async throws {
        let id = UUID()
        let runtime = FakeAgentRuntime(sessionID: id)
        let session = LocalStructuredAgentSession(
            id: id, directory: URL(fileURLWithPath: "/tmp"), adapter: FixedRuntimeAdapter(runtime: runtime),
            eventHandler: { _ in }, stateHandler: { _, _ in }
        )
        await session.start()
        defer { Task { await session.stop() } }

        let first = UUID()
        XCTAssertTrue(session.updateTodo(.add("Interrupt without pending tasks"), commandID: first).succeeded)
        let firstStarts = try await waitForTodoStarts(runtime, count: 1)
        XCTAssertEqual(firstStarts, [first])
        await runtime.emitTurnStarted("first")
        await runtime.emitTurnCompleted("first", status: .interrupted)
        for _ in 0..<100 where session.state != .ready || session.todo.running != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(session.canStartDirectTurn)

        let second = UUID()
        let pending = UUID()
        XCTAssertTrue(session.updateTodo(.add("Interrupt with a pending task"), commandID: second).succeeded)
        let secondStarts = try await waitForTodoStarts(runtime, count: 2)
        XCTAssertEqual(secondStarts, [first, second])
        await runtime.emitTurnStarted("second")
        XCTAssertTrue(session.updateTodo(.add("Start after interruption"), commandID: pending).succeeded)
        await runtime.emitTurnCompleted("second", status: .interrupted)
        let startsAfterInterruption = try await waitForTodoStarts(runtime, count: 3)
        XCTAssertEqual(startsAfterInterruption, [first, second, pending])
    }

    @MainActor
    private func waitForTodoStarts(_ runtime: FakeAgentRuntime, count: Int) async throws -> [UUID] {
        for _ in 0..<100 {
            let ids = await runtime.turnCommandIDs()
            if ids.count >= count { return ids }
            try await Task.sleep(for: .milliseconds(10))
        }
        return await runtime.turnCommandIDs()
    }

    @MainActor
    func testAutomaticallyResolvedRequestsNeverEnterUnifiedInbox() async {
        let sessionID = UUID()
        let runtime = FakeAgentRuntime(sessionID: sessionID)
        var inbox = PendingApprovalInbox()
        let session = LocalStructuredAgentSession(
            id: sessionID,
            directory: URL(fileURLWithPath: "/tmp"),
            adapter: FixedRuntimeAdapter(runtime: runtime),
            eventHandler: { _ in },
            approvalHandler: { inbox.apply($0) },
            stateHandler: { _, _ in }
        )
        await session.start()
        _ = await session.startTurn("test", idempotencyKey: UUID())
        session.setAutoApprovePolicy(AutoApprovalPolicy.all)
        await runtime.emitTurnStarted("turn-a")
        await runtime.emitApproval(turnID: "turn-a", approvalID: "automatic")
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(inbox.bySession[sessionID]?["automatic"])
        let approvalCount = await runtime.approvalActionCount()
        XCTAssertEqual(approvalCount, 1)
        await runtime.emitApprovalResolved(turnID: "turn-a", approvalID: "automatic")
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertNil(inbox.bySession[sessionID])

        session.setAutoApprovePolicy(0)
        await runtime.emitApproval(turnID: "turn-a", approvalID: "manual")
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertNotNil(inbox.bySession[sessionID]?["manual"])
        await session.stop()
    }

    @MainActor
    func testLocalSessionRestoresLastModelAndEffortPerProvider() async throws {
        let suiteName = "AgentConfiguration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let firstRuntime = FakeAgentRuntime(sessionID: UUID(), supportsConfiguration: true)
        let first = LocalStructuredAgentSession(
            directory: URL(fileURLWithPath: "/tmp"),
            adapter: FixedRuntimeAdapter(runtime: firstRuntime),
            defaults: defaults,
            eventHandler: { _ in }, stateHandler: { _, _ in }
        )
        await first.start()
        let initialOptions = first.configurationOptions
        XCTAssertEqual(initialOptions.first?.currentValue, "model-a")
        let modelChange = await first.setConfiguration(id: "model", value: "model-b")
        XCTAssertTrue(modelChange.succeeded)
        let effortChange = await first.setConfiguration(id: "effort", value: "high")
        XCTAssertTrue(effortChange.succeeded)
        await first.stop()

        let otherRuntime = FakeAgentRuntime(sessionID: UUID(), supportsConfiguration: true)
        let other = LocalStructuredAgentSession(
            directory: URL(fileURLWithPath: "/tmp"),
            adapter: FixedRuntimeAdapter(providerID: .copilot, runtime: otherRuntime),
            defaults: defaults,
            eventHandler: { _ in }, stateHandler: { _, _ in }
        )
        await other.start()
        let otherOptions = other.configurationOptions
        XCTAssertEqual(otherOptions.first?.currentValue, "model-a")
        await other.stop()

        let secondRuntime = FakeAgentRuntime(sessionID: UUID(), supportsConfiguration: true)
        let second = LocalStructuredAgentSession(
            directory: URL(fileURLWithPath: "/tmp"),
            adapter: FixedRuntimeAdapter(runtime: secondRuntime),
            defaults: defaults,
            eventHandler: { _ in }, stateHandler: { _, _ in }
        )
        await second.start()
        let restored = second.configurationOptions
        XCTAssertEqual(restored.first(where: { $0.id == "model" })?.currentValue, "model-b")
        XCTAssertEqual(restored.first(where: { $0.id == "effort" })?.currentValue, "high")
        let changes = await secondRuntime.configurationChanges()
        XCTAssertEqual(changes, ["model", "effort"])
        await second.stop()
    }

    private func settle() async {
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(10))
    }
}

private extension AgentProviderID {
    static let fake = Self(rawValue: "fake")
}

private struct FakeAgentAdapter: StructuredAgentAdapter {
    let providerID = AgentProviderID.fake
    let displayName = "Fake Agent"

    func detect() async throws -> AgentInstallation {
        AgentInstallation(
            executableURL: URL(fileURLWithPath: "/usr/bin/false"),
            version: "1.0",
            supported: true,
            unsupportedReason: nil
        )
    }

    func makeRuntime(
        configuration: AgentLaunchConfiguration
    ) async throws -> any StructuredAgentRuntime {
        FakeAgentRuntime(sessionID: configuration.sessionID)
    }
}

private struct FixedRuntimeAdapter: StructuredAgentAdapter {
    let providerID: AgentProviderID
    let displayName = "Fixed Fake Agent"
    let runtime: FakeAgentRuntime

    init(providerID: AgentProviderID = .fake, runtime: FakeAgentRuntime) {
        self.providerID = providerID
        self.runtime = runtime
    }

    func detect() async throws -> AgentInstallation {
        AgentInstallation(
            executableURL: URL(fileURLWithPath: "/usr/bin/false"),
            version: "1.0",
            supported: true,
            unsupportedReason: nil
        )
    }

    func makeRuntime(
        configuration: AgentLaunchConfiguration
    ) async throws -> any StructuredAgentRuntime {
        runtime
    }
}

private actor FakeAgentRuntime: StructuredAgentRuntime {
    nonisolated let events: AsyncStream<ToolEvent>
    let descriptor = AgentDescriptor(
        providerID: .fake,
        providerVersion: "1.0",
        protocolName: "fake",
        protocolVersion: "2",
        capabilities: [.streamingText, .approvals]
    )
    private let sessionID: UUID
    private let continuation: AsyncStream<ToolEvent>.Continuation
    private var sequence: UInt64 = 0
    private(set) var actions: [ToolAction] = []
    private(set) var stopCount = 0
    private var shouldFailNextSend = false
    private let supportsConfiguration: Bool
    private var selectedModel = "model-a"
    private var selectedEffort = "low"
    private var changedConfigurationIDs: [String] = []

    init(sessionID: UUID, supportsConfiguration: Bool = false) {
        self.sessionID = sessionID
        self.supportsConfiguration = supportsConfiguration
        let stream = AsyncStream<ToolEvent>.makeStream()
        events = stream.stream
        continuation = stream.continuation
    }

    func start() async throws {}

    func createSession(_ request: AgentSessionRequest) async throws -> AgentSessionReference {
        AgentSessionReference(providerID: .fake, opaqueID: request.sessionID.uuidString)
    }

    func configurationOptions() throws -> [AgentConfigOption] {
        guard supportsConfiguration else { return [] }
        return [
            AgentConfigOption(id: "model", name: "Model", currentValue: selectedModel, choices: [
                .init(value: "model-a", name: "Model A"), .init(value: "model-b", name: "Model B")
            ]),
            AgentConfigOption(id: "effort", name: "Effort", currentValue: selectedEffort, choices: [
                .init(value: "low", name: "Low"), .init(value: "high", name: "High")
            ])
        ]
    }

    func setConfiguration(id: String, value: String) throws -> [AgentConfigOption] {
        guard try configurationOptions().contains(where: {
            $0.id == id && $0.choices.contains(where: { $0.value == value })
        }) else { throw AgentError.protocolFailure("unsupported configuration") }
        changedConfigurationIDs.append(id)
        if id == "model" {
            selectedModel = value
            selectedEffort = "low"
        } else {
            selectedEffort = value
        }
        return try configurationOptions()
    }

    func configurationChanges() -> [String] { changedConfigurationIDs }

    func send(_ action: ToolAction) async throws {
        if shouldFailNextSend {
            shouldFailNextSend = false
            throw AgentError.protocolFailure("simulated approval transport failure")
        }
        actions.append(action)
    }

    func failNextSend() {
        shouldFailNextSend = true
    }

    func approvalActionCount() -> Int {
        actions.reduce(into: 0) { count, action in
            if case .resolveApproval = action { count += 1 }
        }
    }

    func turnCommandIDs() -> [UUID] {
        actions.compactMap { action in
            if case .startTurn(_, let id) = action { return id }
            return nil
        }
    }

    func stop() async {
        stopCount += 1
        continuation.finish()
    }

    func emitTurnStarted(_ turnID: String) {
        emit(.turnStarted(turnID: turnID), turnID: turnID)
    }

    func emitHistory(count: Int) {
        for _ in 0..<count {
            emit(.assistantMessageCompleted(text: "History \(sequence)"), turnID: "long")
        }
    }

    func emitApproval(
        turnID: String,
        approvalID: String,
        kind: String = "command",
        decisions: [ApprovalDecision] = [.allowOnce, .allowSession, .deny, .cancel]
    ) {
        emit(.approvalRequested(ApprovalRequest(
            approvalID: approvalID,
            turnID: turnID,
            itemID: "item-a",
            kind: kind,
            risk: .high,
            title: "运行命令",
            detail: "echo test",
            availableDecisions: decisions,
            expiresAt: Date().addingTimeInterval(60)
        )), turnID: turnID, approvalID: approvalID)
    }

    func emitApprovalResolved(turnID: String, approvalID: String) {
        emit(.approvalResolved(approvalID: approvalID, turnID: turnID, decision: .allowOnce),
             turnID: turnID, approvalID: approvalID)
    }

    func emitTurnCompleted(_ turnID: String, status: TurnCompletionStatus = .completed) {
        emit(.turnCompleted(turnID: turnID, status: status), turnID: turnID)
    }

    private func emit(
        _ payload: ToolEventPayload,
        turnID: String? = nil,
        approvalID: String? = nil
    ) {
        continuation.yield(ToolEvent(
            sessionID: sessionID,
            sequence: sequence,
            occurredAt: Date(),
            correlation: AgentCorrelation(
                turnID: turnID,
                itemID: nil,
                approvalID: approvalID
            ),
            payload: payload
        ))
        sequence += 1
    }
}

private func XCTAssertThrowsErrorAsync(
    _ expression: () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await expression()
        XCTFail("Expected expression to throw", file: file, line: line)
    } catch {}
}
