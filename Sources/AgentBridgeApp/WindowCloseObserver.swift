import AppKit
import SwiftUI

/// Calls back when the window this view is in closes. Unlike `onDisappear`, it does
/// not when SwiftUI builds the view again, and minimizing or hiding the window or
/// closing another one, such as a sheet, does nothing.
struct WindowCloseObserver: NSViewRepresentable {
    let onClose: @MainActor () -> Void

    func makeNSView(context: Context) -> ObservingView {
        let view = ObservingView()
        view.onClose = onClose
        return view
    }

    func updateNSView(_ view: ObservingView, context: Context) { view.onClose = onClose }

    final class ObservingView: NSView {
        var onClose: (@MainActor () -> Void)?
        private weak var observedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, window !== observedWindow else { return }
            // Notification Center lets go of the view by itself when it is deallocated.
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            center.addObserver(self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: window)
            observedWindow = window
        }

        @objc private func windowWillClose(_ notification: Notification) {
            guard let observedWindow, notification.object as? NSWindow === observedWindow else { return }
            onClose?()
        }
    }
}
