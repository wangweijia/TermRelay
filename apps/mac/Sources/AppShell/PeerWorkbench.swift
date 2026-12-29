import SwiftUI

@MainActor
final class PeerWorkbench: ObservableObject {
    enum Connection { case disconnected, connecting, direct }

    @Published private(set) var connection = Connection.disconnected
    @Published private(set) var grantID: String?
    @Published private(set) var sessions: [PeerSessionSummary] = []
    @Published private var cachedSessions: [String: [PeerSessionSummary]] = [:]
    @Published private(set) var workspaceFeatures: PeerWorkspaceFeatures?
    @Published private(set) var hasLoadedWorkspace = false
    @Published private(set) var conversation: PeerConversation?
    @Published private(set) var terminal: PeerTerminalScreen?
    @Published private(set) var message: String?
    @Published var selectedSession: UUID? {
        didSet { if oldValue != selectedSession { historyCursors.removeAll() } }
    }
    private var historyCursors: [String] = []
    @MainActor @Observable
    fileprivate final class PromptDrafts {
        var text: [DraftKey: String] = [:]
    }
    private let drafts = PromptDrafts()
    let answers = AgentSessionDrafts()
    @Published private var attachmentDrafts: [DraftKey: [ChatAttachment]] = [:]
    @Published private(set) var preparingAttachments = false
    private let attachmentCacheID = UUID()

    fileprivate struct DraftKey: Hashable {
        let grantID: String
        let sessionID: UUID
    }

    var draft: String {
        get {
            guard let grantID, let selectedSession else { return "" }
            return drafts.text[DraftKey(grantID: grantID, sessionID: selectedSession)] ?? ""
        }
        set {
            guard let grantID, let selectedSession else { return }
            drafts.text[DraftKey(grantID: grantID, sessionID: selectedSession)] = newValue.isEmpty ? nil : newValue
        }
    }

    var draftAttachments: [ChatAttachment] {
        guard let grantID, let selectedSession else { return [] }
        return attachmentDrafts[DraftKey(grantID: grantID, sessionID: selectedSession)] ?? []
    }

    func addAttachments(_ urls: [URL], workspace: PeerGrant) async {
        await uploadAttachments(workspace: workspace, count: urls.count) { index in
            try await AttachmentStore.shared.importFile(sessionID: self.attachmentCacheID, source: urls[index])
        }
    }

    func pasteImage(_ data: Data, workspace: PeerGrant) async {
        await uploadAttachments(workspace: workspace, count: 1) { _ in
            try await AttachmentStore.shared.importData(sessionID: self.attachmentCacheID,
                name: "粘贴图片.png", mime: "image/png", data: data)
        }
    }

    private func uploadAttachments(workspace: PeerGrant, count: Int, importFile: (Int) async throws -> ChatAttachment) async {
        guard !preparingAttachments, workspace.id == grantID, workspaceFeatures != nil, connection == .direct,
              let selectedSession, conversation?.sessionId == selectedSession else { return }
        let key = DraftKey(grantID: workspace.id, sessionID: selectedSession)
        preparingAttachments = true
        message = nil
        defer { preparingAttachments = false }
        for index in 0..<count {
            guard attachmentDrafts[key, default: []].count < 8 else { message = "每条消息最多 8 个附件。"; return }
            do {
                let attachment = try await importFile(index)
                guard let id = UUID(uuidString: attachment.id) else { continue }
                do {
                    var offset = 0
                    while offset < attachment.size {
                        let read = AttachmentTransfer(requestId: UUID(), workspaceId: workspace.workspaceId,
                                                      operation: "read", attachmentId: id, offset: offset,
                                                      attachment: nil, data: nil, final: nil)
                        let chunk = await AttachmentStore.shared.transfer(sessionID: attachmentCacheID, request: read)
                        guard let data = chunk.data.flatMap({ Data(base64Encoded: $0) }), !data.isEmpty else {
                            throw PeerOperationError.rejected(chunk.message ?? "无法读取本机附件。")
                        }
                        for index in stride(from: 0, to: data.count, by: 24 * 1_024) {
                            let bytes = Data(data.dropFirst(index).prefix(24 * 1_024))
                            let upload = AttachmentTransfer(requestId: UUID(), workspaceId: workspace.workspaceId, operation: "upload",
                                                            attachmentId: id, offset: offset, attachment: attachment,
                                                            data: bytes.base64EncodedString(), final: offset + bytes.count == attachment.size)
                            _ = try await transfer(upload, grantID: workspace.id, sessionID: selectedSession)
                            offset += bytes.count
                        }
                    }
                    attachmentDrafts[key, default: []].append(attachment)
                } catch {
                    try? await AttachmentStore.shared.removeDraft(sessionID: attachmentCacheID, id: id)
                    let delete = AttachmentTransfer(requestId: UUID(), workspaceId: workspace.workspaceId, operation: "delete",
                                                    attachmentId: id, offset: 0, attachment: nil, data: nil, final: nil)
                    _ = try? await transfer(delete, grantID: workspace.id, sessionID: selectedSession)
                    throw error
                }
            } catch {
                message = error.localizedDescription
                return
            }
        }
    }

