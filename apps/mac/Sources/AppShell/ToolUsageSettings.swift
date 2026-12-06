import SwiftUI

struct ToolUsageSettings: View {
    @EnvironmentObject private var appModel: AppModel
    @State private var provider = ToolUsageProvider.codex
    @State private var snapshots: [ToolUsageProvider: Snapshot] = [:]
    @State private var refreshing = false

    private enum Snapshot {
        case loaded([ToolUsageWindow], Date)
        case failed(String)
    }
    var body: some View {
        Form {
            Section("账户额度") {
                Picker("工具", selection: $provider) {
                    ForEach(ToolUsageProvider.allCases) { provider in
                        Text(provider.tool.displayName).tag(provider)
                    }
                }
                .disabled(refreshing)

                HStack {
                    Button("刷新额度", action: refresh).disabled(refreshing)
                    if refreshing { ProgressView().controlSize(.small) }
                }
                switch snapshots[provider] {
                case .loaded(let windows, let fetchedAt):
                    if windows.isEmpty { Text("服务商没有返回可显示的额度。").foregroundStyle(.secondary) }
                    ForEach(windows) { window in
                        VStack(alignment: .leading, spacing: 6) {
                            if window.unlimited {
                                Text("\(window.title)：不限量")
                            } else if let remaining = window.remainingPercent {
                                ProgressView(value: remaining, total: 100) {
                                    Text("\(window.title) · 剩余 \((remaining / 100).formatted(.percent.precision(.fractionLength(0...1))))")
                                }
                            }
                            if let requests = window.requests {
                                Text("已用 \(requests.used.formatted()) / \(requests.included.formatted()) 次请求")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            resetLabel(window)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("查询时间：\(fetchedAt.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                case .failed(let message):
                    Text(message).foregroundStyle(.red).textSelection(.enabled)
                case nil:
                    Text("点击「刷新额度」查询本机 CLI 当前账户。").foregroundStyle(.secondary)
                }
            }
            Section {
                Text("Codex 显示账户返回的限额窗口；Copilot 显示订阅额度，不等同于 token 数。查询不会发送提示词。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder
    private func resetLabel(_ window: ToolUsageWindow) -> some View {
        if let reset = window.resetsAt {
            Text("重置：\(reset.formatted(date: .abbreviated, time: .shortened))")
        } else if let day = window.resetDay {
            Text("重置日期：\(day)")
        } else if !window.unlimited {
            Text("服务商未提供重置时间")
        }
    }

    private func refresh() {
        let provider = provider
        refreshing = true
        Task {
            defer { refreshing = false }
            do {
                let windows = try await appModel.readToolUsage(provider)
                snapshots[provider] = .loaded(windows, Date())
            } catch let error as ToolUsage.Failure {
                snapshots[provider] = .failed(error.localizedDescription)
            } catch {
                snapshots[provider] = .failed("无法查询 \(provider.tool.displayName) 额度。请确认本机 CLI 已登录支持额度查询的账户，或更新 CLI 后重试。")
            }
        }
    }
}
