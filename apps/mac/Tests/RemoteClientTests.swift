import Foundation
import XCTest
@testable import TermRelay

final class RemoteClientTests: XCTestCase {
    func testSessionProtocolErrorReportsDiagnosticWithoutDegradingConnection() async {
        let deviceID = UUID()
        let states = AsyncStream<ConnectionState>.makeStream()
        let diagnostics = AsyncStream<String>.makeStream()
        let client = RemoteClient(deviceID: deviceID,
            stateHandler: { state, _ in states.continuation.yield(state) },
            commandHandler: { _ in .completed },
            diagnosticHandler: { diagnostics.continuation.yield($0) })
        let message = "Session does not exist for this device."
        await client.handle(IncomingRelayEnvelope(type: "device.registered", protocolVersion: "2",
            messageId: UUID(), deviceId: deviceID.uuidString, sessionId: nil, commandId: nil,
            payload: .object([:])))
        await client.handle(IncomingRelayEnvelope(type: "protocol.error", protocolVersion: "2",
            messageId: UUID(), deviceId: deviceID.uuidString, sessionId: UUID().uuidString, commandId: nil,
            payload: .object(["code": .string("unknown_session"), "message": .string(message)])))
        await client.disconnect()
        states.continuation.finish()
        diagnostics.continuation.finish()

        var observedStates: [ConnectionState] = []
        for await state in states.stream { observedStates.append(state) }
        var observedDiagnostics: [String] = []
        for await diagnostic in diagnostics.stream { observedDiagnostics.append(diagnostic) }
        XCTAssertEqual(observedStates, [.connected, .offline])
        XCTAssertEqual(observedDiagnostics, [message])
    }

    func testApprovalTitlesRespectContractLimitsAndPreserveDetails() throws {
        for title in [String(repeating: "x", count: 257), String(repeating: "e\u{301}", count: 129)] {
            let event = approvalEvent(title: title, detail: "Original tool input")
            let pending = RelayPendingEvent.tool(sequence: 7, event: event)
            let payload = try XCTUnwrap(pending.toolPayload)
            XCTAssertEqual(payload.data["title"]?.string?.unicodeScalars.count, 256)
            XCTAssertTrue(payload.data["title"]?.string?.hasSuffix("...") == true)
            XCTAssertEqual(payload.data["detail"]?.string, "Original tool input\n\n" + title)
            XCTAssertEqual(payload.correlation.approvalId, "approval-1")
            XCTAssertEqual(payload.data["availableDecisions"]?.array?.compactMap(\.string), ["allowOnce", "deny"])
            XCTAssertEqual(pending.sequence, 7)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            XCTAssertEqual(try encoder.encode(payload.normalizingApprovalTitle()), try encoder.encode(payload))
        }
    }

    func testApprovalTitleBoundaryAndEmptyTitle() {
        for title in ["Approve command", String(repeating: "\u{1F600}", count: 256)] {
            let payload = RelayToolEvent(approvalEvent(title: title, detail: nil)).normalizingApprovalTitle()
            XCTAssertEqual(payload.data["title"]?.string, title)
            XCTAssertNil(payload.data["detail"])
        }
        let payload = RelayToolEvent(approvalEvent(title: "", detail: "Tool input")).normalizingApprovalTitle()
        XCTAssertFalse(payload.data["title"]?.string?.isEmpty ?? true)
        XCTAssertEqual(payload.data["detail"]?.string, "Tool input")
    }

    func testLegacyQueuedApprovalIsNormalizedWithoutChangingSequence() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("termrelay-approval-outbox-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let event = approvalEvent(title: "Approval", detail: nil)
        let valid = RelayToolEvent(event)
        let title = String(repeating: "command ", count: 100)
        var data = valid.data
        data["title"] = .string(title)
        let legacy = RelayToolEvent(kind: valid.kind, occurredAt: valid.occurredAt,
            correlation: valid.correlation, data: data)
        let store = RelayOutboxStore(deviceID: UUID(), directory: root)
        try store.save(RelayPendingEvent(kind: .tool, sessionID: event.sessionID, sequence: 42,
            occurredAt: event.occurredAt, terminalData: nil, toolPayload: legacy))
        let recovered = try XCTUnwrap(store.load().first)
        let payload = try XCTUnwrap(recovered.toolPayload).normalizingApprovalTitle()
        XCTAssertEqual(recovered.sequence, 42)
        XCTAssertEqual(payload.data["title"]?.string?.unicodeScalars.count, 256)
        XCTAssertEqual(payload.data["detail"]?.string, title)
    }

