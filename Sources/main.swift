import AppKit
import ApplicationServices
import Foundation
import ServiceManagement
import Darwin

enum LoginItem {
    private static let promptedKey = "loginItemApprovalPromptShown"

    static func registerIfNeeded() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let service = SMAppService.mainApp
        switch service.status {
        case .enabled:
            UserDefaults.standard.removeObject(forKey: promptedKey)
        case .requiresApproval:
            notifyApprovalNeeded()
        case .notFound:
            NSLog("DockToggle: login item not found.")
        case .notRegistered:
            do { try service.register() }
            catch { NSLog("DockToggle: login item registration failed: %@", error.localizedDescription) }
            if service.status == .requiresApproval { notifyApprovalNeeded() }
            else if service.status != .enabled { NSLog("DockToggle: login item status: %d", service.status.rawValue) }
        @unknown default:
            NSLog("DockToggle: unknown login item status: %d", service.status.rawValue)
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
    let fd = open(NSTemporaryDirectory() + "local.docktoggle.lock", O_CREAT | O_RDWR, 0o600)
    guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
    return fd
}

final class DockToggle: NSObject, NSApplicationDelegate {
    private enum Action { case minimize(AXUIElement), restore(AXUIElement) }
    private struct Pending { let pid: pid_t; let action: Action; let point: CGPoint; let time: TimeInterval }
    private enum Minimized { case yes, no, gone, unknown }

    private let subrole = "AXApplicationDockItem"
    private let delay: TimeInterval = 0.12
    private let dockBand: CGFloat = 200
    private let axTimeout: Float = 0.2
    private let axBudget: TimeInterval = 0.4
    private let systemElement = AXUIElementCreateSystemWide()
    private var monitor: Any?
    private var terminationObserver: NSObjectProtocol?
    private var pending: Pending?
    private var generation = 0
    private var deadline = TimeInterval.infinity
    private var minimized: [pid_t: [AXUIElement]] = [:]

