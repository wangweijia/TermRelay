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
    @Published var draft = ""

    private struct Command {
        let request: PeerCommandRequest
        let grantID: String
        var awaitingUntil: Date?
    }

    @Published private var pending: Command?
    private var pendingRead: (id: UUID, sessionID: UUID?, deadline: Date)?
    private var connectionGeneration = UUID()

    var canOperate: Bool { connection == .direct && pending == nil }
    var canCheck: Bool { connection == .direct && pending?.grantID == grantID && pending?.awaitingUntil == nil }
    var canDismissReceipt: Bool { pending != nil && pending?.awaitingUntil == nil }

    func connect(_ grantID: String, using app: AppModel) async {
        let generation = UUID()
        connectionGeneration = generation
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
        guard canOperate, let grantID, request.sessionId == conversation?.sessionId else { return }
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
            message = "直连已关闭。请检查远端 Mac、公网授权及两端网络。"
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
            guard let request = pending?.request, pending?.grantID == grantID,
                  UUID(uuidString: acknowledgement.commandId) == request.commandId,
                  UUID(uuidString: acknowledgement.sessionId) == request.sessionId else { return }
            switch acknowledgement.status {
            case "completed":
                if request.type == "turn.start", request.text == draft { draft = "" }
                message = "远端已确认"
                pending = nil
                await refresh(using: app)
            case "rejected":
                pending = nil
                message = acknowledgement.message ?? "远端拒绝该操作"
            default:
                markUnknown()
            }
        }
    }
}

