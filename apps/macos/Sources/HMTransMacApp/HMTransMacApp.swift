import AppKit
import Combine
import Foundation
import HMTransCore
import SwiftUI

extension Notification.Name {
    static let hmTransOpenFiles = Notification.Name("HMTransOpenFiles")
}

@MainActor
enum AppWindowController {
    static let mainWindowIdentifier = NSUserInterfaceItemIdentifier("HMTransMainWindow")
    private static let closeDelegate = MainWindowCloseDelegate()

    static func configureMainWindow(_ window: NSWindow?) {
        guard let window else { return }
        window.identifier = mainWindowIdentifier
        window.delegate = closeDelegate
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        window.backgroundColor = .clear
        configureWindowButtons(window)
        MainWindowTitlebarDoubleClickMonitor.installIfNeeded()
    }

    /// 隐藏标题栏后窗口按钮只剩三个色点，为读屏与悬停提示补上系统语义。
    private static func configureWindowButtons(_ window: NSWindow) {
        let buttons: [(type: NSWindow.ButtonType, label: String, tooltip: String)] = [
            (.closeButton, "关闭窗口", "关闭窗口"),
            (.miniaturizeButton, "最小化窗口", "最小化"),
            (.zoomButton, "缩放窗口", "缩放")
        ]
        for button in buttons {
            guard let control = window.standardWindowButton(button.type) else { continue }
            control.setAccessibilityLabel(button.label)
            control.toolTip = button.tooltip
        }
    }

    @discardableResult
    static func showExistingMainWindow() -> Bool {
        let windows = NSApp.windows.filter { $0.identifier == mainWindowIdentifier }
        guard let window = windows.first else { return false }
        for duplicate in windows.dropFirst() {
            duplicate.close()
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return true
    }
}

@MainActor
private final class MainWindowCloseDelegate: NSObject, NSWindowDelegate {
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender.orderOut(nil)
        return false
    }
}

// MARK: - 标题栏双击行为

/// 复现 macOS 标准“双击标题栏”行为：按系统偏好缩放、最小化或不做任何事。
@MainActor
enum TitlebarDoubleClickAction {
    enum Behavior {
        case zoom
        case minimize
        case none
    }

    static func currentBehavior(defaults: UserDefaults = .standard) -> Behavior {
        if let rawValue = defaults.string(forKey: "AppleActionOnDoubleClick") {
            switch rawValue {
            case "Minimize":
                return .minimize
            case "None", "DoNothing", "Do Nothing":
                return .none
            default:
                // Maximize 是系统历史取值；Zoom / Fill 也统一按缩放处理。
                return .zoom
            }
        }
        // 旧系统只用 AppleMiniaturizeOnDoubleClick 表达“双击标题栏最小化”。
        if defaults.bool(forKey: "AppleMiniaturizeOnDoubleClick") {
            return .minimize
        }
        return .zoom
    }

    /// - Parameter optionPressed: 系统习惯是按住 Option 双击时强制缩放，不受“最小化”偏好影响。
    static func perform(on window: NSWindow, optionPressed: Bool = false) {
        // 全屏窗口没有标题栏，双击不应改变窗口状态。
        guard !window.styleMask.contains(.fullScreen) else { return }
        var behavior = currentBehavior()
        if case .minimize = behavior, optionPressed {
            behavior = .zoom
        }
        switch behavior {
        case .minimize:
            window.miniaturize(nil)
        case .zoom:
            performZoom(on: window)
        case .none:
            break
        }
    }

    private static func performZoom(on window: NSWindow) {
        guard window.isZoomable else {
            if let screen = window.screen ?? NSScreen.main {
                window.setFrame(screen.visibleFrame, display: true, animate: true)
            }
            return
        }
        window.performZoom(nil)
    }
}

/// `.hiddenTitleBar` 让 SwiftUI 内容盖住标题栏，系统不再处理标题栏双击（实测顶部区域的
/// 鼠标事件会被标题栏/窗口拖动机制先行接管，内容层里的命中视图收不到）。这里改用本地
/// 事件监视器，在事件分派前只消费“主窗口顶部标题栏区域内的左键双击”：
/// 单击、拖动和其他窗口的事件原样放行，因此不影响已有的窗口拖动与控件点击。
@MainActor
enum MainWindowTitlebarDoubleClickMonitor {
    /// macOS 标准标题栏高度，双击判定只在这个高度内生效。
    private static let titlebarBandHeight: CGFloat = 28
    private static var monitor: Any?

