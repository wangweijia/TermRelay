import AppKit
import SwiftUI

struct AgentTranscriptReadingRow: NSViewRepresentable {
    final class Marker: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    @Environment(\.agentTextInteraction) private var interaction

    func makeNSView(context: Context) -> Marker { Marker() }

    func updateNSView(_ view: Marker, context: Context) {
        interaction?.transcriptRows.add(view)
    }
}

struct AgentTranscriptScrollObserver: NSViewRepresentable {
    let sessionID: UUID
    let interaction: AgentTextInteraction
    let firstRowID: String?
    var autoScroll = true
    var jumpID: UUID? = nil

    func makeNSView(context: Context) -> AgentTranscriptScrollAnchor {
        AgentTranscriptScrollAnchor(frame: .zero)
    }

    func updateNSView(_ view: AgentTranscriptScrollAnchor, context: Context) {
        view.configure(sessionID: sessionID, interaction: interaction, firstRowID: firstRowID,
                       autoScroll: autoScroll, jumpID: jumpID)
    }

    static func dismantleNSView(_ view: AgentTranscriptScrollAnchor, coordinator: ()) {
        view.stopObserving()
    }
}

@MainActor
final class AgentTranscriptScrollAnchor: NSView {
    private struct FollowLayout: Equatable {
        let documentBounds: NSRect
        let viewportSize: NSSize
    }

    private struct ReadingRow {
        weak var view: NSView?
        let offset: CGFloat
    }

    private weak var scrollView: NSScrollView?
    private weak var observedDocument: NSView?
    private weak var interaction: AgentTextInteraction?
    private var sessionID: UUID?
    private var followScheduled = false
    private var isUserScrolling = false
    private var isStopped = false
    private var viewportSize: NSSize?
    private var lastFollowLayout: FollowLayout?
    private var autoScroll = true
    private var jumpID: UUID?
    private var jumpPending = false
    private var firstRowID: String?
    private var readingRows: [ReadingRow] = []
    private var recordedFirstRowID: String?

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

    func configure(sessionID: UUID, interaction: AgentTextInteraction, firstRowID: String? = nil, autoScroll: Bool = true,
                   jumpID: UUID? = nil) {
        // Frame notifications already cover content growth. An editor refresh is not a scroll request.
        guard isStopped || self.sessionID != sessionID || self.interaction !== interaction
                || self.firstRowID != firstRowID || self.autoScroll != autoScroll || self.jumpID != jumpID else { return }
        isStopped = false
        let newJump = jumpID != nil && self.jumpID != jumpID
        if self.sessionID != sessionID {
            self.sessionID = sessionID
            jumpPending = false
            lastFollowLayout = nil
            readingRows.removeAll()
        }
        if self.autoScroll != autoScroll { readingRows.removeAll() }
        if newJump || (!self.autoScroll && autoScroll) { lastFollowLayout = nil }
        if newJump { jumpPending = true }
        self.autoScroll = autoScroll
        self.firstRowID = firstRowID
        self.jumpID = jumpID
        self.interaction = interaction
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
        lastFollowLayout = nil
        readingRows.removeAll()
    }

    func stopObserving() {
        isStopped = true
        detach()
        jumpPending = false
    }

    @objc private func layoutChanged(_ notification: Notification) {
        scheduleFollow()
    }

    @objc private func boundsChanged(_ notification: Notification) {
        guard let size = scrollView?.contentView.bounds.size, size != viewportSize || !autoScroll else { return }
        viewportSize = size
        scheduleFollow()
    }

    @objc private func userScrollStarted(_ notification: Notification) {
        isUserScrolling = true
        readingRows.removeAll()
    }

    @objc private func userScrollEnded(_ notification: Notification) {
        isUserScrolling = false
        scheduleFollow()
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
        guard !isUserScrolling, let scrollView, let document = scrollView.documentView else { return }
        if !autoScroll && !jumpPending {
            preserveReadingPosition(in: scrollView, document: document)
            return
        }
        guard jumpPending || interaction?.preventsAutomaticScroll != true else { return }
        scrollView.layoutSubtreeIfNeeded()
        let clip = scrollView.contentView
        let layout = FollowLayout(documentBounds: document.bounds, viewportSize: clip.bounds.size)
        // A changed scroll origin alone is not new content; leave native rebound scrolling alone.
        guard layout != lastFollowLayout else { return }
        lastFollowLayout = layout
        jumpPending = false
        readingRows.removeAll()
        let y = document.isFlipped
            ? max(document.bounds.minY, document.bounds.maxY - clip.bounds.height)
            : document.bounds.minY
        moveViewport(in: scrollView, to: y)
    }

    private func preserveReadingPosition(in scrollView: NSScrollView, document: NSView) {
        guard let firstRowID, document.isFlipped, let interaction else {
            readingRows.removeAll()
            return
        }
        if recordedFirstRowID != firstRowID {
            scrollView.layoutSubtreeIfNeeded()
            // A bounded timeline can evict leading rows. Keep a surviving visible row at the same offset.
            for row in readingRows {
                guard let view = row.view, view.isDescendant(of: document), !view.bounds.isEmpty else { continue }
                let y = view.convert(view.bounds, to: document).minY - row.offset
                let limit = max(document.bounds.minY, document.bounds.maxY - scrollView.contentView.bounds.height)
                moveViewport(in: scrollView, to: min(max(document.bounds.minY, y), limit))
                break
            }
        }
        recordedFirstRowID = firstRowID
        let visible = scrollView.documentVisibleRect
        readingRows = interaction.transcriptRows.allObjects.compactMap { view in
            guard view.isDescendant(of: document) else { return nil }
            let frame = view.convert(view.bounds, to: document)
            guard frame.intersects(visible) else { return nil }
            return ReadingRow(view: view, offset: frame.minY - visible.minY)
        }.sorted { $0.offset < $1.offset }
    }

    private func moveViewport(in scrollView: NSScrollView, to y: CGFloat) {
        let clip = scrollView.contentView
        guard abs(clip.bounds.minY - y) > 0.5 else { return }
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        scrollView.reflectScrolledClipView(clip)
    }
}
