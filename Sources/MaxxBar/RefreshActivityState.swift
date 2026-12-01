import Foundation

/// What MaxxBar may do on each refresh tick, given the Mac's sleep, display and screen lock state.
///
/// Only a real system sleep stops the timer. While the display is off or the screen is locked the Mac is still
/// awake and online, so the Claude quota keeps refreshing (the usage feed and the iPhone widgets read it), but
/// nothing heavy runs: no memory or CPU sampling, no clipboard monitor, no transcript scans.
struct RefreshActivityState: Equatable {
    enum Event: Equatable {
        case willSleep, didWake, displaySleep, displayWake, locked, unlocked
    }

    enum Mode: Equatable {
        /// Screen on and unlocked: everything runs as usual.
        case full
        /// Display off or screen locked: only the Claude quota refresh runs.
        case quotaOnly
        /// The Mac is going to sleep (or is asleep): nothing runs.
        case paused
    }

    /// What the app should do now, besides keeping the timer in line with `mode`.
    enum Action: Equatable {
        case none
        /// Back at an unlocked screen: refresh the menu bar and ask for a forced reading, as before.
        case resumeFull
        /// The Mac woke but the screen is still off or locked: one forced quota refresh, nothing heavy.
        case quotaWake
    }

    private(set) var systemAsleep = false
    private(set) var displayAsleep = false
    private(set) var screenLocked = false

    init(displayAsleep: Bool = false, screenLocked: Bool = false) {
        self.displayAsleep = displayAsleep
        self.screenLocked = screenLocked
    }

    var mode: Mode {
        if systemAsleep { return .paused }
        return displayAsleep || screenLocked ? .quotaOnly : .full
    }

    /// Records `event` and says what to do about it. Waking the display at the lock screen is not a return:
    /// `resumeFull` waits for the unlock.
    mutating func apply(_ event: Event) -> Action {
        let before = mode
        switch event {
        case .willSleep: systemAsleep = true
        case .didWake: systemAsleep = false
        case .displaySleep: displayAsleep = true
        case .displayWake: displayAsleep = false
        case .locked: screenLocked = true
        case .unlocked: screenLocked = false
        }
        let after = mode
        if event == .didWake {
            // Every wake gets one forced refresh: a full one when the screen is up, a quota-only one otherwise.
            return after == .full ? .resumeFull : .quotaWake
        }
        if after == .full, before != .full { return .resumeFull }
        return .none
    }
}
