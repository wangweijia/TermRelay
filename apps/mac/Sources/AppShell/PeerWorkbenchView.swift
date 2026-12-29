import SwiftUI
import UniformTypeIdentifiers

struct PeerWorkbenchView: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var workbench: PeerWorkbench
    let openGit: () -> Void
    let createSession: () -> Void
    let isGitOpen: Bool
    let isVisible: Bool
    @State private var confirmDiscard = false
    @State private var filePreview: FilePreviewTarget?
    @State private var project: LocalProject?

    private struct LocalProject: Identifiable {
        let id = UUID()
        let root: URL
        let grant: PeerGrant
    }

    private struct FilePreviewTarget: Identifiable {
        let id = UUID()
        let file: PeerFileLink
        let grantID: String
        let sessionID: UUID
    }

    private var selectedGrant: PeerGrant? {
        app.outgoingPeerGrants.first { $0.id == workbench.grantID }
    }

    var body: some View {
        VStack(spacing: 0) {
            SessionHeader(
                title: workbench.sessions.first { $0.id == workbench.selectedSession }?.name
                    ?? selectedGrant?.host.name ?? "远端会话",
                directory: [selectedGrant?.host.name, selectedGrant?.workspaceName].compactMap { $0 }.joined(separator: " · "),
                mode: workbench.isTerminalSelected ? "PTY" : (workbench.conversation == nil ? "P2P" : "ACP"),
                status: workbench.terminal.map { .terminal($0.state) }
                    ?? workbench.conversation?.displayStatus ?? connectionStatus
            ) {
                if let conversation = workbench.conversation, let todo = conversation.todo {
                    SessionTodoControl(todo: todo, state: conversation.structuredState ?? .ready,
                                       canRemove: workbench.canOperate && conversation.canUpdateTodo) { itemID in
                        submit(.init(type: "todo.remove", sessionId: conversation.sessionId,
                                     commandId: UUID(), value: itemID.uuidString))
                        return nil
                    }
                }
                if let grant = selectedGrant, workbench.connection == .direct,
                   workbench.workspaceFeatures?.projectCopilot == true,
                   workbench.workspaceFeatures?.launchTools.contains(BuiltInTool.copilot.rawValue) == true {
                    Button {
                        let panel = NSOpenPanel()
                        panel.title = "选择由远端 Copilot 开发的本机项目"
                        panel.prompt = "打开本机项目"
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.directoryURL = app.workingDirectory
                        if panel.runModal() == .OK, let url = panel.url {
                            project = LocalProject(root: url, grant: grant)
                        }
                    } label: {
                        Label("本机项目", systemImage: "folder.badge.gearshape")
                    }
                    .help("用远端 Copilot 开发本机项目")
                }
                Button(action: openGit) {
                    Label("Git", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .disabled(workbench.connection != .direct || workbench.workspaceFeatures == nil)
                if let sessionID = workbench.selectedSession {
                    if workbench.isTerminalSelected {
                        Button {
                            workbench.sendTerminalInput(PeerTerminalInput(sessionId: sessionID, bytes: Data([3])))
                        } label: {
                            Label("中断", systemImage: "stop.circle")
                        }
                        .disabled(workbench.terminal == nil)
                    }
                    Button("停止", role: .destructive) {
                        submit(.init(type: "session.stop", sessionId: sessionID, commandId: UUID()))
                    }
                    .disabled(!workbench.canOperate || workbench.workspaceFeatures == nil
                              || [StructuredSessionState.finished, .failed].contains(workbench.conversation?.structuredState ?? .ready))
                    if workbench.isTerminalSelected, workbench.selectedSummary?.toolKey == BuiltInTool.shell.rawValue {
                        Button {
                            submit(.init(type: "terminal.probe", sessionId: sessionID, commandId: UUID()))
                        } label: {
                            Label("终端显示探针", systemImage: "testtube.2")
                        }
                        .labelStyle(.iconOnly)
                        .disabled(!workbench.canOperate || workbench.terminal?.state != .running)
                    }
                }
                Button {
                    if workbench.connection == .disconnected, let selectedGrant {
                        Task { await workbench.connect(selectedGrant.id, using: app) }
                    } else if workbench.connection != .disconnected {
                        Task { await workbench.disconnect(using: app) }
                    }
                } label: {
                    Image(systemName: workbench.connection == .disconnected ? "link" : "xmark.circle")
                        .frame(width: 18)
                }
                .disabled(workbench.connection == .disconnected && selectedGrant == nil)
                .help(workbench.connection == .disconnected ? "重新连接" : "断开直连")
                .accessibilityLabel(workbench.connection == .disconnected ? "重新连接" : "断开直连")
            }

            Group {
                if let terminal = workbench.terminal {
                    PeerTerminalPane(screen: terminal, send: workbench.sendTerminalInput)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay { RoundedRectangle(cornerRadius: 10).stroke(.separator, lineWidth: 1) }
                        .padding(14)
                        .id(terminal.sessionID)
                } else if let conversation = workbench.conversation {
                    conversationView(conversation)
                        .id(conversation.sessionId)
                } else if workbench.connection == .direct {
                    ContentUnavailableView {
                        Label(workbench.sessions.isEmpty ? "暂无远端会话" : "选择一个远端会话",
                              systemImage: "bubble.left.and.bubble.right")
                    } actions: {
                        Button("新建会话", action: createSession).disabled(workbench.hasPendingCommand)
                    }
                } else {
                    ContentUnavailableView {
                        Label(connectionStatus.label, systemImage: "link")
                    } description: {
                        Text("从侧栏选择一台 Mac 或工作区。")
                    } actions: {
                        Button("新建会话", action: createSession).disabled(workbench.hasPendingCommand)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) { operationNotice }
            .allowsHitTesting(!isGitOpen)
            .disabled(isGitOpen)
            .accessibilityHidden(isGitOpen)
            .overlay {
                if isGitOpen, let grant = selectedGrant {
                    WorkspaceGitView(directoryLabel: grant.workspaceName, run: { action, root in
                        try await workbench.runGit(action, root: root, grantID: grant.id, sessionID: workbench.selectedSession)
                    }, close: openGit)
                    .background(Color(nsColor: .windowBackgroundColor))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: isVisible) {
            while !Task.isCancelled {
                let interval: Duration = isVisible && workbench.isTerminalSelected ? .milliseconds(80) : .seconds(2)
                do { try await Task.sleep(for: interval) } catch { break }
                await workbench.refresh(using: app)
            }
        }
        .confirmationDialog("清除未知结果的操作记录？", isPresented: $confirmDiscard) {
            Button("清除记录", role: .destructive) { workbench.dismissReceipt() }
        } message: {
            Text("远端可能已经执行该操作。清除后将无法从此窗口查询原回执。")
        }
        .sheet(item: $project) { target in
            PeerCopilotView(workbench: workbench, grant: target.grant, root: target.root)
        }
        .sheet(item: $filePreview) { target in
            PeerFilePreviewView(file: target.file) {
                try await workbench.previewFile(target.file.path, grantID: target.grantID, sessionID: target.sessionID)
            }
        }
    }

    @ViewBuilder private var operationNotice: some View {
        if let message = workbench.message {
            HStack {
                Text(message).font(.callout).lineLimit(2).textSelection(.enabled).help(message)
                Spacer(minLength: 0)
                if workbench.canCheck {
                    Button("查询原操作") { Task { await workbench.check(using: app) } }
                }
                if workbench.canDismissReceipt {
                    Button("清除记录…") { confirmDiscard = true }
                }
            }
            .padding(8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .frame(maxWidth: 415)
            .padding(12)
        }
    }

    private var connectionStatus: SessionDisplayStatus {
        switch workbench.connection {
        case .connecting: .init(label: "连接中", color: .orange)
        case .direct: .init(label: "已连接", color: .green)
        case .disconnected: .init(label: "未连接", color: .secondary)
        }
    }

    private func conversationView(_ conversation: PeerConversation) -> some View {
        let readingHistory = conversation.readingHistory == true
        let latestItem = conversation.timeline?.last ?? conversation.messages.last.map { .message(messageState($0)) }
        return VStack(spacing: 0) {
            AgentTranscript(sessionID: conversation.sessionId, isRunning: conversation.running,
                            latestItem: readingHistory ? nil : latestItem,
                            hasNewerPage: readingHistory,
                            onJumpToEnd: {
                                if readingHistory {
                                    Task { await workbench.showHistory(.latest, using: app) }
                                }
                            }, measuresPageBeforeJump: true) {
                if let timeline = conversation.timeline {
                    if conversation.olderCursor != nil {
                        Button("显示更早消息") { Task { await workbench.showHistory(.older, using: app) } }
                    }
                    ForEach(timeline) { item in
                        AgentTimelineRow(item: item, sessionID: conversation.sessionId, allowsFileLinks: false,
                                         loadAttachment: { attachment in
                            guard let grant = selectedGrant else { return (false, nil) }
                            return await workbench.attachmentThumbnail(attachment, workspace: grant, sessionID: conversation.sessionId)
                        }) { input in
                            AgentUserInputCard(
                                value: input,
                                selected: Binding(get: { workbench.answers.selections[input.id] ?? [:] },
                                                  set: { workbench.answers.selections[input.id] = $0 }),
                                custom: Binding(get: { workbench.answers.customAnswers[input.id] ?? [:] },
                                                set: { workbench.answers.customAnswers[input.id] = $0 }),
                                enabled: workbench.canOperate
                            ) { answers in
                                await workbench.sendAndWait(.init(type: "userInput.resolve", sessionId: conversation.sessionId,
                                                                 commandId: UUID(), turnId: input.request.turnID,
                                                                 userInputID: input.id, answers: answers), using: app)
                            }
                        }
                    }
                    if readingHistory {
                        Button("显示较新消息") { Task { await workbench.showHistory(.newer, using: app) } }
                    }
                } else {
                    ForEach(conversation.messages) { item in
                        AgentMessageBubble(message: messageState(item), sessionID: conversation.sessionId, allowsFileLinks: false)
                    }
                }
            }
            .environment(\.openPeerFileLink, { file in
                guard let grantID = workbench.grantID else { return }
                filePreview = FilePreviewTarget(file: file, grantID: grantID, sessionID: conversation.sessionId)
            })
            .overlay(alignment: .topTrailing) { approvalPanel(for: conversation) }

            PeerComposer(workbench: workbench, conversation: conversation, selectedGrant: selectedGrant, submit: submit)
        }
    }

    private func messageState(_ item: PeerConversation.Message) -> AgentMessageViewState {
        AgentMessageViewState(id: item.id, role: item.role == "user" ? .user : .assistant,
                              text: item.text, isStreaming: false, sourceID: item.id, turnID: nil)
    }

    private struct PeerComposer: View {
        @EnvironmentObject private var app: AppModel
        @ObservedObject var workbench: PeerWorkbench
        let conversation: PeerConversation
        let selectedGrant: PeerGrant?
        let submit: (PeerCommandRequest) -> Void

        var body: some View {
            let draftRequest = promptRequest(sessionID: conversation.sessionId)
            let tooLong = !draftRequest.promptFits
            let canSend = workbench.canOperate && canSendPrompt(in: conversation) && !tooLong
            let send = {
                guard workbench.canOperate, let current = workbench.conversation, current.sessionId == conversation.sessionId,
                      canSendPrompt(in: current) else { return }
                let request = promptRequest(sessionID: conversation.sessionId)
                guard request.promptFits else { return }
                submit(request)
            }
            AgentComposer(
                sendTitle: conversation.queueOccupied ? "加入待办" : "发送并执行",
                sendHelp: "发送快捷键 \(app.acpSendShortcut.displayName)",
                canSend: canSend,
                canInterrupt: workbench.canOperate && conversation.activeTurnId != nil,
                send: send,
                interrupt: {
                    guard let turnID = conversation.activeTurnId else { return }
                    submit(.init(type: "turn.interrupt", sessionId: conversation.sessionId,
                                 commandId: UUID(), turnId: turnID))
                }
            ) {
                let options = conversation.options.filter { !$0.choices.isEmpty }
                if !options.isEmpty {
                    AgentConfigurationBar {
                        ForEach(options) { option in
                            AgentConfigurationPicker(
                                option: AgentConfigOption(id: option.id, name: option.name, currentValue: option.value,
                                                          choices: option.choices.map { .init(value: $0.value, name: $0.name) }),
                                disabled: !workbench.canOperate || !conversation.ready
                            ) { value in
                                submit(.init(type: "config.set", sessionId: conversation.sessionId,
                                             commandId: UUID(), optionId: option.id, value: value))
                            }
                        }
                    }
                }
                if !workbench.draftAttachments.isEmpty, let grant = selectedGrant {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(workbench.draftAttachments) { attachment in
                                ChatAttachmentCard(attachment: attachment, sessionID: conversation.sessionId,
                                                   loadThumbnail: { _ in await workbench.localAttachmentThumbnail(attachment) }) {
                                    Task { await workbench.removeAttachment(attachment, workspace: grant) }
                                }
                            }
                        }
                    }
                }
                if tooLong {
                    Text("消息超过直连长度上限。请分段发送。")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } input: {
                if workbench.workspaceFeatures != nil, let grant = selectedGrant {
                    AgentPromptEditor(
                        text: $workbench.draft, shortcut: app.acpSendShortcut,
                        onFiles: { urls in Task { await workbench.addAttachments(urls, workspace: grant) } },
                        onImage: { data in Task { await workbench.pasteImage(data, workspace: grant) } },
                        send: send
                    )
                    .dropDestination(for: URL.self) { urls, _ in
                        guard !workbench.preparingAttachments else { return false }
                        Task { await workbench.addAttachments(urls, workspace: grant) }
                        return true
                    }
                } else {
                    AgentPromptEditor(text: $workbench.draft, shortcut: app.acpSendShortcut, send: send)
                }
            } settings: {
                HStack(spacing: 8) {
                    if let grant = selectedGrant, workbench.workspaceFeatures != nil {
                        Button {
                            let panel = NSOpenPanel()
                            panel.allowsMultipleSelection = true
                            panel.canChooseDirectories = false
                            panel.allowedContentTypes = [.png, .jpeg, .webP, .pdf, .plainText, UTType(filenameExtension: "md") ?? .plainText]
                            panel.begin { response in
                                guard response == .OK else { return }
                                Task { @MainActor in await workbench.addAttachments(panel.urls, workspace: grant) }
                            }
                        } label: {
                            Label(workbench.preparingAttachments ? "处理附件…" : "附件", systemImage: "paperclip")
                        }
                        .disabled(workbench.preparingAttachments || workbench.draftAttachments.count >= 8)
                    }
                    if let policy = conversation.autoApprovalPolicy {
                        AutoApprovalSettingsButton(policy: policy) { value in
                            submit(.init(type: "approval.policy", sessionId: conversation.sessionId,
                                         commandId: UUID(), value: String(value)))
                        }
                        .disabled(!workbench.canOperate)
                    }
                    if conversation.supportsSteering == true, conversation.running, let turnID = conversation.activeTurnId {
                        let reply = PeerCommandRequest(type: "turn.steer", sessionId: conversation.sessionId,
                                                       commandId: UUID(), text: workbench.draft, turnId: turnID)
                        Button { submit(reply) } label: {
                            Label("回复当前任务", systemImage: "arrowshape.turn.up.left")
                        }
                        .disabled(!canSend || !workbench.draftAttachments.isEmpty || !reply.promptFits)
                        .help("将纯文本直接发给正在运行的任务，不加入待办")
                    }
                }
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
            }
        }

        private func canSendPrompt(in conversation: PeerConversation) -> Bool {
            guard !workbench.preparingAttachments else { return false }
            if !workbench.draftAttachments.isEmpty { return conversation.ready && !conversation.queueOccupied }
            return conversation.canSend && workbench.draft.rangeOfCharacter(from: CharacterSet.whitespacesAndNewlines.inverted) != nil
        }

        private func promptRequest(sessionID: UUID) -> PeerCommandRequest {
            let ids = workbench.draftAttachments.map(\.id)
            let direct = !ids.isEmpty || workbench.conversation?.todo == nil
            return .init(type: direct ? "turn.start" : "todo.add", sessionId: sessionID,
                         commandId: UUID(), text: workbench.draft, attachmentIDs: ids.isEmpty ? nil : ids)
        }
    }

    private func approvalPanel(for conversation: PeerConversation) -> some View {
        AgentApprovalPanel(ids: conversation.approvals.map(\.id)) {
            ForEach(conversation.approvals) { approval in
                AgentCard(title: approval.title, icon: "checkmark.shield") {
                    if let detail = approval.detail {
                        AgentApprovalDetail(text: detail)
                    }
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                        if approval.canDeny {
                            Button("拒绝", role: .destructive) {
                                resolve(approval, decision: "deny", sessionID: conversation.sessionId)
                            }
                            .buttonStyle(.bordered)
                        }
                        if approval.canAllowOnce {
                            Button("允许一次") {
                                resolve(approval, decision: "allowOnce", sessionID: conversation.sessionId)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .disabled(!workbench.canOperate)
                }
            }
        }
        .padding(.top, 8)
        .padding(.trailing, 16)
    }

    private func submit(_ request: PeerCommandRequest) {
        Task { await workbench.send(request, using: app) }
    }

    private func resolve(_ approval: PeerConversation.Approval, decision: String, sessionID: UUID) {
        submit(.init(type: "approval.resolve", sessionId: sessionID, commandId: UUID(),
                     approvalId: approval.id, turnId: approval.turnId, decision: decision))
    }
}

extension PeerConversation {
    var structuredState: StructuredSessionState? { state.flatMap(StructuredSessionState.init(rawValue:)) }

    var canUpdateTodo: Bool {
        guard let structuredState else { return false }
        return [.ready, .running, .awaitingApproval, .awaitingUserInput].contains(structuredState)
    }

    var canSend: Bool { todo == nil ? ready : canUpdateTodo }

    var queueOccupied: Bool {
        guard let todo else { return false }
        return structuredState != .ready || todo.running != nil || !todo.pending.isEmpty
    }

    var displayStatus: SessionDisplayStatus {
        if let structuredState { return .agent(structuredState) }
        if !approvals.isEmpty { return .agent(.awaitingApproval) }
        if activeTurnId != nil { return .agent(.running) }
        return ready ? .agent(.ready) : .init(label: "不可发送", color: .secondary)
    }

    var running: Bool {
        if let structuredState { return structuredState == .running }
        return activeTurnId != nil && approvals.isEmpty
    }
}
