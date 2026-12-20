import AppKit
import SwiftUI

struct AgentCommandOutputView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> AgentCommandOutputScrollView {
        AgentCommandOutputScrollView(frame: .zero)
    }

    func updateNSView(_ view: AgentCommandOutputScrollView, context: Context) {
        view.update(text: text)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: AgentCommandOutputScrollView, context: Context) -> CGSize? {
        nsView.outputView.contentSize(for: proposal.width ?? 400, maximumHeight: AgentCommandOutputScrollView.maximumHeight)
    }
}

@MainActor
final class AgentCommandOutputScrollView: NSScrollView {
    static let maximumHeight: CGFloat = 220
    let outputView = AgentSelectableTextView(frame: .zero)
    private var measuredViewport: CGSize?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        borderType = .noBorder
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = false
        autohidesScrollers = true
        scrollerStyle = .overlay
        documentView = outputView
    }

    func update(text: String) {
        guard outputView.update(text: text, markdown: false, style: .output) else { return }
        measuredViewport = nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let viewport = contentView.bounds.size
        guard viewport != measuredViewport, viewport.width > 0, viewport.height > 0,
              let container = outputView.textContainer, let manager = outputView.layoutManager else { return }
        measuredViewport = viewport
        if outputView.frame.width != viewport.width {
            outputView.setFrameSize(CGSize(width: viewport.width, height: max(viewport.height, outputView.frame.height)))
        }
        manager.ensureLayout(for: container)
        let height = max(viewport.height, ceil(manager.usedRect(for: container).height))
        if outputView.frame.height != height {
            outputView.setFrameSize(CGSize(width: viewport.width, height: height))
        }
    }
}
