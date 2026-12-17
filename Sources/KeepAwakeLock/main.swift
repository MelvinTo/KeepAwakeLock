import AppKit
import SwiftUI
import IOKit.pwr_mgt
import ServiceManagement
import os

let appLog = Logger(subsystem: "local.codex.keepawakelock", category: "app")

@main
struct KeepAwakeLockApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra("Keep Awake", systemImage: model.isEnabled ? "sun.max.fill" : "sun.max") {
            Button(model.isEnabled ? "Stop keeping awake" : "Keep Mac awake") {
                model.toggle()
            }
            .keyboardShortcut("k", modifiers: [.command])

            Toggle("Gently nudge cursor while active", isOn: $model.cursorNudgingEnabled)
                .disabled(!model.isEnabled)

            if model.cursorNudgingEnabled && !model.canPostEvents {
                Button("Nudges don't count as activity yet: allow in Accessibility…") {
                    model.openAccessibilitySettings()
                }
            }

            if model.isEnabled {
                Text(model.overlayVisible ? "Lock-style screen is showing" : (model.cursorNudgingEnabled ? "Cursor nudges enabled" : "Display sleep prevented"))
            }

            Divider()

            Picker("Show lock-style screen after", selection: $model.delayMinutes) {
                Text("15 minutes").tag(15)
                Text("30 minutes").tag(30)
                Text("1 hour").tag(60)
                Text("2 hours").tag(120)
                Text("Never").tag(AppModel.neverShowOverlay)
            }

            Button("Show lock-style screen now") { model.showOverlay() }
                .disabled(!model.isEnabled)

            Divider()
            Toggle("Launch at login", isOn: $model.launchAtLogin)
            Button("About Keep Awake Lock") { AppInfo.showAboutPanel() }
            UpdateMenuItems(updater: model.updater)
            Button("Quit Keep Awake") { NSApp.terminate(nil) }
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct UpdateMenuItems: View {
    @ObservedObject var updater: Updater

    var body: some View {
        if updater.isAvailable {
            Toggle("Update automatically", isOn: $updater.isAutomatic)
            Button(updater.isChecking ? "Checking for updates…" : "Check for updates now") {
                Task { await updater.check() }
            }
            .disabled(updater.isChecking)
        }
        Text([AppInfo.versionDescription, updater.status].compactMap { $0 }.joined(separator: " · "))
    }
}

@MainActor
enum AppInfo {
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }

    static var versionDescription: String { "Version \(version) (\(build))" }

    static func showAboutPanel() {
        // Menu-bar-only app (LSUIElement): activate first so the panel comes to the front.
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Keep Awake Lock",
            .applicationVersion: version,
            .version: build,
            .credits: NSAttributedString(
                string: "Keeps the display awake, then shows a lock-style screen.\nNot the macOS login screen.",
                attributes: [
                    .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            )
        ])
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var isEnabled = false
    /// `delayMinutes` value meaning the overlay never appears on its own.
    static let neverShowOverlay = 0
    @Published var delayMinutes = 30 {
        // Apply a newly chosen delay right away instead of after the current countdown.
        didSet {
            if delayMinutes != oldValue, isEnabled, !overlayVisible { scheduleOverlay() }
        }
    }
    @Published var cursorNudgingEnabled = true {
        didSet { configureCursorNudging() }
    }
    @Published private(set) var overlayVisible = false
    let updater = Updater()
    private static let resumeKey = "resumeAfterUpdate"
    private var assertion: IOPMAssertionID = 0
    private var timer: Timer?
    private var cursorTimer: Timer?
    private var overlayWindows: [NSWindow] = []
    private var nudgeDirection: CGFloat = 1
    @Published private(set) var canPostEvents = AppModel.hasEventAccess
    private var didRequestEventAccess = false
    @Published var launchAtLogin = false {
        didSet {
            guard launchAtLogin != oldValue else { return }
            LoginItem.setEnabled(launchAtLogin)
            // Reflect what the system actually accepted.
            let actual = LoginItem.isEnabled
            if actual != launchAtLogin { launchAtLogin = actual }
        }
    }

