import SwiftUI

@MainActor
final class PeerWorkbench: ObservableObject {
    enum Connection { case disconnected, connecting, direct }

    @Published private(set) var connection = Connection.disconnected
    @Published private(set) var grantID: String?
    @Published private(set) var sessions: [PeerSessionSummary] = []
    @Published private(set) var conversation: PeerConversation?
    @Published private(set) var message: String?
    @Published var selectedSession: UUID?
    @Published private var drafts: [DraftKey: String] = [:]

    private struct DraftKey: Hashable {
        let grantID: String
        let sessionID: UUID
    }

    var draft: String {
        get {
            guard let grantID, let selectedSession else { return "" }
            return drafts[DraftKey(grantID: grantID, sessionID: selectedSession)] ?? ""
        }
        set {
            guard let grantID, let selectedSession else { return }
            drafts[DraftKey(grantID: grantID, sessionID: selectedSession)] = newValue.isEmpty ? nil : newValue
        }
    }

    private struct Command {
        let request: PeerCommandRequest
        let grantID: String
        var awaitingUntil: Date?
    }

    @Published private var pending: Command?
    private var pendingRead: (id: UUID, sessionID: UUID?, deadline: Date)?
    private var connectionGeneration = UUID()

    var canOperate: Bool { connection == .direct && pending == nil }
    var canCheck: Bool { connection == .direct && canDismissReceipt && pending?.grantID == grantID }
    var canDismissReceipt: Bool { pending != nil && pending?.awaitingUntil == nil }

    func connect(_ grantID: String, using app: AppModel) async {
        guard self.grantID != grantID || connection == .disconnected else { return }
        let generation = UUID()
        connectionGeneration = generation
        markUnknown()
        connection = .connecting
        self.grantID = grantID
        resetConversation()
        message = nil
        let started = await app.connectPeerWorkspace(grantID) { [weak self, weak app] event in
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
        await app.disconnectPeerWorkspace()
    }

    private func resetConversation() {
        sessions = []
        selectedSession = nil
        conversation = nil
        pendingRead = nil
    }

    func refresh(using app: AppModel, list: Bool = false) async {
        if let deadline = pending?.awaitingUntil, deadline <= .now { markUnknown() }
        guard connection == .direct else { return }
        if let pendingRead, pendingRead.deadline > .now { return }
        let sessionID = list ? nil : selectedSession
        let request = PeerReadRequest(type: sessionID == nil ? "sessions.list" : "session.read",
                                      requestId: UUID(), sessionId: sessionID)
        pendingRead = (request.requestId, sessionID, .now.addingTimeInterval(8))
        if !(await app.sendPeerRequest(request)), pendingRead?.id == request.requestId {
            pendingRead = nil
            message = "无法读取远端会话"
        }
    }

    func selectSession(using app: AppModel) async {
        if conversation?.sessionId != selectedSession { conversation = nil }
        if pendingRead?.sessionID != selectedSession { pendingRead = nil }
        await refresh(using: app)
    }

    func send(_ request: PeerCommandRequest, using app: AppModel) async {
        guard canOperate, let grantID, request.sessionId == selectedSession,
              request.sessionId == conversation?.sessionId else { return }
        pending = Command(request: request, grantID: grantID, awaitingUntil: .now.addingTimeInterval(15))
        message = "等待远端确认…"
        if !(await app.sendPeerRequest(request)), pending?.request.commandId == request.commandId {
            markUnknown()
        }
    }

    func check(using app: AppModel) async {
        guard canCheck, let request = pending?.request else { return }
        pending?.awaitingUntil = .now.addingTimeInterval(15)
        message = "正在查询原操作…"
        if !(await app.sendPeerRequest(PeerCommandRequest(type: "turn.status", sessionId: request.sessionId,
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
                sessions = items
                if !items.contains(where: { $0.id == selectedSession }) {
                    selectedSession = items.first?.id
                    conversation = nil
                }
                if selectedSession != nil { await refresh(using: app) }
            } else if let snapshot = response.conversation, snapshot.sessionId == selectedSession {
                conversation = snapshot
            } else if let error = response.error {
                message = error
                if request.sessionID == selectedSession {
                    conversation = nil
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
                if request.type == "turn.start", request.text == drafts[key] { drafts[key] = nil }
                message = nil
                self.pending = nil
                await refresh(using: app)
            case "rejected":
                self.pending = nil
                message = acknowledgement.message ?? "远端拒绝该操作"
            default:
                markUnknown()
            }
        }
    }
}

struct PeerDeviceSidebar: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var workbench: PeerWorkbench
    @Binding var showsRemote: Bool

    var body: some View {
        let groups = deviceGroups
        let workspaceCount = groups.first(where: { isSelected($0.grants) && $0.grants.count > 1 })?.grants.count ?? 0
        return ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                deviceButton("本机", icon: "desktopcomputer", selected: !showsRemote) {
                    showsRemote = false
                }
                ForEach(groups, id: \.id) { device in
                    let name = groups.contains { $0.id != device.id && $0.name == device.name }
                        ? "\(device.name) · \(device.id.suffix(6))" : device.name
                    deviceButton(name, icon: "macbook", selected: isSelected(device.grants)) {
                        showsRemote = true
                        if let grant = device.grants.first(where: { $0.id == workbench.grantID }) ?? device.grants.first {
                            Task { await workbench.connect(grant.id, using: app) }
                        }
                    }
                    .disabled(workbench.connection == .connecting)

                    if isSelected(device.grants), device.grants.count > 1 {
                        ForEach(device.grants) { grant in
                            deviceButton(grant.workspaceName, icon: "folder", selected: grant.id == workbench.grantID) {
                                Task { await workbench.connect(grant.id, using: app) }
                            }
                            .padding(.leading, 18)
                            .disabled(workbench.connection == .connecting)
                        }
                    }
                }
            }
            .padding(8)
        }
        .frame(height: min(CGFloat(1 + groups.count + workspaceCount) * 34 + 12, 180))
    }

