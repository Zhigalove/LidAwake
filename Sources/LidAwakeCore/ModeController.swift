import Combine
import Foundation
import LidAwakeShared

@MainActor
public final class ModeController: ObservableObject, ScheduledModeStarting {
    /// The manual mode: Off, Keep Screen On (Caffeine-like), or Run with Lid Closed.
    @Published public private(set) var mode: Mode = .off {
        didSet { settleShownMode() }
    }
    @Published public private(set) var message: ModeMessage?
    @Published public private(set) var isBusy = false {
        didSet { settleShownMode() }
    }
    /// The mode the window shows. It changes only once a switch is over.
    @Published public private(set) var shownMode: Mode = .off
    /// Monotonic time the current mode started; the timer counts from here.
    @Published public private(set) var modeStartedAt: TimeInterval?
    /// Kept for the window: a manual session is never paused on battery.
    @Published public private(set) var isPaused = false
    /// True while the helper holds the Mac awake because it is running on AC power (no manual mode).
    @Published public private(set) var isAutoSleepBlocked = false
    /// True on power while the charging-only setting limits the modes to the two lid-closed ones.
    @Published public private(set) var isChargingModeLocked = false

    public let preferences: SafetyPreferences

    private let displayAssertion: PowerAssertion
    private let helper: HelperPreparing
    private let sessions: LidSessionService
    private let activity: ActivityHolding
    private let powerSourceMonitor: PowerSourceMonitoring
    private let powerSource: PowerSourceReading
    private let notifier: StopNotifying
    private let lidMonitor: LidMonitoring
    private let screenLocker: ScreenLocking
    private let activityLog: ActivityLogging
    private let idleEvents: IdleEventFetching
    private let leaseSeconds: Int
    private let renewalSleep: () async throws -> Void
    private let timerCheckSleep: () async throws -> Void
    private let now: () -> TimeInterval
    private var renewalTask: Task<Void, Never>?
    private var timerTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var preferenceChanges: AnyCancellable?
    private var modeChanges: AnyCancellable?
    private var requestedAuthorization = false
    private var helperSessionActive = false
    private var isSyncingHelper = false
    private var lastSource: PowerSource?
    private var recoveryPending = false
    private var renewing = false
    private var pendingPowerSync = false
    private var isLidClosed = IOKitLidMonitor.currentClosed()
    /// True when the current lid-closed mode was entered by the charging-only rule; on battery
    /// the mode turns back into the simple mode it was made from.
    private var isChargingModeForced = false

    public init(
        displayAssertion: PowerAssertion = DisplaySleepAssertion(),
        helper: HelperPreparing,
        sessions: LidSessionService,
        preferences: SafetyPreferences,
        notifier: StopNotifying,
        activity: ActivityHolding = AppNapActivity(),
        powerSourceMonitor: PowerSourceMonitoring = IOKitPowerSourceMonitor(),
        powerSource: PowerSourceReading = IOKitPowerSource(),
        lidMonitor: LidMonitoring = IOKitLidMonitor(),
        screenLocker: ScreenLocking = LoginScreenLocker(),
        activityLog: ActivityLogging = NoActivityLog(),
        idleEvents: IdleEventFetching = NoIdleEvents(),
        leaseSeconds: Int = 120,
        renewalSleep: @escaping () async throws -> Void = { try await Task.sleep(nanoseconds: 30_000_000_000) },
        timerCheckSleep: @escaping () async throws -> Void = { try await Task.sleep(nanoseconds: 5_000_000_000) },
        now: @escaping () -> TimeInterval = { TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1_000_000_000 }
    ) {
        self.displayAssertion = displayAssertion
        self.helper = helper
        self.sessions = sessions
        self.preferences = preferences
        self.notifier = notifier
        self.activity = activity
        self.powerSourceMonitor = powerSourceMonitor
        self.powerSource = powerSource
        self.lidMonitor = lidMonitor
        self.screenLocker = screenLocker
        self.activityLog = activityLog
        self.idleEvents = idleEvents
        self.leaseSeconds = leaseSeconds
        self.renewalSleep = renewalSleep
        self.timerCheckSleep = timerCheckSleep
        self.now = now
        preferenceChanges = preferences.changes.sink { [weak self] in
            Task { @MainActor in await self?.safetyChanged() }
        }
        modeChanges = $mode.map { $0 != .off }.removeDuplicates().sink { [preferences] isOn in
            MainActor.assumeIsolated { preferences.modeIsOn = isOn }
        }
        lastSource = powerSource.read().source
        powerSourceMonitor.start { [weak self] in
            Task { @MainActor in await self?.powerSourceChanged() }
        }
        lidMonitor.start { [weak self] closed in
            MainActor.assumeIsolated { self?.lidChanged(closed: closed) }
        }
    }