struct PeerWorkbenchView: View {
    @EnvironmentObject private var app: AppModel
    @ObservedObject var workbench: PeerWorkbench
    @State private var grantSelection: String?
    @State private var confirmDiscard = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Picker("远端工作区", selection: $grantSelection) {
                    Text("选择工作区").tag(nil as String?)
                    ForEach(app.outgoingPeerGrants) { grant in
                        Text("\(grant.host.name) · \(grant.workspaceName)").tag(Optional(grant.id))
                    }
                }
                .disabled(workbench.connection != .disconnected)
                if workbench.connection == .disconnected {
                    Button("连接") {
                        if let grantSelection { Task { await workbench.connect(grantSelection, using: app) } }
                    }
                    .disabled(grantSelection == nil)
                } else {
                    Button("断开") { Task { await workbench.disconnect(using: app) } }
                }
                Label(connectionLabel, systemImage: workbench.connection == .direct ? "link.circle.fill" : "link")
                    .foregroundStyle(workbench.connection == .direct ? Color.green : Color.secondary)
                Spacer()
                Button("管理授权") { app.openPeerManagement() }
            }
            .padding(14)

            Divider()
            if workbench.connection == .direct {
                HSplitView {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text("远端会话").font(.headline)
                            Spacer()
                            Button { Task { await workbench.refresh(using: app, list: true) } } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .help("刷新会话列表")
                        }
                        .padding(10)
                        List(workbench.sessions, selection: $workbench.selectedSession) { session in
                            Text(session.name).tag(session.id)
                        }
                    }
                    .frame(minWidth: 185, idealWidth: 220)
                    if let conversation = workbench.conversation {
                        conversationView(conversation)
                            .frame(minWidth: 470, maxWidth: .infinity)
                    } else {
                        ContentUnavailableView("选择一个远端 ACP 会话", systemImage: "bubble.left.and.bubble.right")
                            .frame(minWidth: 470, maxWidth: .infinity)
                    }
                }
            } else if app.outgoingPeerGrants.isEmpty {
                ContentUnavailableView("暂无远端工作区授权", systemImage: "macbook",
                                       description: Text("在两台 Mac 的设置中登记设备，再通过网页批准控制方向和工作区。"))
            } else {
                ContentUnavailableView(connectionLabel, systemImage: "point.3.connected.trianglepath.dotted",
                                       description: Text("选择已授权的 Mac 工作区以打开远端会话。"))
            }

            if let message = workbench.message {
                Divider()
                HStack {
                    Text(message).font(.callout)
                    Spacer()
                    if workbench.canCheck {
                        Button("查询原操作") { Task { await workbench.check(using: app) } }
                    }
                    if workbench.canDismissReceipt {
                        Button("清除记录…") { confirmDiscard = true }
                    }
                }
                .padding(12)
            }
        }
        .frame(minWidth: 760, minHeight: 520)
        .onChange(of: app.outgoingPeerGrants.map(\.id), initial: true) {
            let available = app.outgoingPeerGrants.map(\.id)
            if !available.contains(where: { $0 == grantSelection }) { grantSelection = available.first }
        }
        .onChange(of: workbench.selectedSession) { Task { await workbench.selectSession(using: app) } }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { await workbench.refresh(using: app) }
            }
        }
        .onDisappear { Task { await workbench.disconnect(using: app) } }
        .confirmationDialog("清除未知结果的操作记录？", isPresented: $confirmDiscard) {
            Button("清除记录", role: .destructive) { workbench.dismissReceipt() }
        } message: {
            Text("远端可能已经执行该操作。清除后将无法从此窗口查询原回执。")
        }
    }

    private var connectionLabel: String {
        switch workbench.connection {
        case .connecting: "建立直连中"
        case .direct: "P2P 已连接"
        case .disconnected: "未连接"
        }
    }

    private func conversationView(_ conversation: PeerConversation) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !conversation.options.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(conversation.options) { option in
                            Menu {
                                ForEach(option.choices, id: \.value) { choice in
                                    Button {
                                        submit(.init(type: "config.set", sessionId: conversation.sessionId,
                                                     commandId: UUID(), optionId: option.id, value: choice.value))
                                    } label: {
                                        if choice.value == option.value { Label(choice.name, systemImage: "checkmark") }
                                        else { Text(choice.name) }
                                    }
                                }
                            } label: {
                                Text(option.name + " · " + (option.choices.first { $0.value == option.value }?.name ?? option.value))
                            }
                            .disabled(!workbench.canOperate || !conversation.ready || option.choices.isEmpty)
                        }
                    }
                }
                .padding(12)
                Divider()
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(conversation.messages) { item in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.role == "user" ? "用户" : "助手").font(.caption.bold()).foregroundStyle(.secondary)
                            Text(item.text).textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                    }
                    ForEach(conversation.approvals) { approval in
                        GroupBox(approval.title) {
                            VStack(alignment: .leading, spacing: 8) {
                                if let detail = approval.detail { Text(detail).textSelection(.enabled) }
                                HStack {
                                    if approval.canDeny {
                                        Button("拒绝") { resolve(approval, decision: "deny", sessionID: conversation.sessionId) }
                                    }
                                    if approval.canAllowOnce {
                                        Button("仅本次允许") { resolve(approval, decision: "allowOnce", sessionID: conversation.sessionId) }
                                    }
                                }
                                .disabled(!workbench.canOperate)
                            }
                        }
                    }
                }
                .padding(14)
            }
            .defaultScrollAnchor(.bottom)

            Divider()
            VStack(alignment: .trailing, spacing: 8) {
                TextEditor(text: $workbench.draft)
                    .frame(height: 74)
                    .accessibilityLabel("给远端会话的消息")
                HStack {
                    if let turnID = conversation.activeTurnId {
                        Button("停止运行") {
                            submit(.init(type: "turn.interrupt", sessionId: conversation.sessionId,
                                         commandId: UUID(), turnId: turnID))
                        }
                        .disabled(!workbench.canOperate)
                    }
                    Button("发送") {
                        submit(.init(type: "turn.start", sessionId: conversation.sessionId,
                                     commandId: UUID(), text: workbench.draft))
                    }
                    .keyboardShortcut(.return, modifiers: [.command])
                    .buttonStyle(.borderedProminent)
                    .disabled(!workbench.canOperate || !conversation.ready ||
                              workbench.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              workbench.draft.utf8.count > 48 * 1_024)
                }
            }
            .padding(12)
        }
    }

    private func submit(_ request: PeerCommandRequest) {
        Task { await workbench.send(request, using: app) }
    }

    private func resolve(_ approval: PeerConversation.Approval, decision: String, sessionID: UUID) {
        submit(.init(type: "approval.resolve", sessionId: sessionID, commandId: UUID(),
                     approvalId: approval.id, turnId: approval.turnId, decision: decision))
    }
}
