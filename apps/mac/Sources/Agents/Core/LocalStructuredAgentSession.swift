import Foundation
import Observation

@MainActor
@Observable
final class AgentSessionDrafts {
    private static let nonWhitespace = CharacterSet.whitespacesAndNewlines.inverted
    var prompt = "" {
        didSet {
            let hasText = prompt.rangeOfCharacter(from: Self.nonWhitespace) != nil
            if hasText != hasPrompt { hasPrompt = hasText }
        }
    }
    private(set) var hasPrompt = false
    var manualModel = ""
    var selections: [String: [String: String]] = [:]
    var customAnswers: [String: [String: String]] = [:]
}

@MainActor
@Observable
final class AgentTranscriptState {
    fileprivate(set) var items: [AgentTimelineItem] = []
}

@MainActor
final class LocalStructuredAgentSession: ObservableObject, Identifiable {
    private static let maximumRetainedEvents = 2_000
    private static let eventTrimThreshold = 2_200
    private static let maximumTimelineItems = 500

    let id: UUID
    let directory: URL
    let startedAt: String
    @Published private(set) var activeTurnID: String?
    private var supportsSteering = false
    @Published private(set) var state: StructuredSessionState = .created
    private(set) var events: [ToolEvent] = []
    private let transcript = AgentTranscriptState()
    var timeline: [AgentTimelineItem] { transcript.items }
    @Published private(set) var failureMessage: String?
    private(set) var providerReference: AgentSessionReference?
    @Published private(set) var autoApprovePolicy = 0
    @Published private(set) var configurationOptions: [AgentConfigOption] = []
    @Published private(set) var configurationUpdating = false
    @Published var draftAttachments: [ChatAttachment] = []
    @Published var attachmentError: String?
    @Published var preparingAttachments = false
    let drafts = AgentSessionDrafts()
    @Published private(set) var todo = SessionTodo()

    private let adapter: any StructuredAgentAdapter
    let providerSessionID: String?
    private let defaults: UserDefaults
    private let environment: [String: String]
    private let eventHandler: @Sendable (ToolEvent) -> Void
    private let todoHandler: @Sendable (UUID, SessionTodo) -> Void
    private let approvalHandler: @MainActor (ToolEvent) -> Void
    private let stateHandler: @MainActor (UUID, StructuredSessionState) -> Void
    let isExternal: Bool
    private let externalActionHandler: (@Sendable (ToolAction) async -> RemoteCommandResult)?
    private var coordinator: StructuredSessionCoordinator?
    private var eventTask: Task<Void, Never>?
    private var timelineFlushTask: Task<Void, Never>?
    private var pendingTimelineEvents: [ToolEvent] = []
    private var autoApprovalAttempts: [String: Task<Bool, Never>] = [:]
    private var observedTurnID: String?
    private var awaitingTurnOutcome = false

    init(
        id: UUID = UUID(),
        directory: URL,
        adapter: any StructuredAgentAdapter,
        providerSessionID: String? = nil,
        defaults: UserDefaults = .standard,
        environment: [String: String] = TerminalEnvironment.make(),
        eventHandler: @escaping @Sendable (ToolEvent) -> Void,
        todoHandler: @escaping @Sendable (UUID, SessionTodo) -> Void = { _, _ in },
        approvalHandler: @escaping @MainActor (ToolEvent) -> Void = { _ in },
        stateHandler: @escaping @MainActor (UUID, StructuredSessionState) -> Void,
        externalActionHandler: (@Sendable (ToolAction) async -> RemoteCommandResult)? = nil
    ) {
        self.id = id
        self.directory = directory
        self.adapter = adapter
        self.providerSessionID = providerSessionID
        self.defaults = defaults
        self.environment = environment
        self.eventHandler = eventHandler
        self.todoHandler = todoHandler
        self.approvalHandler = approvalHandler
        self.stateHandler = stateHandler
        self.externalActionHandler = externalActionHandler
        isExternal = externalActionHandler != nil
        startedAt = RelayDate.now()
    }

