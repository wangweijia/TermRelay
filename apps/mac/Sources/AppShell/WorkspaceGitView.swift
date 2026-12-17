import SwiftUI

struct WorkspaceGitView: View {
    @EnvironmentObject private var appModel: AppModel
    @State private var directory: URL?
    @State private var root: URL?
    @State private var snapshot: WorkspaceGitSnapshot?
    @State private var fetchState: String?
    @State private var diff: Diff?
    @State private var commitMessage = ""
    @State private var error: String?
    @State private var notice: String?
    @State private var busy = false
    @State private var fetching = false
    @State private var confirmation: SyncConfirmation?
    let allowsDirectorySelection: Bool
    private let directoryLabel: String?
    private let remoteRun: ((WorkspaceGitAction, URL?) async throws -> WorkspaceGitOutput)?
    let close: () -> Void

    private struct Diff {
        let title: String
        let text: String
    }

    private struct SyncConfirmation {
        let isPull: Bool
        let target: WorkspaceGitTarget

        var title: String { isPull ? "Pull" : "Push" }
        var action: WorkspaceGitAction { isPull ? .pull(target) : .push(target) }
        var message: String {
            let branch = target.branch.dropFirst("refs/heads/".count)
            return isPull ? "\(target.displayName) → \(branch)（仅快进）"
                          : "\(branch) → \(target.displayName)（不强制推送）"
        }
    }

    init(directory: URL, allowsDirectorySelection: Bool = false, close: @escaping () -> Void) {
        _directory = State(initialValue: directory)
        self.allowsDirectorySelection = allowsDirectorySelection
        self.directoryLabel = nil
        self.remoteRun = nil
        self.close = close
    }

