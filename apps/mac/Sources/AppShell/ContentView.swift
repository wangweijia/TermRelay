import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var peerWorkbench: PeerWorkbench
    @State private var showsRemote = false
    @State private var selectedSessionID: UUID?
    @State private var sidebarTab: SessionSidebarTab = .active
    @State private var isPresentingNewSession = false
    @State private var isPresentingQuickActions = false
    @State private var gitTarget: GitTarget?
    @State private var gitSessionID: UUID?
    @State private var sessionPendingClose: ManagedSession?
    @State private var historyPendingDelete: CopilotHistorySession?
    @State private var purgeHistoryData = false
    @State private var isDeletingHistory = false
    @State private var historyDeleteError: String?

    private struct GitTarget: Identifiable {
        let directory: URL
        var id: URL { directory }
    }

    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                if showsRemote || !appModel.outgoingPeerGrants.isEmpty {
                    PeerDeviceSidebar(workbench: peerWorkbench, showsRemote: $showsRemote)
                    Divider()
                }
                if showsRemote {
                    PeerSessionSidebar(workbench: peerWorkbench)
                } else {
                    SessionSidebar(
                        sessions: visibleSessions,
                        copilotHistory: appModel.copilotHistory,
                        terminalSessions: appModel.terminalSessions,
                        structuredSessions: appModel.structuredSessions,
                        selection: $selectedSessionID,
                        tab: $sidebarTab,
                        addAction: { isPresentingNewSession = true },
                        shortcutAction: { isPresentingQuickActions = true },
                        closeAction: requestCloseSession,
                        deleteHistoryAction: { archive in
                            purgeHistoryData = false
                            historyDeleteError = nil
                            historyPendingDelete = archive
                        }
                    )
                }
            }
            .background(Color(nsColor: .controlBackgroundColor))
            .frame(minWidth: 220, idealWidth: 260, maxWidth: 320)

            Group {
                if showsRemote {
                    PeerWorkbenchView(workbench: peerWorkbench)
                } else {
                    sessionDetail
                }
            }
            .frame(minWidth: 580, maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 900, minHeight: 600)
        .toolbar {
            if !showsRemote && selectedTerminalSession == nil && selectedStructuredSession == nil {
                Button {
                    gitTarget = GitTarget(directory: selectedSession?.directory ?? appModel.workingDirectory)
                } label: {
                    Label("项目 Git", systemImage: "point.3.connected.trianglepath.dotted")
                }
            }
        }
        .overlay(alignment: .topTrailing) {
            if !showsRemote {
                ApprovalToastCenter(selectedSessionID: $selectedSessionID)
                    .padding(.top, sessionHeaderHeight + 8)
                    .padding(.trailing, 16)
            }
        }
        .sheet(isPresented: $isPresentingNewSession) {
            NewSessionSheet(
                didCreate: {
                    if let sessionID = appModel.startLocalSession() {
                        selectedSessionID = sessionID
                    }
                },
                didResume: { savedSession in
                    if let sessionID = appModel.startLocalSession(resuming: savedSession) {
                        selectedSessionID = sessionID
                    }
                }
            )
            .environmentObject(appModel)
        }
        .sheet(isPresented: $isPresentingQuickActions) {
            QuickActionManageView()
                .environmentObject(appModel)
        }
        .sheet(item: $gitTarget) { target in
            WorkspaceGitView(directory: target.directory, allowsDirectorySelection: true) { gitTarget = nil }
                .frame(minWidth: 690, idealWidth: 780, minHeight: 430, idealHeight: 530)
                .environmentObject(appModel)
        }
        .sheet(item: $historyPendingDelete) { archive in
            VStack(alignment: .leading, spacing: 16) {
                Text("删除历史会话？").font(.headline)
                Text(archive.displayName)
                Text(archive.id.uuidString)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Toggle("同时永久删除数据库关联数据", isOn: $purgeHistoryData)
                    .disabled(isDeletingHistory)
                Text(purgeHistoryData
                     ? "会话、终端事件、命令和审批记录将无法恢复。"
                     : "仅从 Web 和 Mac 历史列表隐藏；数据库历史数据仍然保留。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let historyDeleteError {
                    Text(historyDeleteError).foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("取消") { historyPendingDelete = nil }
                        .disabled(isDeletingHistory)
                    Button(isDeletingHistory ? "删除中…" : "确认删除", role: .destructive) {
                        isDeletingHistory = true
                        Task {
                            do {
                                try await appModel.deleteCopilotHistory(archive, purge: purgeHistoryData)
                                historyPendingDelete = nil
                            } catch {
                                historyDeleteError = error.localizedDescription
                            }
                            isDeletingHistory = false
                        }
                    }
                    .disabled(isDeletingHistory)
                }
            }
            .padding(24)
            .frame(width: 420)
            .interactiveDismissDisabled(isDeletingHistory)
        }
        .alert(
            "关闭会话？",
            isPresented: Binding(
                get: { sessionPendingClose != nil },
                set: { if !$0 { sessionPendingClose = nil } }
            )
        ) {
            Button("取消", role: .cancel) {
                sessionPendingClose = nil
            }
            Button("关闭", role: .destructive) {
                confirmCloseSession()
            }
        } message: {
            if let sessionPendingClose {
                Text(sessionPendingClose.projectID != nil ? "关闭“\(sessionPendingClose.displayName)”将结束项目会话，调用项目无法再使用该 conversationId。" : "关闭“\(sessionPendingClose.displayName)”将终止其中正在运行的终端进程。")
            }
        }
        .task {
            while !Task.isCancelled {
                await appModel.refreshProjectHistory()
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
            }
        }
        .onAppear {
            selectedSessionID = appModel.sessions.last?.id ?? appModel.copilotHistory.first?.id
            synchronizeSidebarTab()
        }
        .onChange(of: sidebarTab) { _, _ in
            reconcileSidebarSelection()
        }
        .onChange(of: visibleSessions.map(\.id) + appModel.copilotHistory.map(\.id)) { _, _ in
            reconcileSidebarSelection()
        }
        .onChange(of: selectedSessionID) { _, _ in
            gitSessionID = nil
            synchronizeSidebarTab()
        }
    }

    @ViewBuilder
    private var sessionDetail: some View {
        if let session = selectedTerminalSession {
            ActiveSessionView(
                session: session,
                displayName: selectedSession?.displayName ?? session.title,
                isGitOpen: gitSessionID == session.id,
                toggleGit: { toggleGit(for: session.id) }
            )
        } else if let session = selectedStructuredSession {
            StructuredAgentSessionView(
                session: session,
                displayName: selectedSession?.displayName ?? "Agent",
                isGitOpen: gitSessionID == session.id,
                toggleGit: { toggleGit(for: session.id) }
            )
        } else if let id = selectedSessionID, let archive = appModel.projectArchive(id: id) {
            CopilotHistoryView(archive: archive, isProject: true) { false }
        } else if let selectedSession {
            SessionSummaryView(session: selectedSession) {
                isPresentingNewSession = true
            }
        } else if let archive = appModel.copilotHistory.first(where: { $0.id == selectedSessionID }) {
            CopilotHistoryView(archive: archive) {
                if let id = await appModel.importCopilotHistory(archive) {
                    selectedSessionID = id
                    return true
                }
                return false
            }
        } else {
            EmptySessionView {
                isPresentingNewSession = true
            }
        }
    }

    private var selectedTerminalSession: LocalTerminalSession? {
        guard let selectedSessionID else { return nil }
        return appModel.terminalSession(id: selectedSessionID)
    }

    private var selectedSession: ManagedSession? {
        guard let selectedSessionID else { return nil }
        return visibleSessions.first { $0.id == selectedSessionID }
    }

    private var selectedStructuredSession: LocalStructuredAgentSession? {
        guard let selectedSessionID else { return nil }
        return appModel.structuredSession(id: selectedSessionID)
    }

    private var visibleSessions: [ManagedSession] {
        appModel.sessions + appModel.visibleProjectSessions
    }

    private func toggleGit(for sessionID: UUID) {
        gitSessionID = gitSessionID == sessionID ? nil : sessionID
    }

    private func synchronizeSidebarTab() {
        if let tab = SessionSidebarTab.containing(selection: selectedSessionID, sessions: visibleSessions, historyIDs: appModel.copilotHistory.map(\.id)) {
            sidebarTab = tab
        }
    }

    private func reconcileSidebarSelection() {
        selectedSessionID = sidebarTab.selection(current: selectedSessionID, sessions: visibleSessions, historyIDs: appModel.copilotHistory.map(\.id))
    }

    private func requestCloseSession(_ sessionID: UUID) {
        if !appModel.sessions.contains(where: { $0.id == sessionID }),
           let archive = appModel.projectArchive(id: sessionID) {
            guard archive.status == "finished" || archive.status == "failed" else { return }
            purgeHistoryData = false
            historyDeleteError = nil
            historyPendingDelete = archive
        } else {
            sessionPendingClose = appModel.sessions.first { $0.id == sessionID }
        }
    }

    private func confirmCloseSession() {
        guard let sessionID = sessionPendingClose?.id else { return }
        sessionPendingClose = nil
        appModel.closeLocalTerminal(id: sessionID)
        reconcileSidebarSelection()
    }
}