    func applicationDidFinishLaunching(_ note: Notification) {
        requestAccessibility()
        LoginItem.registerIfNeeded()
        setTimeout(systemElement)
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] in self?.handle($0) }
        if monitor == nil { NSLog("DockToggle: global mouse monitor unavailable.") }
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.minimized.removeValue(forKey: app.processIdentifier)
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        if let monitor { NSEvent.removeMonitor(monitor) }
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
        pending = nil
        generation &+= 1
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              AXIsProcessTrusted() else { return }
        let point = NSEvent.mouseLocation
        guard isInDockZone(point) else { return }
        beginBudget()
        guard let item = dockItem(at: point), let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.bundleIdentifier != "com.apple.dock", matches(item, app) else { return }
        let pid = app.processIdentifier
        let appElement = AXUIElementCreateApplication(pid)
        setTimeout(appElement)
        let action: Action
        if let window = focusedWindow(appElement) { action = .minimize(window) }
        else if visibleWindowState(appElement) == false, let window = lastMinimizedWindow(pid) { action = .restore(window) }
        else { return }
        pending = Pending(pid: pid, action: action, point: point, time: ProcessInfo.processInfo.systemUptime)
    }

    private func mouseUp() {
        guard let item = pending else { return }
        pending = nil
        let point = NSEvent.mouseLocation
        guard hypot(point.x - item.point.x, point.y - item.point.y) < 10,
              ProcessInfo.processInfo.systemUptime - item.time < 2 else { return }
        let token = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, token == self.generation else { return }
            self.perform(item)
        }
    }

    private func perform(_ item: Pending) {
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == item.pid else { return }
        beginBudget()
        let app = AXUIElementCreateApplication(item.pid)
        setTimeout(app)
        switch item.action {
        case .minimize(let window):
            guard minimizedState(window) == .no else { return }
            let result = setMinimized(window, true)
            if result == .success { remember(window, pid: item.pid) }
            else { NSLog("DockToggle: minimize failed (AX %d).", result.rawValue) }
        case .restore(let window):
            guard visibleWindowState(app) == false, minimizedState(window) == .yes else { return }
            let result = setMinimized(window, false)
            guard result == .success else {
                NSLog("DockToggle: restore failed (AX %d).", result.rawValue)
                return
            }
            forget(window, pid: item.pid)
            let raiseResult = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            if raiseResult != .success { NSLog("DockToggle: raise failed (AX %d).", raiseResult.rawValue) }
        }
    }

    private func remember(_ window: AXUIElement, pid: pid_t) {
        var list = minimized[pid] ?? []
        list.removeAll { CFEqual($0, window) }
        list.append(window)
        minimized[pid] = list
    }

    private func forget(_ window: AXUIElement, pid: pid_t) {
        guard var list = minimized[pid] else { return }
        list.removeAll { CFEqual($0, window) }
        minimized[pid] = list.isEmpty ? nil : list
    }

    private func lastMinimizedWindow(_ pid: pid_t) -> AXUIElement? {
        guard let list = minimized[pid] else { return nil }
        let states = list.map { ($0, minimizedState($0)) }
        let valid = states.filter { $0.1 == .yes || $0.1 == .unknown }.map { $0.0 }
        minimized[pid] = valid.isEmpty ? nil : valid
        return states.last(where: { $0.1 == .yes })?.0
    }

    private func isInDockZone(_ point: NSPoint) -> Bool {
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) }) else { return false }
        let frame = screen.frame, visible = screen.visibleFrame
        if point.x < visible.minX || point.x > visible.maxX || point.y < visible.minY { return true }
        return point.x - frame.minX < dockBand || frame.maxX - point.x < dockBand || point.y - frame.minY < dockBand
    }

    private func dockItem(at point: NSPoint) -> AXUIElement? {
        guard let primary = NSScreen.screens.first, ProcessInfo.processInfo.systemUptime < deadline else { return nil }
        var hit: AXUIElement?
        let y = Float(primary.frame.maxY - point.y)
        guard AXUIElementCopyElementAtPosition(systemElement, Float(point.x), y, &hit) == .success,
              let item = hit, attribute(item, kAXSubroleAttribute) as? String == subrole else { return nil }
        return item
    }

    private func matches(_ item: AXUIElement, _ app: NSRunningApplication) -> Bool {
        if let url = attribute(item, kAXURLAttribute) as? URL, let appURL = app.bundleURL {
            return url.standardizedFileURL == appURL.standardizedFileURL
        }
        return (attribute(item, kAXTitleAttribute) as? String) == app.localizedName
    }

    private func copyAttribute(_ element: AXUIElement, _ name: String) -> (AXError, CFTypeRef?) {
        guard ProcessInfo.processInfo.systemUptime < deadline else { return (.cannotComplete, nil) }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return (error, error == .success ? value : nil)
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? { copyAttribute(element, name).1 }

    private func setMinimized(_ window: AXUIElement, _ value: Bool) -> AXError {
        guard ProcessInfo.processInfo.systemUptime < deadline else { return .cannotComplete }
        return AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, value ? kCFBooleanTrue : kCFBooleanFalse)
    }

    private func setTimeout(_ element: AXUIElement) {
        let error = AXUIElementSetMessagingTimeout(element, axTimeout)
        if error != .success { NSLog("DockToggle: set AX timeout failed (%d).", error.rawValue) }
    }

    private func beginBudget() { deadline = ProcessInfo.processInfo.systemUptime + axBudget }

    private func minimizedState(_ window: AXUIElement) -> Minimized {
        let (error, value) = copyAttribute(window, kAXMinimizedAttribute)
        if error == .invalidUIElement { return .gone }
        guard error == .success, let flag = value as? Bool else { return .unknown }
        return flag ? .yes : .no
    }

    private func visibleWindowState(_ app: AXUIElement) -> Bool? {
        let (error, value) = copyAttribute(app, kAXWindowsAttribute)
        guard error == .success, let windows = value as? [AXUIElement] else { return nil }
        var unknown = false
        for window in windows {
            switch minimizedState(window) {
            case .no: return true
            case .unknown: unknown = true
            case .yes, .gone: continue
            }
        }
        return unknown ? nil : false
    }

    private func focusedWindow(_ app: AXUIElement) -> AXUIElement? {
        for name in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            guard let value = attribute(app, name),
                  CFGetTypeID(value) == AXUIElementGetTypeID() else { continue }
            let window = value as! AXUIElement
            if minimizedState(window) == .no && isSafeToMinimize(window) { return window }
        }
        return nil
    }

    private func isSafeToMinimize(_ window: AXUIElement) -> Bool {
        let (buttonError, buttonValue) = copyAttribute(window, kAXMinimizeButtonAttribute)
        if buttonError == .success, let buttonValue, CFGetTypeID(buttonValue) == AXUIElementGetTypeID() {
            let button = buttonValue as! AXUIElement
            let (enabledError, enabled) = copyAttribute(button, kAXEnabledAttribute)
            if enabledError == .success, (enabled as? Bool) == false { return false }
        }
        guard let frame = axFrame(window), let primary = NSScreen.screens.first else { return false }
        let screens = NSScreen.screens.map {
            CGRect(x: $0.frame.minX, y: primary.frame.maxY - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height)
        }
        guard let screen = screens.max(by: { overlap($0, frame) < overlap($1, frame) }), overlap(screen, frame) > 0 else { return false }
        return !frame.insetBy(dx: -2, dy: -2).contains(screen)
    }

    private func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        return intersection.isNull ? 0 : intersection.width * intersection.height
    }

    private func axFrame(_ window: AXUIElement) -> CGRect? {
        let (pe, pv) = copyAttribute(window, kAXPositionAttribute)
        let (se, sv) = copyAttribute(window, kAXSizeAttribute)
        guard pe == .success, se == .success, let pv, let sv,
              CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(pv as! AXValue, .cgPoint, &origin), AXValueGetValue(sv as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}

let instanceLock = acquireInstanceLock()
guard instanceLock != nil else { exit(0) }
let app = NSApplication.shared
let delegate = DockToggle()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
