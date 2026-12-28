import SwiftUI
import UniformTypeIdentifiers

struct WorkbenchWindowTarget: Codable, Hashable {
    var windowID = UUID()
    let grantID: String
    let sessionID: UUID

}

struct ContentView: View {
    @EnvironmentObject private var appModel: AppModel
    @StateObject private var peerWorkbench = PeerWorkbench()
    @Environment(\.openWindow) private var openWindow
    var initialTarget: WorkbenchWindowTarget?
    @State private var showsRemote: Bool
    @State private var openedInitialTarget = false

    init(initialTarget: WorkbenchWindowTarget? = nil) {
        self.initialTarget = initialTarget
        _showsRemote = State(initialValue: initialTarget != nil)
    }

    private var initialPeerAvailable: Bool {
        appModel.outgoingPeerGrants.contains { $0.id == initialTarget?.grantID }
    }
    @State private var peerSessionPendingClose: PeerSessionSummary?
    @State private var selectedSessionID: UUID?
    @State private var sidebarTab: SessionSidebarTab = .active
    @State private var newSessionTarget: NewSessionTarget?
    @State private var peerCreationOrigin: PeerCreationOrigin?
    @State private var shortcutTarget: ShortcutTarget?
    @State private var gitTarget: GitTarget?
    @State private var gitSessionID: UUID?
    @State private var peerGitSessionID: UUID?
    @State private var sessionPendingClose: ManagedSession?
    @State private var historyPendingDelete: CopilotHistorySession?
    @State private var purgeHistoryData = false
    @State private var isDeletingHistory = false
    @State private var historyDeleteError: String?

    private struct PeerCreationOrigin {
        let grantID: String?
        let sessionID: UUID?
        let wasConnected: Bool
    }

    private enum NewSessionTarget: Identifiable {
        case local
        case peer

        var id: String {
            switch self {
            case .local: "local"
            case .peer: "peer"
            }
        }
    }

    private enum ShortcutTarget: Identifiable {
        case local
        case peer(PeerGrant)

        var id: String {
            switch self {
            case .local: "local"
            case .peer(let grant): grant.id
            }
        }
    }

    private enum GitTarget: Identifiable {
        case local(URL)
        case peer(String, UUID?, String)

        var id: String {
            switch self {
            case .local(let url): url.path
            case .peer(let grantID, let sessionID, _): grantID + (sessionID?.uuidString ?? "")
            }
        }
    }