private struct ApprovalToastEntry: Identifiable {
    let session: LocalStructuredAgentSession
    let sessionName: String
    let request: ApprovalRequest

    var id: String { "\(session.id.uuidString):\(request.approvalID)" }
}

private struct ApprovalToastCenter: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var peerWorkbench: PeerWorkbench
    @State private var showsRemote = false
    @Binding var selectedSessionID: UUID?
    @State private var isExpanded = true

    private var entries: [ApprovalToastEntry] {
        appModel.pendingApprovals.bySession.flatMap { sessionID, requests -> [ApprovalToastEntry] in
            guard let session = appModel.structuredSessions[sessionID] else { return [] }
            let name = appModel.sessions.first(where: { $0.id == sessionID })?.displayName ?? "Agent"
            return requests.values.map {
                ApprovalToastEntry(session: session, sessionName: name, request: $0)
            }
        }
        .sorted {
            $0.request.expiresAt == $1.request.expiresAt
                ? $0.id < $1.id
                : $0.request.expiresAt < $1.request.expiresAt
        }
    }

    var body: some View {
        Group {
            if !entries.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        isExpanded.toggle()
                    } label: {
                        HStack {
                            Label("待审批 \(entries.count)", systemImage: "checkmark.shield")
                                .font(.headline)
                            Spacer()
                            Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isExpanded ? "收起待审批消息" : "展开待审批消息")

                    if isExpanded {
                        ScrollView {
                            LazyVStack(spacing: 8) {
                                ForEach(entries) { entry in
                                    AgentApprovalToast(
                                        request: entry.request,
                                        session: entry.session,
                                        sessionName: entry.sessionName,
                                        showSession: { selectedSessionID = entry.session.id }
                                    )
                                    .id(entry.id)
                                }
                            }
                        }
                        .frame(maxHeight: 460)
                    }
                }
                .padding(10)
                .frame(width: 380)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .overlay { RoundedRectangle(cornerRadius: 12).stroke(.separator) }
                .shadow(radius: 12, y: 5)
            }
        }
        .onChange(of: entries.map(\.id)) { old, new in
            if !Set(new).isSubset(of: Set(old)) { isExpanded = true }
        }
    }
}

