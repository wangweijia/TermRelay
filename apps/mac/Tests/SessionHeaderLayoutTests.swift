import SwiftUI
import XCTest
@testable import TermRelay

final class SessionHeaderLayoutTests: XCTestCase {
    @MainActor
    func testConnectionAndSessionStatesKeepTheSameHeaderHeight() {
        let host = NSHostingView(rootView: header(mode: "ACP", status: .agent(.ready), hasActions: true))
        for (mode, status, hasActions) in [
            ("ACP", SessionDisplayStatus.agent(.ready), true),
            ("P2P", SessionDisplayStatus(label: "连接中", color: .orange), false),
            ("PTY", SessionDisplayStatus.terminal(.running), true),
            ("P2P", SessionDisplayStatus(label: "未连接", color: .secondary), true),
        ] {
            host.rootView = header(mode: mode, status: status, hasActions: hasActions)
            XCTAssertEqual(host.fittingSize.height, sessionHeaderHeight, accuracy: 0.5)
        }
    }

    @MainActor
    private func header(mode: String, status: SessionDisplayStatus, hasActions: Bool) -> some View {
        SessionHeader(title: "会话", directory: "/workspace/project", mode: mode, status: status) {
            if hasActions {
                Button("Git") {}
                Button("断开直连") {}
            }
        }
        .frame(width: 580)
    }
}
