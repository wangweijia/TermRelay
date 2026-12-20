import Foundation
import XCTest
@testable import TermRelay

final class CopilotACPClientTests: XCTestCase {
    func testServerHistoryImportsOnlyConversationAndRecentWork() {
        let events: [RelayHistoryEvent] = [
            .init(seq: 1, type: "tool.event", payload: .object([
                "kind": .string("user.message"), "data": .object(["text": .string("Fix the parser")]),
            ]), createdAt: ""),
            .init(seq: 2, type: "tool.event", payload: .object([
                "kind": .string("command.started"), "data": .object(["command": .string("pnpm test")]),
            ]), createdAt: ""),
            .init(seq: 3, type: "tool.event", payload: .object([
                "kind": .string("assistant.delta"), "data": .object(["text": .string("Fixed")]),
            ]), createdAt: ""),
            .init(seq: 4, type: "tool.event", payload: .object([
                "kind": .string("assistant.completed"), "data": .object(["text": .string("Fixed the parser")]),
            ]), createdAt: ""),
        ]
        XCTAssertEqual(CopilotHistory.messages(from: events), [
            .init(role: "用户", text: "Fix the parser"),
            .init(role: "Copilot", text: "Fixed the parser"),
        ])
        let context = CopilotHistory.context(from: events)
        XCTAssertTrue(context?.contains("用户：Fix the parser") == true)
        XCTAssertTrue(context?.contains("执行命令：pnpm test") == true)
        XCTAssertTrue(context?.contains("Copilot：Fixed the parser") == true)
        XCTAssertFalse(context?.contains("assistant.delta") == true)
        XCTAssertNil(CopilotHistory.context(from: []))
        let bounded = CopilotHistory.context(from: events, maximumCharacters: 15)
        XCTAssertFalse(bounded?.contains("Fix the parser") == true)
    }

    func testNewCopilotSessionReceivesImportedContextOnFirstPrompt() async throws {
        let transport = FakeCopilotACPTransport()
        let sessionID = UUID()
        let runtime = CopilotStructuredRuntime(
            sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp"),
            providerVersion: "1.0.0", initialContext: "Previous work: fixed parser",
            client: ACPClient(transport: transport, providerName: "Copilot")
        )
        let starting = Task {
            try await runtime.start()
            _ = try await runtime.createSession(AgentSessionRequest(
                sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp")
            ))
        }
        transport.respond(to: try await transport.waitForSentMessage(at: 0), result: [
            "protocolVersion": 1, "agentCapabilities": ["promptCapabilities": ["image": true]],
        ])
        transport.respond(to: try await transport.waitForSentMessage(at: 1), result: ["sessionId": "new-session"])
        try await starting.value
        let image = AgentImage(data: "c3ludGhldGlj", mimeType: "image/png")
        try await runtime.send(.startTurn(TurnInput(text: "Continue", images: [image]), idempotencyKey: UUID()))
        let first = try await transport.waitForSentMessage(at: 2)
        let prompt = (first["params"] as? [String: Any])?["prompt"] as? [[String: Any]]
        XCTAssertTrue((prompt?.first?["text"] as? String)?.contains("Previous work: fixed parser") == true)
        XCTAssertTrue((prompt?.first?["text"] as? String)?.contains("Continue") == true)
        XCTAssertEqual(prompt?.count, 2)
        XCTAssertEqual(prompt?.last?["type"] as? String, "image")
        XCTAssertEqual(prompt?.last?["data"] as? String, image.data)
        XCTAssertEqual(prompt?.last?["mimeType"] as? String, "image/png")
        await runtime.stop()
    }

