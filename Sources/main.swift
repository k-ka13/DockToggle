import AppKit
import ApplicationServices
import Foundation

/// Minimize only the focused window when its already-active app's Dock icon is clicked.
final class DockToggle: NSObject, NSApplicationDelegate {
    private let dockItemSubrole = "AXApplicationDockItem"
    private var mouseMonitor: Any?
    private var statusItem: NSStatusItem?
    private var minimizedWindowByPID: [pid_t: AXUIElement] = [:]

    func applicationDidFinishLaunching(_ notification: Notification) {
        requestAccessibilityPermission()
        installMenuBarItem()

        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] _ in
            self?.handleGlobalMouseDown()
        }
        if mouseMonitor == nil {
            NSLog("DockToggle: could not install the global mouse monitor.")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
    }

    private func requestAccessibilityPermission() {
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary

        if !AXIsProcessTrusted() {
            _ = AXIsProcessTrustedWithOptions(options)
            NSLog("DockToggle: enable DockToggle in System Settings > Privacy & Security > Accessibility.")
        }
    }

    private func installMenuBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.title = "DT"
        item.button?.toolTip = "DockToggle"

        let menu = NSMenu()
        let quitItem = NSMenuItem(title: "Quit DockToggle", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
        item.menu = menu
        statusItem = item
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    private func handleGlobalMouseDown() {
        guard AXIsProcessTrusted(),
              let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) else {
            return
        }

        // NSEvent uses a bottom-left origin; Accessibility uses a top-left origin.
        let mouseLocation = NSEvent.mouseLocation
        let accessibilityPoint = CGPoint(
            x: mouseLocation.x,
            y: primaryScreen.frame.maxY - mouseLocation.y
        )

        let systemElement = AXUIElementCreateSystemWide()
        var hitElement: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            systemElement,
            Float(accessibilityPoint.x),
            Float(accessibilityPoint.y),
            &hitElement
        ) == .success, let dockItem = hitElement else {
            return
        }

        guard attribute(dockItem, kAXSubroleAttribute) as? String == dockItemSubrole,
              let frontmostApp = NSWorkspace.shared.frontmostApplication,
              frontmostApp.bundleIdentifier != Bundle.main.bundleIdentifier,
              frontmostApp.bundleIdentifier != "com.apple.dock" else {
            return
        }

        // Prefer the Dock item's URL because its displayed title can differ from the app name.
        let clickedURL = (attribute(dockItem, kAXURLAttribute) as? URL)?.standardizedFileURL
        let clickedTitle = attribute(dockItem, kAXTitleAttribute) as? String
        let frontmostURL = frontmostApp.bundleURL?.standardizedFileURL
        let urlMatches = clickedURL != nil && clickedURL == frontmostURL
        let titleMatches = clickedTitle != nil && clickedTitle == frontmostApp.localizedName
        guard urlMatches || titleMatches else { return }

        let processID = frontmostApp.processIdentifier

        // Toggle back the exact window DockToggle minimized on the previous click.
        if let previousWindow = minimizedWindowByPID[processID] {
            if isMinimized(previousWindow) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    guard let self,
                          NSWorkspace.shared.frontmostApplication?.processIdentifier == processID else {
                        return
                    }

                    let result = AXUIElementSetAttributeValue(
                        previousWindow,
                        kAXMinimizedAttribute as CFString,
                        kCFBooleanFalse
                    )
                    if result == .success {
                        self.minimizedWindowByPID.removeValue(forKey: processID)
                    }
                }
                return
            } else {
                // Dock (or the user) has already restored this window.
                // Do not immediately minimize it again during the same click.
                minimizedWindowByPID.removeValue(forKey: processID)
            }
            return
        }

        guard let focusedWindow = focusedWindow(of: frontmostApp) else { return }

        // Allow Dock to process the click, then minimize just the focused window.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self,
                  let currentApp = NSWorkspace.shared.frontmostApplication,
                  currentApp.processIdentifier == processID,
                  !currentApp.isTerminated else {
                return
            }

            let result = AXUIElementSetAttributeValue(
                focusedWindow,
                kAXMinimizedAttribute as CFString,
                kCFBooleanTrue
            )
            if result == .success {
                self.minimizedWindowByPID[processID] = focusedWindow
            } else {
                NSLog("DockToggle: could not minimize focused window (AX error %d).", result.rawValue)
            }
        }
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return result == .success ? value : nil
    }

    private func focusedWindow(of app: NSRunningApplication) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        guard let value = attribute(appElement, kAXFocusedWindowAttribute) else { return nil }
        return (value as! AXUIElement)
    }

    private func isMinimized(_ window: AXUIElement) -> Bool {
        (attribute(window, kAXMinimizedAttribute) as? Bool) == true
    }
}

let application = NSApplication.shared
let delegate = DockToggle()
application.setActivationPolicy(.accessory)
application.delegate = delegate
application.run()