    func start() async {
        guard state == .created else { return }
        setState(.starting)
        do {
            let runtime = try await adapter.makeRuntime(configuration: AgentLaunchConfiguration(
                sessionID: id,
                workspaceURL: directory,
                environment: environment
            ))
            supportsSteering = await runtime.descriptor.capabilities.contains(.steering)
            let coordinator = StructuredSessionCoordinator(runtime: runtime)
            self.coordinator = coordinator
            let stream = coordinator.events
            eventTask = Task { [weak self] in
                for await var event in stream {
                    guard !Task.isCancelled, let self else { return }
                    if case .approvalRequested(let request) = event.payload,
                       await self.handleAutomaticApproval(request) { continue }
                    guard !Task.isCancelled else { return }
                    if case .turnStarted = event.payload { event.supportsSteering = self.supportsSteering }
                    self.events.append(event)
                    if self.events.count > Self.eventTrimThreshold {
                        self.events.removeFirst(self.events.count - Self.maximumRetainedEvents)
                    }
                    self.approvalHandler(event)
                    self.eventHandler(event)
                    if case .configurationUpdated(let options) = event.payload {
                        self.configurationOptions = options
                    }
                    if case .userInputResolved(let requestID, _, _) = event.payload {
                        self.drafts.selections[requestID] = nil
                        self.drafts.customAnswers[requestID] = nil
                    }
                    if case .turnCompleted = event.payload {
                        self.autoApprovalAttempts.removeAll()
                        self.drafts.selections.removeAll()
                        self.drafts.customAnswers.removeAll()
                    }
                    self.enqueueTimelineEvent(event)
                    self.observeTodoTurn(event)
                }
            }
            try await coordinator.start(request: AgentSessionRequest(
                sessionID: id,
                workspaceURL: directory,
                providerSessionID: providerSessionID
            ))
            providerReference = await coordinator.snapshot().reference
            await refreshState()
            if var options = try? await coordinator.configurationOptions(), !options.isEmpty {
                let saved = defaults.dictionary(forKey: configurationKey) as? [String: String] ?? [:]
                for id in ["model", "effort"] {
                    guard let value = saved[id],
                          let option = options.first(where: { $0.id == id }),
                          option.currentValue != value,
                          option.choices.contains(where: { $0.value == value }),
                          let restored = try? await coordinator.setConfiguration(id: id, value: value) else { continue }
                    options = restored
                }
                configurationOptions = options
                await coordinator.publishConfiguration(options)
                persistConfiguration(options)
            }
        } catch {
            failureMessage = error.localizedDescription
            eventTask?.cancel()
            eventTask = nil
            timelineFlushTask?.cancel()
            timelineFlushTask = nil
            await coordinator?.stop()
            coordinator = nil
            setState(.failed)
        }
    }

    func supportsImageInput() async -> Bool { await coordinator?.supportsImageInput() ?? false }

    var canStartDirectTurn: Bool {
        state == .ready && !awaitingTurnOutcome && !preparingAttachments && !configurationUpdating
            && todo.pending.isEmpty && todo.running == nil
    }

    func startTurn(_ text: String, attachmentIDs: [String] = [], idempotencyKey: UUID, images: [AgentImage] = []) async -> RemoteCommandResult {
        guard isExternal || canStartDirectTurn || (state == .ready && todo.running?.id == idempotencyKey) else {
            return .rejected("todo_waiting", "当前会话尚未空闲，请等待当前轮次和待办任务。")
        }
        guard !preparingAttachments else { return .rejected("attachment_busy", "正在处理附件") }
        preparingAttachments = true
        defer {
            preparingAttachments = false
            dispatchTodoIfReady()
        }
        if !images.isEmpty, !(await supportsImageInput()) {
            return .rejected("image_input_unsupported", "当前 AI 会话不支持图片输入，请移除截图或切换支持图片的会话。")
        }
        do {
            let attachments = try await AttachmentStore.shared.prepare(sessionID: id, ids: attachmentIDs)
            if !isExternal, state == .ready { awaitingTurnOutcome = true }
            let result = await send(.startTurn(TurnInput(text: text, images: images, attachments: attachments), idempotencyKey: idempotencyKey))
            if !result.succeeded, !isExternal, observedTurnID == nil {
                awaitingTurnOutcome = false
            }
            attachmentError = result.message
            do { try await AttachmentStore.shared.release(sessionID: id, attachments: attachments, used: result.succeeded) }
            catch { attachmentError = "消息提交结果已确认，但附件保留状态未能写入：\(error.localizedDescription)" }
            return result
        } catch {
            let message = (error as? AgentError)?.localizedDescription ?? "附件不存在、已清理或无法读取，请重新添加"
            attachmentError = message
            return .rejected("attachment_failed", message)
        }
    }

