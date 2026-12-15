import AppKit
import SwiftUI

extension Notification.Name {
    /// Posted before a retained Settings window is ordered out, so live views
    /// can discard anything private they were holding.
    static let dotSettingsDidClose = Notification.Name("dot.settings.didClose")
}

@MainActor
private final class OffscreenDotWindow: NSWindow {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    /// An off-screen window is on no display, so the window server never
    /// reports it visible, and it cannot be covered by another window either.
    /// While it is ordered in, a view that asks whether it is on screen gets
    /// the answer for a window nobody can see: it is not occluded.
    override var occlusionState: NSWindow.OcclusionState {
        isVisible ? .visible : []
    }
}

/// The shared light window: transparent title bar, native traffic lights,
/// paper content, and a short fade-and-settle when it appears.
@MainActor
final class DotWindowHost: NSWindowController, NSWindowDelegate {
    private static let offscreenOrigin = NSPoint(x: -20_000, y: -20_000)

    private let windowTitle: String
    private let contentSize: CGSize
    private let offscreen: Bool
    private let retainOnClose: Bool
    private let onClose: (() -> Void)?
    private var hosting: NSHostingController<AnyView>?
    private var isDismissing = false
    private var closeNotified = false
    #if DEBUG
    static var debugRetainOverride: Bool?
    static var debugSetContentSizeCount = 0

    static func debugResetSetContentSizeCount() { debugSetContentSizeCount = 0 }
    #endif

    init(
        title: String,
        size: CGSize,
        offscreen: Bool = false,
        retainOnClose: Bool = false,
        onClose: (() -> Void)? = nil
    ) {
        self.windowTitle = title
        self.contentSize = size
        self.offscreen = offscreen
        self.retainOnClose = retainOnClose
        self.onClose = onClose
        super.init(window: nil)
    }

    required init?(coder: NSCoder) {
        nil
    }

    private var retainsWindow: Bool {
        #if DEBUG
        if let override = Self.debugRetainOverride { return override }
        #endif
        return retainOnClose
    }

    var hasContent: Bool { hosting != nil && window != nil }
    var isRetained: Bool { retainsWindow }

    /// Shows the window, replacing its content if it is already open.
    func present<Content: View>(@ViewBuilder content: () -> Content) {
        if window == nil {
            makeWindow()
        }
        hosting?.rootView = AnyView(content())
        // Assigning a new root view re-applies the hosting view's fitting size
        // to the window, so restore the fixed size before showing it.
        window?.setContentSize(contentSize)
        #if DEBUG
        Self.debugSetContentSizeCount += 1
        #endif
        reveal()
    }

    /// Shows an already built window without rebuilding its SwiftUI tree.
    func reveal() {
        isDismissing = false
        closeNotified = false
        guard let window else { return }
        if window.alphaValue != 1 { window.alphaValue = 1 }
        if offscreen {
            window.setFrameOrigin(Self.offscreenOrigin)
            window.orderFrontRegardless()
            return
        }
        if !isOnScreen(window) {
            center(window)
        }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// Fades the window out, then closes it or orders it out for a retained
    /// host. A retained window remains off screen with its hosting controller
    /// intact; a normal host drops both as it always has.
    func dismiss(animated: Bool = true) {
        guard let window, !isDismissing else { return }
        isDismissing = true
        guard animated else {
            hide(window)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            window.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.hide(window)
                self.isDismissing = false
            }
        }
    }

    /// The close button and Command-W reach the delegate before AppKit closes
    /// the window. A retained host uses the same hide path as `dismiss`, so a
    /// secret is cleared and the window is only ordered out.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard retainsWindow else { return true }
        hide(sender)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if retainsWindow {
            // A direct `window.close()` bypasses `windowShouldClose`. The
            // window stays unreleased and can be revealed again later.
            if let window = notification.object as? NSWindow {
                prepareForClose(window)
            }
            return
        }
        hosting = nil
        window = nil
        notifyClose()
    }

    private func hide(_ window: NSWindow) {
        prepareForClose(window)
        if retainsWindow {
            window.orderOut(nil)
        } else {
            window.close()
        }
        isDismissing = false
    }

    private func prepareForClose(_ window: NSWindow) {
        guard !closeNotified else { return }
        window.makeFirstResponder(nil)
        if retainsWindow {
            NotificationCenter.default.post(name: .dotSettingsDidClose, object: self)
        }
        notifyClose()
    }

    private func notifyClose() {
        guard !closeNotified else { return }
        closeNotified = true
        onClose?()
    }

    private func makeWindow() {
        let initialOrigin = offscreen ? Self.offscreenOrigin : .zero
        let windowType: NSWindow.Type = offscreen ? OffscreenDotWindow.self : NSWindow.self
        let window = windowType.init(
            contentRect: NSRect(origin: initialOrigin, size: contentSize),
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = windowTitle
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = NSColor(DotTheme.paper)
        window.isOpaque = true
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenAuxiliary]
        window.animationBehavior = .none
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.delegate = self

        let hosting = NSHostingController(rootView: AnyView(EmptyView()))
        // The window draws its own fixed-size paper layout, including the
        // room for the traffic lights, so the hosting view must not add the
        // titlebar's safe area on top of it.
        hosting.safeAreaRegions = []
        hosting.view.wantsLayer = true
        window.contentViewController = hosting
        self.hosting = hosting
        self.window = window

        // Installing the hosting controller also installs its empty root view,
        // and AppKit collapses the window to that view's zero fitting size.
        // Restore the requested content size before centring: a zero-width
        // window is centred on the screen's middle, and the real content then
        // grows it to the right from there.
        window.setContentSize(contentSize)
        if offscreen {
            window.setFrameOrigin(Self.offscreenOrigin)
        } else {
            center(window)
        }
    }

    private func isOnScreen(_ window: NSWindow) -> Bool {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return true }
        return DotWindowPlacement.isOnScreen(
            window.frame,
            visibleFrames: screens.map(\.visibleFrame)
        )
    }

    private func center(_ window: NSWindow) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            window.center()
            return
        }
        let content = DotWindowPlacement.contentFrame(
            contentSize: contentSize,
            visibleFrame: screen.visibleFrame
        )
        window.setFrame(
            window.frameRect(forContentRect: content),
            display: false
        )
    }
}
