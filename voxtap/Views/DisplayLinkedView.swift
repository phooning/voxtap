import AppKit
import QuartzCore

@MainActor
class DisplayLinkedView: NSView {
    var presenting = false { didSet { refreshDisplayLink() } }
    private var link: CADisplayLink?
    var observeFrame: ((Double) -> Void)?

    @MainActor
    private final class Target: NSObject {
        weak var view: DisplayLinkedView?
        init(_ view: DisplayLinkedView) { self.view = view }

        @objc func tick(_ link: CADisplayLink) {
            guard let view else { return }
            view.observeFrame?(visualizationTime())
            view.present(at: link.targetTimestamp)
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        stopPresentation()
        NotificationCenter.default.removeObserver(self)
        if let window {
            for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                         NSWindow.didChangeOcclusionStateNotification, NSWindow.didChangeScreenNotification,
                         NSWindow.willCloseNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: window)
            }
        }
        if let clip = enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(clipChanged), name: NSView.boundsDidChangeNotification,
                                                   object: clip)
        }
        refreshDisplayLink()
    }

    override func layout() {
        super.layout()
        refreshDisplayLink()
    }

    override func viewDidHide() { super.viewDidHide(); refreshDisplayLink() }
    override func viewDidUnhide() { super.viewDidUnhide(); refreshDisplayLink() }

    @objc private func clipChanged() { refreshDisplayLink() }

    @objc private func windowChanged(_ notification: Notification) {
        if notification.name == NSWindow.willCloseNotification { stopPresentation(); return }
        refreshDisplayLink()
    }

    private func refreshDisplayLink() {
        guard presenting, let window, window.isVisible, !window.isMiniaturized,
              window.occlusionState.contains(.visible), !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else {
            stopPresentation()
            return
        }
        guard link == nil else { return }
        let link = displayLink(target: Target(self), selector: #selector(Target.tick(_:)))
        self.link = link
        presentationResumed()
        link.add(to: .main, forMode: .common)
    }

    func stopPresentation() {
        guard let link else { return }
        link.invalidate()
        self.link = nil
        presentationPaused()
    }

    func present(at time: Double) {}
    func presentationPaused() {}
    func presentationResumed() {}

    func updateLayers(_ changes: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        changes()
        CATransaction.commit()
    }
}
