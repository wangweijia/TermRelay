import Foundation

struct DSHStructuredAdapter: StructuredAgentAdapter {
    let providerID = AgentProviderID.dsh
    let displayName = "DeepSeek DSH"
    let configuredExecutableURL: URL?
    let transportFactory: (@Sendable (URL, URL, [String: String]) -> any ACPTransport)?

    init(
        configuredExecutableURL: URL? = nil,
        transportFactory: (@Sendable (URL, URL, [String: String]) -> any ACPTransport)? = nil
    ) {
        self.configuredExecutableURL = configuredExecutableURL
        self.transportFactory = transportFactory
    }

    func detect() async throws -> AgentInstallation {
        guard let executable = configuredExecutableURL ?? ExecutableLocator.find(named: "dsh") else {
            throw AgentError.providerUnavailable("找不到 dsh 可执行程序")
        }
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw AgentError.providerUnavailable("dsh 文件不存在或不可执行：\(executable.path)")
        }
        let version = try readVersion(executable)
        return AgentInstallation(
            executableURL: executable,
            version: version,
            supported: true,
            unsupportedReason: nil
        )
    }

    func makeRuntime(
        configuration: AgentLaunchConfiguration
    ) async throws -> any StructuredAgentRuntime {
        let installation = try await detect()
        let runtimeHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("termrelay-dsh-\(configuration.sessionID.uuidString.lowercased())", isDirectory: true)
        try FileManager.default.createDirectory(
            at: runtimeHome,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var environment = configuration.environment
        environment["DSH_HOME"] = runtimeHome.path
        environment["DSH_TELEMETRY_DISABLED"] = "1"
        let transport = transportFactory?(
            installation.executableURL,
            configuration.workspaceURL,
            environment
        ) ?? DSHACPProcess(
            executableURL: installation.executableURL,
            directory: configuration.workspaceURL,
            environment: environment
        )
        return DSHStructuredRuntime(
            sessionID: configuration.sessionID,
            workspaceURL: configuration.workspaceURL,
            providerVersion: installation.version,
            client: ACPClient(transport: transport, providerName: "DSH"),
            runtimeHome: runtimeHome
        )
    }

    private func readVersion(_ executable: URL) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["--version"]
        process.environment = TerminalEnvironment.make(executableURL: executable)
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let value = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0, !value.isEmpty else {
            throw AgentError.providerUnavailable(
                value.isEmpty ? "无法读取 DSH 版本" : "无法读取 DSH 版本：\(value)"
            )
        }
        return value
    }
}