    func testOversizedApprovalDetailIsExplicitlyBounded() {
        let detail = String(repeating: "x", count: 65536)
        let payload = RelayToolEvent(approvalEvent(title: String(repeating: "t", count: 257), detail: detail))
            .normalizingApprovalTitle()
        XCTAssertEqual(payload.data["detail"]?.string?.unicodeScalars.count, 65536)
        XCTAssertEqual(payload.data["detail"]?.string, String(detail.prefix(65533)) + "...")
    }

    private func approvalEvent(title: String, detail: String?) -> ToolEvent {
        ToolEvent(sessionID: UUID(), sequence: 1, occurredAt: Date(),
            correlation: AgentCorrelation(turnID: "turn-1", itemID: "item-1", approvalID: "approval-1"),
            payload: .approvalRequested(ApprovalRequest(approvalID: "approval-1", turnID: "turn-1",
                itemID: "item-1", kind: "command", risk: .high, title: title, detail: detail,
                availableDecisions: [.allowOnce, .deny], expiresAt: .distantFuture)))
    }

    func testRemoteStartCachesConcurrentRequestsAndFailuresWithoutRelaunching() async {
        actor Counter {
            var count = 0
            func start() async -> RemoteCommandResult {
                count += 1
                try? await Task.sleep(for: .milliseconds(20))
                return .rejected("startup_failed", "Synthetic startup failure")
            }
        }
        let counter = Counter()
        let client = RemoteClient(deviceID: UUID(), stateHandler: { _, _ in }, commandHandler: { _ in .completed },
            sessionStartHandler: { _ in await counter.start() })
        let id = UUID()
        let request = RemoteSessionStart(commandID: id, sessionID: id, workspaceID: "authorized",
            toolKey: "codex", runtimeMode: "acp", displayName: nil, rows: 24, columns: 80)
        async let first = client.executeSessionStart(request)
        async let second = client.executeSessionStart(request)
        let results = await [first, second]
        XCTAssertTrue(results.allSatisfy { !$0.succeeded && $0.errorCode == "startup_failed" })
        let replay = await client.executeSessionStart(request)
        XCTAssertEqual(replay.errorCode, "startup_failed")
        let count = await counter.count
        XCTAssertEqual(count, 1)
        let changed = RemoteSessionStart(commandID: id, sessionID: id, workspaceID: "other",
            toolKey: "codex", runtimeMode: "acp", displayName: nil, rows: 24, columns: 80)
        let conflict = await client.executeSessionStart(changed)
        XCTAssertEqual(conflict.errorCode, "conflict")
    }