    func removeAttachment(_ attachment: ChatAttachment, workspace: PeerGrant) async {
        guard !preparingAttachments, let selectedSession, let id = UUID(uuidString: attachment.id) else { return }
        let key = DraftKey(grantID: workspace.id, sessionID: selectedSession)
        let delete = AttachmentTransfer(requestId: UUID(), workspaceId: workspace.workspaceId, operation: "delete",
                                        attachmentId: id, offset: 0, attachment: nil, data: nil, final: nil)
        do {
            _ = try await transfer(delete, grantID: workspace.id, sessionID: selectedSession)
            attachmentDrafts[key]?.removeAll { $0.id == attachment.id }
            try? await AttachmentStore.shared.removeDraft(sessionID: attachmentCacheID, id: id)
        } catch {
            message = error.localizedDescription
        }
    }

    func localAttachmentThumbnail(_ attachment: ChatAttachment) async -> (available: Bool, data: Data?) {
        guard let id = UUID(uuidString: attachment.id) else { return (false, nil) }
        return await AttachmentStore.shared.thumbnail(sessionID: attachmentCacheID, id: id)
    }

    func attachmentThumbnail(_ attachment: ChatAttachment, workspace: PeerGrant,
                             sessionID: UUID) async -> (available: Bool, data: Data?) {
        guard let id = UUID(uuidString: attachment.id) else { return (false, nil) }
        let read = AttachmentTransfer(requestId: UUID(), workspaceId: workspace.workspaceId, operation: "thumbnail",
                                      attachmentId: id, offset: 0, attachment: nil, data: nil, final: nil)
        guard let result = try? await transfer(read, grantID: workspace.id, sessionID: sessionID) else {
            return (false, nil)
        }
        return (true, result.data.flatMap { Data(base64Encoded: $0) })
    }

    private func transfer(_ request: AttachmentTransfer, grantID: String, sessionID: UUID) async throws -> AttachmentTransferResult {
        let response = try await transport.call(PeerReadRequest(type: "session.attachment", requestId: request.requestId,
                                                               sessionId: sessionID, attachment: request), grantID: grantID)
        guard let result = response.attachmentResult, result.status == "ok" else {
            throw PeerOperationError.rejected(response.attachmentResult?.message ?? "远端附件不可用。")
        }
        return result
    }

    private struct Command {
        let request: PeerCommandRequest
        let grantID: String
        var awaitingUntil: Date?
        var waiter: CheckedContinuation<RemoteCommandResult, Never>?
    }

