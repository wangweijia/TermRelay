import Foundation

enum ToolUsageProvider: String, CaseIterable, Identifiable, Encodable, Sendable {
    case codex, copilot

    var id: Self { self }
    var tool: BuiltInTool { self == .codex ? .codex : .copilot }
}

struct ToolUsageWindow: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let remainingPercent: Double?
    let resetsAt: Date?
    var unlimited = false
    var resetDay: String? = nil
    var requests: RequestUsage? = nil

    struct RequestUsage: Equatable, Encodable, Sendable {
        let used: Int
        let included: Int
    }
}

struct RelayToolUsageResult: Encodable, Sendable {
    enum Outcome: String, Encodable, Sendable {
        case ok, busy, missing_cli, unavailable
    }

    let requestId: String
    let provider: ToolUsageProvider
    let outcome: Outcome
    let windows: [Window]?

    init(requestId: UUID, provider: ToolUsageProvider, outcome: Outcome, windows: [Window]? = nil) {
        self.requestId = requestId.uuidString.lowercased()
        self.provider = provider
        self.outcome = outcome
        self.windows = windows
    }

    struct Window: Encodable, Sendable {
        let id: String
        let title: String
        let unlimited: Bool
        let remainingPercent: Double?
        let resetsAt: String?
        let resetDay: String?
        let requests: ToolUsageWindow.RequestUsage?

        init(_ window: ToolUsageWindow) {
            id = window.id
            title = window.title
            unlimited = window.unlimited
            remainingPercent = window.remainingPercent
            resetsAt = window.resetsAt.map { $0.ISO8601Format() }
            resetDay = window.resetDay
            requests = window.requests
        }
    }
}

enum ToolUsage {
    enum Failure: LocalizedError {
        case missingCLI(String)

        var errorDescription: String? {
            switch self {
            case .missingCLI(let name): "找不到可执行的 \(name) CLI。"
            }
        }
    }

    static func read(
        _ provider: ToolUsageProvider,
        executable: URL,
        environment: [String: String]
    ) async throws -> [ToolUsageWindow] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("termrelay-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }

        let result: JSONValue
        switch provider {
        case .codex:
            let process = CodexAppServerProcess(executableURL: executable, directory: directory, environment: environment)
            let client = CodexAppServerClient(transport: process)
            do {
                _ = try await client.start()
                result = try await client.request(method: "account/rateLimits/read", params: .object([:]))
            } catch {
                await client.stop()
                throw error
            }
            await client.stop()
        case .copilot:
            let process = CopilotACPProcess(executableURL: executable, directory: directory, environment: environment, quotaOnly: true)
            let client = ACPClient(transport: process, providerName: "Copilot")
            do {
                try await client.startTransport()
                result = try await client.request(method: "account.getQuota", params: .object([:]))
            } catch {
                await client.stop()
                throw error
            }
            await client.stop()
        }
        return windows(from: result, provider: provider)
    }

    static func windows(from result: JSONValue, provider: ToolUsageProvider) -> [ToolUsageWindow] {
        switch provider {
        case .codex:
            let result = result.object
            let main = result?["rateLimitsByLimitId"]?.object?["codex"]?.object
                ?? result?["rateLimits"]?.object
            return ["primary", "secondary"].compactMap { slot in
                guard let window = main?[slot]?.object, let used = percent(window["usedPercent"]) else { return nil }
                let minutes = number(window["windowDurationMins"])
                let title: String = switch minutes {
                case 300: "5 小时额度"
                case 10_080: "周额度"
                case let value? where value > 0 && value <= 1_000_000: "\(Int(value)) 分钟额度"
                default: "额度窗口"
                }
                let reset = number(window["resetsAt"]).flatMap { value in
                    value > 0 && value < 253_402_300_800 ? Date(timeIntervalSince1970: value) : nil
                }
                return ToolUsageWindow(id: slot, title: title, remainingPercent: 100 - used, resetsAt: reset)
            }
        case .copilot:
            guard let quotas = result.object?["quotaSnapshots"]?.object else { return [] }
            return [("premium_interactions", "高级额度"), ("chat", "聊天"), ("completions", "补全")].compactMap { key, title in
                guard let quota = quotas[key]?.object else { return nil }
                let unlimited = quota["isUnlimitedEntitlement"]?.bool == true
                let remaining = percent(quota["remainingPercentage"])
                guard unlimited || remaining != nil else { return nil }
                let reset = quota["resetDate"]?.string
                let requests = requestUsage(quota)
                return ToolUsageWindow(id: key, title: title, remainingPercent: unlimited ? nil : remaining,
                                       resetsAt: resetDate(reset), unlimited: unlimited, resetDay: dateOnly(reset),
                                       requests: unlimited ? nil : requests)
            }
        }
    }

    private static func number(_ value: JSONValue?) -> Double? {
        guard case .number(let number) = value, number.isFinite else { return nil }
        return number
    }

    private static func percent(_ value: JSONValue?) -> Double? {
        guard let value = number(value), value >= 0 else { return nil }
        return min(value, 100)
    }

    private static func requestUsage(_ quota: [String: JSONValue]) -> ToolUsageWindow.RequestUsage? {
        guard let used = number(quota["usedRequests"]).flatMap(Int.init(exactly:)), used >= 0,
              let included = number(quota["entitlementRequests"]).flatMap(Int.init(exactly:)), included > 0,
              max(used, included) <= 9_007_199_254_740_991 else {
            return nil
        }
        return .init(used: used, included: included)
    }

    private static func resetDate(_ value: String?) -> Date? {
        guard let value else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: value) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: value)
    }

    private static func dateOnly(_ value: String?) -> String? {
        guard let value, value.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}/) != nil else { return nil }
        return value
    }
}
