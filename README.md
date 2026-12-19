# DockToggle

A tiny background macOS utility for Intel Macs.

When you click the Dock icon of the app that is already active, DockToggle minimizes its **currently focused window**. Clicking that same app's Dock icon again restores that window. It does not hide the whole application or minimize every window.

## Build

GitHub Actions builds the app on a GitHub-hosted Intel macOS runner. You do not need to install Xcode or Command Line Tools on your own Mac.

1. Open the **Actions** tab in this repository.
2. Select **Build DockToggle**.
3. Choose **Run workflow** (or push a change to the source, Info.plist, or workflow).
4. Open the completed run and download the **DockToggle-intel** artifact.
5. Extract the ZIP and move DockToggle.app to Applications.

## First launch

1. Open DockToggle.
2. In **System Settings → Privacy & Security → Accessibility**, enable DockToggle.
3. Quit and reopen DockToggle if macOS asks.

A small **DT** item appears in the menu bar. Its menu contains only **Quit DockToggle**.

## Compatibility

- Intel Macs (x86_64)
- macOS 13 or later

This is an experimental utility. The workflow verifies compilation and packages the app, but runtime behavior still needs testing on a real Mac and may vary between macOS releases and applications.