    /// The icon the menu bar shows: the active mode itself. While the charging-only rule is locked
    /// the mode is already one of the lid-closed ones; the auto-block fallback covers a charging
    /// block that is running without a lid-closed mode.
    public var effectiveMode: Mode {
        if shownMode == .keepScreenOn, isAutoSleepBlocked { return .lidClosedScreenOn }
        if shownMode != .off { return shownMode }
        if isAutoSleepBlocked { return .lidClosed }
        return .off
    }

    /// Whether the mode can be selected now. On power with the charging-only setting on, Off and
    /// Keep Screen On are blocked: only the two lid-closed modes are offered.
    public func isModeAvailable(_ candidate: Mode) -> Bool {
        !isChargingModeLocked || isManualLidClosed(candidate)
    }

    /// The menu bar icon's left click: on power with the charging-only rule it switches between
    /// the two lid-closed modes; otherwise it toggles Keep Screen On.
    public func toggleFromMenuBar() async {
        if isChargingModeLocked {
            let target: Mode = mode == .lidClosed ? .lidClosedScreenOn : .lidClosed
            try? await select(target)
        } else if mode == .keepScreenOn {
            try? await select(.off)
        } else {
            try? await select(.keepScreenOn)
        }
    }

    /// Shown under the lock setting when it is on but this macOS cannot lock the screen.
    public var screenLockNotice: String? {
        preferences.lockOnLidCloseEnabled && !screenLocker.isAvailable ? ScreenLockNotice.unavailable : nil
    }

    /// Seconds left on the timer of the current mode; nil when the timer is off or no mode runs.
    public func timerRemaining() -> TimeInterval? {
        guard let startedAt = modeStartedAt, let limit = preferences.timerLimit else { return nil }
        return max(0, TimeInterval(limit) - (now() - startedAt))
    }

    private func settleShownMode() {
        if !isBusy, shownMode != mode {
            shownMode = mode
        }
    }

    public func select(_ newMode: Mode) async throws {
        try await select(newMode, bySchedule: false)
    }

    /// Kept for Wake at: it starts the manual screen-on mode after a scheduled wake.
    public func turnOnBySchedule() async {
        guard mode == .off, !isBusy else { return }
        guard powerSource.read().source == .ac else {
            activityLog.record(.modeSkipped(.lidClosed, .notOnPower))
            return
        }
        do {
            try await select(.keepScreenOn, bySchedule: true)
        } catch {
            activityLog.record(.modeSkipped(.lidClosed, .error(error.localizedDescription)))
        }
    }