    func testDecodesRemoteStartWithoutAnExistingSessionAndRejectsUnsafeFields() async {
        let client = RemoteClient(deviceID: UUID(), stateHandler: { _, _ in }, commandHandler: { _ in .completed })
        let id = UUID()
        let payload: [String: JSONValue] = [
            "workspaceId": .string("workspace-1"), "toolKey": .string("codex"), "runtimeMode": .string("acp"),
        ]
        func envelope(_ input: [String: JSONValue], commandID: UUID? = nil) -> IncomingRelayEnvelope {
            IncomingRelayEnvelope(type: "session.start", protocolVersion: "2", messageId: UUID(),
                deviceId: "device", sessionId: id.uuidString, commandId: commandID ?? id, payload: .object(input))
        }
        let decoded = await client.decodeSessionStart(envelope(payload))
        XCTAssertEqual(decoded?.sessionID, id)
        XCTAssertEqual(decoded?.runtimeMode, "acp")
        var nested = payload
        nested["subdirectory"] = .string("projects/my-app")
        let nestedRequest = await client.decodeSessionStart(envelope(nested))
        XCTAssertEqual(nestedRequest?.subdirectory, "projects/my-app")
        for path in ["", "/tmp", "../outside", "a/../b", "./a", "a//b", "a/", "a\\b", "a\0b", String(repeating: "a", count: 1025)] {
            nested["subdirectory"] = .string(path)
            let invalid = await client.decodeSessionStart(envelope(nested))
            XCTAssertNil(invalid, path)
        }
        nested["subdirectory"] = .number(1)
        let invalidType = await client.decodeSessionStart(envelope(nested))
        XCTAssertNil(invalidType)
        nested["subdirectory"] = .string("projects")
        nested["newFolder"] = .string("新项目")
        let creation = await client.decodeSessionStart(envelope(nested))
        XCTAssertEqual(creation?.newFolder, "新项目")
        for value in [JSONValue.string(".."), .string("nested/name"), .string(""), .number(1)] {
            nested["newFolder"] = value
            let invalid = await client.decodeSessionStart(envelope(nested))
            XCTAssertNil(invalid)
        }
        var pty = payload
        pty["toolKey"] = .string("shell")
        pty["runtimeMode"] = .string("pty")
        pty["rows"] = .number(40)
        pty["columns"] = .number(120)
        let terminal = await client.decodeSessionStart(envelope(pty))
        XCTAssertEqual(terminal?.rows, 40)
        XCTAssertEqual(terminal?.columns, 120)
        pty.removeValue(forKey: "rows")
        let missingSize = await client.decodeSessionStart(envelope(pty))
        XCTAssertNil(missingSize)
        for (key, value) in [("path", JSONValue.string("/tmp")), ("initialPrompt", .string("run")),
                             ("rows", .number(0)), ("runtimeMode", .string("invalid"))] {
            var changed = payload
            changed[key] = value
            let rejected = await client.decodeSessionStart(envelope(changed))
            XCTAssertNil(rejected)
        }
        let mismatched = await client.decodeSessionStart(envelope(payload, commandID: UUID()))
        XCTAssertNil(mismatched)
    }

    func testDecodesFilePreviewWithoutCommandOrSequence() async {
        let client = RemoteClient(deviceID: UUID(), stateHandler: { _, _ in },
                                  commandHandler: { _ in .completed })
        let sessionID = UUID()
        let requestID = UUID()
        func envelope(commandID: UUID? = nil, session: String? = nil) -> IncomingRelayEnvelope {
            IncomingRelayEnvelope(
                type: "file.preview.request", protocolVersion: "2", messageId: UUID(),
                deviceId: "device", sessionId: session ?? sessionID.uuidString, commandId: commandID,
                payload: .object([
                    "requestId": .string(requestID.uuidString),
                    "workspaceId": .string("workspace-1"),
                    "path": .string("/project/readme.md"),
                ])
            )
        }
        let decoded = await client.decodeFilePreviewRequest(envelope())
        XCTAssertEqual(decoded?.sessionID, sessionID)
        XCTAssertEqual(decoded?.requestID, requestID)
        XCTAssertEqual(decoded?.workspaceID, "workspace-1")
        XCTAssertEqual(decoded?.path, "/project/readme.md")
        let withCommand = await client.decodeFilePreviewRequest(envelope(commandID: UUID()))
        let withoutSession = await client.decodeFilePreviewRequest(envelope(session: "invalid"))
        XCTAssertNil(withCommand)
        XCTAssertNil(withoutSession)
    }

    func testDecodesOnlyValidShortcutCommands() async {
        let client = RemoteClient(deviceID: UUID(), stateHandler: { _, _ in },
                                  commandHandler: { _ in .completed })
        let runID = UUID()
        let shortcutID = UUID()
        let start = IncomingRelayEnvelope(
            type: "shortcut.run.start", protocolVersion: "2", messageId: UUID(),
            deviceId: "device", sessionId: nil, commandId: nil, payload: .object([
                "runId": .string(runID.uuidString), "shortcutId": .string(shortcutID.uuidString),
                "revision": .number(2),
            ])
        )
        guard case .start(let run, let shortcut, let revision) = await client.decodeQuickActionCommand(start) else {
            return XCTFail("Expected shortcut start")
        }
        XCTAssertEqual(run, runID)
        XCTAssertEqual(shortcut, shortcutID)
        XCTAssertEqual(revision, 2)
        let invalid = IncomingRelayEnvelope(
            type: "shortcut.run.start", protocolVersion: "2", messageId: UUID(),
            deviceId: "device", sessionId: nil, commandId: nil, payload: .object([
                "runId": .string(runID.uuidString), "shortcutId": .string(shortcutID.uuidString),
                "revision": .number(0),
            ])
        )
        let rejected = await client.decodeQuickActionCommand(invalid)
        XCTAssertNil(rejected)
    }

