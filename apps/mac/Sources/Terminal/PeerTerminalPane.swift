import SwiftTerm
import SwiftUI

@MainActor
final class PeerTerminalScreen: ObservableObject {
    let sessionID: UUID
    let view: TerminalView
    private(set) var offset: UInt64?
    private(set) var isFeeding = false
    @Published private(set) var state = SessionState.starting

    init(sessionID: UUID) {
        self.sessionID = sessionID
        var options = TerminalOptions.default
        options.termName = "xterm-256color"
        options.scrollback = 10_000
        view = TerminalView(frame: .zero, font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), options: options)
        configureTerminalAppearance(view)
    }

    func apply(_ page: PeerTerminalPage) {
        guard page.next >= page.start, page.next - page.start == UInt64(page.data.count),
              page.reset || page.start == offset else { return }
        isFeeding = true
        defer { isFeeding = false }
        if page.reset, offset != nil { view.feed(text: "\u{001B}c") }
        offset = page.next
        if !page.data.isEmpty { view.feed(byteArray: Array(page.data)[...]) }
        if state != page.state { state = page.state }
    }
}

struct PeerTerminalPane: NSViewRepresentable {
    let screen: PeerTerminalScreen
    let send: (PeerTerminalInput) -> Void

    func makeCoordinator() -> Delegate { Delegate(sessionID: screen.sessionID, send: send) }

    func makeNSView(context: Context) -> TerminalView {
        screen.view.terminalDelegate = context.coordinator
        return screen.view
    }

    func updateNSView(_ view: TerminalView, context: Context) {
        context.coordinator.send = send
    }

    @MainActor
    final class Delegate: NSObject, @preconcurrency TerminalViewDelegate {
        let sessionID: UUID
        var send: (PeerTerminalInput) -> Void

        init(sessionID: UUID, send: @escaping (PeerTerminalInput) -> Void) {
            self.sessionID = sessionID
            self.send = send
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            send(PeerTerminalInput(sessionId: sessionID, columns: newCols, rows: newRows))
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            for index in stride(from: 0, to: data.count, by: 8 * 1_024) {
                send(PeerTerminalInput(sessionId: sessionID, bytes: Data(data.dropFirst(index).prefix(8 * 1_024))))
            }
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func bell(source: TerminalView) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            guard let url = URL(string: link), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return }
            NSWorkspace.shared.open(url)
        }
    }
}
