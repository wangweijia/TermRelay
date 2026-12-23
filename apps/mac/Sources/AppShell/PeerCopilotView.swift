import SwiftUI

struct PeerCopilotView: View {
    @ObservedObject var workbench: PeerWorkbench
    let grant: PeerGrant
    let root: URL
    @Environment(\.dismiss) private var dismiss
    @State private var session = UUID()
    @State private var draft = ""
    @State private var transcript = ""
    @State private var busy = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Copilot · \(grant.host.name)", systemImage: "desktopcomputer")
                    .font(.headline)
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("本机项目：\(root.path)").lineLimit(1).truncationMode(.middle).help(root.path)
            Text("修改直接写入本机。读取的代码和测试输出会发送给远端 Copilot 和模型服务，可能保留在其历史中。")
                .font(.callout).foregroundStyle(.secondary)
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    Text(transcript.isEmpty ? "描述你希望 Copilot 在本机项目中完成的修改。" : transcript)
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    Color.clear.frame(height: 1).id("bottom")
                }.onChange(of: transcript) { _, _ in reader.scrollTo("bottom") }
            }
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            HStack(alignment: .bottom) {
                TextField("发给远端 Copilot", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(2...6)
                if busy {
                    ProgressView().controlSize(.small)
                    Button("停止并结束会话") { end() }
                } else {
                    Button("发送", action: send).keyboardShortcut(.return, modifiers: .command)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || workbench.connection != .direct || workbench.grantID != grant.id)
                }
            }
        }
        .padding(20).frame(minWidth: 620, minHeight: 460)
        .onDisappear { end() }
    }

    private func end() {
        let old = session
        session = UUID()
        if busy { transcript += "\n会话已结束。已写入的修改不会撤销，下一条消息将新建会话。\n" }
        busy = false
        Task { await workbench.transport.endProject(session: old) }
    }

    private func send() {
        let prompt = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = session
        busy = true
        failure = nil
        draft = ""
        transcript += "\n你：\(prompt)\n\nCopilot：\n"
        Task {
            do {
                try await workbench.transport.promptProject(grantID: grant.id, session: current, root: root, text: prompt) { frame in
                    Task { @MainActor in
                        guard current == session else { return }
                        switch frame.type {
                        case .tool:
                            transcript += "· \(frame.name ?? "") \(frame.arguments?["path"] ?? "")\n"
                        case .output: transcript += frame.text ?? ""
                        case .error: failure = frame.text; busy = false
                        case .done: busy = false
                        default: break
                        }
                        if transcript.utf8.count > 256 * 1024 { transcript = String(transcript.suffix(64000)) }
                    }
                }
            } catch {
                guard current == session else { return }
                failure = error.localizedDescription
                busy = false
                if draft.isEmpty { draft = prompt }
            }
        }
    }
}