    init() {
        // A menu-bar app with no windows must never be quit by the system on its own,
        // including while the Mac is locked.
        ProcessInfo.processInfo.disableAutomaticTermination("Keep Awake Lock runs until quit from its menu")
        ProcessInfo.processInfo.disableSuddenTermination()
        LoginItem.enableOnFirstLaunch()
        launchAtLogin = LoginItem.isEnabled
        // Resolution changed, or a display was connected, removed or rearranged.
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.rebuildOverlayWindows() }
        }
        updater.canRelaunch = { [weak self] in self?.overlayVisible != true }
        updater.willRelaunch = { [weak self] in self?.saveStateForUpdate() }
        updater.start()
        // Keep the Mac awake as soon as the app launches; the menu can turn it off.
        // After an update, carry on as before it instead.
        if restoreStateAfterUpdate() { start() }
    }

    private func saveStateForUpdate() {
        UserDefaults.standard.set(
            ["enabled": isEnabled, "delay": delayMinutes, "nudging": cursorNudgingEnabled], forKey: Self.resumeKey)
    }

    /// Returns whether to keep the Mac awake.
    private func restoreStateAfterUpdate() -> Bool {
        guard let state = UserDefaults.standard.dictionary(forKey: Self.resumeKey) else { return true }
        UserDefaults.standard.removeObject(forKey: Self.resumeKey)
        delayMinutes = state["delay"] as? Int ?? delayMinutes
        cursorNudgingEnabled = state["nudging"] as? Bool ?? cursorNudgingEnabled
        return state["enabled"] as? Bool ?? true
    }

    func toggle() {
        isEnabled ? stop() : start()
    }

    private func start() {
        var newAssertion: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypeNoDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Keep Awake is enabled" as CFString,
            &newAssertion
        )
        guard result == kIOReturnSuccess else { return }
        assertion = newAssertion
        isEnabled = true
        configureCursorNudging()
        scheduleOverlay()
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        cursorTimer?.invalidate()
        cursorTimer = nil
        if assertion != 0 {
            IOPMAssertionRelease(assertion)
            assertion = 0
        }
        isEnabled = false
    }

    private func scheduleOverlay() {
        timer?.invalidate()
        timer = nil
        guard delayMinutes != Self.neverShowOverlay else { return }
        let overlayTimer = Timer(timeInterval: TimeInterval(delayMinutes * 60), repeats: false) { [weak self] _ in
            Task { @MainActor in self?.showOverlay() }
        }
        // Common modes: keep firing while a menu is open (the default mode pauses then).
        RunLoop.main.add(overlayTimer, forMode: .common)
        timer = overlayTimer
    }

    private func configureCursorNudging() {
        cursorTimer?.invalidate()
        cursorTimer = nil
        guard isEnabled, cursorNudgingEnabled else { return }
        requestEventAccessIfNeeded()

        // Tiny, alternating movements near the current pointer position. This is
        // optional and keeps running while the lock-style overlay is showing.
        let nudgeTimer = Timer(timeInterval: 45, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.nudgeCursor() }
        }
        RunLoop.main.add(nudgeTimer, forMode: .common)
        cursorTimer = nudgeTimer
    }

    private func nudgeCursor() {
        guard isEnabled, cursorNudgingEnabled else { return }
        // Quartz global coordinates (origin top-left), the space mouse events use.
        guard let current = CGEvent(source: nil)?.location else { return }
        var next = CGPoint(x: current.x + nudgeDirection * 2, y: current.y)
        if !Self.isOnADisplay(next) {
            next.x = current.x - nudgeDirection * 2
        }
        nudgeDirection *= -1

        canPostEvents = Self.hasEventAccess
        // A real mouse-move event: it moves the pointer and resets the system idle
        // timer, so the Mac counts as in use. Warping alone does not. macOS drops the
        // event silently when the app lacks the Accessibility permission.
        CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved,
                mouseCursorPosition: next, mouseButton: .left)?.post(tap: .cghidEventTap)
        if !canPostEvents {
            // Still move the pointer visibly when the event cannot be delivered.
            CGWarpMouseCursorPosition(next)
        }
        appLog.info("nudge: \(self.canPostEvents ? "posted mouse-move event" : "warped only, no Accessibility permission", privacy: .public)")
    }

    private static func isOnADisplay(_ point: CGPoint) -> Bool {
        var count: UInt32 = 0
        return CGGetDisplaysWithPoint(point, 0, nil, &count) == .success && count > 0
    }

    /// Posting mouse events needs the Accessibility permission. Ask once per launch;
    /// macOS shows its own prompt and lists the app in System Settings.
    private func requestEventAccessIfNeeded() {
        canPostEvents = Self.hasEventAccess
        appLog.info("event access at start: \(self.canPostEvents, privacy: .public)")
        guard !canPostEvents, !didRequestEventAccess else { return }
        didRequestEventAccess = true
        // Ask for Accessibility specifically: macOS ties that grant to the signing
        // certificate, so it survives rebuilds.
        canPostEvents = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// True when macOS will deliver the mouse events this app posts.
    private static var hasEventAccess: Bool {
        AXIsProcessTrusted() || CGPreflightPostEventAccess()
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    func showOverlay() {
        guard isEnabled, !overlayVisible else { return }
        overlayVisible = true
        rebuildOverlayWindows()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Covers every current display with one overlay window each.
    private func rebuildOverlayWindows() {
        guard overlayVisible else { return }
        // Closed only after the new windows are up, so the desktop never shows through.
        let oldWindows = overlayWindows
        overlayWindows = []
        for screen in NSScreen.screens {
            let window = NSWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false,
                screen: screen
            )
            // The array owns the window. Without this, close() releases it a second
            // time and the app crashes when the overlay is dismissed.
            window.isReleasedWhenClosed = false
            // The initializer reads contentRect relative to `screen`; set the global frame
            // so displays away from the origin are covered too.
            window.setFrame(screen.frame, display: false)
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            window.isOpaque = true
            window.backgroundColor = .black
            window.contentView = NSHostingView(rootView: LockOverlay { [weak self] in self?.lockAndDismissOverlay() })
            window.makeKeyAndOrderFront(nil)
            overlayWindows.append(window)
        }
        oldWindows.forEach { $0.close() }
    }

    private func lockAndDismissOverlay() {
        overlayWindows.forEach { $0.close() }
        overlayWindows.removeAll()
        overlayVisible = false
        scheduleOverlay()
        configureCursorNudging()

        SessionLock.lockNow()
        // An update that arrived while the overlay was showing.
        updater.installIfReady()
    }
}

/// Registers the app itself as a login item (System Settings > General > Login Items).
@MainActor
enum LoginItem {
    private static let configuredKey = "didConfigureLoginItem"

    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            appLog.error("could not \(enabled ? "register" : "unregister", privacy: .public) login item: \(error.localizedDescription, privacy: .public)")
        }
        appLog.info("launch at login is \(isEnabled ? "on" : "off", privacy: .public)")
    }

    /// Turns launch-at-login on the first time an installed copy runs. Later launches
    /// leave the setting alone, so switching it off in the menu sticks.
    static func enableOnFirstLaunch() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: configuredKey) else { return }
        // Only for a copy in an Applications folder, not a build run from elsewhere.
        let location = Bundle.main.bundleURL.deletingLastPathComponent().path
        let installDirectories = ["/Applications", NSHomeDirectory() + "/Applications"]
        guard installDirectories.contains(location) else { return }
        defaults.set(true, forKey: configuredKey)
        setEnabled(true)
    }
}

