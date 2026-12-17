import Foundation

struct SessionTodo: Codable, Sendable {
    struct Item: Codable, Identifiable, Sendable {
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