private struct CopilotHistoryView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var peerWorkbench: PeerWorkbench
    @State private var showsRemote = false
    let archive: CopilotHistorySession
    var isProject = false
    let resume: () async -> Bool
    @State private var error: String?
    @State private var importing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading) {
                    Text(archive.displayName).font(.headline)
                    Text(isProject ? "项目调用 · \(archive.toolKey) · \(archive.status)" : archive.directory?.path ?? "原工作目录未知")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("历史记录 · 无法直接向旧会话发送消息")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(isProject ? "新一轮由项目 API 提交。最多读取最近 1000 条保留事件。" : "最多读取最近 1000 条事件；过期的历史无法恢复。新会话会在第一条消息中参考这些记录。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !isProject { Button("以历史创建新 Copilot 会话") {
                    importing = true
                    Task {
                        let success = await resume()
                        error = success ? nil : appModel.errorMessage
                        importing = false
                    }
                }
                .disabled(importing || archive.directory == nil || appModel.connectionState != .connected) }
            }
            if appModel.historyLoadingID == archive.id || importing {
                ProgressView()
            }
            if let error { Text(error).foregroundStyle(.red) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(Array((appModel.historyMessages[archive.id] ?? []).enumerated()), id: \.offset) { _, message in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(message.role).font(.caption.bold()).foregroundStyle(.secondary)
                            if isProject && [archive.toolKey, "思考", "计划"].contains(message.role) {
                                AgentMarkdownView(text: message.text)
                            } else {
                                AgentMarkdownView(text: message.text, markdown: false)
                            }
                            ForEach(message.attachments) { attachment in
                                ChatAttachmentCard(attachment: attachment, sessionID: archive.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.agentLinkDirectory, archive.directory)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: archive.id) {
            repeat {
                do { _ = try await appModel.loadCopilotHistory(archive); self.error = nil }
                catch { self.error = error.localizedDescription }
                guard isProject, archive.status != "finished", archive.status != "failed" else { break }
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
            } while !Task.isCancelled
        }
    }
}

private struct StructuredAgentSessionView: View {
    private static let timelineBottomID = "structured-agent-timeline-bottom"

    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var peerWorkbench: PeerWorkbench
    @State private var showsRemote = false
    @ObservedObject var session: LocalStructuredAgentSession
    let displayName: String
    let isGitOpen: Bool
    let toggleGit: () -> Void
    @State private var configurationError: String?
    @State private var textInteraction = AgentTextInteraction()