/// Locks the macOS session (the real lock screen).
enum SessionLock {
    static func lockNow() {
        // Test hook: exercise the overlay without locking the machine.
        if ProcessInfo.processInfo.environment["KEEPAWAKELOCK_SKIP_LOCK"] != nil { return }
        // `CGSession -suspend` no longer ships with macOS. SACLockScreenImmediate is a
        // private call in login.framework that locks immediately, whatever the
        // "require password after sleep" setting is.
        typealias LockFunction = @convention(c) () -> Int32
        let path = "/System/Library/PrivateFrameworks/login.framework/Versions/Current/login"
        if let handle = dlopen(path, RTLD_LAZY), let symbol = dlsym(handle, "SACLockScreenImmediate") {
            if unsafeBitCast(symbol, to: LockFunction.self)() == 0 { return }
        }

        // Fallback if the private call is missing or fails: sleep the display, which
        // locks only when a password is required immediately after display sleep.
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["displaysleepnow"]
        try? task.run()
    }
}

private struct LockOverlay: View {
    let onClick: () -> Void

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color(red: 0.035, green: 0.045, blue: 0.07)
                VStack(spacing: 18) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 42, weight: .light))
                        .foregroundStyle(.white.opacity(0.9))
                    Text("Screen paused")
                        .font(.system(size: 34, weight: .medium, design: .rounded))
                        .foregroundStyle(.white)
                    Text("Click anywhere to lock this Mac")
                        .font(.system(size: 17))
                        .foregroundStyle(.white.opacity(0.68))
                    Text("Keep Awake utility · not the macOS login screen")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.38))
                        .padding(.top, 18)
                }
                .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: onClick)
        }
        .ignoresSafeArea()
    }
}
