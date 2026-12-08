// Mac Android Subsystem - manages one native NSWindow per Android app in-process.
//
// Replaces the separate AndroidAppHost subprocess and generated ~/Applications
// launcher bundles so the entire app can run cleanly inside macOS App Sandbox:
// each Android app opens as its own resizable NSWindow backed by a mas-windowd
// virtual display (or scrcpy fallback), all inside the main Subsystem process.
//
// Licensed under the GNU General Public License v3 or later.

import AppKit
import Foundation

@MainActor
final class AndroidWindowManager: ObservableObject {
    static let shared = AndroidWindowManager()

    /// Active Android app windows keyed by Android package name.
    @Published private(set) var openPackages: Set<String> = []
    private var controllers: [String: AndroidWindowController] = [:]
    /// Recently opened/focused package so PerformanceManager sees it as frontmost
    /// immediately before macOS finishes activating the window on the next run-loop turn.
    private var activatingPackage: String?
    private var activatingDeadline: Date = .distantPast

    private init() {}

    /// Open an Android app in its own native NSWindow, or bring its existing window to front.
    func open(_ app: AndroidApp) {
        if let existing = controllers[app.package] {
            activatingPackage = app.package
            activatingDeadline = Date().addingTimeInterval(1.0)
            NSApp.setActivationPolicy(.regular)
            existing.showWindow(nil)
            existing.window?.makeKeyAndOrderFront(nil)
            NSApp.activate()
            PerformanceManager.shared.evaluate()
            return
        }

        let iconURL = SubsystemPaths.icon(for: app.package)
        let icon = FileManager.default.fileExists(atPath: iconURL.path)
            ? NSImage(contentsOf: iconURL)
            : nil

        let controller = AndroidWindowController(app: app, icon: icon)
        controller.onWindowClosed = { [weak self] package in
            self?.handleWindowClosed(package: package)
        }
        controllers[app.package] = controller
        openPackages.insert(app.package)
        activatingPackage = app.package
        activatingDeadline = Date().addingTimeInterval(1.0)

        NSApp.setActivationPolicy(.regular)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        PerformanceManager.shared.evaluate()
        controller.start()
    }

    /// Open an Android app by package name using the cached app catalog (or a fallback stub).
    func open(package: String) {
        let app = Subsystem.shared.apps.first { $0.package == package }
            ?? AppStore.load().first { $0.package == package }
            ?? AndroidApp(package: package, activity: package, label: package)
        open(app)
    }

    /// Bring the most recently active Android window to front, if any exist.
    @discardableResult
    func focusAnyWindow() -> Bool {
        guard let controller = controllers.values.first else { return false }
        NSApp.setActivationPolicy(.regular)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return true
    }

    /// Close a specific Android app's window (e.g. when uninstalling the app).
    func close(package: String) {
        controllers[package]?.window?.close()
    }

    /// Close every open Android app window (e.g. before shutting down or resetting Android).
    func closeAll() {
        let all = Array(controllers.values)
        for controller in all {
            controller.window?.close()
        }
    }

    /// True if at least one Android app window is currently open.
    var hasOpenWindows: Bool { !controllers.isEmpty }

    /// Keep the app visible in the Dock and ⌘-Tab while Settings or any Android window is open.
    func updateActivationPolicy() {
        let settingsVisible = SettingsWindowController.shared.window?.isVisible == true
        let policy: NSApplication.ActivationPolicy = (settingsVisible || hasOpenWindows) ? .regular : .accessory
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
        }
    }

    /// Returns the currently focused AndroidWindowController, if the key window is an Android app.
    var keyAndroidWindowController: AndroidWindowController? {
        NSApp.keyWindow?.windowController as? AndroidWindowController
    }

    /// Returns the Android app currently in front (key window, or just opened while activating).
    var frontmostAndroidApp: AndroidApp? {
        if NSApp.isActive, let key = keyAndroidWindowController {
            return key.app
        }
        if let pkg = activatingPackage, Date() < activatingDeadline, let ctrl = controllers[pkg] {
            return ctrl.app
        }
        return nil
    }

    /// Clear transient activation hint when the app deactivates.
    func clearActivatingHint() {
        activatingPackage = nil
        activatingDeadline = .distantPast
    }

    private func handleWindowClosed(package: String) {
        controllers.removeValue(forKey: package)
        openPackages.remove(package)
        if activatingPackage == package {
            clearActivatingHint()
        }
        PerformanceManager.shared.evaluate()
        DispatchQueue.main.async { [weak self] in
            self?.updateActivationPolicy()
        }
    }
}
