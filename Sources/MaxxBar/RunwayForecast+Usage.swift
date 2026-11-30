import Foundation

/// The LLM-aware side of the 5 hour run-out forecast. It lives apart from RunwayForecast.swift because that file
/// is compiled on its own by Scripts/test-runway-forecast.sh and must not know about usage types.
extension RunwayForecast {
    /// When the 5 hour window is expected to hit 0% before it resets, or nil. The menu bar ("out 2h50") and the
    /// popover's runway card both call this, so the two always agree.
    static func fiveHourEmptyAt(
        provider: String, window: LLMUsageWindow, plan: String?, history: [LLMQuotaHistorySample], now: Date
    ) -> Date? {
        let readings = history.suffix(120).compactMap { sample -> Reading? in
            guard let percent = sample.fiveHourRemainingPercent(for: provider) else { return nil }
            return Reading(
                at: sample.sampledAt, remainingPercent: percent,
                resetAt: sample.fiveHourResetAt(for: provider), plan: sample.plan(for: provider)
            )
        }
        let current = Reading(at: now, remainingPercent: window.remainingPercent, resetAt: window.resetAt, plan: plan)
        return emptyAt(readings.filter { $0.at < now } + [current], minimumSpan: 15 * 60)
    }
}
