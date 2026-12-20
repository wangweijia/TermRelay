import Foundation

actor StructuredSessionCoordinator {
    nonisolated let events: AsyncStream<ToolEvent>

    private let runtime: any StructuredAgentRuntime
    private let continuation: AsyncStream<ToolEvent>.Continuation
    private var consumeTask: Task<Void, Never>?
    private(set) var state: StructuredSessionState = .created
    private(set) var reference: AgentSessionReference?
    private(set) var activeTurnID: String?
    private var sessionID: UUID?
    private var pendingApprovals: [String: ApprovalRequest] = [:]
    private var resolvingApprovalIDs: Set<String> = []
    private var pendingUserInputs: [String: UserInputRequest] = [:]
    private var resolvingUserInputIDs: Set<String> = []
    private var lastSequence: UInt64?
    private var stopped = false

    init(runtime: any StructuredAgentRuntime) {
        self.runtime = runtime
        let stream = AsyncStream<ToolEvent>.makeStream()
        events = stream.stream
        continuation = stream.continuation
    }

    func start(request: AgentSessionRequest) async throws {
        guard state == .created else {
            throw AgentError.invalidState(expected: "created", actual: state)
        }
        state = .starting
        sessionID = request.sessionID
        do {
            try await runtime.start()
            beginConsumingEvents()
            reference = try await runtime.createSession(request)
            state = .ready
        } catch {
            state = .failed
            await runtime.stop()
            throw error
        }
    }

    func send(_ action: ToolAction, expectedTurnID: String? = nil) async throws {
        switch action {
        case .startTurn(let input, _):
            guard state == .ready else {
                throw AgentError.invalidState(expected: "ready", actual: state)
            }
            if !input.images.isEmpty {
                guard await runtime.supportsImageInput() else {
                    throw AgentError.unsupportedCapability("当前 AI 会话不支持图片输入，请移除截图或切换支持图片的会话。")
                }
            }
            state = .running
        case .steer(_, let turnID):
            guard await runtime.descriptor.capabilities.contains(.steering) else {
                throw AgentError.unsupportedCapability("steering")
            }
            guard state == .running, activeTurnID == turnID else {
                throw AgentError.correlationMismatch("该轮次已结束、已切换或正在等待审批或回答")
            }
            // Rejecting a late reply must not degrade the current or subsequent turn.
            try await runtime.send(action)
            return
        case .interrupt:
            if let expectedTurnID, activeTurnID != expectedTurnID {
                throw AgentError.correlationMismatch("该轮次已结束或已切换")
            }
            guard state == .running || state == .awaitingApproval || state == .awaitingUserInput else {
                throw AgentError.invalidState(expected: "running/awaitingApproval/awaitingUserInput", actual: state)
            }
            state = .interrupting
        case .resolveApproval(let resolution):
            guard state == .awaitingApproval || state == .awaitingUserInput,
                  let approval = pendingApprovals[resolution.approvalID],
                  approval.turnID == resolution.turnID,
                  activeTurnID == resolution.turnID else {
                throw AgentError.correlationMismatch("approval、turn 或 session 不一致")
            }
            guard approval.availableDecisions.contains(resolution.decision) else {
                throw AgentError.protocolFailure("该审批不支持 \(resolution.decision.rawValue)")
            }
            guard !resolvingApprovalIDs.contains(resolution.approvalID) else {
                throw AgentError.invalidState(expected: "approval awaiting response", actual: state)
            }
            guard approval.expiresAt > Date() else {
                throw AgentError.approvalExpired(resolution.approvalID)
            }
            resolvingApprovalIDs.insert(resolution.approvalID)
            do {
                try await runtime.send(action)
            } catch {
                resolvingApprovalIDs.remove(resolution.approvalID)
                throw error
            }
            resolvingApprovalIDs.remove(resolution.approvalID)
            if pendingApprovals.removeValue(forKey: resolution.approvalID) != nil,
               activeTurnID == resolution.turnID {
                refreshHumanRequestState()
            }
            return
        case .resolveUserInput(let resolution):
            guard state == .awaitingUserInput || state == .awaitingApproval || state == .running,
                  let request = pendingUserInputs[resolution.requestID],
                  request.turnID == resolution.turnID,
                  activeTurnID == resolution.turnID else {
                throw AgentError.correlationMismatch("用户问题、turn 或 session 不一致")
            }
            guard resolvingUserInputIDs.insert(resolution.requestID).inserted else {
                throw AgentError.invalidState(expected: "user input awaiting response", actual: state)
            }
            defer { resolvingUserInputIDs.remove(resolution.requestID) }
            try await runtime.send(action)
            if pendingUserInputs.removeValue(forKey: resolution.requestID) != nil,
               activeTurnID == resolution.turnID {
                refreshHumanRequestState()
            }
            return
        }

        do {
            try await runtime.send(action)
        } catch {
            state = .degraded
            throw error
        }
    }

    func outstandingApprovals() -> [ApprovalRequest] {
        pendingApprovals.values.sorted { $0.approvalID < $1.approvalID }
    }

    func outstandingQuestions() -> [UserInputRequest] {
        pendingUserInputs.values.sorted { $0.requestID < $1.requestID }
    }

    func supportsImageInput() async -> Bool { await runtime.supportsImageInput() }

    func configurationOptions() async throws -> [AgentConfigOption] {
        guard state == .ready else { return [] }
        return try await runtime.configurationOptions()
    }

    func setConfiguration(id: String, value: String) async throws -> [AgentConfigOption] {
        guard state == .ready else {
            throw AgentError.invalidState(expected: "ready", actual: state)
        }
        return try await runtime.setConfiguration(id: id, value: value)
    }

    func publishConfiguration(_ options: [AgentConfigOption]) async {
        await runtime.publishConfiguration(options)
    }

    func stop() async {
        guard !stopped else { return }
        stopped = true
        consumeTask?.cancel()
        consumeTask = nil
        pendingApprovals.removeAll()
        resolvingApprovalIDs.removeAll()
        pendingUserInputs.removeAll()
        await runtime.stop()
        if state != .failed { state = .finished }
        continuation.finish()
    }

    func snapshot() -> (
        state: StructuredSessionState,
        reference: AgentSessionReference?,
        activeTurnID: String?,
        pendingApprovalIDs: [String]
    ) {
        (state, reference, activeTurnID, pendingApprovals.keys.sorted())
    }

    private func beginConsumingEvents() {
        let runtimeEvents = runtime.events
        consumeTask = Task { [weak self] in
            for await event in runtimeEvents {
                guard !Task.isCancelled else { return }
                await self?.receive(event)
            }
        }
    }

    private func receive(_ event: ToolEvent) {
        guard event.sessionID == sessionID else {
            state = .degraded
            continuation.yield(diagnosticEvent(
                after: event,
                error: .correlationMismatch("事件不属于当前 session")
            ))
            return
        }
        let expected = lastSequence.map { $0 + 1 } ?? 0
        guard event.sequence == expected else {
            state = .degraded
            continuation.yield(diagnosticEvent(
                after: event,
                error: .invalidEventSequence(expected: expected, actual: event.sequence)
            ))
            return
        }
        lastSequence = event.sequence

        switch event.payload {
        case .turnStarted(let turnID):
            activeTurnID = turnID
            state = .running
        case .approvalRequested(let approval):
            guard approval.turnID == activeTurnID else {
                state = .degraded
                continuation.yield(diagnosticEvent(
                    after: event,
                    error: .correlationMismatch("审批不属于当前 turn")
                ))
                return
            }
            pendingApprovals[approval.approvalID] = approval
            refreshHumanRequestState()
        case .userInputRequested(let request):
            guard request.turnID == activeTurnID else {
                state = .degraded
                continuation.yield(diagnosticEvent(
                    after: event,
                    error: .correlationMismatch("用户问题不属于当前 turn")
                ))
                return
            }
            pendingUserInputs[request.requestID] = request
            refreshHumanRequestState()
        case .userInputResolved(let requestID, let turnID, _):
            if activeTurnID == turnID, pendingUserInputs.removeValue(forKey: requestID) != nil {
                refreshHumanRequestState()
            }
        case .turnCompleted(let turnID, _):
            guard activeTurnID == nil || activeTurnID == turnID else {
                state = .degraded
                continuation.yield(diagnosticEvent(
                    after: event,
                    error: .correlationMismatch("完成事件不属于当前 turn")
                ))
                return
            }
            activeTurnID = nil
            pendingApprovals.removeAll()
            resolvingApprovalIDs.removeAll()
            resolvingUserInputIDs.removeAll()
            pendingUserInputs.removeAll()
            state = .ready
        case .failed:
            state = .failed
        default:
            break
        }
        continuation.yield(event)
    }

    private func refreshHumanRequestState() {
        guard state == .running || state == .awaitingApproval || state == .awaitingUserInput else { return }
        // Codex default mode can continue working while a question is still open.
        if !pendingUserInputs.isEmpty {
            state = .awaitingUserInput
        } else {
            state = pendingApprovals.isEmpty ? .running : .awaitingApproval
        }
    }

    private func diagnosticEvent(after event: ToolEvent, error: AgentError) -> ToolEvent {
        ToolEvent(
            sessionID: event.sessionID,
            sequence: event.sequence,
            occurredAt: Date(),
            correlation: event.correlation,
            payload: .failed(code: "agent_core", message: error.localizedDescription)
        )
    }
}