    var body: some View {
        VStack(spacing: 0) {
            SessionHeader(
                title: displayName, directory: session.directory.path, mode: "ACP", status: .agent(session.state)
            ) {
                if !session.isExternal {
                    SessionTodoButton(session: session)
                        .id(session.id)
                }
                Button(action: toggleGit) {
                    Label("Git", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .accessibilityValue(isGitOpen ? "已打开" : "已关闭")
                if !session.isExternal {
                    PreviewSharingButton(sharing: appModel.previewSharing, session: session, displayName: displayName)
                        .labelStyle(.iconOnly)
                }
                Button("停止", role: .destructive) { appModel.stopLocalTerminal(id: session.id) }
                    .disabled([.finished, .failed].contains(session.state))
            }

            conversation
                .modifier(SessionGitOverlay(directory: session.directory, isOpen: isGitOpen, close: toggleGit))
        }
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            if let failure = session.failureMessage {
                Label(failure, systemImage: "xmark.octagon")
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(visibleTimeline) { item in
                                AgentTimelineRow(item: item, session: session)
                                    .id(item.id)
                            }
                            if session.state == .running {
                                AgentTurnLoadingBubble()
                                    .id("turn-loading-bubble")
                            }
                        }
                        // The scroll target must stay attached when lazy rows are recycled.
                        AgentTranscriptBottomMarker().frame(height: 1).id(Self.timelineBottomID)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
                    .background {
                        AgentTranscriptScrollObserver(sessionID: session.id, interaction: textInteraction) {
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) {
                                proxy.scrollTo(Self.timelineBottomID, anchor: .bottom)
                            }
                        }
                    }
                }
                .environment(\.agentTextInteraction, textInteraction)
                .environment(\.agentLinkDirectory, session.directory)
                .id(session.id)
            }
            .background(Color(nsColor: .textBackgroundColor))

            VStack(alignment: .trailing, spacing: 10) {
                if !session.configurationOptions.isEmpty {
                    HStack(spacing: 12) {
                        ForEach(session.configurationOptions, id: \.id) { option in
                            if option.choices.isEmpty && option.id == "model" {
                                TextField("模型 ID", text: $session.manualModelDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .frame(maxWidth: 220)
                                Button("切换模型") { submitManualModel() }
                                    .disabled(!session.canStartDirectTurn || !validManualModel)
                            } else if !option.choices.isEmpty {
                                Picker(option.name, selection: Binding(
                                    get: { option.currentValue },
                                    set: { value in
                                        Task {
                                            let result = await session.setConfiguration(id: option.id, value: value)
                                            configurationError = result.message
                                        }
                                    }
                                )) {
                                    ForEach(option.choices, id: \.value) { choice in
                                        Text(choice.name).tag(choice.value)
                                    }
                                }
                                .fixedSize()
                                .disabled(session.state != .ready || session.configurationUpdating)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                }
                if let configurationError {
                    Text(configurationError).font(.caption).foregroundStyle(.red)
                }
                if !session.draftAttachments.isEmpty {
                    ScrollView(.horizontal) {
                        HStack {
                            ForEach(session.draftAttachments) { attachment in
                                ChatAttachmentCard(attachment: attachment, sessionID: session.id) {
                                    session.removeAttachment(attachment)
                                }
                            }
                        }
                    }
                }
                if let error = session.attachmentError { Text(error).font(.caption).foregroundStyle(.red) }
                if session.isExternal {
                    Label("由项目 API 提交消息", systemImage: "link")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    AttachmentTextEditor(text: $session.promptDraft, disabled: isGitOpen,
                        onFiles: { urls in Task { await session.addAttachments(urls) } },
                        onImage: { data in Task { await session.pasteImage(data) } },
                        onKey: { event in
                            guard event.keyCode == 36 || event.keyCode == 76 else { return false }
                            var modifiers: EventModifiers = []
                            if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
                            if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
                            if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
                            if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
                            guard appModel.acpSendShortcut.matches(modifiers) else { return false }
                            submitPrompt(); return true
                        })
                        .font(.body)
                        .frame(minHeight: 56, maxHeight: 110)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.separator) }
                        .accessibilityLabel("会话输入")
                        .dropDestination(for: URL.self) { urls, _ in
                            guard !session.isExternal, !session.preparingAttachments else { return false }
                            Task { await session.addAttachments(urls) }
                            return true
                        }
                }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        composerSettings
                        Spacer(minLength: 0)
                        composerButtons
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        composerSettings
                        composerButtons.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(nsColor: .windowBackgroundColor))
            .overlay(alignment: .top) { Divider() }
        }
    }