    var body: some View {
        HSplitView {
            SessionSidebar(
                sessions: visibleSessions, showsRemote: $showsRemote, selection: $selectedSessionID, tab: $sidebarTab,
                closeAction: requestCloseSession,
                deleteHistoryAction: { archive in
                    purgeHistoryData = false
                    historyDeleteError = nil
                    historyPendingDelete = archive
                },
                closePeerSession: { peerSessionPendingClose = $0 },
                openLocalWindow: { openWindow(id: "workbench") },
                createPeerSession: createPeerSession,
                openPeerWindow: { grant, session in
                    openWindow(value: WorkbenchWindowTarget(grantID: grant.id, sessionID: session.id))
                }
            )
            .frame(minWidth: 220, idealWidth: 260, maxWidth: 320)

            ZStack {
                localPane
                    .opacity(showsRemote ? 0 : 1)
                    .allowsHitTesting(!showsRemote)
                    .accessibilityHidden(showsRemote)
                if showsRemote || peerWorkbench.grantID != nil {
                    PeerWorkbenchView(workbench: peerWorkbench, openGit: openGit, createSession: createSession,
                                      isGitOpen: peerGitSessionID != nil, isVisible: showsRemote)
                        .opacity(showsRemote ? 1 : 0)
                        .allowsHitTesting(showsRemote)
                        .accessibilityHidden(!showsRemote)
                }
            }
            .animation(nil, value: showsRemote)
            .frame(minWidth: 580, maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
            .transition(.identity)
        }
        .frame(minWidth: 900, minHeight: 600)
        .environmentObject(peerWorkbench)
        .navigationTitle("TermRelay")
        .toolbar {
            ToolbarItemGroup {
                Button {
                    if showsRemote, let grant = selectedPeerWorkspace { shortcutTarget = .peer(grant) }
                    else { shortcutTarget = .local }
                } label: {
                    Label("快捷任务", systemImage: "bolt.square")
                }
                .disabled(showsRemote && (peerWorkbench.connection != .direct || peerWorkbench.workspaceFeatures == nil))
                Button(action: openGit) {
                    Label("Git", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .disabled(showsRemote && (peerWorkbench.connection != .direct || peerWorkbench.workspaceFeatures == nil))
                Button(action: createSession) {
                    Label("创建新会话", systemImage: "plus")
                }
                .disabled(showsRemote && peerWorkbench.hasPendingCommand)
            }
        }
        .focusedSceneValue(\.newSessionAction, newSessionCommand)
        .overlay(alignment: .topTrailing) {
            if !showsRemote {
                ApprovalToastCenter(selectedSessionID: $selectedSessionID)
                    .padding(.top, sessionHeaderHeight + 8)
                    .padding(.trailing, 16)
            }
        }
        .sheet(item: $newSessionTarget, onDismiss: restorePeerSelection) { target in
            switch target {
            case .peer:
                PeerNewSessionSheet(workbench: peerWorkbench, initialWorkspaceID: peerCreationOrigin?.grantID) {
                    peerCreationOrigin = nil
                    showsRemote = true
                }
            case .local:
                NewSessionSheet(
                    didCreate: {
                        if let sessionID = appModel.startLocalSession() { selectedSessionID = sessionID }
                    },
                    didResume: { savedSession in
                        if let sessionID = appModel.startLocalSession(resuming: savedSession) { selectedSessionID = sessionID }
                    }
                )
            }
        }
        .sheet(item: $shortcutTarget) { target in
            switch target {
            case .local: QuickActionManageView()
            case .peer(let grant):
                PeerShortcutView(workspace: grant) { request in
                    try await peerWorkbench.shortcuts(request, grantID: grant.id)
                }
            }
        }
        .sheet(item: $gitTarget) { target in
            Group {
                switch target {
                case .local(let directory):
                    WorkspaceGitView(directory: directory, allowsDirectorySelection: true) { gitTarget = nil }
                case .peer(let grantID, let sessionID, let name):
                    WorkspaceGitView(directoryLabel: name, run: { action, root in
                        try await peerWorkbench.runGit(action, root: root, grantID: grantID, sessionID: sessionID)
                    }) { gitTarget = nil }
                }
            }
            .frame(minWidth: 690, idealWidth: 780, minHeight: 430, idealHeight: 530)
        }
        .alert("关闭远端会话？", isPresented: Binding(
            get: { peerSessionPendingClose != nil }, set: { if !$0 { peerSessionPendingClose = nil } }
        ), presenting: peerSessionPendingClose) { session in
            Button("取消", role: .cancel) {}
            Button("关闭", role: .destructive) {
                Task { await peerWorkbench.closeSession(session.id, using: appModel) }
            }
        } message: { session in
            Text("关闭“\(session.name)”将结束它在远端 Mac 上的进程。")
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
        .task(id: initialPeerAvailable) {
            guard initialPeerAvailable, !openedInitialTarget, let initialTarget else { return }
            openedInitialTarget = true
            await peerWorkbench.connect(initialTarget.grantID, select: initialTarget.sessionID, using: appModel)
        }
        .onDisappear { Task { await peerWorkbench.disconnect(using: appModel) } }
        .onChange(of: showsRemote) { NSApp.keyWindow?.makeFirstResponder(nil) }
        .onChange(of: peerWorkbench.selectedSession) {
            peerGitSessionID = nil
            Task { await peerWorkbench.selectSession(using: appModel) }
        }
        .onChange(of: peerWorkbench.grantID) { peerGitSessionID = nil }
        .onChange(of: appModel.outgoingPeerGrants.map(\.id)) { _, ids in
            peerWorkbench.retainWorkspaceRows(Set(ids))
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

    private var localPane: some View {
        VStack(spacing: 0) {
            if selectedStructuredSession == nil && selectedTerminalSession == nil {
                SessionHeader(title: selectedSession?.displayName ?? "本机",
                              directory: selectedSession?.directory.path ?? appModel.workingDirectory.path,
                              mode: "本机", status: .init(label: "本地", color: .secondary)) {
                    Button(action: openGit) {
                        Label("Git", systemImage: "point.3.connected.trianglepath.dotted")
                    }
                }
            }
            sessionDetail.frame(maxWidth: .infinity, maxHeight: .infinity)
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
                .id(archive.id)
        } else if let selectedSession {
            SessionSummaryView(session: selectedSession) {
                newSessionTarget = .local
            }
        } else if let archive = appModel.copilotHistory.first(where: { $0.id == selectedSessionID }) {
            CopilotHistoryView(archive: archive) {
                if let id = await appModel.importCopilotHistory(archive) {
                    selectedSessionID = id
                    return true
                }
                return false
            }
            .id(archive.id)
        } else {
            EmptySessionView {
                newSessionTarget = .local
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

    private var selectedPeerWorkspace: PeerGrant? {
        appModel.outgoingPeerGrants.first { $0.id == peerWorkbench.grantID }
    }

    private var newSessionCommand: (() -> Void)? {
        guard newSessionTarget == nil, shortcutTarget == nil, gitTarget == nil,
              !showsRemote || !peerWorkbench.hasPendingCommand else { return nil }
        return createSession
    }

    private func createSession() {
        if showsRemote {
            createPeerSession()
        } else {
            newSessionTarget = .local
        }
    }

    private func createPeerSession() {
        guard !peerWorkbench.hasPendingCommand else { return }
        peerCreationOrigin = PeerCreationOrigin(grantID: peerWorkbench.grantID, sessionID: peerWorkbench.selectedSession,
                                                wasConnected: peerWorkbench.connection != .disconnected)
        newSessionTarget = .peer
    }

    private func restorePeerSelection() {
        guard let origin = peerCreationOrigin else { return }
        peerCreationOrigin = nil
        guard peerWorkbench.grantID != origin.grantID || !origin.wasConnected else { return }
        Task {
            if origin.wasConnected, let grantID = origin.grantID {
                await peerWorkbench.connect(grantID, select: origin.sessionID, using: appModel)
            } else if peerWorkbench.connection != .disconnected {
                await peerWorkbench.disconnect(using: appModel)
            }
        }
    }

    private func openGit() {
        if showsRemote {
            guard let workspace = selectedPeerWorkspace, peerWorkbench.connection == .direct,
                  peerWorkbench.workspaceFeatures != nil else { return }
            if let sessionID = peerWorkbench.selectedSession {
                peerGitSessionID = peerGitSessionID == sessionID ? nil : sessionID
            } else {
                gitTarget = .peer(workspace.id, nil, [workspace.host.name, workspace.workspaceName].joined(separator: " · "))
            }
        } else if let id = selectedTerminalSession?.id ?? selectedStructuredSession?.id {
            toggleGit(for: id)
        } else {
            gitTarget = .local(selectedSession?.directory ?? appModel.workingDirectory)
        }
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
    @Binding var selectedSessionID: UUID?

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
        AgentApprovalPanel(ids: entries.map(\.id)) {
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
}

private struct CopilotHistoryView: View {
    @EnvironmentObject private var appModel: AppModel
    let archive: CopilotHistorySession
    var isProject = false
    let resume: () async -> Bool
    @State private var error: String?
    @State private var importing = false
    @State private var messages: [CopilotHistoryMessage] = []
    @State private var cursors: [Int] = []
    @State private var older: Int?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading) {
                    Text(archive.displayName).font(.headline)
                    Text(isProject ? "项目调用 · \(archive.toolKey) · \(archive.status)" : archive.directory?.path ?? "原工作目录未知")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("历史记录 · 无法直接向旧会话发送消息")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(isProject ? "新一轮由项目 API 提交。" : "创建新会话时将参考最近 1000 条保留事件；过期的历史无法恢复。")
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
            HStack {
                if let older { Button("显示更早消息") { cursors.append(older) } }
                if !cursors.isEmpty {
                    Button("显示较新消息") { cursors.removeLast() }
                    Button("跳到末尾") { cursors.removeAll() }
                }
                if loading || importing { ProgressView().controlSize(.small) }
            }
            .disabled(loading || importing)
            if let error { Text(error).foregroundStyle(.red) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(messages.enumerated()), id: \.offset) { _, message in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(message.role).font(.caption.bold()).foregroundStyle(.secondary)
                            if isProject && [archive.toolKey, "思考", "计划"].contains(message.role) {
                                AgentFormattedReply(text: message.text)
                            } else {
                                AgentFormattedReply(text: message.text, markdown: false)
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
            .defaultScrollAnchor(cursors.isEmpty ? .bottom : .top)
            .id(cursors.last)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .environment(\.agentLinkDirectory, archive.directory)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: cursors.last) {
            repeat {
                loading = true
                do {
                    let page = try await appModel.historyPage(archive, beforeSeq: cursors.last)
                    guard !Task.isCancelled else { return }
                    messages = page.messages
                    older = page.beforeSeq
                    self.error = nil
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                    older = nil
                }
                loading = false
                guard cursors.isEmpty, isProject, archive.status != "finished", archive.status != "failed" else { break }
                do { try await Task.sleep(for: .seconds(5)) } catch { break }
            } while !Task.isCancelled
        }
    }
}

private struct StructuredAgentSessionView: View {
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject var session: LocalStructuredAgentSession
    let displayName: String
    let isGitOpen: Bool
    let toggleGit: () -> Void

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

            LocalAgentTranscript(session: session, isRunning: session.state == .running)
                .id(session.id)

            LocalAgentComposer(session: session, drafts: session.drafts, isGitOpen: isGitOpen)
        }
    }
}

struct LocalAgentTranscript: View {
    let session: LocalStructuredAgentSession
    let isRunning: Bool
    @State private var readingStart: String?
    private let pageSize = AgentTimelineItem.pageSize

    var body: some View {
        let history = session.timeline.filter {
            if case .approval = $0 { return false }
            return true
        }
        let latest = max(0, history.count - pageSize)
        // Hold the first row while reading; a moving suffix would evict the reader's position.
        let start = readingStart.map { id in
            min(latest, history.firstIndex { $0.id == id } ?? 0)
        } ?? latest
        // Keep one extra page for incoming rows while the user is reading, not the whole session.
        let end = min(history.count, start + pageSize * 2)
        let rows = history[start..<end]
        let earlierQuestions = history[..<start].filter(\.isPendingQuestion)
        let laterQuestions = history[end...].filter(\.isPendingQuestion)
        AgentTranscript(
            sessionID: session.id, directory: session.directory, isRunning: isRunning && end == history.count,
            latestItemID: history.last?.id, hasNewerPage: end < history.count,
            onJumpToEnd: { readingStart = history.suffix(pageSize).first?.id }
        ) {
            if start > 0 {
                Button("显示更早消息") {
                    readingStart = history[max(0, start - pageSize)].id
                }
                .frame(maxWidth: .infinity)
            }
            ForEach(earlierQuestions + rows + laterQuestions) { item in
                LocalTimelineRow(item: item, session: session).equatable()
            }
            if end < history.count {
                Button("显示较新消息（还有 \(history.count - end) 条）") {
                    readingStart = history[min(latest, start + pageSize)].id
                }
                .frame(maxWidth: .infinity)
            }
        }
        .onChange(of: rows.first?.id, initial: true) {
            readingStart = rows.first?.id
        }
    }
}

private extension AgentTimelineItem {
    var isPendingQuestion: Bool {
        if case .userInput(let input) = self { return input.answers == nil }
        return false
    }
}

private struct LocalTimelineRow: View, Equatable {
    let item: AgentTimelineItem
    let session: LocalStructuredAgentSession

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.session === rhs.session && lhs.item == rhs.item
    }

    var body: some View {
        AgentTimelineRow(item: item, sessionID: session.id) { input in
            LocalAgentUserInputCard(value: input, session: session)
        }
    }
}

private struct LocalAgentComposer: View {
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject var session: LocalStructuredAgentSession
    @Bindable var drafts: AgentSessionDrafts
    let isGitOpen: Bool
    @State private var configurationError: String?
    @State private var replying = false

    var body: some View {
        AgentComposer(
            sendTitle: session.isExternal ? nil : queueOccupied ? "加入待办" : "发送并执行",
            sendHelp: session.draftAttachments.isEmpty || !queueOccupied
                ? "发送快捷键 \(appModel.acpSendShortcut.displayName)"
                : "带附件的消息可在会话空闲后发送",
            canSend: canSend,
            canInterrupt: [.running, .awaitingApproval, .awaitingUserInput].contains(session.state),
            send: submitPrompt,
            interrupt: { Task { _ = await session.interrupt() } }
        ) {
            if !session.configurationOptions.isEmpty {
                AgentConfigurationBar {
                    ForEach(session.configurationOptions, id: \.id) { option in
                        if option.choices.isEmpty && option.id == "model" {
                            TextField("模型 ID", text: $drafts.manualModel)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 220)
                            Button("切换模型") { submitManualModel() }
                                .disabled(!session.canStartDirectTurn || !validManualModel)
                        } else if !option.choices.isEmpty {
                            AgentConfigurationPicker(
                                option: option, disabled: session.state != .ready || session.configurationUpdating
                            ) { value in
                                Task {
                                    let result = await session.setConfiguration(id: option.id, value: value)
                                    configurationError = result.message
                                }
                            }
                        }
                    }
                }
            }
            if let configurationError {
                Text(configurationError).font(.caption).foregroundStyle(.red)
            }
            if !session.draftAttachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(session.draftAttachments) { attachment in
                            ChatAttachmentCard(attachment: attachment, sessionID: session.id, remove: {
                                session.removeAttachment(attachment)
                            })
                        }
                    }
                }
            }
            if let error = session.attachmentError { Text(error).font(.caption).foregroundStyle(.red) }
        } input: {
            if session.isExternal {
                Label("由项目 API 提交消息", systemImage: "link")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                AgentPromptEditor(
                    text: $drafts.prompt, disabled: isGitOpen, shortcut: appModel.acpSendShortcut,
                    onFiles: { urls in Task { await session.addAttachments(urls) } },
                    onImage: { data in Task { await session.pasteImage(data) } },
                    send: submitPrompt
                )
                .dropDestination(for: URL.self) { urls, _ in
                    guard !session.isExternal, !session.preparingAttachments else { return false }
                    Task { await session.addAttachments(urls) }
                    return true
                }
            }
        } settings: {
            composerSettings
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
                if let turnID = session.replyTurnID {
                    Button {
                        reply(to: turnID)
                    } label: {
                        Label("回复当前任务", systemImage: "arrowshape.turn.up.left")
                    }
                    .disabled(!canSend || !session.draftAttachments.isEmpty)
                    .help("将纯文本直接发给正在运行的任务，不加入待办")
                }
            }
        }
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var canSend: Bool {
        !replying && session.canUpdateTodo
            && (!session.draftAttachments.isEmpty || drafts.hasPrompt)
            && !session.preparingAttachments
            && (session.draftAttachments.isEmpty || !queueOccupied)
    }

    private var queueOccupied: Bool {
        session.state != .ready || session.todo.running != nil || !session.todo.pending.isEmpty
    }

    private var validManualModel: Bool {
        let value = drafts.manualModel.trimmingCharacters(in: .whitespacesAndNewlines)
        return !value.isEmpty && value.count <= 128 && value.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-")
        }
    }

    private func submitManualModel() {
        guard session.canStartDirectTurn, validManualModel else { return }
        let model = drafts.manualModel.trimmingCharacters(in: .whitespacesAndNewlines)
        drafts.manualModel = ""
        Task {
            let result = await session.startTurn("/model --session \(model)", idempotencyKey: UUID())
            configurationError = result.message
        }
    }

    private func reply(to turnID: String) {
        guard canSend, session.draftAttachments.isEmpty else { return }
        let text = drafts.prompt
        replying = true
        Task {
            defer { replying = false }
            let result = await session.replyToTurn(text, turnID: turnID)
            session.attachmentError = result.message
            if result.succeeded, drafts.prompt == text { drafts.prompt = "" }
        }
    }

    private func submitPrompt() {
        guard canSend else { return }
        let text = drafts.prompt
        let attachments = session.draftAttachments
        if attachments.isEmpty {
            let result = session.updateTodo(.add(text))
            session.attachmentError = result.message
            if result.succeeded { drafts.prompt = "" }
            return
        }
        Task {
            let result = await session.startTurn(text, attachmentIDs: attachments.map(\.id), idempotencyKey: UUID())
            if result.succeeded {
                if drafts.prompt == text { drafts.prompt = "" }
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

struct AgentTimelineRow<UserInput: View>: View {
    let item: AgentTimelineItem
    let sessionID: UUID
    var allowsFileLinks = true
    var loadAttachment: ((ChatAttachment) async -> (available: Bool, data: Data?))? = nil
    @ViewBuilder let userInput: (AgentUserInputViewState) -> UserInput
    @ViewBuilder
    var body: some View {
        switch item {
        case .message(let message):
            AgentMessageBubble(message: message, sessionID: sessionID, allowsFileLinks: allowsFileLinks,
                               loadAttachment: loadAttachment)
        case .reasoning(_, let text):
            DisclosureGroup("思考过程") {
                AgentMarkdownView(text: text, style: .reasoning, allowsFileLinks: allowsFileLinks)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
            }
            .padding(10)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
        case .plan(_, let text):
            AgentCard(title: "计划", icon: "list.bullet.clipboard") {
                AgentFormattedReply(text: text, allowsFileLinks: allowsFileLinks)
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
                    if command.output.utf8.count > 4096 {
                        DisclosureGroup("查看命令输出") {
                            AgentCommandOutputView(text: command.output)
                        }
                    } else {
                        AgentCommandOutputView(text: command.output)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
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
            userInput(input)
        case .notice(_, let text, let isError):
            Label(text, systemImage: isError ? "xmark.octagon.fill" : "checkmark.circle")
                .font(.callout)
                .foregroundStyle(isError ? Color.red : Color.secondary)
        }
    }
}

struct AgentTurnLoadingBubble: View {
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

struct AgentCard<Content: View>: View {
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
            if let detail = request.detail { AgentApprovalDetail(text: detail) }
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
            submittingDecision != nil || ![.awaitingApproval, .awaitingUserInput].contains(session.state)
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

struct AutoApprovalSettingsButton: View {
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
                Text("仅对此会话生效，自动批准使用单次授权。全部审批也不会代你回答问题。")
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

private struct LocalAgentUserInputCard: View {
    let value: AgentUserInputViewState
    @ObservedObject var session: LocalStructuredAgentSession

    var body: some View {
        let id = value.id
        AgentUserInputCard(
            value: value,
            selected: Binding(get: { session.drafts.selections[id] ?? [:] },
                              set: { session.drafts.selections[id] = $0 }),
            custom: Binding(get: { session.drafts.customAnswers[id] ?? [:] },
                            set: { session.drafts.customAnswers[id] = $0 }),
            enabled: true
        ) { answers in
            await session.resolveUserInput(requestID: id, turnID: value.request.turnID, answers: answers)
        }
    }
}

struct AgentUserInputCard: View {
    let value: AgentUserInputViewState
    @Binding var selected: [String: String]
    @Binding var custom: [String: String]
    let enabled: Bool
    let submit: ([String: [String]]) async -> RemoteCommandResult
    @State private var submitting = false
    @State private var answerError: String?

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
                        let result = await submit(answers)
                        submitting = false
                        if result.succeeded {
                            selected = [:]
                            custom = [:]
                        } else {
                            answerError = result.message ?? "回答未提交，请检查请求状态后重试"
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!enabled || !hasAllAnswers || submitting)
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
            set: { selected[id] = $0 }
        )
    }

    private func customBinding(for id: String) -> Binding<String> {
        Binding(
            get: { custom[id] ?? "" },
            set: { custom[id] = $0 }
        )
    }
}

private struct ActiveSessionView: View {
    @EnvironmentObject private var appModel: AppModel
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
