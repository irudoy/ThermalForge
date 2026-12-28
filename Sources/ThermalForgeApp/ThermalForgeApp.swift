//
//  ThermalForgeApp.swift
//  ThermalForge
//
//  Menu bar app for fan control on Apple Silicon Macs: Mac mini, MacBook, MacBook Pro, Mac Studio, iMac.
//

import AppKit
import SwiftUI
import ThermalForgeCore

@main
@MainActor
enum ThermalForgeMain {
    private static let appDelegate = AppDelegate()

    static func main() {
        let app = NSApplication.shared
        app.delegate = appDelegate
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var appState: AppState?
    private var statusBarController: StatusBarController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // No Dock icon — menu bar only
        NSApp.setActivationPolicy(.accessory)

        // Prevent duplicate instances
        let bundleID = Bundle.main.bundleIdentifier ?? "com.thermalforge.app"
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        if running.count > 1 {
            TFLogger.shared.error("Another instance already running — quitting")
            NSApp.terminate(nil)
            return
        }

        let state = AppState()
        self.appState = state
        configureMainMenu()
        self.statusBarController = StatusBarController(appState: state)
    }

    private func configureMainMenu() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(
            withTitle: "Quit ThermalForge",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)

        let editMenuItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenuItem.submenu = editMenu
        mainMenu.addItem(editMenuItem)

        NSApp.mainMenu = mainMenu
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Reset fans on quit so the daemon doesn't hold stale APP settings — but
        // ONLY if the app owns the hold. A CLI hold (`sudo thermalforge max`) is the
        // user's deliberate, unsupervised choice; quitting the menu bar app must not
        // destroy it — that's the v0.1.7 arbitration feature. Synchronous on purpose:
        // the process is exiting, so an async write would be dropped; both calls are
        // bounded by the sendRaw timeout.
        let client = DaemonClient()
        if let state = try? client.readState(), state.owner == "app" {
            _ = try? client.execute(.resetAuto)
        }
        // owner == "cli" → leave the CLI hold alone; owner == "none" → nothing to reset.
    }
}

// MARK: - AppKit Status Bar Controller

/// Drives NSStatusItem + NSPopover directly instead of SwiftUI MenuBarExtra.
/// On multi-display / replicant menu bars, SwiftUI's MenuBarExtraController can enter
/// an appearance-KVO feedback loop with NSStatusItem replicant snapshots (driving both
/// ThermalForgeApp and MenuBarAgent CPU high). Updating NSStatusBarButton only when
/// MenuBarSnapshot changes eliminates idle UI churn and keeps MenuBarView unrendered
/// while the popover is closed.
@MainActor
private final class StatusBarController: NSObject, NSPopoverDelegate {
    private let appState: AppState
    private let statusItem: NSStatusItem
    private let popover: NSPopover
    private var hostingController: NSHostingController<AnyView>?
    private var globalClickMonitor: Any?
    private var localEventMonitor: Any?
    private var resignActiveObserver: NSObjectProtocol?
    private var imageCache: [IconKey: NSImage] = [:]
    private let titleAttributes: [NSAttributedString.Key: Any]

    private struct IconKey: Hashable {
        let name: String
        let badge: Bool
    }

    init(appState: AppState) {
        self.appState = appState
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.popover = NSPopover()
        self.titleAttributes = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .baselineOffset: 0.5,
        ]
        super.init()

        // Use .applicationDefined + .leftMouseDown so clicking the status item
        // toggles the popover cleanly without the .transient mouseDown/mouseUp double-toggle.
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.delegate = self

        if let button = statusItem.button {
            button.imagePosition = .imageLeading
            button.target = self
            button.action = #selector(togglePopover(_:))
            button.sendAction(on: [.leftMouseDown])
        }

