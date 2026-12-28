import AppKit
import SwiftUI

struct SessionSidebar: View {
    @EnvironmentObject private var app: AppModel
    @EnvironmentObject private var peer: PeerWorkbench
    let sessions: [ManagedSession]
    @Binding var showsRemote: Bool
    @Binding var selection: UUID?
    @Binding var tab: SessionSidebarTab
    let closeAction: (UUID) -> Void
    let deleteHistoryAction: (CopilotHistorySession) -> Void
    let closePeerSession: (PeerSessionSummary) -> Void
    let openLocalWindow: () -> Void
    let createPeerSession: () -> Void
    let openPeerWindow: (PeerGrant, PeerSessionSummary) -> Void
    @State private var localExpanded = true
    @State private var expandedDevices: Set<String> = []
    @State private var expandedWorkspaces: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("设备与会话").font(.headline)
                Spacer()
                let title = showsRemote ? "新建远端会话" : "新建本地窗口"
                Button(action: showsRemote ? createPeerSession : openLocalWindow) {
                    Label(title, systemImage: "plus")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help(title)
                .disabled(showsRemote && peer.hasPendingCommand)
            }
            .padding(.horizontal, 14)
            .frame(height: sessionHeaderHeight)
            .overlay(alignment: .bottom) { Divider() }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    branch("本机", icon: "desktopcomputer", expanded: localExpanded, selected: !showsRemote,
                           toggle: { localExpanded.toggle() }) {
                        localExpanded = true
                        showsRemote = false
                    }
                    if localExpanded {
                        localSessions.padding(.leading, 18)
                    }

                    ForEach(devices) { device in
                        branch(device.name, icon: "macbook", expanded: expandedDevices.contains(device.id),
                               selected: showsRemote && device.grants.contains { $0.id == peer.grantID },
                               toggle: { toggleDevice(device) }) {
                            expandedDevices.insert(device.id)
                            if let grant = device.grants.first(where: { $0.id == peer.grantID }) ?? device.grants.first {
                                select(grant)
                            }
                        }
                        if expandedDevices.contains(device.id) {
                            ForEach(device.grants) { grant in
                                let selected = peer.grantID == grant.id
                                branch(grant.workspaceName, icon: "folder",
                                       expanded: expandedWorkspaces.contains(grant.id), selected: showsRemote && selected,
                                       toggle: { toggleWorkspace(grant) }, select: { select(grant) })
                                .padding(.leading, 18)
                                if expandedWorkspaces.contains(grant.id) {
                                    remoteSessions(in: grant).padding(.leading, 36)
                                }
                            }
                        }
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: .infinity)