    init(directoryLabel: String, run: @escaping (WorkspaceGitAction, URL?) async throws -> WorkspaceGitOutput,
         close: @escaping () -> Void) {
        _directory = State(initialValue: nil)
        self.allowsDirectorySelection = false
        self.directoryLabel = directoryLabel
        self.remoteRun = run
        self.close = close
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                if diff != nil {
                    Button("返回变更") { diff = nil }
                        .keyboardShortcut(.cancelAction)
                } else {
                    Label(allowsDirectorySelection ? "项目 Git" : "会话 Git",
                          systemImage: "point.3.connected.trianglepath.dotted").font(.headline)
                }
                Spacer()
                ProgressView().controlSize(.small)
                    .opacity(busy ? 1 : 0)
                    .accessibilityHidden(!busy)
                if allowsDirectorySelection {
                    Button("选择目录…", action: chooseDirectory).disabled(busy)
                }
                Button("刷新（Fetch）", action: refresh).disabled(busy)
                Button("关闭", action: close)
                    .keyboardShortcut(diff == nil ? .cancelAction : nil)
                    .disabled(busy)
            }
            Text(directoryLabel ?? (root ?? directory)?.path ?? "")
                .font(.caption).textSelection(.enabled).foregroundStyle(.secondary)
            let status = error ?? notice ?? (busy ? (fetching ? "正在刷新远端…" : "正在读取或更新 Git…") : "")
            Text(status)
                .foregroundStyle(error == nil ? Color.secondary : Color.red)
                .lineLimit(2)
                .frame(height: 34, alignment: .topLeading)
                .help(status)
                .accessibilityHidden(status.isEmpty)
            Divider()
            ZStack(alignment: .topLeading) {
                if let snapshot {
                    ScrollView {
                        overview(snapshot)
                    }
                    .opacity(diff == nil ? 1 : 0)
                    .allowsHitTesting(diff == nil)
                    .disabled(diff != nil)
                    .accessibilityHidden(diff != nil)
                }
                if let diff {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(diff.title).font(.headline).textSelection(.enabled)
                        ScrollView([.horizontal, .vertical]) {
                            Text(verbatim: diff.text.isEmpty ? "没有文本差异。" : diff.text)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(16)
        .onAppear(perform: refresh)
        .interactiveDismissDisabled(busy)
        .confirmationDialog("确认 Git 操作", isPresented: Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible, presenting: confirmation) { action in
            Button(action.title) { update(action.action, notice: "\(action.title) 已完成。") }
        } message: { action in
            Text(action.message)
        }
    }

    private func overview(_ snapshot: WorkspaceGitSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if fetchState == "failed" {
                Text("Fetch 失败，以下远端信息来自本机上次同步。").foregroundStyle(.secondary)
            } else if fetchState == "no_remotes" {
                Text("此仓库尚未配置远端。").foregroundStyle(.secondary)
            }
            HStack {
                Text(snapshot.branch.isEmpty ? "未知分支" : snapshot.branch).bold()
                if let upstream = snapshot.upstream { Text("→ \(upstream)") }
                if let ahead = snapshot.ahead, let behind = snapshot.behind {
                    Text("领先 \(ahead) · 落后 \(behind)").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Pull") {
                    if let target = snapshot.target { confirmation = .init(isPull: true, target: target) }
                }
                .disabled(busy || snapshot.target == nil)
                Button("Push") {
                    if let target = snapshot.target { confirmation = .init(isPull: false, target: target) }
                }
                .disabled(busy || snapshot.target == nil)
            }
            if snapshot.target == nil {
                Text("没有可用上游；请在终端配置后刷新。").foregroundStyle(.secondary)
            }
            DisclosureGroup("本地与远端分支") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("远端：\(names(snapshot.remotes))")
                    Text("本地分支：\(names(snapshot.localBranches))")
                    Text("远端分支：\(names(snapshot.remoteBranches))")
                    if snapshot.branchesTruncated == true { Text("部分分支未显示。") }
                }
                .textSelection(.enabled)
            }
            Divider()
            HStack {
                Text("工作区状态").font(.headline)
                Spacer()
                if snapshot.stageAll == true {
                    Button("全部暂存") { update(.stageAll) }
                        .disabled(busy || !snapshot.canStageAll)
                }
            }
            if snapshot.files.isEmpty && !snapshot.truncated {
                Text("没有本地变更。").foregroundStyle(.secondary)
            }
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(snapshot.files) { file in fileRow(file) }
            }
            .disabled(busy)
            if snapshot.truncated { Text("部分文件未显示。").foregroundStyle(.secondary) }
            if !snapshot.files.isEmpty || snapshot.commitToken != nil {
                Divider()
                TextField("提交说明", text: $commitMessage, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
                    .disabled(busy)
                if trimmedMessage.unicodeScalars.count > 4096 {
                    Text("提交说明不能超过 4096 个字符。").foregroundStyle(.secondary)
                }
                Button("提交已暂存变更") {
                    guard let token = snapshot.commitToken else { return }
                    update(.commit(trimmedMessage, token: token), notice: "已提交暂存变更。", clearMessage: true)
                }
                .disabled(busy || !snapshot.canCommit || trimmedMessage.isEmpty || trimmedMessage.unicodeScalars.count > 4096)
            }
        }
        .padding(.trailing, 4)
    }

    private func fileRow(_ file: WorkspaceGitFile) -> some View {
        HStack {
            Text(file.code).font(.body.monospaced()).foregroundStyle(.secondary)
            Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
            Spacer()
            if file.conflicted {
                Text("冲突 · 请在终端处理").foregroundStyle(.secondary)
            } else {
                if file.code == "??" { Text("未跟踪").foregroundStyle(.secondary) }
                if file.staged { Button("暂存 Diff") { showDiff(file, staged: true) } }
                if file.unstaged { Button("未暂存 Diff") { showDiff(file, staged: false) } }
                if file.canStage { Button("暂存") { update(.stage(file.path)) } }
                if file.staged { Button("取消暂存") { update(.unstage(file.path)) } }
            }
        }
        .controlSize(.small)
    }

    private var trimmedMessage: String { commitMessage.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func names(_ names: [String]?) -> String {
        guard let names, !names.isEmpty else { return "无" }
        return names.joined(separator: "、")
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = root ?? directory
        if panel.runModal() == .OK, let url = panel.url {
            directory = url
            root = nil
            snapshot = nil
            fetchState = nil
            commitMessage = ""
            refresh()
        }
    }

    private func refresh() {
        perform(fetch: true) {
            diff = nil
            try await readStatus(fetch: true)
        }
    }

    private func readStatus(fetch: Bool = false) async throws {
        let output = try await run(.overview(fetch: fetch, stageAll: true))
        guard let snapshot = output.snapshot, let root = output.root else { throw WorkspaceGitError.failed }
        self.root = root
        self.snapshot = snapshot
        if fetch { fetchState = snapshot.fetchState }
    }

    private func showDiff(_ file: WorkspaceGitFile, staged: Bool) {
        perform {
            guard root != nil else { throw WorkspaceGitError.notRepository }
            let result = try await run(.diff(file.path, staged: staged))
            guard let text = result.diff else { throw WorkspaceGitError.failed }
            diff = Diff(title: "\(staged ? "已暂存" : "未暂存") · \(file.path)", text: text)
        }
    }

    private func update(_ action: WorkspaceGitAction, notice: String? = nil, clearMessage: Bool = false) {
        perform {
            guard root != nil else { throw WorkspaceGitError.notRepository }
            diff = nil
            do {
                _ = try await run(action)
                if clearMessage { commitMessage = "" }
                self.notice = notice
                try await readStatus()
            } catch {
                snapshot = nil
                throw error
            }
        }
    }

    private func run(_ action: WorkspaceGitAction) async throws -> WorkspaceGitOutput {
        if let remoteRun { return try await remoteRun(action, root) }
        guard let directory else { throw WorkspaceGitError.notRepository }
        return try await appModel.workspaceGit.run(action, in: directory, expectedRoot: root)
    }

    private func perform(fetch: Bool = false, _ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        fetching = fetch
        error = nil
        notice = nil
        Task {
            defer {
                fetching = false
                busy = false
            }
            do { try await operation() }
            catch { self.error = error.localizedDescription }
        }
    }
}