    private var composerSettings: some View {
        HStack(spacing: 8) {
            if !session.isExternal {
                Button(action: chooseAttachments) {
                    Label(session.preparingAttachments ? "处理附件…" : "附件", systemImage: "paperclip")
                }
                .disabled(session.preparingAttachments || session.draftAttachments.count >= 8)
                .help("可粘贴图片或拖入文件。每条消息最多 8 个附件，单文件 20 MiB。")
                AutoApprovalSettingsButton(policy: session.autoApprovePolicy) { policy in
                    appModel.setAutoApprove(sessionID: session.id, policy: policy)
                }
            }
        }
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var composerButtons: some View {
        HStack(spacing: 8) {
            Button("中断当前任务") { Task { _ = await session.interrupt() } }
                .buttonStyle(.bordered)
                .tint(.orange)
                .disabled(![.running, .awaitingApproval, .awaitingUserInput].contains(session.state))
                .help("取消本次发送后正在执行的任务；不会关闭会话，也不能从中断处继续")
            if !session.isExternal {
                Button(queueOccupied ? "加入待办" : "发送并执行") { submitPrompt() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSend)
                    .help(session.draftAttachments.isEmpty || !queueOccupied
                        ? "发送快捷键 \(appModel.acpSendShortcut.displayName)"
                        : "带附件的消息可在会话空闲后发送")
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private var canSend: Bool {
        session.canUpdateTodo
            && (!session.promptDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !session.draftAttachments.isEmpty)
            && !session.preparingAttachments
            && (session.draftAttachments.isEmpty || !queueOccupied)
    }

    private var queueOccupied: Bool {
        session.state != .ready || session.todo.running != nil || !session.todo.pending.isEmpty
    }

    private var visibleTimeline: [AgentTimelineItem] {
        session.timeline.filter {
            if case .approval = $0 { return false }
            return true
        }
    }

    private var validManualModel: Bool {
        let value = session.manualModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && value.count <= 128 && value.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-")
        }
    }

    private func submitManualModel() {
        guard session.canStartDirectTurn, validManualModel else { return }
        let model = session.manualModelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        session.manualModelDraft = ""
        Task {
            let result = await session.startTurn("/model --session \(model)", idempotencyKey: UUID())
            configurationError = result.message
        }
    }

    private func submitPrompt() {
        guard canSend else { return }
        let text = session.promptDraft
        let attachments = session.draftAttachments
        if attachments.isEmpty {
            let result = session.updateTodo(.add(text))
            session.attachmentError = result.message
            if result.succeeded { session.promptDraft = "" }
            return
        }
        Task {
            let result = await session.startTurn(text, attachmentIDs: attachments.map(\.id), idempotencyKey: UUID())
            if result.succeeded {
                if session.promptDraft == text { session.promptDraft = "" }
                session.draftAttachments.removeAll { sent in attachments.contains { $0.id == sent.id } }
            }
        }
    }

    private func chooseAttachments() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.png, .jpeg, .webP, .pdf, .plainText, UTType(filenameExtension: "md") ?? .plainText]
        panel.begin { response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { @MainActor in await session.addAttachments(urls) }
        }
    }

}

private extension ACPSendShortcut {
    func matches(_ modifiers: EventModifiers) -> Bool {
        let command = modifiers.contains(.command)
        let control = modifiers.contains(.control)
        let option = modifiers.contains(.option)
        let shift = modifiers.contains(.shift)
        switch self {
        case .commandEnter: return command && !control && !option && !shift
        case .controlEnter: return !command && control && !option && !shift
        case .optionEnter: return !command && !control && option && !shift
        case .shiftEnter: return !command && !control && !option && shift
        }
    }
}

struct AgentMessageImageView: View {
    let image: AgentImage
    @State private var isPreviewPresented = false

