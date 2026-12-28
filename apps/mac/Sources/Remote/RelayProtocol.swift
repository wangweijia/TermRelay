import Foundation

struct RelaySocketPacket<Payload: Encodable & Sendable>: Encodable, Sendable {
    let event = "message"
    let data: RelayEnvelope<Payload>
}

struct RelayEnvelope<Payload: Encodable & Sendable>: Encodable, Sendable {
    let type: String
    let protocolVersion: String
    let messageId: UUID
    let deviceId: String
    let sessionId: String?
    let commandId: UUID?
    let seq: UInt64?
    let sentAt: String
    let payload: Payload
}

struct RelayDeviceRegister: Encodable, Sendable {
    let name: String
    let appVersion: String
    let platform = "macOS"
    let chatAttachments = true
    let tools: [String]
}

struct RelayHeartbeat: Encodable, Sendable {
    let connectionState: String
    let activeSessionCount: Int
}

struct RelayWorkspace: Encodable, Sendable {
    let workspaceId: String
    let displayName: String
    let available: Bool
    let remoteStartAllowed: Bool
    var launchOptions: [RelayLaunchOption] = []
}

struct RelayLaunchOption: Codable, Sendable, Equatable {
    let toolKey: String
    let runtimeMode: String
}

struct RemoteSessionStart: Sendable, Equatable {
    let commandID: UUID
    let sessionID: UUID
    let workspaceID: String
    let toolKey: String
    let runtimeMode: String
    let displayName: String?
    let rows: Int
    let columns: Int
    var subdirectory: String? = nil
    var newFolder: String? = nil

    static func isValidSubdirectory(_ path: String) -> Bool {
        !path.isEmpty && path.count <= 1024 && !path.contains("\\") && !path.utf8.contains(0)
            && path.components(separatedBy: "/").allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    static func isValidFolderName(_ name: String) -> Bool {
        isValidSubdirectory(name) && !name.contains("/") && name.unicodeScalars.count <= 255
            && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct RelaySessionStarted: Encodable, Sendable {
    let workspaceId: String
    let toolKey: String
    let displayName: String
    let runtimeMode: String
    let startedAt: String
    var origin: String? = nil
    var projectId: String? = nil
    var aiResourceId: String? = nil
}

struct RelayToolEvent: Codable, Sendable {
    let kind: String
    let occurredAt: String
    let correlation: RelayToolCorrelation
    let data: [String: JSONValue]

    func normalizingApprovalTitle() -> RelayToolEvent {
        guard kind == "approval.requested", let title = data["title"]?.string else { return self }
        guard title.isEmpty || title.unicodeScalars.count > 256 else { return self }
        var value = data
        value["title"] = .string(title.isEmpty ? "工具操作审批" : String(title.unicodeScalars.prefix(253)) + "...")
        if !title.isEmpty {
            let detail = data["detail"]?.string ?? ""
            let combined = detail.isEmpty ? title : detail + "\n\n" + title
            value["detail"] = .string(combined.unicodeScalars.count > 65536
                ? String(combined.unicodeScalars.prefix(65533)) + "..." : combined)
        }
        return RelayToolEvent(kind: kind, occurredAt: occurredAt, correlation: correlation, data: value)
    }
}

struct RelayToolCorrelation: Codable, Sendable {
    let turnId: String?
    let itemId: String?
    let approvalId: String?
}

struct RelaySessionEnded: Encodable, Sendable {
    let status: String
    let finishedAt: String
}

struct RelayTerminalOutput: Encodable, Sendable {
    let encoding = "base64"
    let data: String
}

struct RelaySessionSync: Encodable, Sendable {
    let autoApprovePolicy: Int?

    init(autoApprovePolicy: Int? = nil) {
        self.autoApprovePolicy = autoApprovePolicy
    }
}

struct RelayCommandAck: Encodable, Sendable {
    let commandId: UUID
    let status: String
    let errorCode: String?
    let message: String?
}

struct IncomingRelayPacket: Decodable, Sendable {
    let event: String
    let data: IncomingRelayEnvelope
}

struct RelayWorkspaceGitAccess: Encodable {
    enum Availability: String, Encodable {
        case off, write
    }

    let workspaceId: String
    let displayName: String
    let access: Availability
}

struct RelayWorkspaceGitResult: Encodable {
    let requestId: String
    let workspaceId: String
    let outcome: String
    let snapshot: WorkspaceGitSnapshot?
    let diff: String?
}

struct IncomingRelayEnvelope: Decodable, Sendable {
    let type: String
    let protocolVersion: String
    let messageId: UUID
    let deviceId: String
    let sessionId: String?
    let commandId: UUID?
    let payload: JSONValue
}

indirect enum JSONValue: Codable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([String: JSONValue].self) { self = .object(value) }
        else { self = .array(try container.decode([JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    var object: [String: JSONValue]? {
        if case .object(let value) = self { value } else { nil }
    }

    var string: String? {
        if case .string(let value) = self { value } else { nil }
    }

    var integer: Int? {
        if case .number(let value) = self, value.rounded() == value { Int(value) } else { nil }
    }

    var bool: Bool? {
        if case .bool(let value) = self { value } else { nil }
    }

    var array: [JSONValue]? {
        if case .array(let value) = self { value } else { nil }
    }
}

enum RemoteTerminalCommand: Sendable {
    case input(commandId: UUID, sessionId: UUID, data: Data)
    case resize(commandId: UUID, sessionId: UUID, columns: Int, rows: Int)
    case interrupt(commandId: UUID, sessionId: UUID)
    case stop(commandId: UUID, sessionId: UUID)
    case startTurn(commandId: UUID, sessionId: UUID, text: String, attachments: [String] = [])
    case steerTurn(commandId: UUID, sessionId: UUID, text: String, turnId: String)
    case updateTodo(commandId: UUID, sessionId: UUID, update: TodoUpdate)
    case setConfiguration(commandId: UUID, sessionId: UUID, id: String, value: String)
    case interruptTurn(commandId: UUID, sessionId: UUID)
    case resolveApproval(commandId: UUID, sessionId: UUID, approvalId: String, turnId: String, decision: ApprovalDecision)
    case resolveUserInput(commandId: UUID, sessionId: UUID, requestId: String, turnId: String, answers: [String: [String]])

    var commandId: UUID {
        switch self {
        case .input(let id, _, _), .resize(let id, _, _, _),
             .interrupt(let id, _), .stop(let id, _), .steerTurn(let id, _, _, _),
             .startTurn(let id, _, _, _), .updateTodo(let id, _, _), .setConfiguration(let id, _, _, _), .interruptTurn(let id, _),
             .resolveApproval(let id, _, _, _, _),
             .resolveUserInput(let id, _, _, _, _): id
        }
    }

    var sessionId: UUID {
        switch self {
        case .input(_, let id, _), .resize(_, let id, _, _),
             .interrupt(_, let id), .stop(_, let id), .steerTurn(_, let id, _, _),
             .startTurn(_, let id, _, _), .updateTodo(_, let id, _), .setConfiguration(_, let id, _, _), .interruptTurn(_, let id),
             .resolveApproval(_, let id, _, _, _),
             .resolveUserInput(_, let id, _, _, _): id
        }
    }
}

struct RemoteCommandResult: Sendable {
    let succeeded: Bool
    let errorCode: String?
    let message: String?

    static let completed = RemoteCommandResult(succeeded: true, errorCode: nil, message: nil)

    static func rejected(_ code: String, _ message: String) -> RemoteCommandResult {
        RemoteCommandResult(succeeded: false, errorCode: code, message: message)
    }
}

enum RelayDate {
    static func now() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }
}
