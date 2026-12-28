import Foundation
import XCTest
@testable import TermRelay

final class PeerWorkbenchTransportTests: XCTestCase {
    func testPeerReadKeepsLatestReasoningThroughRowAndByteLimits() throws {
        let prompt = message("prompt", role: .user)
        let reasoning = AgentTimelineItem.reasoning(id: "latest", text: "Inspecting the build output")
        let answer = message("answer", role: .assistant)
        let question = AgentTimelineItem.userInput(.init(
            request: .init(requestID: "question", turnID: "turn", itemID: "item",
                           questions: [], isBlocking: true, expiresAt: nil), answers: nil
        ))
        let commands = (0..<40).map { index in
            AgentTimelineItem.command(.init(id: "command-\(index)", command: "build",
                                            output: String(repeating: "编译输出", count: 800),
                                            exitCode: 0, isRunning: false))
        }
        let activity = Array(commands.prefix(10)) + [question] + Array(commands.dropFirst(10))
        let timeline = [prompt, .reasoning(id: "first", text: "Reading the prompt"), reasoning] + activity + [answer]
        var conversation = PeerConversation(sessionId: UUID(), ready: false, activeTurnId: "turn",
                                            timeline: timeline, options: [], includesTimeline: true)
        conversation.supportsSteering = true
        let snapshot = try XCTUnwrap(conversation.timeline)
        XCTAssertEqual(snapshot.count, 21, "Keep the pending question outside the 20-row history budget.")
        XCTAssertEqual(snapshot.first, reasoning)
        XCTAssertTrue(snapshot.contains(question))
        XCTAssertEqual(snapshot.last, answer)

        var response = PeerReadResponse(type: "peer.read.result", requestId: UUID(), conversation: conversation)
        let encoder = JSONEncoder()
        XCTAssertGreaterThan(try encoder.encode(response).count, 64 * 1_024)
        let data = try response.encodeDirectRead(using: encoder)
        XCTAssertLessThanOrEqual(data.count, 64 * 1_024)
        let decoded = try JSONDecoder().decode(PeerReadResponse.self, from: data)
        XCTAssertEqual(decoded.conversation?.supportsSteering, true)
        XCTAssertEqual(decoded.conversation?.activeTurnId, "turn")
        let received = try XCTUnwrap(decoded.conversation?.timeline)
        XCTAssertLessThan(received.count, snapshot.count)
        XCTAssertEqual(received.first, reasoning)
        XCTAssertTrue(received.contains(question))
        XCTAssertEqual(received.last, answer)
    }

    func testPeerReadDoesNotBringBackReasoningFromAnEarlierPrompt() throws {
        let oldReasoning = AgentTimelineItem.reasoning(id: "old", text: "Previous turn")
        let newPrompt = message("new", role: .user)
        let notices = (0..<32).map { AgentTimelineItem.notice(id: "notice-\($0)", text: "Activity", isError: false) }
        let conversation = PeerConversation(sessionId: UUID(), ready: false, activeTurnId: "new-turn",
                                            timeline: [oldReasoning, newPrompt] + notices,
                                            options: [], includesTimeline: true)
        let snapshot = try XCTUnwrap(conversation.timeline)
        XCTAssertFalse(snapshot.contains(oldReasoning))
        XCTAssertEqual(snapshot, Array(notices.suffix(20)))
        let older = PeerConversation(sessionId: conversation.sessionId, ready: false, activeTurnId: "new-turn",
                                     timeline: [oldReasoning, newPrompt] + notices, options: [],
                                     includesTimeline: true, beforeItemID: try XCTUnwrap(conversation.olderCursor))
        XCTAssertEqual(older.timeline, [oldReasoning, newPrompt] + notices.prefix(12))
        XCTAssertNil(older.olderCursor)
    }

    private func message(_ id: String, role: AgentMessageRole) -> AgentTimelineItem {
        .message(.init(id: id, role: role, text: id, isStreaming: false, sourceID: id, turnID: "turn"))
    }

