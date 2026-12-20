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
            return
        case .requiresApproval:
            notifyApprovalNeeded()
            return
        case .notFound, .notRegistered:
            do {
                try service.register()
            } catch {
                NSLog("DockToggle: login registration failed: %@", error.localizedDescription)
            }
        @unknown default:
            NSLog("DockToggle: unknown login status: %d", service.status.rawValue)
            return
        }

        switch service.status {
        case .enabled:
            NSLog("DockToggle: login item registered.")
        case .requiresApproval:
            notifyApprovalNeeded()
        default:
            NSLog("DockToggle: login item not enabled (status %d).", service.status.rawValue)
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
            if alert.runModal() == .alertFirstButtonReturn {
                SMAppService.openSystemSettingsLoginItems()
            }
        }
    }
}

private func acquireInstanceLock() -> Int32? {
    let fd = open(NSTemporaryDirectory() + "local.docktoggle.lock", O_CREAT | O_RDWR, 0o600)
    guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { return nil }
    return fd
}

final class DockToggle: NSObject, NSApplicationDelegate {
    private let dockSubrole = "AXApplicationDockItem"
    private var mouseMonitor: Any?
    private var terminationObserver: NSObjectProtocol?
    private var minimizedWindowByPID: [pid_t: AXUIElement] = [:]

    func applicationDidFinishLaunching(_ note: Notification) {
        NSLog("DockToggle: started.")
        requestAccessibility()
        LoginItem.registerIfNeeded()
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            self?.handleDockClick()
        }
        if mouseMonitor == nil {
            NSLog("DockToggle: could not install global mouse monitor.")
        }
        terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.minimizedWindowByPID.removeValue(forKey: app.processIdentifier)
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let terminationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(terminationObserver)
        }
    }

    private func requestAccessibility() {
        guard !AXIsProcessTrusted() else { return }
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        NSLog("DockToggle: enable it in System Settings > Privacy & Security > Accessibility.")
    }

    private func handleDockClick() {
        guard AXIsProcessTrusted(),
              let screen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) else { return }

        let mouse = NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x, y: screen.frame.maxY - mouse.y)
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)

        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let dockItem = hit,
              attribute(dockItem, kAXSubroleAttribute) as? String == dockSubrole,
              let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier,
              app.bundleIdentifier != "com.apple.dock" else { return }

        let clickedURL = (attribute(dockItem, kAXURLAttribute) as? URL)?.standardizedFileURL
        let clickedTitle = attribute(dockItem, kAXTitleAttribute) as? String
        let appURL = app.bundleURL?.standardizedFileURL
        let urlMatches = clickedURL != nil && clickedURL == appURL
        let titleMatches = clickedTitle != nil && clickedTitle == app.localizedName
        guard urlMatches || titleMatches else { return }

        let pid = app.processIdentifier
        if let previous = minimizedWindowByPID[pid] {
            if isMinimized(previous) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
                    let result = AXUIElementSetAttributeValue(
                        previous, kAXMinimizedAttribute as CFString, kCFBooleanFalse
                    )
                    if result == .success { self.minimizedWindowByPID.removeValue(forKey: pid) }
                    else { NSLog("DockToggle: restore failed (AX %d).", result.rawValue) }
                }
            } else {
                minimizedWindowByPID.removeValue(forKey: pid)
            }
            return
        }

        guard let window = focusedWindow(of: app), canMinimize(window) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self,
                  let current = NSWorkspace.shared.frontmostApplication,
                  current.processIdentifier == pid,
                  !current.isTerminated else { return }

            let result = AXUIElementSetAttributeValue(
                window, kAXMinimizedAttribute as CFString, kCFBooleanTrue
            )
            if result == .success {
                self.minimizedWindowByPID[pid] = window
            } else {
                NSLog("DockToggle: minimize failed (AX %d).", result.rawValue)
            }
        }
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private func focusedWindow(of app: NSRunningApplication) -> AXUIElement? {
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(element, 0.5)
        guard let value = attribute(element, kAXFocusedWindowAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return value as? AXUIElement
    }

    private func isMinimized(_ window: AXUIElement) -> Bool {
        (attribute(window, kAXMinimizedAttribute) as? Bool) == true
    }

    private func canMinimize(_ window: AXUIElement) -> Bool {
        // If AX exposes a disabled Minimize button (usually full-screen), don't minimize.
        // If the app doesn't expose this optional button, keep the working toggle behavior.
        guard let value = attribute(window, kAXMinimizeButtonAttribute),
              CFGetTypeID(value) == AXUIElementGetTypeID(),
              let button = value as? AXUIElement,
              let enabled = attribute(button, kAXEnabledAttribute) as? Bool else { return true }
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