            ConnectionFooter()
                .overlay(alignment: .top) { Divider() }
        }
        .frame(maxHeight: .infinity)
        .background(Color(nsColor: .controlBackgroundColor))
        .transaction { $0.disablesAnimations = true }
        .onChange(of: peer.grantID, initial: true) {
            if let grant = app.outgoingPeerGrants.first(where: { $0.id == peer.grantID }) {
                expandedDevices.insert(grant.host.id)
                expandedWorkspaces.insert(grant.id)
            }
        }
    }

    @ViewBuilder private var localSessions: some View {
        Picker("本机会话类型", selection: $tab) {
            ForEach(SessionSidebarTab.allCases, id: \.self) { item in
                Text(item.rawValue).tag(item)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .padding(.vertical, 4)
        .padding(.trailing, 5)

        if tab == .history {
            ForEach(app.copilotHistory) { archive in
                HistorySidebarRow(archive: archive, isSelected: selection == archive.id && !showsRemote,
                                  selectAction: { selectLocal(archive.id) }, deleteAction: { deleteHistoryAction(archive) })
            }
        } else {
            ForEach(sessions.filter(tab.contains)) { session in
                ClosableSessionSidebarRow(session: session, terminalSession: app.terminalSessions[session.id],
                                          structuredSession: app.structuredSession(id: session.id),
                                          isSelected: selection == session.id && !showsRemote,
                                          selectAction: { selectLocal(session.id) }, closeAction: { closeAction(session.id) })
            }
        }
    }

    @ViewBuilder private func remoteSessions(in grant: PeerGrant) -> some View {
        let children = peer.sessions(in: grant.id)
        let isConnected = peer.grantID == grant.id && peer.connection == .direct
        ForEach(children) { session in
            let isSelected = showsRemote && isConnected && peer.selectedSession == session.id
            row(selected: isSelected) {
                select(grant, sessionID: session.id)
            } label: {
                SessionSidebarRowContent(title: session.name, toolKey: session.toolKey ?? "ACP",
                                         status: status(for: session, isSelected: isSelected))
            }
            .contextMenu {
                Button("在新窗口打开") { openPeerWindow(grant, session) }
                if isConnected, peer.workspaceFeatures != nil {
                    Button("关闭会话", role: .destructive) { closePeerSession(session) }
                }
            }
        }
        if children.isEmpty {
            if isConnected {
                Text("暂无会话").font(.caption).foregroundStyle(.secondary).padding(.vertical, 4)
            } else {
                Button("连接查看会话") { select(grant) }
                    .buttonStyle(.link)
                    .font(.caption)
                    .padding(.vertical, 4)
            }
        }
    }

    private func status(for session: PeerSessionSummary, isSelected: Bool) -> SessionDisplayStatus {
        if session.runtimeMode == .pty {
            if isSelected, let terminal = peer.terminal { return .terminal(terminal.state) }
            if let state = session.state.flatMap(SessionState.init(rawValue:)) { return .terminal(state) }
        } else {
            if isSelected, let conversation = peer.conversation { return conversation.displayStatus }
            if let state = session.state.flatMap(StructuredSessionState.init(rawValue:)) { return .agent(state) }
        }
        return .init(label: "在线", color: .secondary)
    }

    private func branch(_ name: String, icon: String, expanded: Bool, selected: Bool,
                        toggle: @escaping () -> Void, select: @escaping () -> Void) -> some View {
        HStack(spacing: 3) {
            Button(action: toggle) {
                Image(systemName: expanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "收起\(name)" : "展开\(name)")
            row(selected: selected, select: select) {
                Label(name, systemImage: icon)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
            }
        }
    }

    private func row<Label: View>(selected: Bool, select: @escaping () -> Void,
                                  @ViewBuilder label: () -> Label) -> some View {
        Button(action: select) {
            label()
                .frame(maxWidth: .infinity, minHeight: 26, alignment: .leading)
                .padding(.horizontal, 5)
                .contentShape(Rectangle())
                .background(selected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private struct Device: Identifiable {
        let id: String
        let name: String
        let grants: [PeerGrant]
    }

    private var devices: [Device] {
        Dictionary(grouping: app.outgoingPeerGrants, by: \.host.id)
            .compactMap { id, grants in
                guard let host = grants.first?.host else { return nil }
                return Device(id: id, name: host.name, grants: grants.sorted {
                    ($0.workspaceName, $0.id) < ($1.workspaceName, $1.id)
                })
            }
            .sorted { ($0.name, $0.id) < ($1.name, $1.id) }
    }

    private func selectLocal(_ id: UUID) {
        selection = id
        showsRemote = false
    }

    private func select(_ grant: PeerGrant, sessionID: UUID? = nil) {
        expandedDevices.insert(grant.host.id)
        expandedWorkspaces.insert(grant.id)
        showsRemote = true
        Task { await peer.connect(grant.id, select: sessionID, using: app) }
    }

    private func toggleDevice(_ device: Device) {
        if !expandedDevices.insert(device.id).inserted { expandedDevices.remove(device.id) }
    }

    private func toggleWorkspace(_ grant: PeerGrant) {
        if !expandedWorkspaces.insert(grant.id).inserted {
            expandedWorkspaces.remove(grant.id)
        }
    }

    private struct HistorySidebarRow: View {
        let archive: CopilotHistorySession
        let isSelected: Bool
        let selectAction: () -> Void
        let deleteAction: () -> Void
        @State private var isHovered = false

        var body: some View {
            HStack(spacing: 8) {
                Button(action: selectAction) {
                    HStack(spacing: 8) {
                        Image(systemName: "clock.arrow.circlepath")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(archive.displayName).lineLimit(1)
                            Text(archive.status == "failed" ? "失败 · Copilot" : "已结束 · Copilot")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                if archive.status == "finished" || archive.status == "failed" {
                    Button(action: deleteAction) {
                        Image(systemName: "trash")
                            .frame(width: 18, height: 18)
                    }
                    .buttonStyle(.borderless)
                    .opacity(isHovered || isSelected ? 1 : 0)
                    .allowsHitTesting(isHovered || isSelected)
                    .help("删除历史")
                    .accessibilityLabel("删除历史")
                }
            }
            .padding(.vertical, 3)
            .padding(.horizontal, 5)
            .background(isSelected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .onHover { isHovered = $0 }
        }
    }

}

private struct ClosableSessionSidebarRow: View {
    let session: ManagedSession
    let terminalSession: LocalTerminalSession?
    let structuredSession: LocalStructuredAgentSession?
    let isSelected: Bool
    let selectAction: () -> Void
    let closeAction: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: selectAction) {
                SessionSidebarRow(session: session, terminalSession: terminalSession, structuredSession: structuredSession)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            Button(action: closeAction) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(session.projectID != nil && structuredSession == nil && session.state != .finished && session.state != .failed)
            .opacity(isHovered || isSelected ? 1 : 0)
            .allowsHitTesting(isHovered || isSelected)
            .help(session.state == .finished || session.state == .failed ? "删除历史" : "关闭会话")
            .accessibilityLabel(session.projectID != nil && structuredSession == nil ? "删除历史" : "关闭会话")
        }
        .padding(.horizontal, 5)
        .background(isSelected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 5))
        .onHover { isHovered = $0 }
    }
}

private struct SessionSidebarRow: View {
    let session: ManagedSession
    let terminalSession: LocalTerminalSession?
    let structuredSession: LocalStructuredAgentSession?

    @ViewBuilder
    var body: some View {
        if let terminalSession {
            ActiveSessionSidebarRow(session: session, activeSession: terminalSession)
        } else if let structuredSession {
            StructuredSessionSidebarRow(session: session, activeSession: structuredSession)
        } else {
            SessionSidebarRowContent(
                session: session,
                title: session.displayName,
                status: .terminal(session.state)
            )
        }
    }
}

private struct StructuredSessionSidebarRow: View {
    let session: ManagedSession
    @ObservedObject var activeSession: LocalStructuredAgentSession

    var body: some View {
        SessionSidebarRowContent(
            session: session,
            title: session.displayName,
            status: session.projectID != nil && activeSession.state == .ready
                ? SessionDisplayStatus(label: "等待下一轮", color: .secondary)
                : .agent(activeSession.state)
        )
    }
}

private struct ActiveSessionSidebarRow: View {
    let session: ManagedSession
    @ObservedObject var activeSession: LocalTerminalSession

    var body: some View {
        SessionSidebarRowContent(
            session: session,
            title: session.displayName,
            status: .terminal(activeSession.state)
        )
    }
}

struct SessionSidebarRowContent: View {
    let title: String
    let toolKey: String
    let status: SessionDisplayStatus
    var project: String?
    var help: String

    init(session: ManagedSession, title: String, status: SessionDisplayStatus) {
        self.init(title: title, toolKey: session.toolID, status: status, project: session.projectID,
                  help: session.projectID != nil ? "项目调用：\(session.displayName)" : session.directory.path)
    }

    init(title: String, toolKey: String, status: SessionDisplayStatus, project: String? = nil, help: String? = nil) {
        self.title = title
        self.toolKey = toolKey
        self.status = status
        self.project = project
        self.help = help ?? title
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: BuiltInTool(rawValue: toolKey)?.iconName ?? "terminal")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(status.color)
                .frame(width: 24, height: 24)
                .background(status.color.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6))

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                if let project {
                    Text("\(project) · 对话")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 5) {
                    Circle()
                        .fill(status.color)
                        .frame(width: 6, height: 6)
                    Text(toolName)
                    Text("·")
                    Text(status.label)
                        .fixedSize()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, 3)
        .help(help)
    }

    private var toolName: String {
        BuiltInTool(rawValue: toolKey)?.displayName ?? toolKey
    }
}

private struct ConnectionFooter: View {
    @EnvironmentObject private var appModel: AppModel
    @State private var isShowingErrorDetail = false

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(appModel.connectionState.color)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text("Server \(appModel.connectionState.label)")
                    .font(.caption.weight(.medium))
                if let errorMessage = appModel.errorMessage {
                    Button {
                        isShowingErrorDetail = true
                    } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(errorMessage)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 8, weight: .semibold))
                        }
                        .font(.caption2)
                        .foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .help("点击查看并复制完整错误信息")
                    .popover(isPresented: $isShowingErrorDetail, arrowEdge: .bottom) {
                        ErrorDiagnosticPopover(message: errorMessage)
                    }
                }
            }
            Spacer()
            SettingsLink {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("设置")
        }
        .padding(.horizontal, 12)
        .frame(height: 58)
    }
}

private struct ErrorDiagnosticPopover: View {
    let message: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("错误详情", systemImage: "xmark.octagon.fill")
                    .font(.headline)
                    .foregroundStyle(.red)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message, forType: .string)
                } label: {
                    Label("复制", systemImage: "doc.on.doc")
                }
            }

            ScrollView {
                Text(message)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(16)
        .frame(width: 460, height: 240)
    }
}