actor DSHStructuredRuntime: StructuredAgentRuntime {
    nonisolated let events: AsyncStream<ToolEvent>
    let descriptor: AgentDescriptor

    private struct PendingApproval {
        let rpcID: JSONValue
        let turnID: String
        let itemID: String
        let optionIDs: [ApprovalDecision: String]
    }

    private let sessionID: UUID
    private let workspaceURL: URL
    private let client: ACPClient
    private let runtimeHome: URL
    private let continuation: AsyncStream<ToolEvent>.Continuation
    private var messageTask: Task<Void, Never>?
    private var promptTask: Task<Void, Never>?
    private var providerSessionID: String?
    private var activeTurnID: String?
    private var pendingApprovals: [String: PendingApproval] = [:]
    private var userInput = ACPUserInput()
    private var assistantMessages: [String: String] = [:]
    private var sequence: UInt64 = 0
    private var stopped = false
    private var imageInputSupported = false

    init(
        sessionID: UUID,
        workspaceURL: URL,
        providerVersion: String,
        client: ACPClient,
        runtimeHome: URL
    ) {
        self.sessionID = sessionID
        self.workspaceURL = workspaceURL
        self.client = client
        self.runtimeHome = runtimeHome
        descriptor = AgentDescriptor(
            providerID: .dsh,
            providerVersion: providerVersion,
            protocolName: "agent-client-protocol",
            protocolVersion: "1",
            capabilities: [
                .streamingText, .reasoning, .commandExecution, .commandOutput,
                .fileChanges, .approvals, .userInput, .plans, .usage,
            ]
        )
        let stream = AsyncStream<ToolEvent>.makeStream()
        events = stream.stream
        continuation = stream.continuation
    }

    func start() async throws {
        let initialized = try await client.start(supportsForms: true)
        guard initialized.object?["protocolVersion"]?.integer == 1 else {
            throw AgentError.protocolFailure("DSH 未协商到 ACP v1")
        }
        imageInputSupported = initialized.object?["agentCapabilities"]?.object?["promptCapabilities"]?.object?["image"]?.bool == true
        let messages = client.messages
        messageTask = Task { [weak self] in
            for await message in messages {
                guard !Task.isCancelled else { return }
                await self?.receive(message)
            }
            await self?.transportClosed()
        }
    }

    func createSession(_ request: AgentSessionRequest) async throws -> AgentSessionReference {
        guard request.sessionID == sessionID,
              request.workspaceURL.standardizedFileURL == workspaceURL.standardizedFileURL else {
            throw AgentError.correlationMismatch("创建请求不属于当前 DSH runtime")
        }
        userInput.interactive = request.interactive
        let result = try await client.request(method: "session/new", params: .object([
            "cwd": .string(workspaceURL.path),
            "mcpServers": .array([]),
        ]), timeout: .seconds(30))
        guard let id = result.object?["sessionId"]?.string, !id.isEmpty else {
            throw AgentError.protocolFailure("session/new 未返回 sessionId")
        }
        providerSessionID = id
        let reference = AgentSessionReference(providerID: .dsh, opaqueID: id)
        emit(.sessionStarted(reference: reference))
        return reference
    }

    private func transportClosed() {
        guard !stopped else { return }
        emit(.failed(code:"runtime_exited",message:"DSH ACP 已退出"))
    }

    func supportsImageInput() async -> Bool { imageInputSupported }

    func send(_ action: ToolAction) async throws {
        guard let providerSessionID else {
            throw AgentError.invalidState(expected: "session created", actual: .starting)
        }
        switch action {
        case .startTurn(let input, let idempotencyKey):
            guard input.images.isEmpty || imageInputSupported else { throw AgentError.unsupportedCapability("image input") }
            guard activeTurnID == nil else {
                throw AgentError.invalidState(expected: "no active prompt", actual: .running)
            }
            let text = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty || !input.attachments.isEmpty || !input.images.isEmpty else { throw AgentError.protocolFailure("Turn 输入不能为空") }
            let content = userInput.prepare(try input.acpContent(supportsImages: imageInputSupported))
            let turnID = idempotencyKey.uuidString.lowercased()
            activeTurnID = turnID
            assistantMessages.removeAll()
            emit(.userMessage(messageID: turnID, text: input.text, images: input.images, attachments: input.attachments.map(\.metadata)), turnID: turnID, itemID: turnID)
            emit(.turnStarted(turnID: turnID), turnID: turnID)
            promptTask = Task { [weak self] in
                await self?.runPrompt(sessionID: providerSessionID, turnID: turnID, content: content)
            }
        case .steer:
            throw AgentError.unsupportedCapability("steering")
        case .interrupt:
            guard let activeTurnID else {
                throw AgentError.invalidState(expected: "active turn", actual: .ready)
            }
            if userInput.interrupt() {
                self.activeTurnID = nil
                emit(.turnCompleted(turnID: activeTurnID, status: .interrupted), turnID: activeTurnID)
                return
            }
            await cancelForms()
            try await client.notify(method: "session/cancel", params: .object([
                "sessionId": .string(providerSessionID),
            ]))
        case .resolveApproval(let resolution):
            guard let pending = pendingApprovals[resolution.approvalID],
                  pending.turnID == resolution.turnID,
                  pending.turnID == activeTurnID else {
                throw AgentError.correlationMismatch("审批响应不属于当前 DSH turn")
            }
            let result: JSONValue
            if resolution.decision == .cancel {
                result = .object(["outcome": .object(["outcome": .string("cancelled")])])
            } else if let optionID = pending.optionIDs[resolution.decision] {
                result = .object(["outcome": .object([
                    "outcome": .string("selected"),
                    "optionId": .string(optionID),
                ])])
            } else {
                throw AgentError.protocolFailure("该 DSH 审批不支持 \(resolution.decision.rawValue)")
            }
            try await client.respond(id: pending.rpcID, result: result)
            pendingApprovals.removeValue(forKey: resolution.approvalID)
            emit(
                .approvalResolved(
                    approvalID: resolution.approvalID,
                    turnID: resolution.turnID,
                    decision: resolution.decision
                ),
                turnID: resolution.turnID,
                itemID: pending.itemID,
                approvalID: resolution.approvalID
            )
        case .resolveUserInput(let resolution):
            guard activeTurnID == resolution.turnID else { throw AgentError.correlationMismatch("问题已结束") }
            if let form = userInput.forms[resolution.requestID] {
                try await client.respond(id: form.rpcID, result: form.response(resolution))
                userInput.forms.removeValue(forKey: resolution.requestID)
            } else {
                let content = try userInput.resume(resolution)
                assistantMessages.removeAll()
                promptTask = Task { [weak self] in
                    await self?.runPrompt(sessionID: providerSessionID, turnID: resolution.turnID, content: content)
                }
            }
            emit(.userInputResolved(requestID: resolution.requestID, turnID: resolution.turnID, answers: resolution.answers),
                 turnID: resolution.turnID, itemID: resolution.requestID)
        }
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        await cancelForms()
        for pending in pendingApprovals.values {
            try? await client.respond(
                id: pending.rpcID,
                result: .object(["outcome": .object(["outcome": .string("cancelled")])])
            )
        }
        pendingApprovals.removeAll()
        if let providerSessionID {
            if activeTurnID != nil {
                try? await client.notify(method: "session/cancel", params: .object([
                    "sessionId": .string(providerSessionID),
                ]))
            }
            _ = try? await client.request(method: "session/close", params: .object([
                "sessionId": .string(providerSessionID),
            ]), timeout: .seconds(10))
        }
        promptTask?.cancel()
        promptTask = nil
        messageTask?.cancel()
        messageTask = nil
        providerSessionID = nil
        activeTurnID = nil
        await client.stop()
        try? FileManager.default.removeItem(at: runtimeHome)
        continuation.finish()
    }

    private func runPrompt(sessionID: String, turnID: String, content: [JSONValue]) async {
        do {
            _ = try await client.request(method: "session/prompt", params: .object([
                "sessionId": .string(sessionID),
                "prompt": .array(content),
            ]), timeout: nil)
        } catch {
            guard activeTurnID == turnID, !stopped else { return }
            userInput.forms.removeAll()
            activeTurnID = nil
            promptTask = nil
            emit(.failed(code: "dsh_prompt", message: error.localizedDescription), turnID: turnID)
            emit(.turnCompleted(turnID: turnID, status: .failed), turnID: turnID)
        }
    }

    private func cancelForms() async {
        let forms = userInput.forms.values
        userInput.forms.removeAll()
        for form in forms {
            try? await client.respond(id: form.rpcID, result: .object(["action": .string("cancel")]))
        }
    }

    private func receive(_ message: ACPMessage) async {
        switch message {
        case .promptCompleted(let result):
            guard !stopped, let turnID = activeTurnID else { return }
            promptTask = nil
            for (messageID, text) in assistantMessages where !text.isEmpty {
                emit(.assistantMessageCompleted(text: text), turnID: turnID, itemID: messageID)
            }
            if let request = userInput.finishPrompt(result, turnID: turnID, messages: assistantMessages) {
                emit(.userInputRequested(request), turnID: turnID, itemID: request.itemID)
                return
            }
            let reason = result.object?["stopReason"]?.string
            let status: TurnCompletionStatus = reason == "cancelled" ? .interrupted : reason == nil ? .failed : .completed
            activeTurnID = nil
            userInput.forms.removeAll()
            emit(.turnCompleted(turnID: turnID, status: status), turnID: turnID)
        case .requestCompleted:
            break
        case .notification(let method, let params):
            if method == "session/update" { receiveSessionUpdate(params) }
        case .request(let id, let method, let params):
            if method == "elicitation/create" {
                if let request = userInput.receiveForm(id: id, params: params, sessionID: providerSessionID, turnID: activeTurnID) {
                    emit(.userInputRequested(request), turnID: request.turnID, itemID: request.itemID)
                } else {
                    try? await client.respond(id: id, result: .object(["action": .string("decline")]))
                }
            } else if method == "session/request_permission" {
                await receivePermissionRequest(id: id, params: params)
            } else {
                try? await client.respond(
                    id: id,
                    result: .object(["outcome": .object(["outcome": .string("cancelled")])])
                )
            }
        }
    }

    private func receiveSessionUpdate(_ params: JSONValue) {
        guard let object = params.object,
              object["sessionId"]?.string == providerSessionID,
              let update = object["update"]?.object,
              let kind = update["sessionUpdate"]?.string,
              let turnID = activeTurnID else { return }
        let itemID = update["messageId"]?.string ?? update["toolCallId"]?.string
        switch kind {
        case "agent_message_chunk":
            guard let text = textContent(update["content"]), !text.isEmpty else { return }
            let messageID = userInput.messageID(update["messageId"]?.string, turnID: turnID)
            assistantMessages[messageID, default: ""] += text
            emit(.assistantTextDelta(text: text), turnID: turnID, itemID: messageID)
        case "agent_thought_chunk":
            if let text = textContent(update["content"]), !text.isEmpty {
                emit(.reasoningDelta(text: text), turnID: turnID, itemID: itemID)
            }
        case "tool_call":
            guard let toolID = update["toolCallId"]?.string else { return }
            let title = update["title"]?.string ?? "DSH 工具"
            let input = update["rawInput"].flatMap(jsonDescription)
            let command = input.map { "\(title)\n\($0)" } ?? title
            emit(.commandStarted(commandID: toolID, command: command), turnID: turnID, itemID: toolID)
        case "tool_call_update":
            guard let toolID = update["toolCallId"]?.string else { return }
            if let output = toolOutput(update), !output.isEmpty {
                emit(.commandOutput(commandID: toolID, text: output), turnID: turnID, itemID: toolID)
            }
            if let status = update["status"]?.string, status == "completed" || status == "failed" {
                emit(
                    .commandCompleted(commandID: toolID, exitCode: status == "failed" ? 1 : 0),
                    turnID: turnID,
                    itemID: toolID
                )
            }
        case "plan", "plan_update":
            if let text = planDescription(update), !text.isEmpty {
                emit(.planUpdated(text: text), turnID: turnID, itemID: itemID)
            }
        case "usage_update":
            if let used = update["used"]?.integer, let size = update["size"]?.integer {
                emit(.warning(code: "usage", message: "上下文用量：\(used) / \(size)"), turnID: turnID)
            }
        default:
            break
        }
    }

    private func receivePermissionRequest(id: JSONValue, params: JSONValue) async {
        guard let object = params.object,
              object["sessionId"]?.string == providerSessionID,
              let tool = object["toolCall"]?.object,
              let toolID = tool["toolCallId"]?.string,
              let turnID = activeTurnID else {
            try? await client.respond(
                id: id,
                result: .object(["outcome": .object(["outcome": .string("cancelled")])])
            )
            return
        }
        var optionIDs: [ApprovalDecision: String] = [:]
        for value in object["options"]?.array ?? [] {
            guard let option = value.object,
                  let optionID = option["optionId"]?.string else { continue }
            switch option["kind"]?.string {
            case "allow_once": optionIDs[.allowOnce] = optionID
            case "allow_always": optionIDs[.allowSession] = optionID
            case "reject_once", "reject_always": optionIDs[.deny] = optionID
            default: break
            }
        }
        let approvalID = "dsh:\(toolID):\(rpcKey(id))"
        var decisions = ApprovalDecision.allCases.filter { optionIDs[$0] != nil }
        decisions.append(.cancel)
        let title = tool["title"]?.string ?? "批准 DSH 工具操作"
        let detail = tool["rawInput"].flatMap(jsonDescription)
        pendingApprovals[approvalID] = PendingApproval(
            rpcID: id,
            turnID: turnID,
            itemID: toolID,
            optionIDs: optionIDs
        )
        emit(.approvalRequested(ApprovalRequest(
            approvalID: approvalID,
            turnID: turnID,
            itemID: toolID,
            kind: tool["kind"]?.string ?? "other",
            risk: .high,
            title: title,
            detail: detail,
            availableDecisions: decisions,
            // ACP does not declare a deadline for this permission request.
            expiresAt: .distantFuture
        )), turnID: turnID, itemID: toolID, approvalID: approvalID)
    }

    private func textContent(_ value: JSONValue?) -> String? {
        guard let object = value?.object, object["type"]?.string == "text" else { return nil }
        return object["text"]?.string
    }

    private func toolOutput(_ update: [String: JSONValue]) -> String? {
        let values = update["content"]?.array ?? []
        let texts = values.compactMap { value -> String? in
            let object = value.object ?? [:]
            if object["type"]?.string == "content" { return textContent(object["content"]) }
            if object["type"]?.string == "diff" {
                return object["newText"]?.string ?? object["oldText"]?.string
            }
            return nil
        }
        return texts.isEmpty ? update["rawOutput"].flatMap(jsonDescription) : texts.joined(separator: "\n")
    }

    private func planDescription(_ update: [String: JSONValue]) -> String? {
        if let text = update["text"]?.string { return text }
        return update["entries"]?.array?.compactMap { entry in
            let object = entry.object ?? [:]
            return object["content"]?.string ?? object["title"]?.string
        }.joined(separator: "\n")
    }

    private func jsonDescription(_ value: JSONValue) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func rpcKey(_ id: JSONValue) -> String {
        (try? String(decoding: JSONEncoder().encode(id), as: UTF8.self)) ?? "null"
    }

    private func emit(
        _ payload: ToolEventPayload,
        turnID: String? = nil,
        itemID: String? = nil,
        approvalID: String? = nil
    ) {
        continuation.yield(ToolEvent(
            sessionID: sessionID,
            sequence: sequence,
            occurredAt: Date(),
            correlation: AgentCorrelation(turnID: turnID, itemID: itemID, approvalID: approvalID),
            payload: payload
        ))
        sequence += 1
    }
}
