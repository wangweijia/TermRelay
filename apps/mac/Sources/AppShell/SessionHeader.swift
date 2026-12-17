import SwiftUI

let sessionHeaderHeight: CGFloat = 54

struct SessionHeader<Actions: View>: View {
    let title: String
    let directory: String
    let mode: String
    let status: SessionDisplayStatus
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline).lineLimit(1).help(title)
                HStack(spacing: 8) {
                    Text(mode)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .frame(width: 28, alignment: .leading)
                    HStack(spacing: 5) {
                        Circle().fill(status.color).frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                        Text(status.label).font(.caption).lineLimit(1)
                    }
                    .frame(width: 68, alignment: .leading)
                    .accessibilityElement(children: .combine)
                    Text(directory)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(directory)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) { actions }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 16)
        .frame(height: sessionHeaderHeight)
        .background(Color(nsColor: .windowBackgroundColor))
        .overlay(alignment: .bottom) { Divider() }
    }
}

struct SessionDisplayStatus {
    let label: String
    let color: Color

    static func agent(_ state: StructuredSessionState) -> Self {
        switch state {
        case .created, .starting: .init(label: "启动中", color: .orange)
        case .ready: .init(label: "空闲", color: .secondary)
        case .running: .init(label: "执行中", color: .green)
        case .awaitingApproval: .init(label: "等待审批", color: .orange)
        case .awaitingUserInput: .init(label: "等待回答", color: .orange)
        case .interrupting: .init(label: "中断中", color: .orange)
        case .degraded: .init(label: "连接受限", color: .orange)
        case .finished: .init(label: "已结束", color: .secondary)
        case .failed: .init(label: "失败", color: .red)
        }
    }

    static func terminal(_ state: SessionState) -> Self {
        switch state {
        case .starting: .init(label: "启动中", color: .orange)
        case .running: .init(label: "运行中", color: .green)
        case .stopping: .init(label: "停止中", color: .orange)
        case .finished: .init(label: "已结束", color: .secondary)
        case .failed: .init(label: "失败", color: .red)
        }
    }
}