    var body: some View {
        if let data = Data(base64Encoded: image.data), let decoded = NSImage(data: data) {
            Button {
                isPreviewPresented = true
            } label: {
                Image(nsImage: decoded)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 320, maxHeight: 240, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("放大查看图片")
            .accessibilityLabel("查看消息图片")
            .sheet(isPresented: $isPreviewPresented) {
                VStack(spacing: 12) {
                    HStack {
                        Text("消息图片").font(.headline)
                        Spacer()
                        Button {
                            isPreviewPresented = false
                        } label: {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(.borderless)
                        .keyboardShortcut(.cancelAction)
                        .help("关闭预览")
                        .accessibilityLabel("关闭预览")
                    }
                    Image(nsImage: decoded)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(16)
                .frame(minWidth: 360, idealWidth: 900, minHeight: 280, idealHeight: 650)
            }
        } else {
            Label("图片无法显示", systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct AgentTimelineRow: View {
    let item: AgentTimelineItem
    @ObservedObject var session: LocalStructuredAgentSession
    @ViewBuilder
    var body: some View {
        switch item {
        case .message(let message):
            HStack {
                if message.role == .user { Spacer(minLength: 80) }
                VStack(alignment: .leading, spacing: 5) {
                    Text(message.role == .user ? "你" : "Agent")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if message.role == .assistant {
                        AgentMarkdownView(text: message.text)
                    } else {
                        AgentMarkdownView(text: message.text, markdown: false)
                        ForEach(message.attachments) { attachment in
                            ChatAttachmentCard(attachment: attachment, sessionID: session.id)
                        }
                    }
                    ForEach(message.images.indices, id: \.self) { index in
                        AgentMessageImageView(image: message.images[index])
                    }
                }
                .padding(12)
                .background(message.role == .user ? Color.accentColor.opacity(0.16) : Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                if message.role == .assistant { Spacer(minLength: 30) }
            }
        case .reasoning(_, let text):
            DisclosureGroup("思考过程") {
                AgentMarkdownView(text: text, style: .reasoning)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
        case .plan(_, let text):
            AgentCard(title: "计划", icon: "list.bullet.clipboard") {
                AgentMarkdownView(text: text)
            }
        case .command(let command):
            AgentCard(
                title: command.isRunning ? "命令执行中" : "命令已完成",
                icon: command.isRunning ? "gearshape.2" : "terminal"
            ) {
                AgentMarkdownView(
                    text: command.command.isEmpty ? "等待命令详情…" : command.command,
                    markdown: false, style: .command
                )
                if !command.output.isEmpty {
                    AgentCommandOutputView(text: command.output)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !command.isRunning { Text("退出码：\(command.exitCode.map(String.init) ?? "—")").font(.caption) }
            }
        case .fileChange(let file):
            AgentCard(title: "文件变更", icon: "doc.badge.gearshape") {
                AgentMarkdownView(text: file.summary, markdown: false, style: .output)
            }
        case .approval:
            EmptyView()
        case .userInput(let input):
            AgentUserInputCard(value: input, session: session)
        case .notice(_, let text, let isError):
            Label(text, systemImage: isError ? "xmark.octagon.fill" : "checkmark.circle")
                .font(.callout)
                .foregroundStyle(isError ? Color.red : Color.secondary)
        }
    }
}

private struct AgentTurnLoadingBubble: View {
    @State private var isAnimating = false

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 6, height: 6)
                        .scaleEffect(isAnimating ? 1 : 0.5)
                        .opacity(isAnimating ? 1 : 0.35)
                        .animation(
                            .easeInOut(duration: 0.6)
                                .repeatForever(autoreverses: true)
                                .delay(Double(index) * 0.15),
                            value: isAnimating
                        )
                }
            }
            Text("正在处理…")
                .font(.callout.weight(.medium))
                .foregroundStyle(Color.accentColor)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.accentColor.opacity(0.12))
        .clipShape(Capsule())
        .overlay {
            Capsule()
                .stroke(Color.accentColor.opacity(isAnimating ? 0.55 : 0.15), lineWidth: 1.2)
                .animation(
                    .easeInOut(duration: 1.2).repeatForever(autoreverses: true),
                    value: isAnimating
                )
        }
        .onAppear { isAnimating = true }
    }
}

private struct AgentCard<Content: View>: View {
    let title: String
    let icon: String
    let content: Content

    init(title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(title, systemImage: icon).font(.headline)
            content
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).stroke(.separator) }
    }
}

private struct AgentApprovalToast: View {
    let request: ApprovalRequest
    @ObservedObject var session: LocalStructuredAgentSession
    let sessionName: String
    let showSession: () -> Void
    @State private var submittingDecision: ApprovalDecision?
    @State private var submissionError: String?
    @State private var isShowingFullDetail = false

    var body: some View {
        AgentCard(title: request.title, icon: "checkmark.shield") {
            HStack {
                Button(sessionName, action: showSession)
                    .buttonStyle(.link)
                    .lineLimit(1)
                Spacer()
                Text(riskLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(request.risk == .critical || request.risk == .high
                        ? Color.red : Color.orange)
            }
            if let detail = request.detail {
                Text(detail)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(isShowingFullDetail ? nil : 6)
                    .textSelection(.enabled)
                Button(isShowingFullDetail ? "收起详情" : "展开完整详情") {
                    isShowingFullDetail.toggle()
                }
                .buttonStyle(.link)
                .font(.caption)
            }
            if request.availableDecisions.isEmpty {
                Text("Agent 未提供可用的审批操作")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else {
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    if request.expiresAt <= timeline.date {
                        Text("审批已过期，等待 Agent 更新")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else {
                        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                            ForEach(request.availableDecisions, id: \.rawValue) { decision in
                                if decision == .allowOnce {
                                    decisionButton(decision).buttonStyle(.borderedProminent)
                                } else {
                                    decisionButton(decision).buttonStyle(.bordered)
                                }
                            }
                        }
                    }
                }
            }
            if let submittingDecision {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在提交：\(decisionLabel(submittingDecision))")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let submissionError {
                Text(submissionError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
        }
    }

    private func decisionButton(_ decision: ApprovalDecision) -> some View {
        Button(decisionLabel(decision), role: decision == .deny ? .destructive : nil) {
            Task {
                submissionError = nil
                submittingDecision = decision
                let result = await session.resolveApproval(
                    approvalID: request.approvalID,
                    turnID: request.turnID,
                    decision: decision
                )
                submittingDecision = nil
                if !result.succeeded {
                    submissionError = result.message ?? "审批提交失败，请重试。"
                }
            }
        }
        .disabled(
            submittingDecision != nil || session.state != .awaitingApproval
                || request.expiresAt <= Date()
        )
    }

    private func decisionLabel(_ decision: ApprovalDecision) -> String {
        switch decision {
        case .allowOnce: "允许一次"
        case .allowSession: "本会话允许"
        case .allowPolicy: "允许并应用规则"
        case .deny: "拒绝"
        case .cancel: "取消"
        }
    }

    private var riskLabel: String {
        switch request.risk {
        case .low: "低风险"
        case .medium: "中风险"
        case .high: "高风险"
        case .critical: "严重风险"
        }
    }
}

private struct AutoApprovalSettingsButton: View {
    private static let presets = [0, AutoApprovalPolicy.permissions, AutoApprovalPolicy.all]
    private static let categories = [
        (bit: AutoApprovalPolicy.command, label: "命令执行"),
        (bit: AutoApprovalPolicy.fileChange, label: "文件变更"),
        (bit: AutoApprovalPolicy.permissions, label: "额外权限"),
    ]

    let policy: Int
    let setPolicy: (Int) -> Void
    @State private var isPresented = false

    private var selectedCategories: Int {
        policy == AutoApprovalPolicy.all
            ? AutoApprovalPolicy.command | AutoApprovalPolicy.fileChange | AutoApprovalPolicy.permissions
            : policy
    }

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 6) {
                Label("自动审批", systemImage: "checkmark.shield")
                Text(policyLabel(policy)).foregroundStyle(.secondary)
                Image(systemName: "chevron.up").imageScale(.small).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("自动审批")
        .accessibilityValue(policyLabel(policy))
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 12) {
                Text("自动审批策略").font(.headline)
                HStack(spacing: 6) {
                    ForEach(Self.presets, id: \.self) { preset in
                        let selected = policy == preset
                        Button {
                            setPolicy(preset)
                        } label: {
                            Text(policyLabel(preset))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                                .foregroundStyle(selected ? Color.accentColor : Color.primary)
                                .background(
                                    selected ? Color.accentColor.opacity(0.15) : Color.primary.opacity(0.06),
                                    in: RoundedRectangle(cornerRadius: 5)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Text("按权限分类").font(.caption).foregroundStyle(.secondary)
                    ForEach(Self.categories, id: \.bit) { category in
                        Toggle(isOn: Binding(
                            get: { selectedCategories & category.bit != 0 },
                            set: { enabled in
                                setPolicy(enabled ? selectedCategories | category.bit : selectedCategories & ~category.bit)
                            }
                        )) {
                            Text(category.label).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    }
                }
                Divider()
                Text("仅对此会话生效，自动批准使用单次授权。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(width: 296)
        }
    }

    private func policyLabel(_ policy: Int) -> String {
        switch policy {
        case 0: "关闭"
        case AutoApprovalPolicy.permissions: "仅额外权限"
        case AutoApprovalPolicy.all: "全部审批"
        default: "自定义"
        }
    }
}

private struct AgentUserInputCard: View {
    let value: AgentUserInputViewState
    @ObservedObject var session: LocalStructuredAgentSession
    @State private var submitting = false
    @State private var answerError: String?

    private var selected: [String: String] {
        session.userInputSelections[value.request.requestID] ?? [:]
    }

    private var custom: [String: String] {
        session.userInputCustomAnswers[value.request.requestID] ?? [:]
    }

    var body: some View {
        AgentCard(title: "Agent 需要你的回答", icon: "questionmark.bubble") {
            if let answers = value.answers {
                ForEach(value.request.questions, id: \.id) { question in
                    Text("\(question.header)：\(question.isSecret ? "已提交私密回答" : answers[question.id]?.joined(separator: "、") ?? "—")")
                        .textSelection(.enabled)
                }
            } else {
                ForEach(value.request.questions, id: \.id) { question in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(question.header).font(.headline)
                        Text(question.question).font(.callout).textSelection(.enabled)
                        if !question.options.isEmpty {
                            Picker(question.header, selection: binding(for: question.id)) {
                                Text("请选择").tag("")
                                ForEach(question.options, id: \.label) { option in
                                    Text(option.label).tag(option.label)
                                }
                            }
                            .labelsHidden()
                        }
                        if question.allowsOther || question.options.isEmpty {
                            if question.isSecret {
                                SecureField("输入回答", text: customBinding(for: question.id))
                            } else {
                                TextEditor(text: customBinding(for: question.id))
                                    .frame(minHeight: 72, idealHeight: 96, maxHeight: 144)
                                    .accessibilityLabel(question.header.isEmpty ? question.question : question.header)
                                    .overlay { RoundedRectangle(cornerRadius: 5).stroke(.separator) }
                            }
                        }
                    }
                    .padding(.vertical, 4)
                }
                if let answerError {
                    Text(answerError).font(.caption).foregroundStyle(.red)
                }
                Button("提交回答") {
                    let answers = Dictionary(uniqueKeysWithValues: value.request.questions.map { question in
                        let answer = custom[question.id] ?? ""
                        let hasCustomAnswer = !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        return (question.id, [hasCustomAnswer ? answer : selected[question.id] ?? ""])
                    })
                    guard answers.values.joined().allSatisfy({ $0.unicodeScalars.count <= 65_536 }),
                          let encoded = try? JSONEncoder().encode(answers), encoded.count <= 512 * 1024 else {
                        answerError = "回答内容过长，请缩短后提交"
                        return
                    }
                    answerError = nil
                    submitting = true
                    Task {
                        let result = await session.resolveUserInput(
                            requestID: value.request.requestID,
                            turnID: value.request.turnID,
                            answers: answers
                        )
                        submitting = false
                        if result.succeeded {
                            session.userInputSelections[value.request.requestID] = nil
                            session.userInputCustomAnswers[value.request.requestID] = nil
                        } else {
                            answerError = "回答未提交，请检查请求状态后重试"
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!hasAllAnswers || submitting)
            }
        }
    }

    private var hasAllAnswers: Bool {
        value.request.questions.allSatisfy { question in
            custom[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                || selected[question.id]?.isEmpty == false
        }
    }

    private func binding(for id: String) -> Binding<String> {
        Binding(
            get: { selected[id] ?? "" },
            set: { session.userInputSelections[value.request.requestID, default: [:]][id] = $0 }
        )
    }

    private func customBinding(for id: String) -> Binding<String> {
        Binding(
            get: { custom[id] ?? "" },
            set: { session.userInputCustomAnswers[value.request.requestID, default: [:]][id] = $0 }
        )
    }
}

private struct ActiveSessionView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var peerWorkbench: PeerWorkbench
    @State private var showsRemote = false
    @ObservedObject var session: LocalTerminalSession
    let displayName: String
    let isGitOpen: Bool
    let toggleGit: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            SessionHeader(
                title: displayName, directory: session.currentDirectory, mode: "PTY", status: .terminal(session.state)
            ) {
                Button(action: toggleGit) {
                    Label("Git", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .accessibilityValue(isGitOpen ? "已打开" : "已关闭")
                Button {
                    session.sendInterrupt()
                } label: {
                    Label("中断", systemImage: "stop.circle")
                }
                .disabled(session.state != .running)
                .help("向当前终端发送 Ctrl-C")

                Button(role: .destructive) {
                    appModel.stopLocalTerminal(id: session.id)
                } label: {
                    Label("停止", systemImage: "xmark.circle")
                }
                .disabled(session.state != .running)

                if session.tool == .shell {
                    Button { session.runVisualProbe() } label: {
                        Label("终端显示探针", systemImage: "testtube.2")
                    }
                    .labelStyle(.iconOnly)
                    .help("输出 ANSI、TrueColor、中文、Emoji 和 PTY 尺寸探针")
                }
            }

            LocalTerminalPane(session: session, connectionState: appModel.connectionState)
                .padding(14)
                .modifier(SessionGitOverlay(directory: session.directory, isOpen: isGitOpen, close: toggleGit))
                .onChange(of: isGitOpen) { _, isOpen in
                    let terminal = session.terminalView
                    if isOpen, let window = terminal.window, window.firstResponder === terminal {
                        window.makeFirstResponder(nil)
                    }
                }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct SessionGitOverlay: ViewModifier {
    let directory: URL
    let isOpen: Bool
    let close: () -> Void

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(!isOpen)
            .disabled(isOpen)
            .accessibilityHidden(isOpen)
            .overlay {
                if isOpen {
                    WorkspaceGitView(directory: directory, close: close)
                        .background(Color(nsColor: .windowBackgroundColor))
                }
            }
    }
}

private struct LocalTerminalPane: View {
    @ObservedObject var session: LocalTerminalSession
    let connectionState: ConnectionState

    var body: some View {
        VStack(spacing: 8) {
            TerminalContainerView(session: session, connectionState: connectionState)
                .id(session.id)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(.separator, lineWidth: 1)
                }

            HStack(spacing: 12) {
                Spacer()
                Text("\(session.probeSnapshot.totalBytes) B")
                Text("\(session.probeSnapshot.batchCount) batches")
                Text("seq \(session.probeSnapshot.lastSequence)")
            }
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
        }
    }
}

private struct SessionSummaryView: View {
    let session: ManagedSession
    let newSessionAction: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(session.displayName, systemImage: "rectangle.stack")
        } description: {
            Text("该会话的本地运行时已不可用。请关闭此记录后创建新会话；这不会重新连接或恢复原进程。")
        } actions: {
            Button("创建新会话", action: newSessionAction)
        }
    }
}

private struct EmptySessionView: View {
    let newSessionAction: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("还没有终端会话", systemImage: "terminal")
        } description: {
            Text("从左侧边栏点击添加按钮，选择工作目录和工具。")
        } actions: {
            Button(action: newSessionAction) {
                Label("创建新会话", systemImage: "plus")
            }
            .keyboardShortcut("n", modifiers: [.command])
        }
    }
}