    func testDecodesOnlyLimitedShortcutConfirmationInput() async {
        let client = RemoteClient(deviceID: UUID(), stateHandler: { _, _ in },
                                  commandHandler: { _ in .completed })
        let runID = UUID()
        let commandID = UUID()
        func envelope(_ answer: String, commandId: UUID? = nil) -> IncomingRelayEnvelope {
            IncomingRelayEnvelope(
                type: "shortcut.run.input", protocolVersion: "2", messageId: UUID(),
                deviceId: "device", sessionId: nil, commandId: commandId,
                payload: .object([
                    "runId": .string(runID.uuidString),
                    "commandId": .string(commandID.uuidString),
                    "answer": .string(answer),
                ])
            )
        }
        let accepted = await client.decodeQuickActionInput(envelope("yes"))
        XCTAssertEqual(accepted?.runID, runID)
        XCTAssertEqual(accepted?.commandID, commandID)
        XCTAssertEqual(accepted?.answer, .yes)
        let rejected = await client.decodeQuickActionInput(envelope("password"))
        XCTAssertNil(rejected)
        let wrongChannel = await client.decodeQuickActionInput(envelope("y", commandId: commandID))
        XCTAssertNil(wrongChannel)
    }

    func testPairingAPIURLUsesTheWebSocketOrigin() throws {
        let websocketURL = try XCTUnwrap(URL(string: "wss://relay.example.com/ws/client-public?ignored=1"))
        let apiURL = try ClientPairingClient.apiURL(
            serverWebSocketURL: websocketURL,
            path: "/api/client-pairings"
        )

        XCTAssertEqual(apiURL.absoluteString, "https://relay.example.com/api/client-pairings")
    }

    func testRelayOutboxPersistsAndPrunesOnlyConfirmedEvents() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("termrelay-outbox-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let sessionID = UUID()
        let store = RelayOutboxStore(deviceID: UUID(), directory: root)
        let first = RelayPendingEvent.terminal(TerminalOutputBatch(
            sessionID: sessionID,
            sequence: 1,
            capturedAt: Date(timeIntervalSince1970: 1),
            bytes: Data("first".utf8)
        ))
        let second = RelayPendingEvent.terminal(TerminalOutputBatch(
            sessionID: sessionID,
            sequence: 2,
            capturedAt: Date(timeIntervalSince1970: 2),
            bytes: Data("second".utf8)
        ))

        try store.save(second)
        try store.save(first)
        XCTAssertEqual(try store.load().map(\.sequence), [1, 2])

        try store.remove(sessionID: sessionID, through: 1)
        let remaining = try store.load()
        XCTAssertEqual(remaining.map(\.sequence), [2])
        XCTAssertEqual(remaining.first?.terminalData, Data("second".utf8))
    }

    func testDecodesInputAndResizeCommands() async throws {
        let client = RemoteClient(
            deviceID: UUID(),
            stateHandler: { _, _ in },
            commandHandler: { _ in .completed }
        )
        let commandID = UUID()
        let sessionID = UUID()
        let input = IncomingRelayEnvelope(
            type: "terminal.input",
            protocolVersion: "2",
            messageId: UUID(),
            deviceId: "device",
            sessionId: sessionID.uuidString,
            commandId: commandID,
            payload: .object([
                "encoding": .string("base64"),
                "data": .string(Data("hello".utf8).base64EncodedString()),
            ])
        )

        guard case .input(let decodedCommandID, let decodedSessionID, let data) =
            await client.decodeCommand(input)
        else { return XCTFail("Expected terminal input") }
        XCTAssertEqual(decodedCommandID, commandID)
        XCTAssertEqual(decodedSessionID, sessionID)
        XCTAssertEqual(data, Data("hello".utf8))

        let resize = IncomingRelayEnvelope(
            type: "terminal.resize",
            protocolVersion: "2",
            messageId: UUID(),
            deviceId: "device",
            sessionId: sessionID.uuidString,
            commandId: commandID,
            payload: .object(["columns": .number(120), "rows": .number(36)])
        )
        guard case .resize(_, _, let columns, let rows) = await client.decodeCommand(resize)
        else { return XCTFail("Expected terminal resize") }
        XCTAssertEqual(columns, 120)
        XCTAssertEqual(rows, 36)
    }

