import Foundation

struct SessionTodo: Encodable, Sendable {
    struct Item: Encodable, Identifiable, Sendable {
        let id: UUID
        let text: String
    }

    enum PauseReason: String, Encodable, Sendable {
        case failed, interrupted, unknown

        var label: String {
            switch self {
            case .failed: "上一轮执行失败"
            case .interrupted: "上一轮已中断"
            case .unknown: "上一轮结果待核实"
            }
        }
    }

    var revision = 0
    var pending: [Item] = []
    var running: Item?
    var pauseReason: PauseReason?
}

enum TodoUpdate: Sendable {
    case add(String)
    case remove(UUID)
    case resume
}
