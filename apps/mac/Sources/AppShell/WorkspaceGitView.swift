import SwiftUI

struct WorkspaceGitView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appModel: AppModel
    @State var directory: URL
    @State private var snapshot: WorkspaceGitSnapshot?
    @State private var diff: String?
    @State private var diffTitle = ""
    @State private var error: String?
    @State private var notice: String?
    @State private var busy = false
    @State private var confirmation: SyncAction?

    private enum SyncAction: String, Identifiable {
        case pull = "Pull", push = "Push"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("项目 Git", systemImage: "point.3.connected.trianglepath.dotted").font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("选择目录…", action: chooseDirectory).disabled(busy)
                Button("刷新") { refresh() }.disabled(busy)
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            }
            Text(directory.path).font(.caption).textSelection(.enabled).foregroundStyle(.secondary)
            if let snapshot {
                HStack {
                    Text(snapshot.branch.isEmpty ? "未知分支" : snapshot.branch).bold()
                    if let upstream = snapshot.upstream { Text("→ \(upstream)") }
                    if let ahead = snapshot.ahead, let behind = snapshot.behind {
                        Text("领先 \(ahead) · 落后 \(behind)（上次 Fetch）").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Pull") { confirmation = .pull }.disabled(busy || snapshot.target == nil)
                    Button("Push") { confirmation = .push }.disabled(busy || snapshot.target == nil)
                }
                if snapshot.target == nil { Text("没有可用上游；请在终端配置后刷新。").foregroundStyle(.secondary) }
                if snapshot.files.isEmpty && !snapshot.truncated { Text("没有本地变更").foregroundStyle(.secondary) }
                if snapshot.truncated { Text("部分文件未显示。").foregroundStyle(.secondary) }
                if !snapshot.files.isEmpty {
                    List(snapshot.files) { file in
                        HStack {
                            Text(file.code).font(.body.monospaced()).foregroundStyle(.secondary)
                            Text(file.path).lineLimit(1).truncationMode(.middle).help(file.path)
                            Spacer()
                            if file.code == "??" {
                                Text("未跟踪").foregroundStyle(.secondary)
                            } else if file.conflicted {
                                Text("冲突 · 请在终端处理").foregroundStyle(.secondary)
                            } else {
                                if file.staged { Button("已暂存") { showDiff(file, staged: true) } }
                                if file.unstaged { Button("未暂存") { showDiff(file, staged: false) } }
                            }
                        }
                        .buttonStyle(.borderless)
                    }
                    .frame(minHeight: 110, idealHeight: 190)
                    .disabled(busy)
                }
            }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            if let error { Text(error).foregroundStyle(.red) }
            Divider()
            Text(diff == nil ? "选择已暂存或未暂存的变更查看 Diff" : diffTitle).font(.caption)
            ScrollView([.horizontal, .vertical]) {
                if let diff {
                    Text(verbatim: diff.isEmpty ? "没有文本差异" : diff)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(minHeight: 180, maxHeight: .infinity)
        }
        .padding(18)
        .frame(minWidth: 690, idealWidth: 780, minHeight: 430, idealHeight: 530)
        .onAppear { refresh() }
        .interactiveDismissDisabled(busy)
        .confirmationDialog("确认 Git 操作", isPresented: Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }
        ), titleVisibility: .visible, presenting: confirmation) { action in
            Button(action.rawValue) { sync(action) }
        } message: { action in
            let branch = snapshot?.branch ?? ""
            let target = snapshot?.target?.displayName ?? ""
            Text(action == .pull ? "\(target) → \(branch)（仅快进）" : "\(branch) → \(target)（不强制推送）")
        }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.directoryURL = directory
        if panel.runModal() == .OK, let url = panel.url {
            directory = url
            refresh()
        }
    }

    private func refresh() {
        snapshot = nil
        diff = nil
        perform(.status) {
            snapshot = $0.snapshot
            if let root = $0.root { directory = root }
        }
    }

    private func showDiff(_ file: WorkspaceGitFile, staged: Bool) {
        diff = nil
        diffTitle = "\(staged ? "已暂存" : "未暂存") · \(file.path)"
        perform(.diff(file.path, staged: staged)) { diff = $0.diff }
    }

    private func sync(_ action: SyncAction) {
        guard let target = snapshot?.target else { return }
        snapshot = nil
        diff = nil
        perform(action == .pull ? .pull(target) : .push(target)) { _ in
            refresh()
            notice = "\(action.rawValue) 已完成。"
        }
    }

    private func perform(_ action: WorkspaceGitAction, update: @escaping (WorkspaceGitOutput) -> Void) {
        busy = true
        error = nil
        notice = nil
        let directory = directory
        Task {
            do {
                let result = try await appModel.workspaceGit.run(action, in: directory, requireRoot: action.writes)
                busy = false
                update(result)
            } catch {
                busy = false
                self.error = error.localizedDescription
            }
        }
    }
}