    func testRejectsMalformedRemoteCommand() async {
        let client = RemoteClient(
            deviceID: UUID(),
            stateHandler: { _, _ in },
            commandHandler: { _ in .completed }
        )
        let malformed = IncomingRelayEnvelope(
            type: "terminal.input",
            protocolVersion: "2",
            messageId: UUID(),
            deviceId: "device",
            sessionId: UUID().uuidString,
            commandId: UUID(),
            payload: .object(["encoding": .string("base64"), "data": .string("not base64")])
        )
        let result = await client.decodeCommand(malformed)
        XCTAssertNil(result)
    }

    func testOnlySteerableTurnsAdvertiseReplies() {
        var event = ToolEvent(sessionID: UUID(), sequence: 1, occurredAt: Date(),
                              correlation: AgentCorrelation(turnID: "a", itemID: nil, approvalID: nil),
                              payload: .turnStarted(turnID: "a"))
        XCTAssertNil(RelayToolEvent(event).data["supportsSteering"])
        event.supportsSteering = true
        guard case .bool(true) = RelayToolEvent(event).data["supportsSteering"] else {
            return XCTFail("Missing reply capability")
        }
    }

    func testDecodesStructuredTurnAndApprovalCommands() async {
        let client = RemoteClient(
            deviceID: UUID(),
            stateHandler: { _, _ in },
            commandHandler: { _ in .completed }
        )
        let sessionID = UUID()
        func envelope(type: String, payload: JSONValue) -> IncomingRelayEnvelope {
            IncomingRelayEnvelope(
                type: type,
                protocolVersion: "2",
                messageId: UUID(),
                deviceId: "device",
                sessionId: sessionID.uuidString,
                commandId: UUID(),
                payload: payload
            )
        }
        let turn = await client.decodeCommand(envelope(
            type: "tool.turn.start",
            payload: .object(["text": .string("fix the tests")])
        ))
        guard case .startTurn(_, _, let text, _) = turn else {
            return XCTFail("Expected structured turn command")
        }
        XCTAssertEqual(text, "fix the tests")

        let reply = await client.decodeCommand(envelope(
            type: "tool.turn.steer", payload: .object(["turnId": .string("a"), "text": .string("only tests")])
        ))
        guard case .steerTurn(_, sessionID, "only tests", "a") = reply else {
            return XCTFail("Expected reply bound to the current turn")
        }
        let unbound = await client.decodeCommand(envelope(
            type: "tool.turn.steer", payload: .object(["text": .string("only tests")])
        ))
        XCTAssertNil(unbound)

        let approval = await client.decodeCommand(envelope(
            type: "tool.approval.resolve",
            payload: .object([
                "approvalId": .string("approval-1"),
                "turnId": .string("turn-1"),
                "decision": .string("allowOnce"),
            ])
        ))
        guard case .resolveApproval(_, _, let approvalID, let turnID, let decision) = approval else {
            return XCTFail("Expected approval command")
        }
        XCTAssertEqual(approvalID, "approval-1")
        XCTAssertEqual(turnID, "turn-1")
        XCTAssertEqual(decision, .allowOnce)

        let userInput = await client.decodeCommand(envelope(
            type: "tool.user-input.resolve",
            payload: .object([
                "requestId": .string("input-1"), "turnId": .string("turn-1"),
                "answers": .object(["strategy": .array([.string("修复")])]),
            ])
        ))
        guard case .resolveUserInput(_, _, let requestID, let inputTurnID, let answers) = userInput else {
            return XCTFail("Expected requestUserInput resolution")
        }
        XCTAssertEqual(requestID, "input-1")
        XCTAssertEqual(inputTurnID, "turn-1")
        XCTAssertEqual(answers, ["strategy": ["修复"]])
    }
}
