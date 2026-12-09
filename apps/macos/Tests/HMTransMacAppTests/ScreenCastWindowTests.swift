import AppKit
import Testing
@testable import HMTransMacApp

@Test("Screen cast initial window fits landscape and portrait streams in the active display")
func screenCastInitialWindowFitsStream() {
    let workArea = NSRect(x: 1440, y: 44, width: 1440, height: 900)
    for ratio: CGFloat in [1920.0 / 1134.0, 1134.0 / 1920.0] {
        let size = ScreenCastWindowGeometry.preferredContentSize(
            visibleFrame: workArea, ratio: ratio, titleHeight: 30
        )
        #expect(abs(size.width / size.height - ratio) < 0.001)
        #expect(size.width <= workArea.width * 0.78 + 0.001)
        #expect(size.height + 30 <= workArea.height * 0.8 + 0.001)
        #expect(size.height > 600)
        let frame = ScreenCastWindowGeometry.centeredFrame(
            size: NSSize(width: size.width, height: size.height + 30), within: workArea,
            around: NSPoint(x: workArea.maxX, y: workArea.maxY)
        )
        #expect(workArea.contains(frame))
    }
}

@Test("Missing or malformed screen cast aspect ratio falls back safely")
func screenCastInitialWindowHandlesInvalidRatio() {
    let expected: CGFloat = 16.0 / 9.0
    for ratio: CGFloat in [0, -.infinity, .nan, 1000] {
        #expect(abs(ScreenCastWindowGeometry.usableRatio(ratio) - expected) < 0.001)
    }
}

@Test("Cast drag locks the full video viewport and fits a rotated stream inside screen bounds")
func screenCastDragAndRotationKeepVideoRatio() {
    let ratio: CGFloat = 16 / 9
    let available = NSSize(width: 800, height: 600)
    let current = NSSize(width: 500, height: 240)
    let vertical = ScreenCastWindowGeometry.lockedContentSize(
        proposed: NSSize(width: 500, height: 320), current: current,
        available: available, ratio: ratio
    )
    #expect(vertical.height == 320)
    #expect(abs(vertical.width / vertical.height - ratio) < 0.001)
    let horizontal = ScreenCastWindowGeometry.lockedContentSize(
        proposed: NSSize(width: 640, height: 240), current: current,
        available: available, ratio: ratio
    )
    #expect(abs(horizontal.width - 640) < 0.001)
    #expect(abs(horizontal.width / horizontal.height - ratio) < 0.001)
    let oversized = ScreenCastWindowGeometry.lockedContentSize(
        proposed: NSSize(width: 3_000, height: 3_000), current: horizontal,
        available: available, ratio: 1 / ratio
    )
    #expect(oversized.width <= available.width)
    #expect(oversized.height <= available.height)
    let viewport = ScreenCastWindowGeometry.videoSize(
        constrainedTo: oversized, ratio: 1 / ratio
    )
    #expect(abs(viewport.width - oversized.width) < 0.001)
    #expect(abs(viewport.height - oversized.height) < 0.001)
}

@MainActor
@Test("Pinning a screen cast window changes only window level, not its frame or view")
func screenCastPinPreservesWindowFrame() {
    _ = NSApplication.shared
    let window = NSWindow(
        contentRect: NSRect(x: 160, y: 140, width: 680, height: 420),
        styleMask: [.titled, .resizable], backing: .buffered, defer: false
    )
    window.isReleasedWhenClosed = false
    let originalFrame = window.frame
    let originalBehavior = window.collectionBehavior
    let originalContent = window.contentView
    ScreenCastWindowLevel.setPinned(true, on: window)
    #expect(window.level == .floating)
    #expect(window.frame == originalFrame)
    #expect(window.collectionBehavior == originalBehavior)
    #expect(window.contentView === originalContent)
    ScreenCastWindowLevel.setPinned(false, on: window)
    #expect(window.level == .normal)
    #expect(window.frame == originalFrame)
    #expect(window.contentView === originalContent)
}


@MainActor
@Test("Screen cast controls live in native titlebar and pinning preserves video geometry")
func screenCastNativeTitlebarKeepsVideoArea() throws {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 80, y: 90, width: 400, height: 680),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let originalContent = window.contentView
    let originalArea = window.contentRect(forFrameRect: window.frame)
    var pinCount = 0
    var stopCount = 0
    let controls = ScreenCastTitlebarControls(togglePinned: { pinCount += 1 },
                                               stop: { stopCount += 1 })
    window.addTitlebarAccessoryViewController(controls)
    #expect(controls.layoutAttribute == .right)
    #expect(window.titlebarAccessoryViewControllers.contains { $0 === controls })
    #expect(window.contentView === originalContent)
    #expect(window.contentRect(forFrameRect: window.frame) == originalArea)
    let stack = try #require(controls.view.subviews.first as? NSStackView)
    let buttons = stack.arrangedSubviews.compactMap { $0 as? NSButton }
    #expect(buttons.map(\.toolTip) == ["置顶", "停止投屏"])
    #expect(buttons.map { $0.accessibilityLabel() } == ["置顶", "停止投屏"])
    #expect(buttons.allSatisfy { $0.isEnabled && $0.image != nil })
    for button in buttons {
        let action = try #require(button.action)
        #expect(NSApp.sendAction(action, to: button.target, from: button))
    }
    #expect(pinCount == 1)
    #expect(stopCount == 1)
    let frame = window.frame
    controls.updatePinned(true)
    ScreenCastWindowLevel.setPinned(true, on: window)
    #expect(buttons.first?.toolTip == "取消置顶")
    #expect(window.frame == frame)
    #expect(window.contentRect(forFrameRect: window.frame) == originalArea)
}
