import SwiftUI

struct NewSessionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appModel: AppModel
    let didCreate: () -> Void
    let didResume: (CopilotSavedSession) -> Void
    @State private var savedSessions: [CopilotSavedSession] = []
    @State private var loadingSavedSessions = false
    @State private var savedSessionsError: String?
    @State private var selectedSavedSessionID: String?
    @State private var creatingFolder = false
    @State private var folderName = ""
    @State private var folderError: String?

    var body: some View {
        let availability = appModel.selectedToolAvailability
        VStack(alignment: .leading, spacing: 22) {
            SessionCreationHeader(detail: "命名会话，选择工具以及交互模式。")

            VStack(alignment: .leading, spacing: 9) {
                Text("会话名称")
                    .font(.headline)
                TextField(
                    "会话名称",
                    text: $appModel.sessionName,
                    prompt: Text(appModel.suggestedSessionName)
                )
                .textFieldStyle(.roundedBorder)
                .onChange(of: appModel.sessionName) { _, value in
                    if value.count > 128 {
                        appModel.sessionName = String(value.prefix(128))
                    }
                }
                Text("留空将使用“\(appModel.suggestedSessionName)”。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 9) {
                Text("工作目录")
                    .font(.headline)
                HStack(spacing: 10) {
                    Image(systemName: "folder")
                        .foregroundStyle(.secondary)
                    Text(appModel.workingDirectory.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .help(appModel.workingDirectory.path)
                    Button("选择…") {
                        appModel.chooseWorkingDirectory()
                        folderError = nil
                    }
                    Button("新建文件夹…") {
                        folderName = ""
                        creatingFolder = true
                    }
                }
                .padding(12)
                .background(Color(nsColor: .controlBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 9))
                if let folderError {
                    Text(folderError).font(.caption).foregroundStyle(.red)
                }
            }

            VStack(alignment: .leading, spacing: 9) {
                Text("会话")
                    .font(.headline)
                Picker("终端工具", selection: $appModel.selectedTool) {
                    ForEach(BuiltInTool.allCases) { tool in
                        Label(tool.displayName, systemImage: tool.iconName)
                            .tag(tool)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)

                Label(
                    availability.detail,
                    systemImage: availability.isAvailable
                        ? "checkmark.circle"
                        : "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(
                    availability.isAvailable ? Color.secondary : Color.orange
                )
            }

            if appModel.selectedTool == .codex {
                VStack(alignment: .leading, spacing: 9) {
                    Text("Codex 交互模式")
                        .font(.headline)
                    Text("ACP")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.accentColor.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    Text("通过 Codex App Server 运行；Mac 和 Web 都使用原生 Agent 界面，不启动终端。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if appModel.selectedTool == .dsh {
                VStack(alignment: .leading, spacing: 9) {
                    Text("DeepSeek 交互模式")
                        .font(.headline)
                    Text("ACP")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.accentColor.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    Label(
                        appModel.dshAPIKeyConfigured
                            ? "API Key 已安全保存在这台 Mac"
                            : "请先在设置中配置 DeepSeek API Key",
                        systemImage: appModel.dshAPIKeyConfigured ? "key.fill" : "exclamationmark.triangle"
                    )
                    .font(.caption)
                    .foregroundStyle(appModel.dshAPIKeyConfigured ? Color.secondary : Color.orange)
                    Text("DSH 通过标准 ACP v1 与原生界面交互，不启动终端 UI。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if appModel.selectedTool == .copilot {
                VStack(alignment: .leading, spacing: 9) {
                    Text("GitHub Copilot 交互模式")
                        .font(.headline)
                    Text("ACP")
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.accentColor.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                    Text("通过 Copilot CLI 官方 ACP Server 连接。请先在终端运行 copilot login 完成登录。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("推理强度", selection: $appModel.copilotReasoningEffort) {
                        ForEach(CopilotReasoningEffort.allCases, id: \.self) { effort in
                            Text(effort.displayName).tag(effort)
                        }
                    }
                    Text("创建会话时设置；只有 CLI 通过 ACP 公布推理强度选项时，才能在会话内切换。可用等级取决于模型。")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        Text("继续已有 Copilot 会话")
                            .font(.headline)
                        Spacer()
                        Button("查找当前工作目录的会话") {
                            Task { await loadSavedSessions() }
                        }
                        .disabled(loadingSavedSessions)
                    }
                    if loadingSavedSessions { ProgressView() }
                    if let savedSessionsError {
                        Text(savedSessionsError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                    if !savedSessions.isEmpty {
                        Picker("已有会话", selection: $selectedSavedSessionID) {
                            Text("选择会话").tag(String?.none)
                            ForEach(savedSessions) { session in
                                Text(
                                    session.updatedAt.map { "\(session.title) · \($0.prefix(10))" }
                                        ?? session.title
                                )
                                .tag(Optional(session.id))
                            }
                        }
                        Text("继续原 Copilot 上下文；历史会复制到新的 TermRelay 记录，原记录不变。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let session = savedSessions.first(where: { $0.id == selectedSavedSessionID }) {
                            Button("继续所选会话") {
                                didResume(session)
                                if appModel.errorMessage == nil { dismiss() }
                            }
                        }
                    }
                }
                .onChange(of: appModel.workingDirectory) { _, _ in
                    savedSessions = []
                    selectedSavedSessionID = nil
                    savedSessionsError = nil
                }
            }

            HStack {
                Label(
                    proxySummary,
                    systemImage: appModel.proxyConfiguration(for: appModel.selectedTool).mode == .custom
                        ? "network" : "network.slash"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                Spacer()
                SettingsLink { Text("配置工具路径和代理…") }
                    .font(.caption)
            }

            if let errorMessage = appModel.errorMessage {
                Label(errorMessage, systemImage: "xmark.octagon")
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("创建") {
                    didCreate()
                    if appModel.errorMessage == nil { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(
                    !availability.isAvailable
                        || (appModel.selectedTool == .dsh && !appModel.dshAPIKeyConfigured)
                )
            }
        }
        .padding(24)
        .frame(width: 560)
        .alert("新建文件夹", isPresented: $creatingFolder) {
            TextField("文件夹名称", text: $folderName)
            Button("取消", role: .cancel) {}
            Button("创建并选中") {
                do {
                    try appModel.createWorkingDirectory(folderName.trimmingCharacters(in: .whitespacesAndNewlines))
                    folderError = nil
                } catch {
                    folderError = error.localizedDescription
                }
            }
        } message: {
            Text("在 \(appModel.workingDirectory.path) 下创建文件夹。")
        }
    }

    private var proxySummary: String {
        switch appModel.proxyConfiguration(for: appModel.selectedTool).mode {
        case .inherit: "启动代理：跟随 App 环境"
        case .disabled: "启动代理：已禁用"
        case .custom: "启动代理：使用 \(appModel.selectedTool.displayName) 的独立配置"
        }
    }

    @MainActor
    private func loadSavedSessions() async {
        loadingSavedSessions = true
        defer { loadingSavedSessions = false }
        savedSessionsError = nil
        savedSessions = []
        selectedSavedSessionID = nil
        let directory = appModel.workingDirectory
        do {
            let sessions = try await appModel.listCopilotSessions()
            guard appModel.workingDirectory == directory else { return }
            savedSessions = sessions
            if sessions.isEmpty { savedSessionsError = "当前工作目录没有可继续的 Copilot 会话。" }
        } catch {
            savedSessionsError = error.localizedDescription
        }
    }
}

private struct SessionCreationHeader: View {
    @Environment(\.dismiss) private var dismiss
    let detail: String

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 5) {
                Text("创建新会话").font(.title2.weight(.semibold))
                Text(detail).foregroundStyle(.secondary)
            }
            Spacer()
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭")
        }
    }
}

struct PeerNewSessionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppModel
    @ObservedObject var workbench: PeerWorkbench
    let initialWorkspaceID: String?
    let showPeerWorkbench: () -> Void

    @State private var workspaceID = ""
    @State private var toolKey = ""
    @State private var name = ""
    @State private var path: [String] = []
    @State private var verifiedPath: [String]?
    @State private var folder = ""
    @State private var submitting = false
    @State private var error: String?

    private var workspaces: [PeerGrant] {
        app.outgoingPeerGrants.sorted {
            ($0.host.name, $0.workspaceName, $0.id) < ($1.host.name, $1.workspaceName, $1.id)
        }
    }

    private var workspace: PeerGrant? { workspaces.first { $0.id == workspaceID } }
    private var tools: [String] {
        guard canBrowse else { return [] }
        return workbench.workspaceFeatures?.launchTools.filter { BuiltInTool(rawValue: $0) != nil } ?? []
    }

    private var canBrowse: Bool {
        workspace != nil && workbench.grantID == workspaceID && workbench.connection == .direct
            && workbench.workspaceFeatures != nil
    }

    private var directory: String? { path.isEmpty ? nil : path.joined(separator: "/") }
    private var newFolder: String? { optionalText(folder) }
    private var valid: Bool {
        workbench.canOperate && tools.contains(toolKey) && name.count <= 128
            && (path.isEmpty || verifiedPath == path)
            && (directory.map(RemoteSessionStart.isValidSubdirectory) ?? true)
            && (newFolder.map(RemoteSessionStart.isValidFolderName) ?? true)
    }

    private var destination: String {
        ([workspace?.workspaceName].compactMap { $0 } + path + [newFolder].compactMap { $0 })
            .joined(separator: " / ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("新建远端会话").font(.title2.weight(.semibold))

            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("工作目录").font(.headline)
                    Picker("设备 / 工作区", selection: $workspaceID) {
                        if workspaceID.isEmpty { Text("选择设备 / 工作区").tag("") }
                        ForEach(workspaces) { workspace in
                            Text("\(workspace.host.name) · \(workspace.workspaceName)").tag(workspace.id)
                        }
                    }
                    .labelsHidden()

                    if let workspace, canBrowse {
                        PeerDirectoryPicker(root: workspace.workspaceName, path: $path, verifiedPath: $verifiedPath) { path in
                            try await workbench.subdirectories(path, grantID: workspace.id)
                        }
                        .id(workspace.id)
                    }
                }
                .frame(width: 268, alignment: .leading)

                VStack(alignment: .leading, spacing: 12) {
                    if workspace != nil {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("启动目录").font(.headline)
                            Text(destination)
                                .lineLimit(2)
                                .truncationMode(.middle)
                                .help(destination)
                                .foregroundStyle(.secondary)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                    }

                    Form {
                        TextField("新建文件夹（可选）", text: $folder, prompt: Text("例如 my-app"))
                        Picker("工具 / 模式", selection: $toolKey) {
                            if tools.isEmpty { Text("没有可用选项").tag("") }
                            ForEach(tools, id: \.self) { key in
                                if let tool = BuiltInTool(rawValue: key) {
                                    Text("\(tool.displayName) · \(tool == .shell ? "PTY" : "ACP")").tag(key)
                                }
                            }
                        }
                        TextField("会话名称（可选）", text: $name, prompt: Text("留空使用默认名称"))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 292, alignment: .topLeading)
            .disabled(submitting)

            connectionStatus

            if newFolder.map({ !RemoteSessionStart.isValidFolderName($0) }) == true {
                Text("请输入单个有效的文件夹名称。").foregroundStyle(.red)
            }
            if name.count > 128 { Text("会话名称最多 128 个字符。").foregroundStyle(.red) }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }

            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(submitting)
                Button(submitting ? "创建中…" : "在此创建会话", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(submitting || !valid)
            }
        }
        .padding(24)
        .frame(width: 720)
        .interactiveDismissDisabled(submitting)
        .onChange(of: workspaces.map(\.id), initial: true) { _, ids in
            guard !submitting, !ids.contains(workspaceID) else { return }
            workspaceID = ids.first { $0 == initialWorkspaceID } ?? ids.first ?? ""
        }
        .onChange(of: workspaceID) {
            path = []
            verifiedPath = nil
            folder = ""
            error = nil
        }
        .onChange(of: canBrowse) { _, available in
            if !available { verifiedPath = nil }
        }
        .task(id: workspaceID) {
            guard let workspace else { return }
            await workbench.connect(workspace.id, using: app)
        }
        .onChange(of: tools, initial: true) { _, available in
            if !available.contains(toolKey) { toolKey = available.first ?? "" }
        }
        .transaction { $0.disablesAnimations = true }
    }

    @ViewBuilder private var connectionStatus: some View {
        if workspace == nil {
            Text("没有可用的 P2P 工作区。请确认远端 Mac 已开启跨网连接。")
                .foregroundStyle(.secondary)
        } else if workbench.grantID != workspaceID || workbench.connection == .connecting
                    || (workbench.connection == .direct && !workbench.hasLoadedWorkspace && workbench.message == nil) {
            ProgressView("正在连接并获取可用工具…").controlSize(.small)
        } else if workbench.connection == .disconnected {
            HStack {
                Text(workbench.message ?? "直连未建立。").foregroundStyle(.secondary)
                Button("重新连接") {
                    let id = workspaceID
                    Task { await workbench.connect(id, using: app) }
                }
                .disabled(submitting)
            }
        } else if tools.isEmpty {
            Text(workbench.message ?? "此工作区没有可用的会话工具。").foregroundStyle(.secondary)
        }
    }

    private func optionalText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func submit() {
        guard !submitting, valid else { return }
        let id = workspaceID
        let launch = PeerSessionLaunch(toolKey: toolKey, displayName: optionalText(name),
                                       subdirectory: directory, newFolder: newFolder)
        submitting = true
        error = nil
        Task {
            let result = await workbench.createSession(launch, grantID: id, using: app)
            submitting = false
            if result.succeeded || result.errorCode == "unknown" {
                showPeerWorkbench()
                dismiss()
            } else {
                error = result.message ?? "创建会话失败。"
            }
        }
    }
}

private struct PeerDirectoryPicker: View {
    let root: String
    @Binding var path: [String]
    @Binding var verifiedPath: [String]?
    let list: (String?) async throws -> [String]
    @State private var children: [String] = []
    @State private var error: String?
    @State private var loading = true
    @State private var retry = 0

    private struct Request: Equatable {
        let path: [String]
        let retry: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { navigate(Array(path.dropLast())) } label: {
                    Label("上一级", systemImage: "chevron.left")
                }
                .disabled(path.isEmpty || loading)
                if path.count > 1 {
                    Button("回到根目录") { navigate([]) }
                        .disabled(loading)
                }
            }

            let location = ([root] + path).joined(separator: " / ")
            Text(location)
                .font(.caption)
                .lineLimit(2)
                .truncationMode(.middle)
                .help(location)
                .foregroundStyle(.secondary)

            Group {
                if loading {
                    ProgressView("正在读取目录…").controlSize(.small)
                        .padding(10)
                } else if let error {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(error).foregroundStyle(.red)
                        Button("重试") {
                            loading = true
                            retry += 1
                        }
                    }
                    .padding(10)
                } else if children.isEmpty {
                    Text("当前目录没有可选子目录。")
                        .foregroundStyle(.secondary)
                        .padding(10)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(children, id: \.self) { child in
                                Button { navigate(path + [child]) } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "folder").foregroundStyle(Color.accentColor)
                                        Text(child).lineLimit(1).truncationMode(.middle)
                                        Spacer(minLength: 3)
                                        Image(systemName: "chevron.right")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 9)
                                    .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(child)
                            }
                        }
                        .padding(4)
                    }
                    .id(path)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .frame(height: 184, alignment: .topLeading)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
        }
        .task(id: Request(path: path, retry: retry)) {
            let requestedPath = path
            loading = true
            verifiedPath = nil
            error = nil
            do {
                let entries = try await list(requestedPath.isEmpty ? nil : requestedPath.joined(separator: "/"))
                guard !Task.isCancelled, path == requestedPath else { return }
                children = entries
                verifiedPath = requestedPath
            } catch {
                guard !Task.isCancelled, path == requestedPath else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }

    private func navigate(_ destination: [String]) {
        loading = true
        verifiedPath = nil
        path = destination
    }
}
