import Foundation

struct SessionTodo: Encodable, Sendable {
    struct Item: Encodable, Identifiable, Sendable {
        let id: UUID
        let text: String
    }

    var revision = 0
    var pending: [Item] = []
    var running: Item?
}

enum TodoUpdate: Sendable {
    case add(String)
    case remove(UUID)
}