    var replyTurnID: String? {
        !isExternal && supportsSteering && state == .running ? activeTurnID : nil
    }

    func replyToTurn(_ text: String, turnID: String) async -> RemoteCommandResult {
        guard replyTurnID == turnID else {
            return .rejected("turn_unavailable", "当前任务已结束或暂时无法接收回复")
        }
        return await send(.steer(text: text, turnID: turnID))
    }

    var canUpdateTodo: Bool {
        !isExternal && [.ready, .running, .awaitingApproval, .awaitingUserInput].contains(state)
    }

    func updateTodo(_ update: TodoUpdate, commandID: UUID = UUID()) -> RemoteCommandResult {
        guard canUpdateTodo else {
            return .rejected("todo_unavailable", "当前会话无法修改待办。")
        }
        switch update {
        case .add(let text):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.unicodeScalars.count <= 65536 else {
                return .rejected("todo_invalid", "请输入任务内容，最多 65,536 个字符。")
            }
            guard todo.pending.count < 12 else {
                return .rejected("todo_full", "待办已满，最多保留 12 条等待任务。")
            }
            updateTodoState { $0.pending.append(.init(id: commandID, text: text)) }
        case .remove(let itemID):
            guard todo.pending.contains(where: { $0.id == itemID }) else {
                return .rejected("todo_missing", "任务已开始或已移除。")
            }
            updateTodoState { $0.pending.removeAll { $0.id == itemID } }
        }
        dispatchTodoIfReady()
        return .completed
    }

    private func updateTodoState(_ update: (inout SessionTodo) -> Void) {
        var snapshot = todo
        update(&snapshot)
        snapshot.revision += 1
        todo = snapshot
        todoHandler(id, snapshot)
    }

    private func observeTodoTurn(_ event: ToolEvent) {
        switch event.payload {
        case .turnStarted(let turnID):
            observedTurnID = turnID
            awaitingTurnOutcome = true
        case .turnCompleted(let turnID, _) where awaitingTurnOutcome && (observedTurnID == nil || observedTurnID == turnID):
            finishTodoTurn()
        case .failed:
            finishTodoTurn()
        default: break
        }
    }

    private func finishTodoTurn() {
        observedTurnID = nil
        awaitingTurnOutcome = false
        if todo.running != nil { updateTodoState { $0.running = nil } }
    }

    private func dispatchTodoIfReady() {
        guard state == .ready, !awaitingTurnOutcome, !preparingAttachments, !configurationUpdating,
              todo.running == nil, let next = todo.pending.first else { return }
        updateTodoState {
            $0.pending.removeFirst()
            $0.running = next
        }
        Task { [weak self] in
            guard let self, self.todo.running?.id == next.id else { return }
            let result = await self.startTurn(next.text, idempotencyKey: next.id)
            if !result.succeeded, self.todo.running?.id == next.id, self.observedTurnID == nil {
                self.finishTodoTurn()
                self.dispatchTodoIfReady()
            }
        }
    }

    func addAttachments(_ urls: [URL]) async {
        guard !isExternal, !preparingAttachments else { return }
        preparingAttachments = true
        defer { preparingAttachments = false }
        attachmentError = nil
        do { try await AttachmentStore.shared.bind(sessionID: id, workspace: directory) }
        catch { attachmentError = error.localizedDescription; return }
        for url in urls {
            guard draftAttachments.count < 8 else { attachmentError = "每条消息最多 8 个附件"; break }
            do { draftAttachments.append(try await AttachmentStore.shared.importFile(sessionID: id, source: url)) }
            catch { attachmentError = error.localizedDescription }
        }
    }