    func testDirectChannelCarriesGitFragmentsAndTerminalBytes() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["TERMRELAY_PEER_HELPER"] != nil,
                          "Set TERMRELAY_PEER_HELPER to a bundled termrelay-peer executable for the loopback probe.")
        let controller = MacPeerConnection()
        let host = MacPeerConnection()
        let identity = try PeerIdentity.load(account: "peer-probe", store: ProbePeerKeyStore())
        let device: [String: String] = ["id": UUID().uuidString, "name": "Probe", "publicKey": identity.publicKey]
        let grant = try JSONDecoder().decode(PeerGrant.self, from: JSONSerialization.data(withJSONObject: [
            "id": UUID().uuidString.lowercased(), "workspaceId": "workspace", "workspaceName": "Probe",
            "host": device, "controller": device,
        ]))
        let ready = expectation(description: "Direct channel ready")
        let terminalRead = expectation(description: "Terminal bytes received")
        let terminalInput = expectation(description: "Terminal input received")
        let createAck = expectation(description: "Remote session creation acknowledged")
        let sessionID = UUID()
        let create = PeerCommandRequest(type: "session.create", sessionId: sessionID, commandId: UUID(),
                                        launch: .init(toolKey: "shell", displayName: nil, subdirectory: nil, newFolder: nil))
        let diff = String(repeating: "+ 中文 / changed line\n", count: 5_000)
        let parent = URL(fileURLWithPath: "/probe")
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workspace) }
        let source = String(repeating: "let message = \"中文/\"\n", count: 3_000)
        try source.write(to: workspace.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)
        let live = ProcessInfo.processInfo.environment["TERMRELAY_PROBE_PEER_COPILOT"] == "1"
        let engine = live ? PeerCopilotHost(executable: ExecutableLocator.find(named: "copilot"), proxy: .inherited) : nil
        let started = await controller.connect(grant: grant, identity: identity, send: { signal in
            await host.accept(signal, identity: identity, grant: grant, copilot: engine, send: { answer in
                await controller.acceptAnswer(answer)
                return true
            }, read: { request in
                var result = PeerReadResponse(type: "peer.read.result", requestId: request.requestId)
                if request.type == "workspace.git" {
                    result.gitOutput = WorkspaceGitOutput(diff: diff, root: parent)
                }
                if request.type == "terminal.read" {
                    result.terminal = PeerTerminalPage(start: 0, next: 3, reset: true, data: Data([0x1b, 0x5b, 0x32]), state: .running)
                }
                if request.type == "session.attachment" {
                    result.attachmentResult = AttachmentTransferResult(requestId: request.requestId, status: "ok", data: "iVBORw==")
                }
                if request.type == "session.file.preview", let path = request.filePath {
                    result.filePreview = FilePreviewReader.readPeer(requestId: request.requestId, path: path,
                                                                    directory: workspace, workspace: workspace)
                }
                return result
            }, execute: { request in
                XCTAssertEqual(request.type, create.type)
                XCTAssertEqual(request.sessionId, create.sessionId)
                XCTAssertEqual(request.launch?.toolKey, "shell")
                return .completed
            }, terminalInput: { input in
                XCTAssertEqual(input.sessionId, sessionID)
                XCTAssertEqual(input.bytes, Data([3]))
                terminalInput.fulfill()
            })
            return true
        }, event: { event in
            switch event {
            case .connected: ready.fulfill()
            case .read(let response):
                XCTAssertEqual(response.terminal?.data, Data([0x1b, 0x5b, 0x32]))
                terminalRead.fulfill()
            case .acknowledgement(let response):
                XCTAssertEqual(UUID(uuidString: response.commandId), create.commandId)
                XCTAssertEqual(response.status, "completed")
                createAck.fulfill()
            case .closed: break
            }
        })
        XCTAssertTrue(started)
        await fulfillment(of: [ready], timeout: 10)
        do {
            let request = PeerGitOperation(action: .diff("example", staged: false), expectedRoot: parent)
            let output = try await controller.runGit(request, grantID: grant.id, sessionID: sessionID)
            XCTAssertEqual(output.diff, diff)
            XCTAssertEqual(output.root, parent)
            let attachment = try await controller.call(PeerReadRequest(type: "session.attachment", requestId: UUID(),
                                                                       sessionId: sessionID), grantID: grant.id)
            XCTAssertEqual(attachment.attachmentResult?.data, "iVBORw==")
            let preview = try await controller.call(PeerReadRequest(type: "session.file.preview", requestId: UUID(),
                                                                    sessionId: sessionID, filePath: "App.swift"), grantID: grant.id)
            XCTAssertEqual(preview.filePreview?.content, source)
            let created = await controller.request(create)
            let outputRequested = await controller.request(PeerReadRequest(type: "terminal.read", requestId: UUID(), sessionId: sessionID))
            let sent = await controller.request(PeerTerminalInput(sessionId: sessionID, bytes: Data([3])))
            XCTAssertTrue(created && outputRequested && sent)
            await fulfillment(of: [createAck, terminalRead, terminalInput], timeout: 5)
            if live {
                let config = workspace.appendingPathComponent("config.json")
                try #"{"pageSize":0}"#.write(to: config, atomically: true, encoding: .utf8)
                try """
                import assert from 'node:assert/strict';
                import fs from 'node:fs';
                assert.equal(JSON.parse(fs.readFileSync('config.json')).pageSize, 20);
                """.write(to: workspace.appendingPathComponent("config.test.mjs"), atomically: true, encoding: .utf8)
                let completed = expectation(description: "Copilot completed a local edit")
                let tested = expectation(description: "Copilot ran the local tests")
                tested.assertForOverFulfill = false
                let project = UUID()
                try await controller.promptProject(grantID: grant.id, session: project, root: workspace,
                    text: "Remember the marker plum-312. Read config.json, use edit_file to set pageSize to 20, then run_tests and report the result.") { frame in
                    if frame.type == .tool, frame.name == "run_tests" { tested.fulfill() }
                    if frame.type == .error { XCTFail(frame.text ?? "Copilot failed"); completed.fulfill() }
                    if frame.type == .done { completed.fulfill() }
                }
                await fulfillment(of: [tested, completed], timeout: 150)
                let continued = expectation(description: "Copilot retained the previous turn")
                let finished = expectation(description: "Follow-up finished")
                try await controller.promptProject(grantID: grant.id, session: project, root: workspace,
                    text: "Reply only with the marker from my previous message.") { frame in
                    if frame.type == .output, frame.text?.contains("plum-312") == true { continued.fulfill() }
                    if frame.type == .error { XCTFail(frame.text ?? "Copilot failed") }
                    if frame.type == .done { finished.fulfill() }
                }
                await fulfillment(of: [continued, finished], timeout: 90)
                await controller.endProject(session: project)
                let result = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: config))
                XCTAssertEqual(result["pageSize"], 20)
            }
        } catch {
            await controller.disconnect()
            await host.disconnect()
            throw error
        }
        await controller.disconnect()
        await host.disconnect()
    }
}

private struct ProbePeerKeyStore: CredentialStoring {
    func read(account: String) throws -> String? { Data(repeating: 4, count: 32).base64EncodedString() }
    func write(_ value: String, account: String) throws {}
    func delete(account: String) throws {}
}