    private func select(_ newMode: Mode, bySchedule: Bool) async throws {
        guard newMode != mode, !isBusy, isModeAvailable(newMode) else { return }
        isBusy = true
        defer {
            isBusy = false
            flushPowerChange()
        }
        message = nil
        if newMode != .off {
            requestNotificationAuthorization()
        }

        switch newMode {
        case .off:
            let previous = mode
            leaveManual()
            mode = .off
            recordTurnedOffByUser(previous)
            modeEnded(previous)
            await syncHelperSession()

        case .keepScreenOn:
            let previous = mode
            let wasLidClosed = isManualLidClosed(previous)
            if wasLidClosed {
                timerTask?.cancel()
                timerTask = nil
                modeStartedAt = nil
            }
            do {
                try displayAssertion.acquire()
            } catch {
                message = .couldNotTurnOn(RefusalNotice.text(for: error))
                throw error
            }
            mode = .keepScreenOn
            if wasLidClosed {
                activityLog.record(.modeOff(previous, .user))
                modeEnded(previous)
            }
            activityLog.record(bySchedule ? .modeOnBySchedule(.keepScreenOn) : .modeOn(.keepScreenOn))
            startTimer()
            await syncHelperSession()

        case .lidClosed, .lidClosedScreenOn:
            let previous = mode
            // Switching between the two lid-closed modes keeps the helper session as it is.
            if isManualLidClosed(previous) {
                mode = newMode
                if newMode == .lidClosed, isLidClosed {
                    displayAssertion.release()
                } else {
                    try? displayAssertion.acquire()
                }
                activityLog.record(.modeOff(previous, .user))
                activityLog.record(bySchedule ? .modeOnBySchedule(newMode) : .modeOn(newMode))
                return
            }
            timerTask?.cancel()
            timerTask = nil
            modeStartedAt = nil
            mode = newMode
            do {
                // Both modes hold the screen while the lid is open; the screen-on variant keeps
                // holding it after the lid is shut.
                if newMode == .lidClosed, isLidClosed {
                    displayAssertion.release()
                } else {
                    try displayAssertion.acquire()
                }
                try await ensureHelperSession()
                if previous != .off {
                    activityLog.record(.modeOff(previous, .user))
                    modeEnded(previous)
                }
                activityLog.record(bySchedule ? .modeOnBySchedule(newMode) : .modeOn(newMode))
                startTimer()
            } catch {
                await stopHelperSession()
                if previous == .keepScreenOn, (try? displayAssertion.acquire()) != nil {
                    mode = previous
                    startTimer()
                } else {
                    displayAssertion.release()
                    mode = previous == .keepScreenOn ? .off : previous
                }
                message = .couldNotTurnOn(RefusalNotice.text(for: error))
                scheduleAutoRetryIfNeeded()
                throw error
            }
        }
    }

    /// Removes the current message.
    public func dismissMessage() {
        message = nil
    }

    /// Ends a session left over from an earlier run and reports why the helper last stopped.
    public func clearLeftover() async {
        guard await helper.isReady(), mode == .off, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        var endedSession = false
        do {
            if let status = try? await sessions.sessionStatus(), status.session != .noSession {
                try await sessions.endSession()
                endedSession = true
            } else {
                try await sessions.clearLeftover()
            }
        } catch {
            message = .failed(error.localizedDescription)
        }
        await recordIdleEvents()
        if await reportStopReason(mode: .lidClosed) {
            return
        }
        if endedSession {
            message = .restarted
            activityLog.record(.modeOff(.lidClosed, .previousSession))
            modeEnded(.lidClosed)
        }
    }

    /// Starts or stops the helper session that follows the current mode and AC power.
    public func syncHelperSession() async {
        guard !isSyncingHelper else { return }
        isSyncingHelper = true
        defer {
            isSyncingHelper = false
            flushPowerChange()
        }
        if helperSessionWanted {
            do {
                try await ensureHelperSession()
            } catch {
                await helperSessionFailed(error)
            }
        } else {
            await stopHelperSession()
        }
    }