    func pasteImage(_ data: Data) async {
        guard !isExternal, !preparingAttachments, draftAttachments.count < 8 else { return }
        preparingAttachments = true
        defer { preparingAttachments = false }
        do {
            try await AttachmentStore.shared.bind(sessionID: id, workspace: directory)
            draftAttachments.append(try await AttachmentStore.shared.importData(sessionID: id,
                name: "粘贴图片.png", mime: "image/png", data: data))
        } catch { attachmentError = error.localizedDescription }
    }

    func removeAttachment(_ attachment: ChatAttachment) {
        guard !preparingAttachments else { return }
        draftAttachments.removeAll { $0.id == attachment.id }
        if let attachmentID = UUID(uuidString: attachment.id) {
            Task { try? await AttachmentStore.shared.removeDraft(sessionID: id, id: attachmentID) }
        }
    }

    func interrupt(expectedTurnID: String? = nil) async -> RemoteCommandResult {
        await send(.interrupt, expectedTurnID: expectedTurnID)
    }

    func resolveApproval(
        approvalID: String,
        turnID: String,
        decision: ApprovalDecision
    ) async -> RemoteCommandResult {
        await send(.resolveApproval(ApprovalResolution(
            approvalID: approvalID,
            turnID: turnID,
            decision: decision
        )))
    }

    func resolveUserInput(
        requestID: String,
        turnID: String,
        answers: [String: [String]]
    ) async -> RemoteCommandResult {
        await send(.resolveUserInput(UserInputResolution(
            requestID: requestID,
            turnID: turnID,
            answers: answers
        )))
    }

    func setAutoApprovePolicy(_ policy: Int) {
        guard !isExternal, autoApprovePolicy != policy else { return }
        autoApprovePolicy = policy
        if policy != 0 { schedulePendingAutoApprovals() }
    }

    func setConfiguration(id: String, value: String) async -> RemoteCommandResult {
        guard !isExternal else { return .rejected("external_session", "外部会话配置在创建时固定") }
        guard let coordinator else {
            return .rejected("agent_not_ready", "The structured Agent is not ready.")
        }
        guard !configurationUpdating, todo.running == nil else {
            return .rejected("agent_config_busy", "A session configuration change is already in progress.")
        }
        configurationUpdating = true
        defer {
            configurationUpdating = false
            dispatchTodoIfReady()
        }
        do {
            let options = try await coordinator.setConfiguration(id: id, value: value)
            await coordinator.publishConfiguration(options)
            persistConfiguration(options)
            return .completed
        } catch {
            return .rejected("agent_config_failed", error.localizedDescription)
        }
    }

    func stop() async {
        eventTask?.cancel()
        eventTask = nil
        for attempt in autoApprovalAttempts.values { attempt.cancel() }
        autoApprovalAttempts.removeAll()
        timelineFlushTask?.cancel()
        timelineFlushTask = nil
        flushTimelineEvents()
        await coordinator?.stop()
        coordinator = nil
        setState(.finished)
    }

    private func send(_ action: ToolAction, expectedTurnID: String? = nil) async -> RemoteCommandResult {
        if let externalActionHandler { return await externalActionHandler(action) }
        guard let coordinator else {
            return .rejected("agent_not_ready", "The structured Agent is not ready.")
        }
        do {
            try await coordinator.send(action, expectedTurnID: expectedTurnID)
            await refreshState()
            return .completed
        } catch {
            await refreshState()
            return .rejected("agent_action_failed", error.localizedDescription)
        }
    }

    private func refreshState() async {
        guard let coordinator else { return }
        let snapshot = await coordinator.snapshot()
        if activeTurnID != snapshot.activeTurnID { activeTurnID = snapshot.activeTurnID }
        setState(snapshot.state)
        dispatchTodoIfReady()
    }

    private var configurationKey: String {
        "agentConfiguration.\(adapter.providerID.rawValue)"
    }

