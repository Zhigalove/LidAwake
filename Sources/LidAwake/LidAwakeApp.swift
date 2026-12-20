import AppKit
import Combine
import LidAwakeCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let helperClient: HelperClient
    let modeController: ModeController
    let helperSetup: HelperSetup
    let launchAtLogin = LaunchAtLogin()
    let accent = AccentPreference(systemColorsChanged: NSColor.systemColorsDidChangeNotification)
    let windowStyle = WindowAppearancePreference()
    let settingsDisclosure = SettingsDisclosurePreference()
    let updates = UpdateChecker(source: UpdateBuild.source())
    let autoLogout = AutoLogoutMonitor()
    let activityLog = ActivityLog()
    let powerStatus = PowerStatus()
    let whatsNewChoice = WhatsNewChoice()
    let sleepRecorder: SystemSleepRecorder
    let wakeScheduler: WakeScheduler
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private var iconCancellable: AnyCancellable?
    private(set) lazy var activityLogWindow = ActivityLogWindowController(log: activityLog, accent: accent)
    private(set) lazy var watchedAppsWindow = WatchedAppsWindowController(
        preferences: modeController.preferences,
        accent: accent
    )
    private(set) lazy var whatsNewWindow = InfoWindowController.whatsNew(
        updates: updates,
        accent: accent,
        choice: whatsNewChoice,
        showsPro: false
    )
    private(set) lazy var helpWindow = InfoWindowController.help(accent: accent)

    override init() {
        helperClient = HelperClient()
        let controller = ModeController(
            helper: helperClient,
            sessions: XPCHelperConnection(),
            preferences: SafetyPreferences(),
            notifier: UserNotificationNotifier(),
            activityLog: activityLog,
            idleEvents: XPCHelperConnection()
        )
        let scheduler = WakeScheduler(
            preferences: WakePreferences(),
            helper: helperClient,
            service: XPCHelperConnection(),
            mode: controller,
            log: activityLog
        )
        wakeScheduler = scheduler
        sleepRecorder = SystemSleepRecorder(log: activityLog, wakeHandler: scheduler)
        modeController = controller
        helperSetup = HelperSetup(
            helper: helperClient,
            dismissModeMessage: { controller.dismissMessage() },
            selectMode: { try await controller.select($0) },
            syncWake: { await scheduler.sync() }
        )
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        launchAtLogin.enableOnFirstLaunch()
        sleepRecorder.start()
        wakeScheduler.start()
        setupStatusItem()
        Task {
            await helperClient.updateIfOutdated()
            await modeController.clearLeftover()
            await wakeScheduler.appDidLaunch()
            await modeController.syncHelperSession()
        }
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = currentStatusImage()
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem = item

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        let rootView = ContentView(
            controller: modeController,
            preferences: modeController.preferences,
            helperSetup: helperSetup,
            launchAtLogin: launchAtLogin,
            accent: accent,
            windowStyle: windowStyle,
            disclosure: settingsDisclosure,
            updates: updates,
            autoLogout: autoLogout,
            wake: wakeScheduler,
            wakePreferences: wakeScheduler.preferences,
            powerStatus: powerStatus,
            idleSource: XPCHelperConnection(),
            openActivityLog: { [weak self] in
                self?.closePopover()
                self?.activityLogWindow.show()
            },
            openWatchedApps: { [weak self] in
                self?.closePopover()
                self?.watchedAppsWindow.show()
            },
            openWhatsNew: { [weak self] in
                self?.closePopover()
                self?.whatsNewChoice.recent()
                self?.whatsNewWindow.show()
            },
            openHowToUse: { [weak self] in
                self?.closePopover()
                self?.helpWindow.show()
            }
        )
        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = [.preferredContentSize]
        popover.contentViewController = hostingController
        self.popover = popover

        iconCancellable = Publishers.CombineLatest3(
            modeController.$shownMode,
            modeController.$isAutoSleepBlocked,
            modeController.$isPaused
        )
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in
                self?.updateStatusIcon()
            }
    }

    private func currentStatusImage() -> NSImage {
        ModeIcon.menuBarImage(for: modeController.effectiveMode)
    }

    private func updateStatusIcon() {
        statusItem?.button?.image = currentStatusImage()
    }

    private func closePopover() {
        popover?.performClose(nil)
    }

    private func togglePopover(from button: NSStatusBarButton) {
        guard let popover else { return }
        if popover.isShown {
            popover.performClose(button)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isSecondary = event?.type == .rightMouseUp
            || (event?.modifierFlags.contains(.control) ?? false)
            || (event?.modifierFlags.contains(.option) ?? false)

        if isSecondary {
            togglePopover(from: sender)
            return
        }

        if popover?.isShown == true {
            popover?.performClose(sender)
            return
        }

        // Left-click: plain caffeine toggle for the screen; sleep on AC is handled automatically.
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.modeController.mode == .keepScreenOn {
                try? await self.modeController.select(.off)
            } else {
                try? await self.modeController.select(.keepScreenOn)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await modeController.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        wakeScheduler.appWillTerminate()
    }
}

struct LidAwakeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}