    /// Brings the mode in line with the charging-only rule. On power with the setting on only the
    /// two lid-closed modes are available: Off becomes Run with Lid Closed and Keep Screen On
    /// becomes Run with Lid Closed + Screen On. On battery the rule releases and a mode it created
    /// turns back into Off or Keep Screen On.
    public func reconcileChargingRule() async {
        guard !isBusy else {
            pendingPowerSync = true
            return
        }
        let wantsLock = preferences.chargingOnlyEnabled && isOnPower
        isChargingModeLocked = wantsLock
        if wantsLock {
            switch mode {
            case .off:
                await enterChargingMode(.lidClosed)
            case .keepScreenOn:
                await enterChargingMode(.lidClosedScreenOn)
            case .lidClosed, .lidClosedScreenOn:
                await syncHelperSession()
            }
            return
        }
        if isChargingModeForced {
            isChargingModeForced = false
            let target: Mode = (mode == .lidClosedScreenOn && !isLidClosed) ? .keepScreenOn : .off
            do {
                if target != mode {
                    try await select(target)
                } else {
                    await syncHelperSession()
                }
            } catch {
                await syncHelperSession()
            }
        } else {
            await syncHelperSession()
        }
    }

    private func enterChargingMode(_ target: Mode) async {
        isChargingModeForced = true
        do {
            try await select(target)
        } catch {
            isChargingModeForced = false
            await syncHelperSession()
        }
    }

    /// Ends everything this app holds; used when quitting.
    public func shutdown() async {
        if mode != .off {
            let previous = mode
            leaveManual()
            mode = .off
            modeEnded(previous)
        }
        await stopHelperSession()
    }

    func checkTimer() async {
        guard !isBusy, let remaining = timerRemaining(), remaining <= 0 else { return }
        switch mode {
        case .off:
            break
        case .keepScreenOn:
            isBusy = true
            defer { isBusy = false }
            let previous = mode
            leaveManual()
            mode = .off
            report(StopRecord(reason: .timer, time: Date()), mode: previous)
        case .lidClosed, .lidClosedScreenOn:
            await renewHelper()
        }
    }

    private func isManualLidClosed(_ candidate: Mode) -> Bool {
        candidate == .lidClosed || candidate == .lidClosedScreenOn
    }

    private var isManualLidClosedMode: Bool {
        isManualLidClosed(mode)
    }

    private func safetyChanged() async {
        if mode != .off {
            await checkTimer()
        }
        if isBusy {
            pendingPowerSync = true
            return
        }
        await reconcileChargingRule()
    }

    // Closing the lid ends Keep Screen On. Run with Lid Closed turns the screen off with the lid,
    // Run with Lid Closed + Screen On keeps it on; both stay awake while shut and end when the lid
    // opens again, unless the user turned that reset off.
    private func lidChanged(closed: Bool) {
        guard closed != isLidClosed else { return }
        isLidClosed = closed
        if closed && helperSessionActive {
            Task { @MainActor [weak self] in await self?.renewHelper() }
        }
        guard !isBusy else { return }
        if closed {
            if mode == .keepScreenOn {
                let previous = mode
                leaveManual()
                mode = .off
                activityLog.record(.modeOff(previous, .user))
                modeEnded(previous)
            } else if mode == .lidClosed {
                // The lid turns the screen off; the Mac itself stays awake through the helper.
                displayAssertion.release()
            }
            // .lidClosedScreenOn keeps holding the display assertion with the lid shut.
            // Whenever LidAwake keeps the Mac awake (manual lid-closed modes or the automatic
            // charging session), macOS will not lock on sleep, so lock the screen here.
            if helperSessionActive, preferences.lockOnLidCloseEnabled, screenLocker.isAvailable {
                screenLocker.lock()
            }
            return
        }
        if isManualLidClosedMode {
            if preferences.resetLidClosedOnLidOpen {
                if isChargingModeLocked {
                    // Off is blocked while the charging-only rule is locked, so the screen-on
                    // lid-closed mode falls back to the screen-off one and stays lid-closed.
                    if mode == .lidClosedScreenOn {
                        Task { @MainActor [weak self] in
                            try? await self?.select(.lidClosed)
                        }
                    } else {
                        try? displayAssertion.acquire()
                    }
                } else {
                    let previous = mode
                    displayAssertion.release()
                    timerTask?.cancel()
                    timerTask = nil
                    modeStartedAt = nil
                    mode = .off
                    activityLog.record(.modeOff(previous, .user))
                    modeEnded(previous)
                    Task { @MainActor [weak self] in await self?.syncHelperSession() }
                }
            } else if mode == .lidClosed {
                // The mode carries on after opening; screen is held again while the lid is open.
                try? displayAssertion.acquire()
            }
        }
    }

