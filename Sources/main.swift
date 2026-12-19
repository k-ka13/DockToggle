import AppKit
import ApplicationServices
import Foundation

/// DockToggle: minimize the active application's windows when its Dock icon
/// is clicked again. If all of that app's windows are already minimized,
/// the click is left alone so macOS can restore them.
final class DockToggle: NSObject, NSApplicationDelegate {
    private let dockItemSubrole = "AXApplicationDockItem"
    private var mouseMonitor: Any?
    private var statusItem: NSStatusItem?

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
        menu.addItem(
            NSMenuItem(
                title: "Quit DockToggle",
                action: #selector(quit),
                keyEquivalent: "q"
            )
        )
        menu.items.first?.target = self
        item.menu = menu
        statusItem = item
    }

    @objc private func quit() {
        NSApplication.shared.terminate(nil)
    }

    private func handleGlobalMouseDown() {
        guard AXIsProcessTrusted() else { return }

        // NSEvent.mouseLocation uses Cocoa's bottom-left origin.
        // Accessibility coordinates use a top-left origin on the primary display.
        guard let primaryScreen = NSScreen.screens.first(where: { $0.frame.origin == .zero }) else {
            return
        }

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
        ) == .success,
        let dockItem = hitElement else {
            return
        }

        guard attribute(dockItem, kAXSubroleAttribute) as? String == dockItemSubrole else {
            return
        }

        guard let frontmostApp = NSWorkspace.shared.frontmostApplication,
              frontmostApp.bundleIdentifier != Bundle.main.bundleIdentifier,
              frontmostApp.bundleIdentifier != "com.apple.dock" else {
            return
        }

        // The Dock's displayed title can differ from CFBundleDisplayName,
        // so prefer the app URL and use the title only as a fallback.
        let clickedURL = (attribute(dockItem, kAXURLAttribute) as? URL)?.standardizedFileURL
        let clickedTitle = attribute(dockItem, kAXTitleAttribute) as? String
        let frontmostURL = frontmostApp.bundleURL?.standardizedFileURL
        let urlMatches = clickedURL != nil && clickedURL == frontmostURL
        let titleMatches = clickedTitle != nil && clickedTitle == frontmostApp.localizedName

        guard urlMatches || titleMatches else { return }

        // A minimized app must be allowed to follow the Dock's normal restore action.
        if allWindowsAreMinimized(of: frontmostApp) {
            return
        }

        let processID = frontmostApp.processIdentifier

        // Let Dock finish handling the click before minimizing the windows.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard self != nil,
                  let currentFrontmostApp = NSWorkspace.shared.frontmostApplication,
                  currentFrontmostApp.processIdentifier == processID,
                  !currentFrontmostApp.isTerminated else {
                return
            }

            self?.minimizeWindows(of: currentFrontmostApp)
        }
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return result == .success ? value : nil
    }

    private func windows(of app: NSRunningApplication) -> [AXUIElement] {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        return (attribute(appElement, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    }

    private func allWindowsAreMinimized(of app: NSRunningApplication) -> Bool {
        let appWindows = windows(of: app)
        guard !appWindows.isEmpty else { return false }

        return appWindows.allSatisfy { window in
            (attribute(window, kAXMinimizedAttribute) as? Bool) == true
        }
    }

    private func minimizeWindows(of app: NSRunningApplication) {
        let appWindows = windows(of: app)
        guard !appWindows.isEmpty else {
            NSLog("DockToggle: no accessible windows for %@.", app.localizedName ?? "unknown app")
            return
        }

        var minimizedCount = 0

        for window in appWindows {
            let result = AXUIElementSetAttributeValue(
                window,
                kAXMinimizedAttribute as CFString,
                kCFBooleanTrue
            )

            if result == .success {
                minimizedCount += 1
            }
        }

        if minimizedCount == 0 {
            NSLog("DockToggle: macOS did not allow minimizing windows for %@.", app.localizedName ?? "unknown app")
        }
    }
}

let application = NSApplication.shared
let dockToggle = DockToggle()
application.setActivationPolicy(.accessory)
application.delegate = dockToggle
application.run()
