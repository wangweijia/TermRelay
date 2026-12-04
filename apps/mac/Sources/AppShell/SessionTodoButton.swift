import SwiftUI

struct SessionTodoButton: View {
    @ObservedObject var session: LocalStructuredAgentSession
    @State private var isPresented = false
    @State private var removalError: String?

    private var activeStatus: String? {
        switch session.state {
        case .running: "正在执行"
        case .awaitingApproval: "等待审批"
        case .awaitingUserInput: "等待回答"
        case .interrupting: "正在中断"
        default: session.todo.running == nil ? nil : "执行状态待确认"
        }
    }

    var body: some View {
        Button {
            removalError = nil
            isPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                Label("待办", systemImage: "list.bullet.rectangle")
                if !session.todo.pending.isEmpty {
                    Text(session.todo.pending.count, format: .number)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                if activeStatus != nil {
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 5, height: 5)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityLabel("待办")
        .accessibilityValue("\(session.todo.pending.count) 项等待，\(activeStatus ?? "当前空闲")")
        .help("查看当前会话的待办队列")
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("会话待办").font(.headline)
                    Spacer()
                    Text("\(session.todo.pending.count) 项等待")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Divider()
                if activeStatus != nil || !session.todo.pending.isEmpty {
                    ViewThatFits(in: .vertical) {
                        queueRows.fixedSize(horizontal: false, vertical: true)
                        ScrollView { queueRows }
                    }
                    .frame(maxHeight: 300)
                } else {
                    Text("当前没有待办")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                }
                if let removalError {
                    Label(removalError, systemImage: "exclamationmark.circle")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            .padding(14)
            .frame(width: 380)
        }
    }

    private var queueRows: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let activeStatus {
                VStack(alignment: .leading, spacing: 4) {
                    Label(activeStatus, systemImage: "play.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    if let running = session.todo.running {
                        taskText(running.text)
                    }
                }
                .padding(.bottom, 8)
            }
            ForEach(Array(session.todo.pending.enumerated()), id: \.element.id) { index, item in
                if index > 0 || activeStatus != nil { Divider() }
                HStack(alignment: .top, spacing: 8) {
                    Text("\(index + 1).")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    taskText(item.text)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button {
                        removalError = session.updateTodo(.remove(item.id)).message
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                    .disabled(!session.canUpdateTodo)
                    .help("删除待办")
                    .accessibilityLabel("删除待办 \(index + 1)")
                }
                .padding(.vertical, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func taskText(_ text: String) -> some View {
        Text(verbatim: text)
            .font(.callout)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }
}