    private func powerSourceChanged() async {
        let source = powerSource.read().source
        guard source != lastSource else { return }
        lastSource = source
        if isBusy || isSyncingHelper || renewing {
            pendingPowerSync = true
            return
        }
        await reconcileChargingRule()
    }

    private func flushPowerChange() {
        guard pendingPowerSync, !isBusy, !isSyncingHelper, !renewing else { return }
        pendingPowerSync = false
        Task { @MainActor [weak self] in await self?.reconcileChargingRule() }
    }

    private var isOnPower: Bool {
        let reading = powerSource.read()
        return reading.source == .ac || reading.battery == .none
    }

    private var wantsAutoSleepBlock: Bool {
        preferences.chargingOnlyEnabled && isOnPower && !isManualLidClosedMode
    }

    private var helperSessionWanted: Bool {
        isManualLidClosedMode || wantsAutoSleepBlock
    }

    private var helperSafety: SafetySettings {
        if isManualLidClosedMode {
            // Manual lid-closed modes must keep working on battery too.
            let safety = preferences.helperSettings
            return SafetySettings(
                timerSeconds: safety.timerSeconds,
                batteryLimitPercent: preferences.batteryLimitEnabled ? preferences.batteryLimitPercent : 0,
                thermalProtection: safety.thermalProtection,
                thermalStopAtFair: safety.thermalStopAtFair,
                chargingOnly: false,
                idleSleepMinutes: safety.idleSleepMinutes,
                watchedAppPaths: safety.watchedAppPaths
            )
        }
        return preferences.helperSettings
    }

    private func refreshAutoFlag() {
        isAutoSleepBlocked = helperSessionActive && wantsAutoSleepBlock
    }

    private func ensureHelperSession() async throws {
        let safety = helperSafety
        if helperSessionActive {
            try await checkSleepFlag(safety)
            refreshAutoFlag()
            return
        }
        try await helper.prepareForSession()
        try await sessions.startSession(leaseSeconds: leaseSeconds, safety: safety)
        requestNotificationAuthorization()
        if recoveryPending && retryTask != nil {
            activityLog.record(.flagRestored)
        }
        recoveryPending = false
        helperSessionActive = true
        isPaused = false
        retryTask?.cancel()
        retryTask = nil
        refreshAutoFlag()
        try? await sessions.clearStopReason()
        activity.begin()
        startRenewals()
    }

    private func helperSessionFailed(_ error: Error) async {
        let stopRecord: StopRecord?
        if case HelperError.helper(.noSession, _) = error {
            stopRecord = try? await sessions.lastStopReason()
        } else {
            stopRecord = nil
        }
        let failedMode = mode
        let wasManual = isManualLidClosedMode
        await stopHelperSession()
        if wasManual {
            displayAssertion.release()
            timerTask?.cancel()
            timerTask = nil
            modeStartedAt = nil
            mode = .off
            if isChargingModeLocked || isChargingModeForced {
                isChargingModeLocked = false
                isChargingModeForced = false
            }
            if let record = stopRecord {
                report(record, mode: failedMode)
                try? await sessions.clearStopReason()
            } else {
                let text = error.localizedDescription
                message = .turnedOffWithError(text)
                activityLog.record(.modeOff(failedMode, .error(text)))
                modeEnded(failedMode)
            }
        } else if let record = stopRecord {
            report(record, mode: .lidClosed)
            try? await sessions.clearStopReason()
        }
        scheduleAutoRetryIfNeeded()
    }

    private func stopHelperSession() async {
        retryTask?.cancel()
        retryTask = nil
        renewalTask?.cancel()
        renewalTask = nil
        guard helperSessionActive else {
            refreshAutoFlag()
            return
        }
        helperSessionActive = false
        refreshAutoFlag()
        try? await sessions.endSession()
        activity.end()
    }