    @Published private var pending: Command?
    private var pendingRead: (id: UUID, sessionID: UUID?, deadline: Date)?
    private let controllerID = UUID()
    let transport = MacPeerConnection()
    private var connectionGeneration = UUID()
    private var selectAfterList: UUID?
    private var nextListRefresh = Date.distantPast
    private var terminalInputBuffer: [PeerTerminalInput] = []
    private var terminalInputTask: Task<Void, Never>?

    var selectedSummary: PeerSessionSummary? { sessions.first { $0.id == selectedSession } }
    var isTerminalSelected: Bool { selectedSummary?.runtimeMode == .pty }

    func sessions(in grantID: String) -> [PeerSessionSummary] {
        cachedSessions[grantID] ?? []
    }

    func discoverSessions(in grantIDs: [String], using app: AppModel) async {
        let controller = MacPeerConnection()
        let discoveryID = UUID()
        for id in grantIDs {
            guard !Task.isCancelled else { break }
            // The active connection refreshes its own list.
            guard id != grantID || connection == .disconnected else { continue }
            let items = await readSessionList(in: id, using: app, controller: controller, controllerID: discoveryID)
            await app.disconnectPeerWorkspace(controllerID: discoveryID)
            if let items, !Task.isCancelled, app.outgoingPeerGrants.contains(where: { $0.id == id }),
               id != grantID || !hasLoadedWorkspace {
                cachedSessions[id] = items
            }
        }
    }

    private func readSessionList(in grantID: String, using app: AppModel,
                                 controller: MacPeerConnection, controllerID: UUID) async -> [PeerSessionSummary]? {
        let (events, continuation) = AsyncStream<PeerControllerEvent>.makeStream()
        let timeout = Task {
            try? await Task.sleep(for: .seconds(10))
            continuation.finish()
        }
        defer {
            timeout.cancel()
            continuation.finish()
        }

        let request = PeerReadRequest(type: "sessions.list", requestId: UUID(), supportsTerminal: true)
        guard await app.connectPeerWorkspace(grantID, controllerID: controllerID, controller: controller, event: {
            continuation.yield($0)
        }) else { return nil }

        for await event in events {
            switch event {
            case .connected:
                guard await controller.request(request) else { return nil }
            case .read(let response) where response.requestId == request.requestId:
                return response.sessions
            case .closed:
                return nil
            default:
                break
            }
        }
        return nil
    }

    func retainWorkspaceRows(_ allowed: Set<String>) {
        let retained = cachedSessions.filter { allowed.contains($0.key) }
        if retained.count != cachedSessions.count { cachedSessions = retained }
    }

    var hasPendingCommand: Bool { pending != nil }
    var canOperate: Bool { connection == .direct && !hasPendingCommand }
    var canCheck: Bool { connection == .direct && canDismissReceipt && pending?.grantID == grantID }
    var canDismissReceipt: Bool { pending != nil && pending?.awaitingUntil == nil }

    func connect(_ grantID: String, select sessionID: UUID? = nil, using app: AppModel) async {
        if self.grantID == grantID, connection != .disconnected {
            if let sessionID {
                if connection == .direct, sessions.contains(where: { $0.id == sessionID }) {
                    selectedSession = sessionID
                    await selectSession(using: app)
                } else {
                    selectAfterList = sessionID
                }
            }
            return
        }
        let generation = UUID()
        connectionGeneration = generation
        markUnknown()
        connection = .connecting
        self.grantID = grantID
        resetConversation()
        selectAfterList = sessionID
        message = nil
        let started = await app.connectPeerWorkspace(grantID, controllerID: controllerID, controller: transport) { [weak self, weak app] event in
            Task { @MainActor [weak self, weak app] in
                guard let self, let app, connectionGeneration == generation else { return }
                await self.receive(event, using: app)
            }
        }
        if !started && connectionGeneration == generation {
            connection = .disconnected
            message = "无法启动直连。请确认已登记，且使用 macOS 15 或更新版本的完整 TermRelay App。"
        }
    }

    func disconnect(using app: AppModel) async {
        connectionGeneration = UUID()
        connection = .disconnected
        resetConversation()
        markUnknown()
        await app.disconnectPeerWorkspace(controllerID: controllerID)
    }