    func observeExternal(_ event: ToolEvent) {
        events.append(event)
        if events.count > Self.eventTrimThreshold { events.removeFirst(events.count - Self.maximumRetainedEvents) }
        if case .approvalRequested = event.payload, isExternal {
            // AIRuntimeManager resolves external approvals; avoid duplicate UI requests.
        } else {
            approvalHandler(event)
        }
        enqueueTimelineEvent(event)
        switch event.payload {
        case .sessionStarted: setState(.ready)
        case .turnStarted: setState(.running)
        case .approvalRequested: setState(.awaitingApproval)
        case .approvalResolved: setState(.running)
        case .userInputRequested: setState(.awaitingUserInput)
        case .turnCompleted: setState(.ready)
        case .failed: setState(.failed)
        default: break
        }
    }

    private func persistConfiguration(_ options: [AgentConfigOption]) {
        let values = Dictionary(uniqueKeysWithValues: options.compactMap { option -> (String, String)? in
            guard (option.id == "model" || option.id == "effort"),
                  !option.currentValue.isEmpty,
                  option.choices.contains(where: { $0.value == option.currentValue }) else { return nil }
            return (option.id, option.currentValue)
        })
        if !values.isEmpty { defaults.set(values, forKey: configurationKey) }
    }

    private func setState(_ value: StructuredSessionState) {
        guard state != value else { return }
        state = value
        stateHandler(id, value)
    }

    private func enqueueTimelineEvent(_ event: ToolEvent) {
        pendingTimelineEvents.append(event)
        guard timelineFlushTask == nil else { return }
        timelineFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(33))
            guard !Task.isCancelled, let self else { return }
            self.timelineFlushTask = nil
            self.flushTimelineEvents()
            await self.refreshState()
        }
    }

    private func schedulePendingAutoApprovals() {
        Task { [weak self] in
            guard let self, let coordinator = self.coordinator else { return }
            for request in await coordinator.outstandingApprovals() {
                _ = await self.handleAutomaticApproval(request)
            }
        }
    }

    // Keep auto-handled requests out of both the local inbox and the replayable relay stream.
    private func handleAutomaticApproval(_ request: ApprovalRequest) async -> Bool {
        if let attempt = autoApprovalAttempts[request.approvalID] { return await attempt.value }
        guard AutoApprovalPolicy.allows(request, policy: autoApprovePolicy) else { return false }
        let attempt = Task { [weak self] in
            guard !Task.isCancelled, let self else { return true }
            guard AutoApprovalPolicy.allows(request, policy: self.autoApprovePolicy) else {
                self.autoApprovalAttempts[request.approvalID] = nil
                return false
            }
            let result = await self.resolveApproval(approvalID: request.approvalID, turnID: request.turnID, decision: .allowOnce)
            if result.succeeded { return true }
            guard let coordinator = self.coordinator else { return true }
            return !(await coordinator.outstandingApprovals()).contains {
                $0.approvalID == request.approvalID && $0.turnID == request.turnID && $0.expiresAt > Date()
            }
        }
        autoApprovalAttempts[request.approvalID] = attempt
        return await attempt.value
    }

    private func flushTimelineEvents() {
        guard !pendingTimelineEvents.isEmpty else { return }
        var projected = timeline
        AgentTimelineProjector.applyBatch(pendingTimelineEvents, to: &projected)
        pendingTimelineEvents.removeAll(keepingCapacity: true)
        transcript.items = Self.trimTimeline(projected)
    }

    private static func trimTimeline(_ items: [AgentTimelineItem]) -> [AgentTimelineItem] {
        var removeCount = max(0, items.count - maximumTimelineItems)
        guard removeCount > 0 else { return items }
        return items.filter { item in
            if removeCount > 0 && !item.requiresUserAction {
                removeCount -= 1
                return false
            }
            return true
        }
    }
}

private extension AgentTimelineItem {
    var requiresUserAction: Bool {
        switch self {
        case .approval(let value): value.decision == nil
        case .userInput(let value): value.answers == nil
        default: false
        }
    }
}
