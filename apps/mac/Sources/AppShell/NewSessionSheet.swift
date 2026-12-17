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
    let workspace: PeerGrant
    let tools: [String]
    let subdirectories: (String?) async throws -> [String]
    let create: (PeerSessionLaunch) async -> Bool
    @State private var toolKey = ""
    @State private var name = ""
    @State private var subdirectory = ""
    @State private var folder = ""
    @State private var folderDraft = ""
    @State private var creatingFolder = false
    @State private var browsing = false
    @State private var error: String?

    private var directory: String? { subdirectory.isEmpty ? nil : subdirectory }
    private var newFolder: String? { folder.isEmpty ? nil : folder }
    private var valid: Bool {
        tools.contains(toolKey) && name.count <= 128
            && (directory.map(RemoteSessionStart.isValidSubdirectory) ?? true)
            && (newFolder.map(RemoteSessionStart.isValidFolderName) ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SessionCreationHeader(detail: workspace.host.name)

            VStack(alignment: .leading, spacing: 9) {
                Text("会话名称").font(.headline)
                TextField("会话名称", text: $name, prompt: Text("留空使用默认名称"))
                    .textFieldStyle(.roundedBorder)
            }
            VStack(alignment: .leading, spacing: 9) {
                Text("工作目录").font(.headline)
                HStack {
                    Label(workspace.workspaceName, systemImage: "folder")
                    Spacer()
                    Button("选择…") { browsing = true }
                        .popover(isPresented: $browsing) {
                            PeerDirectoryPicker(root: workspace.workspaceName, list: subdirectories) { path in
                                subdirectory = path
                                browsing = false
                            }
                        }
                    Button("新建文件夹…") {
                        folderDraft = folder
                        creatingFolder = true
                    }
                }
                .padding(12)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
                TextField("相对子目录", text: $subdirectory, prompt: Text("留空使用当前工作区"))
                    .textFieldStyle(.roundedBorder)
                if let newFolder {
                    HStack {
                        Label(newFolder, systemImage: "folder.badge.plus")
                        Spacer()
                        Button("移除") { folder = "" }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 9) {
                Text("会话").font(.headline)
                Picker("终端工具", selection: $toolKey) {
                    ForEach(tools, id: \.self) { key in
                        if let tool = BuiltInTool(rawValue: key) {
                            Label(tool.displayName, systemImage: tool.iconName).tag(key)
                        }
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("创建") {
                    let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let launch = PeerSessionLaunch(toolKey: toolKey, displayName: title.isEmpty ? nil : title,
                                                   subdirectory: directory, newFolder: newFolder)
                    Task {
                        if await create(launch) { dismiss() }
                        else { error = "远端工作区当前不可用，请重新连接后再试。" }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
            }
        }
        .padding(24)
        .frame(width: 560)
        .onAppear { toolKey = tools.first ?? "" }
        .alert("新建文件夹", isPresented: $creatingFolder) {
            TextField("文件夹名称", text: $folderDraft)
            Button("取消", role: .cancel) {}
            Button("使用此名称") { folder = folderDraft }
                .disabled(!RemoteSessionStart.isValidFolderName(folderDraft))
        }
    }
}

private struct PeerDirectoryPicker: View {
    let root: String
    let list: (String?) async throws -> [String]
    let select: (String) -> Void
    @State private var path: [String] = []
    @State private var children: [String] = []
    @State private var error: String?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { if !path.isEmpty { path.removeLast() } } label: {
                    Image(systemName: "chevron.left").accessibilityLabel("上一级")
                }
                .disabled(path.isEmpty)
                Text(([root] + path).joined(separator: " / ")).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button("选择当前目录") { select(path.joined(separator: "/")) }
                    .disabled(loading || error != nil)
            }
            Divider()
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            else if loading { ProgressView().controlSize(.small) }
            else if children.isEmpty { Text("没有子目录").foregroundStyle(.secondary) }
            else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(children, id: \.self) { child in
                            Button { path.append(child) } label: {
                                Label(child, systemImage: "folder")
                                    .frame(maxWidth: .infinity, minHeight: 23, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(width: 420, height: 320)
        .task(id: path) {
            loading = true
            error = nil
            do {
                let entries = try await list(path.isEmpty ? nil : path.joined(separator: "/"))
                if !Task.isCancelled { children = entries }
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
            if !Task.isCancelled { loading = false }
        }
    }
}
