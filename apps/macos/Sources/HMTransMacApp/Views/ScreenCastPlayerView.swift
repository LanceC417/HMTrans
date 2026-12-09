import AppKit
import AVFoundation
import SwiftUI

private struct ScreenCastPlayerView: View {
    let session: ScreenCastSessionModel

    var body: some View {
        GeometryReader { proxy in
            let size = ScreenCastWindowGeometry.videoSize(
                constrainedTo: proxy.size, ratio: session.sourceAspectRatio
            )
            // The video hit area contains only the decoded picture. Controls live
            // in window chrome, leaving this geometry ready for future input mapping.
            ScreenCastLayerView(displayLayer: session.renderer.displayLayer)
                .frame(width: size.width, height: size.height)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.black)
    }
}

@MainActor
final class ScreenCastTitlebarControls: NSTitlebarAccessoryViewController {
    private let togglePinned: () -> Void
    private let stop: () -> Void
    private let pinButton = NSButton()

    init(togglePinned: @escaping () -> Void, stop: @escaping () -> Void) {
        self.togglePinned = togglePinned
        self.stop = stop
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .right

        let stopButton = NSButton()
        configure(pinButton, symbol: "pin", label: "置顶", action: #selector(togglePinAction))
        configure(stopButton, symbol: "stop.fill", label: "停止投屏", action: #selector(stopAction))
        let stack = NSStackView(views: [pinButton, stopButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 65, height: 24))
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -5),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        view = container
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func updatePinned(_ pinned: Bool) {
        let label = pinned ? "取消置顶" : "置顶"
        pinButton.image = NSImage(systemSymbolName: pinned ? "pin.fill" : "pin", accessibilityDescription: label)
        pinButton.contentTintColor = pinned ? .controlAccentColor : .labelColor
        pinButton.toolTip = label
        pinButton.setAccessibilityLabel(label)
    }

    private func configure(_ button: NSButton, symbol: String, label: String, action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.imagePosition = .imageOnly
        button.bezelStyle = .accessoryBarAction
        button.isBordered = false
        button.contentTintColor = .labelColor
        button.toolTip = label
        button.setAccessibilityLabel(label)
        button.target = self
        button.action = action
        button.widthAnchor.constraint(equalToConstant: 27).isActive = true
        button.heightAnchor.constraint(equalToConstant: 22).isActive = true
    }

    @objc private func togglePinAction() { togglePinned() }
    @objc private func stopAction() { stop() }
}

private struct ScreenCastLayerView: NSViewRepresentable {
    let displayLayer: AVSampleBufferDisplayLayer

    func makeNSView(context: Context) -> ScreenCastLayerHostView {
        ScreenCastLayerHostView(displayLayer: displayLayer)
    }

    func updateNSView(_ nsView: ScreenCastLayerHostView, context: Context) {
        nsView.install(displayLayer)
    }
}

private final class ScreenCastLayerHostView: NSView {
    private weak var displayLayer: AVSampleBufferDisplayLayer?

    init(displayLayer: AVSampleBufferDisplayLayer) {
        super.init(frame: .zero)
        wantsLayer = true
        install(displayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func install(_ layer: AVSampleBufferDisplayLayer) {
        guard displayLayer !== layer else { return }
        displayLayer?.removeFromSuperlayer()
        displayLayer = layer
        self.layer?.addSublayer(layer)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        displayLayer?.frame = bounds
    }
}

@MainActor
enum ScreenCastWindowRegistry {
    private static var controllers: [String: ScreenCastWindowController] = [:]

    static func show(
        session: ScreenCastSessionModel,
        stop: @escaping () -> Void
    ) {
        if controllers[session.id] == nil {
            controllers[session.id] = ScreenCastWindowController(session: session, stop: stop)
        }
        controllers[session.id]?.show()
    }

    static func updateAspectRatio(sessionID: String, ratio: CGFloat) {
        controllers[sessionID]?.updateAspectRatio(ratio)
    }

    static func close(sessionID: String) {
        controllers.removeValue(forKey: sessionID)?.closeWithoutStopping()
    }

    static func closeAll() {
        controllers.values.forEach { $0.closeWithoutStopping() }
        controllers.removeAll()
    }
}

/// Fit source-shaped content inside the current screen rather than reusing one fixed rectangle.
enum ScreenCastWindowGeometry {
    static func usableRatio(_ ratio: CGFloat) -> CGFloat {
        guard ratio.isFinite, ratio >= 0.25, ratio <= 4 else { return 16.0 / 9.0 }
        return ratio
    }

    static func videoSize(constrainedTo bounds: NSSize, ratio: CGFloat) -> NSSize {
        let ratio = usableRatio(ratio)
        let height = max(0, min(bounds.height, bounds.width / ratio))
        return NSSize(width: height * ratio, height: height)
    }

    static func preferredContentSize(visibleFrame: NSRect, ratio: CGFloat, titleHeight: CGFloat) -> NSSize {
        videoSize(constrainedTo: NSSize(
            width: max(1, visibleFrame.width * 0.78),
            height: max(1, visibleFrame.height * 0.8 - titleHeight)
        ), ratio: ratio)
    }

    static func lockedContentSize(
        proposed: NSSize, current: NSSize, available: NSSize, ratio: CGFloat
    ) -> NSSize {
        let ratio = usableRatio(ratio)
        let maximum = videoSize(constrainedTo: available, ratio: ratio).height
        // Make room for both native window buttons and the three trailing controls
        // where the screen permits, without compromising the video aspect ratio.
        let minimum = min(max(180, 210 / ratio), maximum)
        let dw = proposed.width - current.width
        let dh = proposed.height - current.height
        // Use the dominant edge for horizontal/vertical drags, after converting
        // to equal units; corners therefore remain stable on either orientation.
        let requested = abs(dw / ratio) > abs(dh) ? proposed.width / ratio : proposed.height
        let height = min(maximum, max(minimum, requested))
        return NSSize(width: height * ratio, height: height)
    }

    static func centeredFrame(size: NSSize, within visibleFrame: NSRect, around center: NSPoint) -> NSRect {
        let x = min(max(visibleFrame.minX, center.x - size.width / 2), max(visibleFrame.minX, visibleFrame.maxX - size.width))
        let y = min(max(visibleFrame.minY, center.y - size.height / 2), max(visibleFrame.minY, visibleFrame.maxY - size.height))
        return NSRect(origin: NSPoint(x: x, y: y), size: size)
    }
}

@MainActor
enum ScreenCastWindowLevel {
    static func setPinned(_ pinned: Bool, on window: NSWindow) {
        window.level = pinned ? .floating : .normal
    }
}

@MainActor
private final class ScreenCastWindowController: NSObject, NSWindowDelegate {
    private let stop: () -> Void
    private let window: NSWindow
    private var titlebarControls: ScreenCastTitlebarControls?
    private var isPinned = false
    private var currentRatio: CGFloat
    private var isFullScreenTransition = false
    private var needsWindowedRefit = false

    init(session: ScreenCastSessionModel, stop: @escaping () -> Void) {
        self.stop = stop
        currentRatio = ScreenCastWindowGeometry.usableRatio(session.sourceAspectRatio)
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        let visible = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let titleHeight = NSWindow.frameRect(forContentRect: .zero, styleMask: style).height
        let size = ScreenCastWindowGeometry.preferredContentSize(
            visibleFrame: visible, ratio: currentRatio, titleHeight: titleHeight
        )
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: style,
            backing: .buffered,
            defer: false
        )
        super.init()
        window.delegate = self
        window.title = session.deviceName
        window.titleVisibility = .visible
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.contentViewController = NSHostingController(rootView: ScreenCastPlayerView(session: session))
        let controls = ScreenCastTitlebarControls(
            togglePinned: { [weak self] in self?.togglePinned() },
            stop: stop
        )
        window.addTitlebarAccessoryViewController(controls)
        titlebarControls = controls
        let frameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
        window.setFrame(ScreenCastWindowGeometry.centeredFrame(
            size: frameSize, within: visible, around: NSPoint(x: visible.midX, y: visible.midY)
        ), display: false)
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func updateAspectRatio(_ ratio: CGFloat) {
        let ratio = ScreenCastWindowGeometry.usableRatio(ratio)
        guard abs(currentRatio - ratio) > 0.001 else { return }
        currentRatio = ratio
        if isFullScreenTransition || window.styleMask.contains(.fullScreen) {
            needsWindowedRefit = true
            return
        }
        refitWindowedFrame()
    }

    private func refitWindowedFrame() {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let frame = window.frame
        let oldContent = window.contentRect(forFrameRect: frame).size
        let titleHeight = window.frameRect(forContentRect: .zero).height
        // Preserve the user's approximate zoom (video height), changing only the
        // dimensions required by the new stream ratio and the active screen bounds.
        let size = ScreenCastWindowGeometry.lockedContentSize(
            proposed: oldContent, current: oldContent,
            available: NSSize(width: visible.width, height: max(0, visible.height - titleHeight)),
            ratio: currentRatio
        )
        let frameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: size)).size
        window.setFrame(ScreenCastWindowGeometry.centeredFrame(
            size: frameSize, within: visible, around: NSPoint(x: frame.midX, y: frame.midY)
        ), display: true)
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard !isFullScreenTransition, !sender.styleMask.contains(.fullScreen),
              let visible = (sender.screen ?? NSScreen.main)?.visibleFrame else { return frameSize }
        let proposed = sender.contentRect(forFrameRect: NSRect(origin: .zero, size: frameSize)).size
        let current = sender.contentRect(forFrameRect: sender.frame).size
        let titleHeight = sender.frameRect(forContentRect: .zero).height
        let adjusted = ScreenCastWindowGeometry.lockedContentSize(
            proposed: proposed, current: current,
            available: NSSize(width: visible.width, height: max(0, visible.height - titleHeight)),
            ratio: currentRatio
        )
        return sender.frameRect(forContentRect: NSRect(origin: .zero, size: adjusted)).size
    }

    func closeWithoutStopping() {
        window.orderOut(nil)
        window.delegate = nil
        window.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Let AppKit finish processing the close-button event before closing the
        // window ourselves; closing inside this delegate would re-enter AppKit.
        DispatchQueue.main.async { [weak self] in self?.stop() }
        return false
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        isFullScreenTransition = true
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        finishFullScreenTransition()
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        finishFullScreenTransition()
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        isFullScreenTransition = true
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        finishFullScreenTransition()
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        finishFullScreenTransition()
    }

    private func finishFullScreenTransition() {
        isFullScreenTransition = false
        if !window.styleMask.contains(.fullScreen) && needsWindowedRefit {
            needsWindowedRefit = false
            refitWindowedFrame()
        }
    }

    private func togglePinned() {
        isPinned.toggle()
        ScreenCastWindowLevel.setPinned(isPinned, on: window)
        titlebarControls?.updatePinned(isPinned)
    }
}