    func testCopilotListsSavedSessionsAcrossPagesForWorkspace() async throws {
        let transport = FakeCopilotACPTransport()
        let adapter = CopilotStructuredAdapter(
            configuredExecutableURL: URL(fileURLWithPath: "/bin/echo"),
            transportFactory: { _, _, _ in transport }
        )
        let listing = Task {
            try await adapter.listSessions(in: URL(fileURLWithPath: "/tmp"), environment: [:])
        }
        transport.respond(to: try await transport.waitForSentMessage(at: 0), result: [
            "protocolVersion": 1,
            "agentCapabilities": ["sessionCapabilities": ["list": [:]]],
        ])
        let first = try await transport.waitForSentMessage(at: 1)
        XCTAssertEqual(first["method"] as? String, "session/list")
        XCTAssertEqual((first["params"] as? [String: Any])?["cwd"] as? String, "/tmp")
        transport.respond(to: first, result: [
            "sessions": [
                ["sessionId": "old-one", "cwd": "/tmp", "title": "Old conversation"],
                ["sessionId": "other", "cwd": "/elsewhere"],
            ],
            "nextCursor": "page-two",
        ])
        let second = try await transport.waitForSentMessage(at: 2)
        XCTAssertEqual((second["params"] as? [String: Any])?["cursor"] as? String, "page-two")
        transport.respond(to: second, result: [
            "sessions": [["sessionId": "old-two", "cwd": "/tmp", "title": "Later conversation"]],
        ])
        let result = try await listing.value
        XCTAssertEqual(result.map(\.id), ["old-one", "old-two"])
        XCTAssertEqual(result[0].title, "Old conversation")
    }

    func testCopilotLoadsPriorConversationBeforeNewPrompt() async throws {
        let transport = FakeCopilotACPTransport()
        let sessionID = UUID()
        let coordinator = StructuredSessionCoordinator(runtime: CopilotStructuredRuntime(
            sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp"),
            providerVersion: "1.0.88", client: ACPClient(transport: transport, providerName: "Copilot")
        ))
        let replayed = Task {
            var events: [ToolEvent] = []
            for await event in coordinator.events {
                events.append(event)
                if case .turnCompleted = event.payload { return events }
            }
            return events
        }
        let starting = Task {
            try await coordinator.start(request: AgentSessionRequest(
                sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp"),
                providerSessionID: "saved-copilot-session"
            ))
        }
        transport.respond(to: try await transport.waitForSentMessage(at: 0), result: [
            "protocolVersion": 1, "agentCapabilities": ["loadSession": true],
        ])
        let load = try await transport.waitForSentMessage(at: 1)
        XCTAssertEqual(load["method"] as? String, "session/load")
        XCTAssertEqual(
            (load["params"] as? [String: Any])?["sessionId"] as? String, "saved-copilot-session"
        )
        transport.receive([
            "jsonrpc": "2.0", "method": "session/update", "params": [
                "sessionId": "saved-copilot-session", "update": [
                    "sessionUpdate": "user_message_chunk", "messageId": "prior-user",
                    "content": ["type": "text", "text": "Original question"],
                ],
            ],
        ])
        transport.receive([
            "jsonrpc": "2.0", "method": "session/update", "params": [
                "sessionId": "saved-copilot-session", "update": [
                    "sessionUpdate": "agent_message_chunk", "messageId": "prior-answer",
                    "content": ["type": "text", "text": "Original answer"],
                ],
            ],
        ])
        transport.respond(to: load, result: [:])
        try await starting.value
        let reference = await coordinator.reference
        XCTAssertEqual(reference?.opaqueID, "saved-copilot-session")
        let events = await replayed.value
        XCTAssertEqual(events.compactMap { event -> String? in
            if case .userMessage(_, let text, _, _) = event.payload { return text }
            return nil
        }, ["Original question"])
        XCTAssertEqual(events.compactMap { event -> String? in
            if case .assistantMessageCompleted(let text) = event.payload { return text }
            return nil
        }, ["Original answer"])
        let state = await coordinator.snapshot().state
        XCTAssertEqual(state, .ready)
        try await coordinator.send(.startTurn(TurnInput(text: "Follow-up"), idempotencyKey: UUID()))
        let prompt = try await transport.waitForSentMessage(at: 2)
        XCTAssertEqual(prompt["method"] as? String, "session/prompt")
        XCTAssertEqual(
            (prompt["params"] as? [String: Any])?["sessionId"] as? String, "saved-copilot-session"
        )
        await coordinator.stop()
    }