    private func resetConversation() {
        sessions = []
        workspaceFeatures = nil
        hasLoadedWorkspace = false
        selectAfterList = nil
        selectedSession = nil
        conversation = nil
        terminal = nil
        nextListRefresh = .distantPast
        pendingRead = nil
        terminalInputTask?.cancel()
        terminalInputTask = nil
        terminalInputBuffer.removeAll()
        answers.selections.removeAll()
        answers.customAnswers.removeAll()
    }

    func refresh(using app: AppModel, list: Bool = false) async {
        if let deadline = pending?.awaitingUntil, deadline <= .now { markUnknown() }
        guard connection == .direct else { return }
        if let pendingRead, pendingRead.deadline > .now { return }
        let sessionID = list || nextListRefresh <= .now ? nil : selectedSession
        if sessionID == nil { nextListRefresh = .now.addingTimeInterval(3) }
        let type = sessionID == nil ? "sessions.list" : (isTerminalSelected ? "terminal.read" : "session.read")
        let request = PeerReadRequest(type: type, requestId: UUID(), sessionId: sessionID,
                                      terminalOffset: isTerminalSelected ? terminal?.offset : nil,
                                      supportsTerminal: true, supportsTimeline: true,
                                      beforeItemID: type == "session.read" ? historyCursors.last : nil)
        pendingRead = (request.requestId, sessionID, .now.addingTimeInterval(8))
        if !(await transport.request(request)), pendingRead?.id == request.requestId {
            pendingRead = nil
            message = "无法读取远端会话"
        }
    }

    enum HistoryDirection { case older, newer, latest }

    func showHistory(_ direction: HistoryDirection, using app: AppModel) async {
        guard let conversation, conversation.sessionId == selectedSession else { return }
        switch direction {
        case .older:
            guard let cursor = conversation.olderCursor, historyCursors.last != cursor else { return }
            historyCursors.append(cursor)
        case .newer: _ = historyCursors.popLast()
        case .latest: historyCursors.removeAll()
        }
        pendingRead = nil
        await refresh(using: app)
    }

    func selectSession(using app: AppModel) async {
        if conversation?.sessionId != selectedSession { conversation = nil }
        if terminal?.sessionID != selectedSession { terminal = nil }
        if pendingRead?.sessionID != selectedSession { pendingRead = nil }
        await refresh(using: app)
    }

    @discardableResult
    func send(_ request: PeerCommandRequest, using app: AppModel,
              waiter: CheckedContinuation<RemoteCommandResult, Never>? = nil) async -> Bool {
        guard canOperate, let grantID else {
            waiter?.resume(returning: .rejected("busy", "当前远端会话不可操作。"))
            return false
        }
        let supported: Bool
        switch request.type {
        case "session.create":
            supported = workspaceFeatures != nil
        case "session.close", "session.stop", "terminal.probe":
            supported = workspaceFeatures != nil && sessions.contains { $0.id == request.sessionId }
        default:
            supported = request.sessionId == selectedSession && request.sessionId == conversation?.sessionId
        }
        guard supported else {
            waiter?.resume(returning: .rejected("unavailable", "该会话或操作已不可用。"))
            return false
        }
        let timeout: TimeInterval = request.type == "session.create" ? 60 : 15
        pending = Command(request: request, grantID: grantID, awaitingUntil: .now.addingTimeInterval(timeout), waiter: waiter)
        message = "等待远端确认…"
        if !(await transport.request(request)), pending?.request.commandId == request.commandId {
            markUnknown()
        }
        return true
    }

    func sendAndWait(_ request: PeerCommandRequest, using app: AppModel) async -> RemoteCommandResult {
        guard let encoded = try? JSONEncoder().encode(request), encoded.count <= peerRequestByteLimit else {
            return .rejected("too_large", "内容超过直连长度上限，请缩短后提交。")
        }
        return await withCheckedContinuation { continuation in
            Task { await send(request, using: app, waiter: continuation) }
        }
    }

