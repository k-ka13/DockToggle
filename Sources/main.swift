import AppKit
import ApplicationServices
import Foundation
import ServiceManagement
import Darwin
enum LoginItem {
    private static let promptedKey = "loginItemApprovalPromptShown"
    static func registerIfNeeded() {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            NSLog("DockToggle: launch item requires an .app bundle.")
            return
        }
        let service = SMAppService.mainApp
        if service.status == .enabled { return }
        if service.status == .requiresApproval { notifyApprovalNeeded(); return }
        do { try service.register() }
        catch { NSLog("DockToggle: login registration failed: %@", error.localizedDescription) }
        if service.status == .requiresApproval { notifyApprovalNeeded() }
        else if service.status != .enabled {
            NSLog("DockToggle: login item is not enabled (status %d).", service.status.rawValue)
        }
    }
    private static func notifyApprovalNeeded() {
        guard !UserDefaults.standard.bool(forKey: promptedKey) else { return }
        UserDefaults.standard.set(true, forKey: promptedKey)
        DispatchQueue.main.async {
            NSApplication.shared.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Разрешите автозапуск DockToggle"
            alert.informativeText = "Включите DockToggle в System Settings → General → Login Items."
            alert.addButton(withTitle: "Открыть настройки")
            alert.addButton(withTitle: "Позже")
            if alert.runModal() == .alertFirstButtonReturn { SMAppService.openSystemSettingsLoginItems() }
        }
    }
}
private func acquireInstanceLock() -> Int32? {
    let path = NSTemporaryDirectory() + "local.docktoggle.lock"
    let fd = open(path, O_CREAT | O_RDWR, 0o600)
    guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
    return fd
}
final class DockToggle: NSObject, NSApplicationDelegate {
    private enum Action { case minimize(AXUIElement), restore(AXUIElement) }
    private struct Pending {
        let pid: pid_t
        let action: Action
        let point: CGPoint
        let time: TimeInterval
    }
    private enum WindowState { case minimized, visible, gone, unknown }
    private let dockSubrole = "AXApplicationDockItem"
    private let clickDelay: TimeInterval = 0.14
    private let mouseTolerance: CGFloat = 10
    private let axTimeout: Float = 0.25
    private let axBudget: TimeInterval = 0.45
    private let systemElement = AXUIElementCreateSystemWide()
    private var mouseMonitor: Any?
    private var terminationObserver: NSObjectProtocol?
    private var pending: Pending?
    private var generation = 0
    private var deadline = TimeInterval.infinity
    private var minimizedWindows: [pid_t: [AXUIElement]] = [:]
    private var lastActionTime: [pid_t: TimeInterval] = [:]
    func applicationDidFinishLaunching(_ note: Notification) {
        NSLog("DockToggle: started.")
        requestAccessibility()
        LoginItem.registerIfNeeded()
        setTimeout(systemElement)
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] in
            self?.handle($0)
        }
        if mouseMonitor == nil { NSLog("DockToggle: global mouse monitor unavailable.") }
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.minimizedWindows.removeValue(forKey: app.processIdentifier)
        }
    }
    func applicationWillTerminate(_ note: Notification) {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let terminationObserver { NSWorkspace.shared.notificationCenter.removeObserver(terminationObserver) }
    }

    private func requestAccessibility() {
        guard !AXIsProcessTrusted() else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        NSLog("DockToggle: enable it in System Settings > Privacy & Security > Accessibility.")
    }

    private func handle(_ event: NSEvent) {
        if event.type == .leftMouseDown { mouseDown(event) }
        else if event.type == .leftMouseUp { mouseUp() }
    }

    private func mouseDown(_ event: NSEvent) {
        // A new press cancels any action queued by the previous click.
        pending = nil
        generation &+= 1
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              AXIsProcessTrusted() else { return }

        let point = NSEvent.mouseLocation
        beginAXBudget()
        guard let item = dockItem(at: point),
              let app = runningApp(for: item),
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.bundleIdentifier != "com.apple.dock" else { return }
        let pid = app.processIdentifier
        if ProcessInfo.processInfo.systemUptime - (lastActionTime[pid] ?? -.infinity) < 0.35 { return }
        let appElement = AXUIElementCreateApplication(pid)
        setTimeout(appElement)
        let action: Action
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
           let window = focusedVisibleWindow(of: appElement) {
            action = .minimize(window)
        } else if let window = lastMinimizedWindow(pid) {
            action = .restore(window)
        } else { return }
        pending = Pending(pid: pid, action: action, point: point,
                          time: ProcessInfo.processInfo.systemUptime)
    }

    private func mouseUp() {
        guard let click = pending else { return }
        pending = nil
        let point = NSEvent.mouseLocation
        guard hypot(point.x - click.point.x, point.y - click.point.y) < mouseTolerance,
              ProcessInfo.processInfo.systemUptime - click.time < 2 else { return }

        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + clickDelay) { [weak self] in
            guard let self, token == self.generation else { return }
            self.perform(click)
        }
    }

    private func perform(_ click: Pending) {
        beginAXBudget()
        guard let runningApp = NSRunningApplication(processIdentifier: click.pid), !runningApp.isTerminated else { return }
        let app = AXUIElementCreateApplication(click.pid)
        setTimeout(app)
        switch click.action {
        case .minimize(let window):
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == click.pid,
                  windowState(window) == .visible else { return }
            let result = setMinimized(window, true)
            if result == .success {
                remember(window, pid: click.pid)
                lastActionTime[click.pid] = ProcessInfo.processInfo.systemUptime
            } else { NSLog("DockToggle: minimize failed (AX %d).", result.rawValue) }
        case .restore(let window):
            guard visibleWindowState(app) == false, windowState(window) == .minimized else { return }
            runningApp.activate(options: [.activateIgnoringOtherApps])
            let result = setMinimized(window, false)
            guard result == .success else {
                NSLog("DockToggle: restore failed (AX %d).", result.rawValue)
                return
            }
            forget(window, pid: click.pid)
            lastActionTime[click.pid] = ProcessInfo.processInfo.systemUptime
            let raised = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            if raised != .success { NSLog("DockToggle: raise failed (AX %d).", raised.rawValue) }
        }
    }

    private func remember(_ window: AXUIElement, pid: pid_t) {
        var list = minimizedWindows[pid] ?? []
        list.removeAll { CFEqual($0, window) }
        list.append(window)
        minimizedWindows[pid] = list
    }

    private func forget(_ window: AXUIElement, pid: pid_t) {
        guard var list = minimizedWindows[pid] else { return }
        list.removeAll { CFEqual($0, window) }
        minimizedWindows[pid] = list.isEmpty ? nil : list
    }

    private func lastMinimizedWindow(_ pid: pid_t) -> AXUIElement? {
        guard let list = minimizedWindows[pid] else { return nil }
        let states = list.map { ($0, windowState($0)) }
        let kept = states.filter { $0.1 == .minimized || $0.1 == .unknown }.map { $0.0 }
        minimizedWindows[pid] = kept.isEmpty ? nil : kept
        return states.last(where: { $0.1 == .minimized })?.0
    }

    private func dockItem(at point: NSPoint) -> AXUIElement? {
        guard let primary = NSScreen.screens.first,
              ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        let y = Float(primary.frame.maxY - point.y)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemElement, Float(point.x), y, &hit) == .success,
              let item = hit,
              attribute(item, kAXSubroleAttribute) as? String == dockSubrole else { return nil }
        return item
    }

    private func runningApp(for item: AXUIElement) -> NSRunningApplication? {
        let apps = NSWorkspace.shared.runningApplications.filter { !$0.isTerminated }
        if let url = attribute(item, kAXURLAttribute) as? URL {
            let path = url.standardizedFileURL.path
            if let app = apps.first(where: { $0.bundleURL?.standardizedFileURL.path == path }) { return app }
        }
        guard let title = attribute(item, kAXTitleAttribute) as? String else { return nil }
        return apps.first { $0.localizedName == title }
    }

    private func copyAttribute(_ element: AXUIElement, _ name: String) -> (AXError, CFTypeRef?) {
        guard ProcessInfo.processInfo.systemUptime < deadline else { return (.cannotComplete, nil) }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return (error, error == .success ? value : nil)
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        copyAttribute(element, name).1
    }

    private func setMinimized(_ window: AXUIElement, _ value: Bool) -> AXError {
        guard ProcessInfo.processInfo.systemUptime < deadline else { return .cannotComplete }
        return AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString,
                                             value ? kCFBooleanTrue : kCFBooleanFalse)
    }

    private func setTimeout(_ element: AXUIElement) {
        let error = AXUIElementSetMessagingTimeout(element, axTimeout)
        if error != .success { NSLog("DockToggle: set AX timeout failed (%d).", error.rawValue) }
    }

    private func beginAXBudget() {
        deadline = ProcessInfo.processInfo.systemUptime + axBudget
    }

    private func windowState(_ window: AXUIElement) -> WindowState {
        let (error, value) = copyAttribute(window, kAXMinimizedAttribute)
        if error == .invalidUIElement { return .gone }
        guard error == .success, let flag = value as? Bool else { return .unknown }
        return flag ? .minimized : .visible
    }

    private func visibleWindowState(_ app: AXUIElement) -> Bool? {
        let (error, value) = copyAttribute(app, kAXWindowsAttribute)
        guard error == .success, let windows = value as? [AXUIElement] else { return nil }
        var unknown = false
        for window in windows {
            switch windowState(window) {
            case .visible: return true
            case .unknown: unknown = true
            case .minimized, .gone: continue
            }
        }
        return unknown ? nil : false
    }

    private func focusedVisibleWindow(of app: AXUIElement) -> AXUIElement? {
        for name in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            guard let value = attribute(app, name),
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { continue }
            let window = value as! AXUIElement
            guard windowState(window) == .visible, canMinimize(window) else { continue }
            return window
        }
        return nil
    }

    private func canMinimize(_ window: AXUIElement) -> Bool {
        // A missing AX button is not proof of full-screen mode; only an explicitly disabled button blocks.
        guard let value = attribute(window, kAXMinimizeButtonAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return true }
        let button = value as! AXUIElement
        guard let enabled = attribute(button, kAXEnabledAttribute) as? Bool else { return true }
        return enabled
    }
}

let instanceLock = acquireInstanceLock()
guard instanceLock != nil else { exit(0) }
let application = NSApplication.shared
let delegate = DockToggle()
application.setActivationPolicy(.accessory)
application.delegate = delegate
application.run()