        appState.onMenuBarSnapshotChange = { [weak self] snapshot in
            self?.render(snapshot)
        }
    }

    deinit {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
        }
        if let observer = resignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func render(_ snapshot: MenuBarSnapshot) {
        guard let button = statusItem.button else { return }

        let iconName: String
        switch snapshot.state {
        case .safetyOverride: iconName = "exclamationmark.triangle.fill"
        case .active: iconName = "fan.fill"
        case .idle: iconName = "fan"
        }

        let icon = cachedImage(name: iconName, badge: snapshot.needsDaemonUpdate)
        if button.image !== icon {
            button.image = icon
        }

        let newText = snapshot.displayedTemp.map { " \($0)°" } ?? ""
        if button.attributedTitle.string != newText {
            button.attributedTitle = NSAttributedString(string: newText, attributes: titleAttributes)
        }
    }

    private func cachedImage(name: String, badge: Bool) -> NSImage? {
        let key = IconKey(name: name, badge: badge)
        if let existing = imageCache[key] { return existing }

        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: "ThermalForge")?
            .withSymbolConfiguration(config) else {
            return nil
        }

        let image: NSImage
        if !badge {
            base.isTemplate = true
            image = base
        } else {
            let size = NSSize(width: max(base.size.width + 4, 18), height: max(base.size.height, 16))
            let composite = NSImage(size: size, flipped: false) { rect in
                let symbolOrigin = NSPoint(
                    x: 0,
                    y: (rect.height - base.size.height) / 2
                )
                let tinted = base.withSymbolConfiguration(
                    NSImage.SymbolConfiguration(hierarchicalColor: .labelColor)
                ) ?? base
                tinted.draw(at: symbolOrigin, from: .zero, operation: .sourceOver, fraction: 1.0)

                let dotRect = NSRect(x: rect.width - 5.5, y: rect.height - 6.5, width: 5, height: 5)
                NSColor.systemOrange.setFill()
                NSBezierPath(ovalIn: dotRect).fill()
                return true
            }
            composite.isTemplate = false
            image = composite
        }

        imageCache[key] = image
        return image
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            ensureContentViewController()
            appState.setMenuOpen(true)
            NSApp.activate()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func ensureContentViewController() {
        if hostingController == nil {
            let root = AnyView(MenuBarView().environmentObject(appState))
            let controller = NSHostingController(rootView: root)
            controller.sizingOptions = .preferredContentSize
            hostingController = controller
            popover.contentViewController = controller
        }
    }

    private func installDismissMonitors() {
        if globalClickMonitor == nil {
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.popover.performClose(nil)
                }
            }
        }

        if localEventMonitor == nil {
            localEventMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .keyDown]
            ) { [weak self] event in
                guard let self, self.popover.isShown else { return event }

                if event.type == .keyDown {
                    if event.keyCode == 53 { // Escape
                        self.popover.performClose(nil)
                        return nil
                    }
                    return event
                }

                // Allow clicks inside the popover itself.
                if let popoverWindow = self.popover.contentViewController?.view.window,
                   event.window === popoverWindow {
                    return event
                }

                // Let left-click on our status item button route solely through togglePopover
                // so we don't close here and immediately re-open in button.action.
                if event.type == .leftMouseDown,
                   let button = self.statusItem.button,
                   event.window === button.window {
                    let point = button.convert(event.locationInWindow, from: nil)
                    if button.bounds.contains(point) {
                        return event
                    }
                }

                self.popover.performClose(nil)
                return event
            }
        }

        if resignActiveObserver == nil {
            resignActiveObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification,
                object: NSApp,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.popover.performClose(nil)
                }
            }
        }
    }

    private func removeDismissMonitors() {
        if let monitor = globalClickMonitor {
            NSEvent.removeMonitor(monitor)
            globalClickMonitor = nil
        }
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
        if let observer = resignActiveObserver {
            NotificationCenter.default.removeObserver(observer)
            resignActiveObserver = nil
        }
    }

    // MARK: - NSPopoverDelegate

    func popoverWillShow(_ notification: Notification) {
        appState.setMenuOpen(true)
        installDismissMonitors()
    }

    func popoverDidClose(_ notification: Notification) {
        removeDismissMonitors()
        appState.setMenuOpen(false)
    }
}
