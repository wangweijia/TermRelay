import AppKit
import SwiftUI

struct AgentTranscriptBottomMarker: NSViewRepresentable {
    @Environment(\.agentTextInteraction) private var interaction

    func makeNSView(context: Context) -> NSView { NSView(frame: .zero) }

    func updateNSView(_ view: NSView, context: Context) {
        interaction?.timelineEnd = view
    }
}

struct AgentTranscriptScrollObserver: NSViewRepresentable {
    let sessionID: UUID
    let interaction: AgentTextInteraction
    var autoScroll = true
    var jumpID: UUID? = nil
    let scrollToEnd: () -> Void

    func makeNSView(context: Context) -> AgentTranscriptScrollAnchor {
        AgentTranscriptScrollAnchor(frame: .zero)
    }

    func updateNSView(_ view: AgentTranscriptScrollAnchor, context: Context) {
        view.configure(sessionID: sessionID, interaction: interaction, autoScroll: autoScroll,
                       jumpID: jumpID, scrollToEnd: scrollToEnd)
    }

    static func dismantleNSView(_ view: AgentTranscriptScrollAnchor, coordinator: ()) {
        view.stopObserving()
    }
}

@MainActor
final class AgentTranscriptScrollAnchor: NSView {
    private struct FollowLayout: Equatable {
        let documentBounds: NSRect
        let end: NSRect
        let viewportSize: NSSize
    }

    private weak var scrollView: NSScrollView?
    private weak var observedDocument: NSView?
    private weak var interaction: AgentTextInteraction?
    private var sessionID: UUID?
    private var followScheduled = false
    private var isUserScrolling = false
    private var scrollToEnd: (() -> Void)?
    private var isStopped = false
    private var viewportSize: NSSize?
    private var lastFollowLayout: FollowLayout?
    private var requestedLayout: FollowLayout?
    private var followAttempts = 0
    private var autoScroll = true
    private var jumpID: UUID?
    private var jumpPending = false

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            scheduleFollow()
        } else {
            detach()
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        if superview != nil { scheduleFollow() }
    }

    func configure(sessionID: UUID, interaction: AgentTextInteraction, autoScroll: Bool = true,
                   jumpID: UUID? = nil, scrollToEnd: @escaping () -> Void) {
        isStopped = false
        let newJump = jumpID != nil && self.jumpID != jumpID
        if self.sessionID != sessionID {
            self.sessionID = sessionID
            jumpPending = false
            resetFollowLayout()
        }
        if newJump || (!self.autoScroll && autoScroll) { resetFollowLayout() }
        if newJump { jumpPending = true }
        self.autoScroll = autoScroll
        self.jumpID = jumpID
        self.interaction = interaction
        self.scrollToEnd = scrollToEnd
        scheduleFollow()
    }

    func attach(to scrollView: NSScrollView) {
        guard let document = scrollView.documentView else { return }
        guard self.scrollView !== scrollView || observedDocument !== scrollView.documentView else { return }
        detach()
        self.scrollView = scrollView
        observedDocument = document
        viewportSize = scrollView.contentView.bounds.size
        document.postsFrameChangedNotifications = true
        scrollView.contentView.postsFrameChangedNotifications = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(layoutChanged), name: NSView.frameDidChangeNotification,
                           object: document)
        center.addObserver(self, selector: #selector(layoutChanged), name: NSView.frameDidChangeNotification,
                           object: scrollView.contentView)
        center.addObserver(self, selector: #selector(boundsChanged), name: NSView.boundsDidChangeNotification,
                           object: scrollView.contentView)
        center.addObserver(self, selector: #selector(userScrollStarted), name: NSScrollView.willStartLiveScrollNotification,
                           object: scrollView)
        center.addObserver(self, selector: #selector(userScrollEnded), name: NSScrollView.didEndLiveScrollNotification,
                           object: scrollView)
    }

    private func detach() {
        NotificationCenter.default.removeObserver(self)
        scrollView = nil
        observedDocument = nil
        isUserScrolling = false
        viewportSize = nil
        resetFollowLayout()
    }

    private func resetFollowLayout() {
        lastFollowLayout = nil
        requestedLayout = nil
        followAttempts = 0
    }

    func stopObserving() {
        isStopped = true
        detach()
        scrollToEnd = nil
        jumpPending = false
    }

    @objc private func layoutChanged(_ notification: Notification) {
        scheduleFollow()
    }

    @objc private func boundsChanged(_ notification: Notification) {
        guard let size = scrollView?.contentView.bounds.size, size != viewportSize else { return }
        viewportSize = size
        scheduleFollow()
    }

    @objc private func userScrollStarted(_ notification: Notification) {
        isUserScrolling = true
    }

    @objc private func userScrollEnded(_ notification: Notification) {
        isUserScrolling = false
        scheduleFollow()
    }

    private func endRect(in document: NSView, scrollView: NSScrollView) -> NSRect {
        if let marker = interaction?.timelineEnd, marker.enclosingScrollView === scrollView {
            return marker.convert(marker.bounds, to: document)
        }
        return document.bounds
    }

    private func scheduleFollow() {
        guard !isStopped, !followScheduled else { return }
        followScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.followScheduled = false
            guard !self.isStopped else { return }
            if let enclosingScrollView = self.enclosingScrollView {
                self.attach(to: enclosingScrollView)
            }
            self.scrollToEndIfNeeded()
        }
    }

    func scrollToEndIfNeeded() {
        guard !isUserScrolling, jumpPending || (autoScroll && interaction?.preventsAutomaticScroll != true),
              let scrollView, let document = scrollView.documentView else { return }
        scrollView.layoutSubtreeIfNeeded()
        let clip = scrollView.contentView
        let end = endRect(in: document, scrollView: scrollView)
        let layout = FollowLayout(documentBounds: document.bounds, end: end, viewportSize: clip.bounds.size)
        // A changed scroll origin alone is not new content; leave native rebound scrolling alone.
        guard layout != lastFollowLayout else { return }
        let y = document.isFlipped
            ? max(document.bounds.minY, end.maxY - clip.bounds.height)
            : max(document.bounds.minY, end.minY)
        guard abs(clip.bounds.minY - y) > 0.5 else {
            lastFollowLayout = layout
            requestedLayout = nil
            followAttempts = 0
            jumpPending = false
            return
        }
        if requestedLayout != layout {
            requestedLayout = layout
            followAttempts = 0
        }
        // Retry deferred lazy-layout scrolls without spinning on an unchanged estimate.
        guard followAttempts < 3 else {
            jumpPending = false
            return
        }
        followAttempts += 1
        // SwiftUI must perform the scroll so LazyVStack also updates its realized rows.
        scrollToEnd?()
        scheduleFollow()
    }
}