    func createSession(_ launch: PeerSessionLaunch, grantID: String, using app: AppModel) async -> RemoteCommandResult {
        guard self.grantID == grantID, workspaceFeatures?.launchTools.contains(launch.toolKey) == true else {
            return .rejected("unavailable", "远端工作区或所选工具当前不可用。")
        }
        return await sendAndWait(.init(type: "session.create", sessionId: UUID(), commandId: UUID(), launch: launch), using: app)
    }

    func closeSession(_ sessionID: UUID, using app: AppModel) async {
        await send(.init(type: "session.close", sessionId: sessionID, commandId: UUID()), using: app)
    }

    func runGit(_ action: WorkspaceGitAction, root: URL?, grantID: String, sessionID: UUID?) async throws -> WorkspaceGitOutput {
        guard self.grantID == grantID, connection == .direct, workspaceFeatures != nil else { throw PeerOperationError.disconnected }
        return try await transport.runGit(PeerGitOperation(action: action, expectedRoot: root), grantID: grantID, sessionID: sessionID)
    }

    func shortcuts(_ request: PeerShortcutRequest, grantID: String) async throws -> [PeerShortcutSummary] {
        guard self.grantID == grantID, workspaceFeatures != nil else { throw PeerOperationError.disconnected }
        let result = try await transport.call(PeerReadRequest(type: "workspace.shortcuts", requestId: UUID(),
                                                             shortcut: request), grantID: grantID)
        return result.shortcuts ?? []
    }

    func subdirectories(_ path: String?, grantID: String) async throws -> [String] {
        guard self.grantID == grantID, workspaceFeatures != nil else { throw PeerOperationError.disconnected }
        let response = try await transport.call(PeerReadRequest(type: "workspace.directories", requestId: UUID(),
                                                               subdirectory: path), grantID: grantID)
        return response.subdirectories ?? []
    }

    func previewFile(_ path: String, grantID: String, sessionID: UUID) async throws -> FilePreviewResult {
        guard self.grantID == grantID, connection == .direct, selectedSession == sessionID else {
            throw PeerOperationError.disconnected
        }
        guard workspaceFeatures?.filePreview == true else {
            throw PeerOperationError.rejected("请更新远端 Mac 上的 TermRelay 以使用文件预览。")
        }
        let request = PeerReadRequest(type: "session.file.preview", requestId: UUID(), sessionId: sessionID, filePath: path)
        let response = try await transport.call(request, grantID: grantID)
        guard let result = response.filePreview, result.requestId == request.requestId else {
            throw PeerOperationError.rejected("远端 Mac 未返回文件预览。")
        }
        return result
    }

    func sendTerminalInput(_ input: PeerTerminalInput) {
        guard connection == .direct, input.sessionId == selectedSession, terminal?.isFeeding == false else { return }
        guard terminalInputBuffer.count < 64 else {
            message = "终端输入缓冲区已满。请减小粘贴内容。"
            return
        }
        terminalInputBuffer.append(input)
        guard terminalInputTask == nil else { return }
        terminalInputTask = Task { [weak self] in
            while let self, !Task.isCancelled, !terminalInputBuffer.isEmpty {
                let input = terminalInputBuffer.removeFirst()
                guard input.sessionId == selectedSession else { continue }
                if !(await transport.request(input)), !Task.isCancelled { message = "远端终端未接收输入。" }
            }
            if !Task.isCancelled { self?.terminalInputTask = nil }
        }
    }

    func check(using app: AppModel) async {
        guard canCheck, let request = pending?.request else { return }
        pending?.awaitingUntil = .now.addingTimeInterval(15)
        message = "正在查询原操作…"
        if !(await transport.request(PeerCommandRequest(type: "turn.status", sessionId: request.sessionId,
                                                          commandId: request.commandId))),
           pending?.request.commandId == request.commandId {
            markUnknown()
        }
    }

