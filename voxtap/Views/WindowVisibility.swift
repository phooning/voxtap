import AppKit
import SwiftUI

struct WindowVisibility: NSViewRepresentable {
    var closed: (@MainActor () -> Void)? = nil
    var changed: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> Observer { Observer() }

    func updateNSView(_ view: Observer, context: Context) {
        view.changed = changed
        view.closed = closed
        view.refresh()
    }

    static func dismantleNSView(_ view: Observer, coordinator: ()) {
        view.changed?(false)
        view.changed = nil
        view.closed = nil
    }

    final class Observer: NSView {
        var changed: (@MainActor (Bool) -> Void)?
        var closed: (@MainActor () -> Void)?
        private var previous: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let window {
                for name in [NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                             NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification] {
                    NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: window)
                }
            }
            refresh()
        }

        @objc private func windowChanged(_ notification: Notification) {
            if notification.name == NSWindow.willCloseNotification {
                submit(false)
                closed?()
            } else { refresh() }
        }

        func refresh() {
            let visible = window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) } ?? false
            submit(visible)
        }

        private func submit(_ visible: Bool) {
            guard previous != visible else { return }
            previous = visible
            Task { @MainActor [weak self] in
                guard let self, previous == visible else { return }
                changed?(visible)
            }
        }
    }
}