    func testCopilotRejectsLoadWithoutCapability() async throws {
        let transport = FakeCopilotACPTransport()
        let sessionID = UUID()
        let runtime = CopilotStructuredRuntime(
            sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp"),
            providerVersion: "1.0.88", client: ACPClient(transport: transport, providerName: "Copilot")
        )
        let starting = Task { try await runtime.start() }
        transport.respond(to: try await transport.waitForSentMessage(at: 0), result: [
            "protocolVersion": 1, "agentCapabilities": ["loadSession": false],
        ])
        try await starting.value
        do {
            _ = try await runtime.createSession(AgentSessionRequest(
                sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp"),
                providerSessionID: "old"
            ))
            XCTFail("Expected unsupported session/load")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("session/load"))
        }
        XCTAssertFalse(transport.sentMethods.contains("session/new"))
        XCTAssertFalse(transport.sentMethods.contains("session/load"))
        await runtime.stop()
    }

    func testCopilotACPReasoningEffortLaunchArguments() {
        XCTAssertEqual(CopilotReasoningEffort.automatic.launchArguments, ["--acp", "--stdio"])
        for effort in CopilotReasoningEffort.allCases where effort != .automatic {
            XCTAssertEqual(
                effort.launchArguments,
                ["--acp", "--stdio", "--effort=\(effort.rawValue)"]
            )
        }
    }

    func testCopilotAdvertisedModelCommandWithoutConfigOptions() async throws {
        let transport = FakeCopilotACPTransport()
        let sessionID = UUID()
        let runtime = CopilotStructuredRuntime(
            sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp"),
            providerVersion: "1.0.88", client: ACPClient(transport: transport, providerName: "Copilot")
        )
        let starting = Task {
            try await runtime.start()
            _ = try await runtime.createSession(AgentSessionRequest(
                sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp")
            ))
        }
        transport.respond(to: try await transport.waitForSentMessage(at: 0), result: ["protocolVersion": 1])
        transport.respond(to: try await transport.waitForSentMessage(at: 1), result: ["sessionId": "copilot-command"])
        try await starting.value
        let initial = try await runtime.configurationOptions()
        XCTAssertTrue(initial.isEmpty)
        transport.receive([
            "jsonrpc": "2.0", "method": "session/update", "params": [
                "sessionId": "copilot-command", "update": [
                    "sessionUpdate": "available_commands_update",
                    "availableCommands": [["name": "model", "description": "Change model"]],
                ],
            ],
        ])
        for _ in 0..<50 {
            let options = try await runtime.configurationOptions()
            if !options.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let options = try await runtime.configurationOptions()
        XCTAssertEqual(options.map(\.id), ["model"])
        XCTAssertTrue(options[0].choices.isEmpty)
        await runtime.stop()
    }

    func testCopilotModelOptionsAndIdleUpdates() async throws {
        let transport = FakeCopilotACPTransport()
        let sessionID = UUID()
        let runtime = CopilotStructuredRuntime(
            sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp"),
            providerVersion: "1.0.88", client: ACPClient(transport: transport, providerName: "Copilot")
        )
        let starting = Task {
            try await runtime.start()
            _ = try await runtime.createSession(AgentSessionRequest(
                sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp")
            ))
        }
        let initialize = try await transport.waitForSentMessage(at: 0)
        transport.respond(to: initialize, result: ["protocolVersion": 1])
        let newSession = try await transport.waitForSentMessage(at: 1)
        let initial = [[
            "id": "provider-model", "name": "Model", "category": "model", "type": "select",
            "currentValue": "model-a", "options": [
                ["value": "model-a", "name": "Model A"], ["value": "model-b", "name": "Model B"],
            ],
        ] as [String: Any]]
        transport.respond(to: newSession, result: ["sessionId": "copilot-model", "configOptions": initial])
        try await starting.value
        let options = try await runtime.configurationOptions()
        XCTAssertEqual(options.first?.currentValue, "model-a")

        let changing = Task { try await runtime.setConfiguration(id: "model", value: "model-b") }
        let request = try await transport.waitForSentMessage(at: 2)
        XCTAssertEqual(request["method"] as? String, "session/set_config_option")
        XCTAssertEqual((request["params"] as? [String: Any])?["configId"] as? String, "provider-model")
        let changed = initial.map { option -> [String: Any] in
            var copy = option
            copy["currentValue"] = "model-b"
            return copy
        }
        transport.respond(to: request, result: ["configOptions": changed])
        let confirmed = try await changing.value
        XCTAssertEqual(confirmed.first?.currentValue, "model-b")

        transport.receive([
            "jsonrpc": "2.0", "method": "session/update", "params": [
                "sessionId": "copilot-model", "update": [
                    "sessionUpdate": "config_option_update", "configOptions": initial,
                ],
            ],
        ])
        for _ in 0..<50 {
            let latest = try await runtime.configurationOptions()
            if latest.first?.currentValue == "model-a" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let refreshed = try await runtime.configurationOptions()
        XCTAssertEqual(refreshed.first?.currentValue, "model-a")
        await runtime.stop()
    }

    func testCopilotAdvertisedThoughtLevelOptionCanChange() async throws {
        let transport = FakeCopilotACPTransport()
        let sessionID = UUID()
        let runtime = CopilotStructuredRuntime(
            sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp"),
            providerVersion: "1.0.88", client: ACPClient(transport: transport, providerName: "Copilot")
        )
        let starting = Task {
            try await runtime.start()
            _ = try await runtime.createSession(AgentSessionRequest(
                sessionID: sessionID, workspaceURL: URL(fileURLWithPath: "/tmp")
            ))
        }
        transport.respond(to: try await transport.waitForSentMessage(at: 0), result: ["protocolVersion": 1])
        let original: [[String: Any]] = [
            [
                "id": "provider-model", "name": "Model", "category": "model", "type": "select",
                "currentValue": "model-a", "options": [["value": "model-a", "name": "Model A"]],
            ],
            [
                "id": "reasoning-level", "name": "Reasoning", "category": "thought_level", "type": "select",
                "currentValue": "medium", "options": [
                    ["value": "medium", "name": "Medium"], ["value": "high", "name": "High"],
                ],
            ],
        ]
        transport.respond(
            to: try await transport.waitForSentMessage(at: 1),
            result: ["sessionId": "copilot-thought-level", "configOptions": original]
        )
        try await starting.value
        let initialOptions = try await runtime.configurationOptions()
        XCTAssertEqual(initialOptions.map(\.id), ["model", "effort"])

        let changing = Task { try await runtime.setConfiguration(id: "effort", value: "high") }
        let request = try await transport.waitForSentMessage(at: 2)
        XCTAssertEqual(request["method"] as? String, "session/set_config_option")
        XCTAssertEqual((request["params"] as? [String: Any])?["configId"] as? String, "reasoning-level")
        var updated = original
        updated[1]["currentValue"] = "high"
        transport.respond(to: request, result: ["configOptions": updated])
        let options = try await changing.value
        XCTAssertEqual(options.map(\.id), ["model", "effort"])
        XCTAssertEqual(options.last?.currentValue, "high")
        await runtime.stop()
    }

    func testCopilotACPHandshakeTurnPermissionAndShutdown() async throws {
        let transport = FakeCopilotACPTransport()
        let client = ACPClient(transport: transport, providerName: "Copilot")
        let sessionID = UUID()
        let runtime = CopilotStructuredRuntime(
            sessionID: sessionID,
            workspaceURL: URL(fileURLWithPath: "/tmp"),
            providerVersion: "1.0.0",
            client: client
        )
        let coordinator = StructuredSessionCoordinator(runtime: runtime)
        let starting = Task {
            try await coordinator.start(request: AgentSessionRequest(
                sessionID: sessionID,
                workspaceURL: URL(fileURLWithPath: "/tmp")
            ))
        }

        let initialize = try await transport.waitForSentMessage(at: 0)
        XCTAssertEqual(initialize["method"] as? String, "initialize")
        XCTAssertEqual((initialize["params"] as? [String: Any])?["protocolVersion"] as? Int, 1)
        transport.respond(to: initialize, result: [
            "protocolVersion": 1,
            "agentInfo": ["name": "github-copilot", "version": "1.0.0"],
            "agentCapabilities": [:],
        ])

        let sessionNew = try await transport.waitForSentMessage(at: 1)
        XCTAssertEqual(sessionNew["method"] as? String, "session/new")
        XCTAssertEqual((sessionNew["params"] as? [String: Any])?["cwd"] as? String, "/tmp")
        transport.respond(to: sessionNew, result: ["sessionId": "copilot-session-a"])
        try await starting.value
        let readyState = await coordinator.state
        XCTAssertEqual(readyState, .ready)

        try await coordinator.send(.startTurn(TurnInput(text: "检查项目"), idempotencyKey: UUID()))
        let prompt = try await transport.waitForSentMessage(at: 2)
        XCTAssertEqual(prompt["method"] as? String, "session/prompt")

        transport.receive([
            "jsonrpc": "2.0",
            "method": "session/update",
            "params": [
                "sessionId": "copilot-session-a",
                "update": [
                    "sessionUpdate": "agent_message_chunk",
                    "messageId": "message-a",
                    "content": ["type": "text", "text": "完成"],
                ],
            ],
        ])
        transport.receive([
            "jsonrpc": "2.0",
            "id": 91,
            "method": "session/request_permission",
            "params": [
                "sessionId": "copilot-session-a",
                "toolCall": [
                    "toolCallId": "tool-a",
                    "title": "shell",
                    "kind": "execute",
                    "rawInput": ["command": "touch result.txt"],
                ],
                "options": [
                    ["optionId": "allow-once", "name": "Allow once", "kind": "allow_once"],
                    ["optionId": "reject-once", "name": "Reject once", "kind": "reject_once"],
                ],
            ],
        ])
        try await Task.sleep(for: .milliseconds(30))
        let approvalSnapshot = await coordinator.snapshot()
        let approvalID = try XCTUnwrap(approvalSnapshot.pendingApprovalIDs.first)
        let turnID = try XCTUnwrap(approvalSnapshot.activeTurnID)
        XCTAssertTrue(approvalID.hasPrefix("copilot:"))
        try await coordinator.send(.resolveApproval(ApprovalResolution(
            approvalID: approvalID,
            turnID: turnID,
            decision: .allowOnce
        )))
        let permissionResponse = try await transport.waitForSentMessage(at: 3)
        let result = try XCTUnwrap(permissionResponse["result"] as? [String: Any])
        let outcome = try XCTUnwrap(result["outcome"] as? [String: Any])
        XCTAssertEqual(outcome["optionId"] as? String, "allow-once")

        transport.respond(to: prompt, result: ["stopReason": "end_turn"])
        try await Task.sleep(for: .milliseconds(30))
        let completedState = await coordinator.state
        XCTAssertEqual(completedState, .ready)

        await coordinator.stop()
        XCTAssertFalse(transport.sentMethods.contains("session/close"))
        XCTAssertTrue(transport.didStop)
    }
}

final class ACPClientTests: XCTestCase {
    func testBothProvidersWaitForFormsAndResumeClarificationsInTheSameTurn() async throws {
        for provider in ["Copilot", "DSH"] {
            let transport = FakeCopilotACPTransport()
            let client = ACPClient(transport: transport, providerName: provider)
            let sessionID = UUID()
            let directory = FileManager.default.temporaryDirectory
            let runtime: any StructuredAgentRuntime = if provider == "Copilot" {
                CopilotStructuredRuntime(sessionID: sessionID, workspaceURL: directory, providerVersion: "test", client: client)
            } else {
                DSHStructuredRuntime(sessionID: sessionID, workspaceURL: directory, providerVersion: "test",
                                     client: client, runtimeHome: directory.appendingPathComponent(UUID().uuidString))
            }
            let coordinator = StructuredSessionCoordinator(runtime: runtime)
            let starting = Task {
                try await coordinator.start(request: .init(sessionID: sessionID, workspaceURL: directory))
            }
            let initialize = try await transport.waitForSentMessage(at: 0)
            let capabilities = (initialize["params"] as? [String: Any])?["clientCapabilities"] as? [String: Any]
            XCTAssertNotNil((capabilities?["elicitation"] as? [String: Any])?["form"])
            transport.respond(to: initialize, result: ["protocolVersion": 1])
            transport.respond(to: try await transport.waitForSentMessage(at: 1), result: ["sessionId": "acp-session"])
            try await starting.value
            let turn = UUID()
            let turnID = turn.uuidString.lowercased()
            try await coordinator.send(.startTurn(.init(text: "选择接口"), idempotencyKey: turn))
            let prompt = try await transport.waitForSentMessage(at: 2)
            func pendingQuestion() async throws -> UserInputRequest {
                for _ in 0..<100 {
                    if let question = await coordinator.outstandingQuestions().first { return question }
                    try await Task.sleep(for: .milliseconds(5))
                }
                throw AgentError.protocolFailure("Missing user input for \(provider)")
            }
            func form(_ session: String, id: Int) {
                transport.receive(["jsonrpc": "2.0", "id": id, "method": "elicitation/create", "params": [
                    "sessionId": session, "mode": "form", "message": "选择接口",
                    "requestedSchema": ["type": "object", "properties": [
                        "connector": ["type": "string", "oneOf": [["title": "两针", "const": "2P"]]],
                        "notes": ["type": "string"],
                    ], "required": ["connector", "notes"]],
                ]])
            }
            form("other-session", id: 41)
            let declined = try await transport.waitForSentMessage(at: 3)
            XCTAssertEqual((declined["result"] as? [String: Any])?["action"] as? String, "decline")
            form("acp-session", id: 42)
            let question = try await pendingQuestion()
            let state = await coordinator.state
            XCTAssertEqual(state, .awaitingUserInput)
            XCTAssertEqual(question.questions.count, 2)
            do {
                try await coordinator.send(.resolveUserInput(.init(requestID: question.requestID, turnID: turnID,
                                                                    answers: ["connector": ["两针"]])))
                XCTFail("A missing answer must keep the request pending.")
            } catch { XCTAssertTrue(error is AgentError) }
            try await coordinator.send(.resolveUserInput(.init(requestID: question.requestID, turnID: turnID,
                                                                answers: ["connector": ["两针"], "notes": ["白色"]])))
            let response = try await transport.waitForSentMessage(at: 4)
            XCTAssertEqual(response["id"] as? Int, 42)
            let result = try XCTUnwrap(response["result"] as? [String: Any])
            XCTAssertEqual(result["action"] as? String, "accept")
            XCTAssertEqual(result["content"] as? [String: String], ["connector": "2P", "notes": "白色"])

            for text in ["请核对。\n需要你", "回答：插头间距是多少？"] {
                transport.receive(["method": "session/update", "params": ["sessionId": "acp-session", "update": [
                    "sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": text],
                ]]])
            }
            transport.respond(to: prompt, result: ["stopReason": "end_turn"])
            let followUp = try await pendingQuestion()
            XCTAssertEqual(followUp.questions.first?.question, "插头间距是多少？")
            XCTAssertEqual(followUp.turnID, turnID)
            try await coordinator.send(.resolveUserInput(.init(requestID: followUp.requestID, turnID: turnID,
                                                                answers: ["answer": ["2 mm"]])))
            let next = try await transport.waitForSentMessage(at: 5)
            XCTAssertEqual(next["method"] as? String, "session/prompt")
            let params = try XCTUnwrap(next["params"] as? [String: Any])
            XCTAssertEqual(params["sessionId"] as? String, "acp-session")
            XCTAssertTrue((params["prompt"] as? [[String: String]])?.first?["text"]?.contains("2 mm") == true)
            transport.respond(to: next, result: ["stopReason": "end_turn"])
            for _ in 0..<100 {
                if await coordinator.state == .ready { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let finished = await coordinator.state
            XCTAssertEqual(finished, .ready)
            let stopping = Task { await coordinator.stop() }
            if provider == "DSH" {
                transport.respond(to: try await transport.waitForSentMessage(at: 6), result: [:])
            }
            await stopping.value
        }
    }

    func testLoadCompletionFollowsReplayNotificationsForBothProviders() async throws {
        for provider in ["Copilot", "DSH"] {
            let (client, transport) = try await startedClient(provider: provider)
            let messages = Task {
                var received: [String] = []
                for await message in client.messages {
                    switch message {
                    case .notification(let method, _): received.append(method)
                    case .requestCompleted(let method): received.append("completed:\(method)")
                    case .request, .promptCompleted: XCTFail("Unexpected message during session load")
                    }
                }
                return received
            }
            let loading = Task {
                try await client.request(method: "session/load", params: .object([:]), timeout: nil)
            }
            let request = try await transport.waitForSentMessage(at: 1)
            transport.receive(["jsonrpc": "2.0", "method": "session/update", "params": [:]])
            transport.respond(to: request, result: ["sessionId": "saved"])
            _ = try await loading.value
            await client.stop()
            let received = await messages.value
            XCTAssertEqual(received, ["session/update", "completed:session/load"], provider)
        }
    }

    func testRPCErrorsAndTimeoutsRemainExplicitForBothProviders() async throws {
        for provider in ["Copilot", "DSH"] {
            let (client, transport) = try await startedClient(provider: provider)
            let prompting = Task {
                try await client.request(method: "session/prompt", params: .object([:]), timeout: nil)
            }
            let request = try await transport.waitForSentMessage(at: 1)
            transport.receive([
                "jsonrpc": "2.0", "id": try XCTUnwrap(request["id"]),
                "error": ["code": -32601, "message": "unsupported"],
            ])
            do {
                _ = try await prompting.value
                XCTFail("RPC error must reject the pending request")
            } catch {
                XCTAssertEqual(error as? AgentError, .protocolFailure("-32601: unsupported"))
            }
            do {
                _ = try await client.request(method: "session/list", params: .object([:]),
                                             timeout: .milliseconds(5))
                XCTFail("Request must time out")
            } catch {
                XCTAssertEqual(error as? AgentError, .protocolFailure("\(provider) ACP 请求超时：session/list"))
            }
            await client.stop()
        }
    }

    func testTransportExitFailsEveryPendingRequestForBothProviders() async throws {
        for provider in ["Copilot", "DSH"] {
            let (client, transport) = try await startedClient(provider: provider)
            let first = Task {
                try await client.request(method: "session/prompt", params: .object([:]), timeout: nil)
            }
            _ = try await transport.waitForSentMessage(at: 1)
            let second = Task {
                try await client.request(method: "session/list", params: .object([:]), timeout: nil)
            }
            _ = try await transport.waitForSentMessage(at: 2)
            transport.stop()
            for pending in [first, second] {
                do {
                    _ = try await pending.value
                    XCTFail("Transport exit must fail all pending requests")
                } catch {
                    XCTAssertEqual(error as? AgentError, .providerUnavailable("\(provider) ACP 进程已退出"))
                }
            }
        }
    }

    func testSendFailureDoesNotLeaveAPendingContinuation() async throws {
        for provider in ["Copilot", "DSH"] {
            let (client, transport) = try await startedClient(provider: provider)
            let failure = AgentError.protocolFailure("synthetic send failure")
            transport.failSends(with: failure)
            do {
                _ = try await client.request(method: "session/prompt", params: .object([:]), timeout: nil)
                XCTFail("Send failure must reject the request immediately")
            } catch {
                XCTAssertEqual(error as? AgentError, failure)
            }
            await client.stop()
        }
    }

    private func startedClient(provider: String) async throws -> (ACPClient, FakeCopilotACPTransport) {
        let transport = FakeCopilotACPTransport()
        let client = ACPClient(transport: transport, providerName: provider)
        let starting = Task { try await client.start() }
        let initialize = try await transport.waitForSentMessage(at: 0)
        XCTAssertEqual(initialize["jsonrpc"] as? String, "2.0")
        XCTAssertEqual(initialize["method"] as? String, "initialize")
        XCTAssertEqual((initialize["params"] as? [String: Any])?["protocolVersion"] as? Int, 1)
        transport.respond(to: initialize, result: ["protocolVersion": 1])
        _ = try await starting.value
        return (client, transport)
    }
}

private final class FakeCopilotACPTransport: @unchecked Sendable, ACPTransport {
    let lines: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var sent: [Data] = []
    private var stopped = false
    private var sendFailure: AgentError?

    var sentMethods: [String] {
        lock.withLock {
            sent.compactMap { data in
                (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["method"] as? String
            }
        }
    }

    var didStop: Bool { lock.withLock { stopped } }

    init() {
        let stream = AsyncThrowingStream<Data, Error>.makeStream()
        lines = stream.stream
        continuation = stream.continuation
    }

    func start() throws {}

    func stop() {
        lock.withLock { stopped = true }
        continuation.finish()
    }

    func diagnosticTail() -> String { "" }

    func send(_ line: Data) throws {
        try lock.withLock {
            if let sendFailure { throw sendFailure }
            sent.append(line)
        }
    }

    func failSends(with error: AgentError) {
        lock.withLock { sendFailure = error }
    }

    func receive(_ object: [String: Any]) {
        continuation.yield(try! JSONSerialization.data(withJSONObject: object))
    }

    func respond(to request: [String: Any], result: [String: Any]) {
        receive(["jsonrpc": "2.0", "id": request["id"]!, "result": result])
    }

    func waitForSentMessage(at index: Int) async throws -> [String: Any] {
        for _ in 0..<200 {
            if let data = lock.withLock({ sent.indices.contains(index) ? sent[index] : nil }) {
                return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw AgentError.protocolFailure("Timed out waiting for Copilot ACP message")
    }
}