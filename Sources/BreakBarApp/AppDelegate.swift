import AppKit
import BreakBarCore
import Combine
import Sparkle
import SwiftUI
@preconcurrency import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    let model: AppModel
    private let launchConfiguration: AppLaunchConfiguration
    private let updaterController: SPUStandardUpdaterController?

    private var statusItem: NSStatusItem?
    private var lastStatusItemRenderKey: StatusItemRenderKey?
    private let popover = NSPopover()
    private let settingsWindowController = SettingsWindowController()
    private let onboardingWindowController = OnboardingWindowController()
    private var modelObservation: AnyCancellable?

    override init() {
        let launchConfiguration = AppLaunchConfiguration.current
        self.launchConfiguration = launchConfiguration
        model = AppModel(configuration: launchConfiguration)
        updaterController = launchConfiguration.isUITestMode
            ? nil
            : SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: nil,
                userDriverDelegate: nil
            )
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureStatusItem()
        configurePopover()
        observeModel()
        updateStatusItem()

        if launchConfiguration.isUITestMode {
            switch launchConfiguration.uiTestScenario {
            case .automaticTimer:
                model.observeActivity(idleDuration: 0, at: AppLaunchConfiguration.uiTestReferenceDate)
            case .pausedReturn:
                let date = AppLaunchConfiguration.uiTestReferenceDate
                model.pauseReminders()
                model.observeActivity(idleDuration: 600, at: date)
                model.observeActivity(idleDuration: 0, at: date)
            case .settingsPrivacy:
                showSettings()
            case nil:
                break
            }
            return
        }

        observeLifecycleChanges()

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        refreshNotificationAccessState()

        if !model.isDemoMode && OnboardingPreferences.shouldPresent() {
            showOnboarding()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard !launchConfiguration.isUITestMode else { return }
        model.refreshLaunchAtLoginStatus()
        model.calendarMonitor.refresh()
        refreshNotificationAccessState()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func checkForUpdates() {
        updaterController?.checkForUpdates(nil)
    }

    func showSettings() {
        settingsWindowController.show(
            model: model,
            checkForUpdates: checkForUpdates,
            requestNotificationAccess: requestNotificationAccess,
            runOnboarding: showOnboarding
        )
    }

    func showOnboarding() {
        onboardingWindowController.show(
            model: model,
            requestNotificationAccess: requestNotificationAccess
        )
    }

    func requestNotificationAccess() {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] granted, error in
            if let error {
                NSLog("BreakBar could not request notification permission: %@", error.localizedDescription)
            } else if !granted {
                NSLog("BreakBar notifications are disabled; warning sounds will still play.")
            }
            Task { @MainActor [weak self] in
                self?.refreshNotificationAccessState()
            }
        }
    }

    private func refreshNotificationAccessState() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let state: NotificationAccessState
            switch settings.authorizationStatus {
            case .notDetermined:
                state = .notDetermined
            case .authorized, .provisional, .ephemeral:
                state = .enabled
            case .denied:
                state = .disabled
            @unknown default:
                state = .unknown
            }
            Task { @MainActor [weak self] in
                self?.model.setNotificationAccessState(state)
            }
        }
    }

    private func configureStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: StatusItemRenderKey.compactWidth)
        guard let button = item.button else { return }

        button.target = self
        button.action = #selector(togglePopover(_:))
        button.imagePosition = .imageOnly
        button.imageScaling = .scaleNone
        button.toolTip = "BreakBar"
        statusItem = item
    }

    private func configurePopover() {
        let content = BreakBarMenuView(
            model: model,
            checkForUpdates: checkForUpdates,
            showSettings: showSettings
        )
            .fixedSize(horizontal: false, vertical: true)
        let hostingController = NSHostingController(rootView: content)
        hostingController.view.layoutSubtreeIfNeeded()

        popover.behavior = .transient
        popover.animates = false
        popover.contentViewController = hostingController
        popover.contentSize = NSSize(
            width: 360,
            height: hostingController.view.fittingSize.height
        )
    }

    private func observeModel() {
        modelObservation = Publishers.CombineLatest3(
            model.$state,
            model.$policy,
            model.$now
        ).sink { [weak self] state, policy, now in
            self?.updateStatusItem(
                presentation: BreakBarPresentation(
                    state: state,
                    policy: policy,
                    now: now
                )
            )
        }
    }

    private func observeLifecycleChanges() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(prepareForSystemSleep(_:)),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(reconcileAfterLifecycleChange(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(reconcileAfterLifecycleChange(_:)),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(reconcileAfterLifecycleChange(_:)),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(reconcileAfterLifecycleChange(_:)),
            name: Notification.Name("com.apple.screensaver.didstop"),
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(reconcileAfterLifecycleChange(_:)),
            name: .NSSystemClockDidChange,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(reconcileAfterLifecycleChange(_:)),
            name: .NSSystemTimeZoneDidChange,
            object: nil
        )
    }

    @objc private func reconcileAfterLifecycleChange(_ notification: Notification) {
        model.reconcileAfterLifecycleEvent()
        model.calendarMonitor.refresh()
    }

    @objc private func prepareForSystemSleep(_ notification: Notification) {
        model.prepareForSystemSleep()
    }

    private func updateStatusItem(presentation: BreakBarPresentation? = nil) {
        guard let statusItem, let button = statusItem.button else { return }
        let presentation = presentation ?? model.presentation
        let renderKey = StatusItemRenderKey.make(for: presentation)
        guard renderKey != lastStatusItemRenderKey else { return }
        lastStatusItemRenderKey = renderKey

        if statusItem.length != renderKey.width {
            statusItem.length = renderKey.width
        }
        button.image = statusImage(
            symbolName: renderKey.symbolName,
            text: renderKey.text,
            width: renderKey.width
        )
        button.toolTip = "BreakBar — \(renderKey.text)"
        button.setAccessibilityLabel("BreakBar, \(renderKey.text)")
    }

    private func statusImage(symbolName: String, text: String, width: CGFloat) -> NSImage {
        StatusItemImageRenderer.image(
            symbolName: symbolName,
            text: text,
            width: width
        )
    }

    @objc private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            popover.performClose(sender)
        } else {
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}

struct StatusItemRenderKey: Equatable, Sendable {
    static let compactWidth: CGFloat = 62
    static let longTimerWidth: CGFloat = 70
    static let expandedWidth: CGFloat = 86
    static let travelWarningWidth: CGFloat = 104

    let symbolName: String
    let text: String
    let width: CGFloat

    static func make(for presentation: BreakBarPresentation) -> StatusItemRenderKey {
        let width: CGFloat
        if presentation.statusLabel == "Leave " {
            width = travelWarningWidth
        } else if presentation.timer == nil && presentation.statusLabel == "BreakBar" {
            width = expandedWidth
        } else if presentation.shortLabel.count > 5 {
            width = longTimerWidth
        } else {
            width = compactWidth
        }
        return StatusItemRenderKey(
            symbolName: symbolName(for: presentation.tone),
            text: presentation.shortLabel,
            width: width
        )
    }

    static func symbolName(for tone: BreakBarPresentation.Tone) -> String {
        switch tone {
        case .neutral: "figure.stand"
        case .focus: "timer"
        case .meeting: "video.fill"
        case .warning: "exclamationmark.circle.fill"
        case .required: "figure.walk.motion"
        case .breakTime: "cup.and.heat.waves.fill"
        case .lunch: "fork.knife"
        case .away: "figure.walk"
        case .travel: "car.fill"
        }
    }
}