    private func scheduleAutoRetryIfNeeded() {
        guard !isManualLidClosedMode, preferences.chargingOnlyEnabled, isOnPower else { return }
        scheduleAutoRetry()
    }

    private func scheduleAutoRetry() {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 60_000_000_000)
            guard !Task.isCancelled, let self else { return }
            await self.reconcileChargingRule()
        }
    }

    private func startRenewals() {
        renewalTask?.cancel()
        renewalTask = repeating(renewalSleep) { await $0.renewHelper() }
    }

    private func checkSleepFlag(_ safety: SafetySettings) async throws {
        guard !renewing else { return }
        renewing = true
        defer {
            renewing = false
            flushPowerChange()
        }
        do {
            if try await sessions.renewSession(leaseSeconds: leaseSeconds, safety: safety) {
                activityLog.record(.flagReset)
                activityLog.record(.flagRestored)
                recoveryPending = false
            }
        } catch {
            if case HelperError.helper(.restorationFailed, _) = error, !recoveryPending {
                recoveryPending = true
                activityLog.record(.flagReset)
                activityLog.record(.flagRestoreFailed)
                notifier.post(title: "LidAwake", body: String(localized: "Could not restore sleep prevention. Your Mac may go to sleep."))
            }
            throw error
        }
    }

    private func renewHelper() async {
        guard helperSessionActive else { return }
        let safety = helperSafety
        do {
            try await checkSleepFlag(safety)
            refreshAutoFlag()
        } catch {
            await helperSessionFailed(error)
        }
    }

    /// Writes what the helper saw during the idle count, at the times it saw it.
    private func recordIdleEvents() async {
        guard let events = try? await idleEvents.takeIdleEvents() else { return }
        for event in events {
            activityLog.record(ActivityEvent(event.cause), at: event.time)
        }
    }

    private func requestNotificationAuthorization() {
        guard !requestedAuthorization else { return }
        requestedAuthorization = true
        notifier.requestAuthorization()
    }

    /// Shows and clears the reason the helper last ended a session; false when there is none.
    @discardableResult
    private func reportStopReason(mode: Mode) async -> Bool {
        let record: StopRecord?
        do {
            record = try await sessions.lastStopReason()
        } catch {
            return false
        }
        guard let record else { return false }
        report(record, mode: mode)
        do {
            try await sessions.clearStopReason()
        } catch {
            message = .failed(error.localizedDescription)
        }
        return true
    }

    private func report(_ record: StopRecord, mode: Mode) {
        let body = StopNotice.body(for: record)
        notifier.post(title: StopNotice.title, body: body)
        message = .turnedOff(body)
        let reason = ModeOffReason.stopped(
            record.reason,
            batteryPercent: record.batteryPercent,
            idleMinutes: record.idleMinutes,
            timerSeconds: record.reason == .timer ? preferences.timerLimit : nil
        )
        activityLog.record(.modeOff(mode, reason), at: record.time)
        modeEnded(mode)
    }

    private func recordTurnedOffByUser(_ previous: Mode) {
        guard previous != .off else { return }
        activityLog.record(.modeOff(previous, .user))
    }

    private func modeEnded(_ previous: Mode) {
        guard isManualLidClosed(previous) else { return }
        preferences.endIdleSleepSession()
    }

    private func leaveManual() {
        timerTask?.cancel()
        timerTask = nil
        modeStartedAt = nil
        displayAssertion.release()
    }

    private func startTimer() {
        modeStartedAt = now()
        timerTask?.cancel()
        timerTask = repeating(timerCheckSleep) { await $0.checkTimer() }
    }

    private func repeating(
        _ sleep: @escaping () async throws -> Void,
        _ action: @escaping (ModeController) async -> Void
    ) -> Task<Void, Never> {
        Task { [weak self] in
            while true {
                do {
                    try await sleep()
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                await action(self)
            }
        }
    }
}