    func dismissReceipt() {
        guard canDismissReceipt else { return }
        pending = nil
        message = nil
    }

    private func markUnknown() {
        guard pending != nil else { return }
        pending?.awaitingUntil = nil
        let waiter = pending?.waiter
        pending?.waiter = nil
        waiter?.resume(returning: .rejected("unknown", "操作结果未知，请在远端工作区查询原操作。"))
        message = "操作结果未知。可在同一远端工作区查询原操作。"
    }

    private func receive(_ event: PeerControllerEvent, using app: AppModel) async {
        switch event {
        case .connected:
            connection = .direct
            message = canDismissReceipt ? "上一条操作结果未知" : nil
            await refresh(using: app, list: true)
        case .closed:
            connection = .disconnected
            resetConversation()
            message = "直连已关闭。请检查远端 Mac 和两端网络。"
            markUnknown()
        case .read(let response):
            guard let request = pendingRead, response.requestId == request.id else { return }
            pendingRead = nil
            if let items = response.sessions {
                if sessions != items { sessions = items }
                if let grantID, cachedSessions[grantID] != items { cachedSessions[grantID] = items }
                workspaceFeatures = response.workspaceFeatures
                hasLoadedWorkspace = true
                if let id = selectAfterList {
                    selectAfterList = nil
                    selectedSession = items.contains(where: { $0.id == id }) ? id : nil
                    if conversation?.sessionId != id { conversation = nil }
                    if selectedSession == nil { message = "该会话已关闭或不在当前工作区内。" }
                } else if !items.contains(where: { $0.id == selectedSession }) {
                    selectedSession = items.first?.id
                    conversation = nil
                }
                if terminal?.sessionID != selectedSession { terminal = nil }
                if selectedSession != nil { await refresh(using: app) }
            } else if let page = response.terminal, let sessionID = request.sessionID, sessionID == selectedSession {
                let screen = terminal ?? PeerTerminalScreen(sessionID: sessionID)
                screen.apply(page)
                if terminal == nil { terminal = screen }
            } else if let snapshot = response.conversation, snapshot.sessionId == selectedSession {
                if snapshot.readingHistory != true { historyCursors.removeAll() }
                conversation = snapshot
            } else if let error = response.error {
                message = error
                if request.sessionID == selectedSession {
                    conversation = nil
                    terminal = nil
                    selectedSession = nil
                }
            }
        case .acknowledgement(let acknowledgement):
            guard let pending, pending.grantID == grantID,
                  UUID(uuidString: acknowledgement.commandId) == pending.request.commandId,
                  UUID(uuidString: acknowledgement.sessionId) == pending.request.sessionId else { return }
            let request = pending.request
            switch acknowledgement.status {
            case "completed":
                let key = DraftKey(grantID: pending.grantID, sessionID: request.sessionId)
                if ["turn.start", "turn.steer", "todo.add"].contains(request.type), request.text == drafts.text[key] { drafts.text[key] = nil }
                if let ids = request.attachmentIDs {
                    attachmentDrafts[key]?.removeAll { ids.contains($0.id) }
                    Task { [attachmentCacheID] in
                        for id in ids.compactMap(UUID.init(uuidString:)) {
                            try? await AttachmentStore.shared.removeDraft(sessionID: attachmentCacheID, id: id)
                        }
                    }
                }
                message = nil
                self.pending = nil
                pending.waiter?.resume(returning: .completed)
                if request.type == "session.create" { selectAfterList = request.sessionId }
                let listChanged = request.type == "session.create" || request.type == "session.close"
                if listChanged { pendingRead = nil }
                await refresh(using: app, list: listChanged)
            case "rejected":
                self.pending = nil
                message = acknowledgement.message ?? "远端拒绝该操作"
                pending.waiter?.resume(returning: .rejected("rejected", acknowledgement.message ?? "远端拒绝该操作"))
            default:
                markUnknown()
            }
        }
    }
}
