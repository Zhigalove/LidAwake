import AppKit

/// The window under the menu bar icon.
@MainActor
enum MenuBarWindow {
    private static var clickMonitor: Any?
    private static var bypassIntercept = false

    /// Installs a one-click toggle on left-click while keeping right-click (or Option-click)
    /// to open the full LidAwake popover window.
    static func installClickHandler(onPrimaryClick: @escaping @MainActor () -> Void) {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            guard let button = statusButton(), event.window === button.window else {
                return event
            }

            if event.type == .rightMouseDown {
                togglePopover(using: button)
                return nil
            }

            if bypassIntercept {
                bypassIntercept = false
                return event
            }

            if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.control) {
                return event
            }

            if isPopoverVisible(excluding: button.window) {
                return event
            }

            onPrimaryClick()
            return nil
        }
    }

    /// Opens the menu bar window if it is currently closed.
    static func open() {
        guard let button = statusButton(), !isPopoverVisible(excluding: button.window) else { return }
        togglePopover(using: button)
    }

    private static func togglePopover(using button: NSStatusBarButton) {
        bypassIntercept = true
        button.performClick(nil)
        bypassIntercept = false
    }

    private static func isPopoverVisible(excluding statusWindow: NSWindow?) -> Bool {
        NSApp.windows.contains { window in
            guard window.isVisible, window !== statusWindow else { return false }
            let typeName = String(describing: type(of: window))
            return typeName.contains("MenuBarExtra") || typeName.contains("StatusBar")
        }
    }

    /// Closes the window by clicking the app's own menu bar icon, as a person would. The menu bar
    /// extra then hides the window itself and knows it is closed, so the next click on the icon
    /// opens it again. Closing the window directly would leave the extra thinking it is open.
    /// `window` is the open menu bar window; it is closed directly only if the icon is not found.
    static func close(_ window: NSWindow) {
        guard window.isVisible else { return }
        if let button = statusButton() {
            togglePopover(using: button)
        } else {
            window.close()
        }
    }

    /// The app has one menu bar icon.
    static func statusButton() -> NSStatusBarButton? {
        for window in NSApp.windows {
            if let button = firstStatusButton(in: window.contentView) {
                return button
            }
        }
        return nil
    }

    private static func firstStatusButton(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        if let button = view as? NSStatusBarButton {
            return button
        }
        for subview in view.subviews {
            if let button = firstStatusButton(in: subview) {
                return button
            }
        }
        return nil
    }
}