    static func installIfNeeded() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            handle(event)
        }
    }

    private static func handle(_ event: NSEvent) -> NSEvent? {
        guard event.clickCount == 2,
              let window = event.window,
              window.identifier == AppWindowController.mainWindowIdentifier,
              !window.styleMask.contains(.fullScreen),
              isInTitlebarBand(event: event, in: window),
              !hitsWindowButton(event: event, in: window)
        else { return event }
        TitlebarDoubleClickAction.perform(
            on: window,
            optionPressed: event.modifierFlags.contains(.option)
        )
        return nil
    }

    /// `locationInWindow` 以窗口左下角为原点，先换算到窗口顶部距离再判定标题栏区域。
    private static func isInTitlebarBand(event: NSEvent, in window: NSWindow) -> Bool {
        let distanceFromWindowTop = window.frame.height - event.locationInWindow.y
        return distanceFromWindowTop >= 0 && distanceFromWindowTop <= titlebarBandHeight
    }

    /// 红黄绿按钮由 AppKit 自己处理双击，监视器要让开，避免一次双击触发两次动作。
    private static func hitsWindowButton(event: NSEvent, in window: NSWindow) -> Bool {
        let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        for buttonType in buttonTypes {
            guard let button = window.standardWindowButton(buttonType) else { continue }
            let pointInButton = button.convert(event.locationInWindow, from: nil)
            if button.bounds.contains(pointInButton) {
                return true
            }
        }
        return false
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    private let instanceGuard = MacSingleInstanceGuard()
    @Published private(set) var ownsInstanceLock = false
    private var launchObserver: NSObjectProtocol?

    func applicationWillFinishLaunching(_ notification: Notification) {
        if let existing = RunningHMTransCopies.otherCopy() {
            refuseSecondInstance(existing: existing)
            return
        }
        guard instanceGuard.acquire() else {
            refuseSecondInstance(existing: RunningHMTransCopies.otherCopy())
            return
        }
        ownsInstanceLock = true
        launchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication,
                  application.bundleIdentifier == Bundle.main.bundleIdentifier,
                  application.processIdentifier != ProcessInfo.processInfo.processIdentifier
            else { return }
            // 旧版本不认识进程锁时，由已经运行的新版本请求后来副本退出。
            application.terminate()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard ownsInstanceLock else { return }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async {
            _ = AppWindowController.showExistingMainWindow()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard ownsInstanceLock else { return }
        DispatchQueue.main.async {
            _ = AppWindowController.showExistingMainWindow()
        }
    }

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        guard ownsInstanceLock else {
            sender.reply(toOpenOrPrint: .failure)
            return
        }
        _ = AppWindowController.showExistingMainWindow()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .hmTransOpenFiles, object: filenames)
        }
        sender.reply(toOpenOrPrint: .success)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard ownsInstanceLock else { return false }
        if AppWindowController.showExistingMainWindow() {
            return false
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let launchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(launchObserver)
        }
    }

    private func refuseSecondInstance(existing: NSRunningApplication?) {
        RunningHMTransCopies.activate(existing)
        DispatchQueue.main.async {
            let alert = NSAlert()
            alert.messageText = "HM互传已在运行"
            alert.informativeText = "检测到另一个位置的 HMTrans.app。为避免设备重复发现和端口冲突，本副本不会启动。请先退出已有副本，再打开需要使用的版本。"
            alert.addButton(withTitle: "知道了")
            alert.runModal()
            NSApp.terminate(nil)
        }
    }
}

enum AppIconLoader {
    static func deviceIconImage(platform: String) -> NSImage? {
        let resource = platform == "HarmonyOS" ? "DeviceMatePad" : "DeviceMacBook"
        return Bundle.module.url(forResource: resource, withExtension: "png").flatMap {
            NSImage(contentsOf: $0)
        }
    }
}

@main
struct HMTransMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let model = TransferViewModel()

    var body: some Scene {
        WindowGroup(id: "main") {
            Group {
                if appDelegate.ownsInstanceLock {
                    PrivacyGateView(model: model)
                } else {
                    Color.clear
                }
            }
            .frame(minWidth: 1040, minHeight: 720)
            .background(MainWindowReader())
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 780)
        .windowResizability(.contentSize)

        Settings {
            SettingsView(model: model)
        }

    }

}

private struct MainWindowReader: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        resolve(view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        resolve(nsView)
    }

    private func resolve(_ view: NSView) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            guard window.identifier != AppWindowController.mainWindowIdentifier else { return }
            AppWindowController.configureMainWindow(window)
            _ = AppWindowController.showExistingMainWindow()
        }
    }
}
