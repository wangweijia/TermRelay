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
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("创建新会话")
                        .font(.title2.weight(.semibold))
                    Text("命名会话，选择工具以及交互模式。")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }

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