    private struct DeviceGroup {
        let id: String
        let name: String
        let grants: [PeerGrant]
    }

    private var deviceGroups: [DeviceGroup] {
        Dictionary(grouping: app.outgoingPeerGrants, by: \.host.id)
            .compactMap { id, grants in
                guard let host = grants.first?.host else { return nil }
                return DeviceGroup(id: id, name: host.name, grants: grants.sorted {
                    $0.workspaceName == $1.workspaceName ? $0.id < $1.id : $0.workspaceName < $1.workspaceName
                })
            }
            .sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }
    }

    private func isSelected(_ grants: [PeerGrant]) -> Bool {
        showsRemote && grants.contains { $0.id == workbench.grantID }
    }

    private func deviceButton(_ name: String, icon: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(name, systemImage: icon)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(selected ? Color.accentColor.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct PeerSessionSidebar: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var workbench: PeerWorkbench

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("会话").font(.headline)
                Spacer()
                if workbench.connection == .direct {
                    Button { Task { await workbench.refresh(using: app, list: true) } } label: {
                        Image(systemName: "arrow.clockwise").frame(width: 20, height: 20)
                    }
                    .buttonStyle(.borderless)
                    .help("刷新会话列表")
                    .accessibilityLabel("刷新会话列表")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .overlay(alignment: .bottom) { Divider() }

            List(workbench.sessions, selection: $workbench.selectedSession) { session in
                SessionSidebarRowContent(
                    title: session.name,
                    toolKey: session.toolKey ?? "ACP",
                    status: status(for: session)
                )
                .tag(session.id)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
        .onChange(of: workbench.selectedSession) { Task { await workbench.selectSession(using: app) } }
    }

    private func status(for session: PeerSessionSummary) -> SessionDisplayStatus {
        if let conversation = workbench.conversation, conversation.sessionId == session.id {
            return conversation.displayStatus
        }
        if let state = session.state.flatMap(StructuredSessionState.init(rawValue:)) { return .agent(state) }
        return SessionDisplayStatus(label: "在线", color: .secondary)
    }
}

struct PeerWorkbenchView: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var workbench: PeerWorkbench
    @State private var confirmDiscard = false

    private var selectedGrant: PeerGrant? {
        app.outgoingPeerGrants.first { $0.id == workbench.grantID }
    }

    var body: some View {
        VStack(spacing: 0) {
            SessionHeader(
                title: workbench.sessions.first { $0.id == workbench.selectedSession }?.name
                    ?? selectedGrant?.host.name ?? "远端会话",
                directory: [selectedGrant?.host.name, selectedGrant?.workspaceName].compactMap { $0 }.joined(separator: " · "),
                mode: workbench.conversation == nil ? "P2P" : "ACP",
                status: workbench.conversation?.displayStatus ?? connectionStatus
            ) {
                if workbench.connection == .disconnected {
                    if let selectedGrant {
                        Button("重新连接") { Task { await workbench.connect(selectedGrant.id, using: app) } }
                    }
                } else {
                    Button("断开直连") { Task { await workbench.disconnect(using: app) } }
                }
            }

            if let message = workbench.message {
                HStack {
                    Text(message).font(.callout).textSelection(.enabled)
                    Spacer()
                    if workbench.canCheck {
                        Button("查询原操作") { Task { await workbench.check(using: app) } }
                    }
                    if workbench.canDismissReceipt {
                        Button("清除记录…") { confirmDiscard = true }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                Divider()
            }

            if let conversation = workbench.conversation {
                conversationView(conversation)
                    .id(conversation.sessionId)
            } else if workbench.connection == .direct {
                ContentUnavailableView(
                    workbench.sessions.isEmpty ? "暂无远端 ACP 会话" : "选择一个远端 ACP 会话",
                    systemImage: "bubble.left.and.bubble.right"
                )
            } else {
                ContentUnavailableView(connectionStatus.label, systemImage: "link",
                                       description: Text("从左侧选择开启 P2P 的 Mac。"))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(2)) } catch { break }
                await workbench.refresh(using: app)
            }
        }
        .confirmationDialog("清除未知结果的操作记录？", isPresented: $confirmDiscard) {
            Button("清除记录", role: .destructive) { workbench.dismissReceipt() }
        } message: {
            Text("远端可能已经执行该操作。清除后将无法从此窗口查询原回执。")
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
        let draftRequest = promptRequest(sessionID: conversation.sessionId)
        let tooLong = !draftRequest.promptFits
        let canSend = workbench.canOperate && conversation.ready && !tooLong
            && !workbench.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let send = {
            guard workbench.canOperate, workbench.conversation?.ready == true else { return }
            let request = promptRequest(sessionID: conversation.sessionId)
            guard request.promptFits, let text = request.text,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            submit(request)
        }

        return VStack(spacing: 0) {
            AgentTranscript(sessionID: conversation.sessionId, isRunning: conversation.running) {
                ForEach(conversation.messages) { item in
                    AgentMessageBubble(
                        message: AgentMessageViewState(id: item.id, role: item.role == "user" ? .user : .assistant,
                                                       text: item.text, isStreaming: false, sourceID: item.id, turnID: nil),
                        sessionID: conversation.sessionId, allowsFileLinks: false
                    )
                }
            }
            .overlay(alignment: .topTrailing) { approvalPanel(for: conversation) }

            AgentComposer(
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
                if tooLong {
                    Text("消息超过直连长度上限。请分段发送。")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } input: {
                AgentPromptEditor(text: $workbench.draft, shortcut: app.acpSendShortcut, send: send)
            } settings: {
                EmptyView()
            }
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

    private func promptRequest(sessionID: UUID) -> PeerCommandRequest {
        .init(type: "turn.start", sessionId: sessionID, commandId: UUID(), text: workbench.draft)
    }

    private func submit(_ request: PeerCommandRequest) {
        Task { await workbench.send(request, using: app) }
    }

    private func resolve(_ approval: PeerConversation.Approval, decision: String, sessionID: UUID) {
        submit(.init(type: "approval.resolve", sessionId: sessionID, commandId: UUID(),
                     approvalId: approval.id, turnId: approval.turnId, decision: decision))
    }
}

private extension PeerConversation {
    var displayStatus: SessionDisplayStatus {
        if let state = state.flatMap(StructuredSessionState.init(rawValue:)) { return .agent(state) }
        if !approvals.isEmpty { return .agent(.awaitingApproval) }
        if activeTurnId != nil { return .agent(.running) }
        return ready ? .agent(.ready) : .init(label: "不可发送", color: .secondary)
    }

    var running: Bool {
        if let state = state.flatMap(StructuredSessionState.init(rawValue:)) { return state == .running }
        return activeTurnId != nil && approvals.isEmpty
    }
}
