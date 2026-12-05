import Darwin
import AppKit
import Foundation
import MachO
import CryptoKit

@MainActor
final class MemoryModel: ObservableObject {
    @Published private(set) var snapshot = MemorySnapshot(
        pressurePercent: 0,
        usedPercent: 0,
        breakdown: MemoryBreakdown(app: 0, wired: 0, compressed: 0, free: 0),
        processes: [],
        processRows: [],
        pageIns: 0,
        pageOuts: 0,
        cumulativePageIns: 0,
        cumulativePageOuts: 0,
        swapUsed: 0,
        swapTotal: 0
    )
    @Published private(set) var history: [MemoryBreakdown] = []
    @Published private(set) var sensors = SensorSnapshot.empty
    @Published private(set) var cpuGPU = CPUGPUSnapshot.empty
    @Published private(set) var llmUsage = LLMUsageSnapshot.empty
    @Published private(set) var llmQuotaHistory: [LLMQuotaHistorySample] = []
    @Published private(set) var aiUsage = AIUsageSnapshot.empty
    /// Closed Claude quota windows from llm-window-ledger.jsonl.
    @Published private(set) var quotaWindowLedger: [QuotaWindowRecord] = []
    private var scheduledResetSampleAt: Date?
    private var resetSampleWork: DispatchWorkItem?
    @Published private(set) var isGeneratingUsageReport = false
    private var previousCumulativePageIns: UInt64?
    private var previousCumulativePageOuts: UInt64?
    private var previousCPUInfo: CPUReader.CPULoadInfo?
    private var previousLLMUsageRefresh: Date?
    private var previousLLMQuotaSample: Date?
    private var previousLLMQuotaActivitySignature: LLMQuotaActivitySignature?
    private var isRefreshing = false
    private var isRefreshingStatus = false
    /// The activity log samples the frontmost app (and asks Chrome/Arc for the tab); once a minute is enough.
    private var lastActivityRecordAt: Date?
    private static let activityRecordInterval: TimeInterval = 60
    private var isRefreshingLLMUsage = false
    private var claudeCheckID: UUID?
    private let claudeCheckQueue = DispatchQueue(label: "com.hector.MaxxBar.claude-check", qos: .userInitiated)
    @Published private(set) var isCheckingClaude = false
    /// A short result shown after "Check now" when no request was made (e.g. "Checked 12s ago").
    @Published private(set) var claudeCheckNote: String?
    /// After "Sign in again": what the Claude card says while the login runs in Terminal (nil when idle).
    @Published private(set) var claudeSignInNote: String?
    @Published private(set) var isWaitingForClaudeSignIn = false
    private var claudeSignInWaitID: UUID?
    private var isGeneratingAIReport = false
    private let clipboardProcessingQueue = DispatchQueue(
        label: "com.hector.MaxxBar.clipboard-processing",
        qos: .utility
    )
    private static let llmQuotaHistoryLimit = 4_320

    init() {
        llmQuotaHistory = Self.loadLLMQuotaHistory()
        previousLLMQuotaSample = llmQuotaHistory.last?.sampledAt
        quotaWindowLedger = QuotaWindowLedgerStore.load()
    }

    init(
        snapshot: MemorySnapshot,
        history: [MemoryBreakdown],
        llmUsage: LLMUsageSnapshot = .demo,
        aiUsage: AIUsageSnapshot = .demo,
        llmQuotaHistory: [LLMQuotaHistorySample] = .demo
    ) {
        self.snapshot = snapshot
        self.history = history
        self.llmUsage = llmUsage
        self.aiUsage = aiUsage
        self.llmQuotaHistory = llmQuotaHistory
    }

    func applyDemoSnapshots(claudeRunningOut: Bool = false) {
        sensors = .demo
        cpuGPU = CPUReader.read(previous: nil, sensors: .demo).snapshot
        llmUsage = claudeRunningOut ? .demoClaudeRunningOut : .demo
        aiUsage = .demo
        llmQuotaHistory = claudeRunningOut ? .demoClaudeRunningOut : .demo
    }

    func seedInitialMemorySnapshot() {
        let stats = MemoryReader.read(includeProcesses: false, precisePressure: false)
        snapshot = stats
        previousCumulativePageIns = stats.cumulativePageIns
        previousCumulativePageOuts = stats.cumulativePageOuts
        history = [stats.breakdown]
    }

    func refresh() {
        let stats = MemoryReader.read()
        var displayStats = stats
        displayStats.pageIns = delta(from: previousCumulativePageIns, to: stats.cumulativePageIns)
        displayStats.pageOuts = delta(from: previousCumulativePageOuts, to: stats.cumulativePageOuts)
        previousCumulativePageIns = stats.cumulativePageIns
        previousCumulativePageOuts = stats.cumulativePageOuts
        snapshot = displayStats
        sensors = SensorReader.read()
        let cpuResult = CPUReader.read(previous: previousCPUInfo, sensors: sensors)
        previousCPUInfo = cpuResult.current
        cpuGPU = cpuResult.snapshot
        llmUsage = LLMUsageReader.read()
        aiUsage = AIUsageReader.recordAndRead(memory: snapshot, cpuGPU: cpuGPU, llmUsage: llmUsage)
        previousLLMUsageRefresh = Date()
        sampleLLMQuotaIfNeeded(force: true)
        history.append(stats.breakdown)
        if history.count > 60 {
            history.removeFirst(history.count - 60)
        }
    }

    func captureLLMQuotaSample() {
        sampleLLMQuotaIfNeeded(force: true)
    }

    /// True while the CPU/GPU tab is on screen; process and GPU detail is only collected then.
    private var isPerformanceVisible = false

    func setPerformanceVisible(_ visible: Bool) {
        guard visible != isPerformanceVisible else { return }
        isPerformanceVisible = visible
        if visible { refreshInBackground() }
    }

    func refreshInBackground(completion: (@MainActor @Sendable () -> Void)? = nil) {
        guard !isRefreshing else { return }
        isRefreshing = true
        let includeDetail = isPerformanceVisible

        let previousPageIns = previousCumulativePageIns
        let previousPageOuts = previousCumulativePageOuts
        let previousCPUInfo = previousCPUInfo
        let currentLLMUsage = llmUsage

        DispatchQueue.global(qos: .utility).async {
            let result = Self.collectRefresh(
                previousPageIns: previousPageIns,
                previousPageOuts: previousPageOuts,
                previousCPUInfo: previousCPUInfo,
                llmUsage: currentLLMUsage,
                includeDetail: includeDetail
            )

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.apply(result)
                self.isRefreshing = false
                completion?()
            }
        }
    }

    func refreshStatusInBackground(completion: (@MainActor @Sendable () -> Void)? = nil) {
        guard !isRefreshingStatus else { return }
        isRefreshingStatus = true

        let previousPageIns = previousCumulativePageIns
        let previousPageOuts = previousCumulativePageOuts
        let currentCPUGPU = cpuGPU
        let currentLLMUsage = llmUsage
        let now = Date()
        let shouldRecordActivity = lastActivityRecordAt.map { now.timeIntervalSince($0) >= Self.activityRecordInterval } ?? true
        if shouldRecordActivity { lastActivityRecordAt = now }

        DispatchQueue.global(qos: .utility).async {
            let stats = MemoryReader.read(includeProcesses: false, precisePressure: false)
            var displayStats = stats
            displayStats.pageIns = Self.deltaValue(from: previousPageIns, to: stats.cumulativePageIns)
            displayStats.pageOuts = Self.deltaValue(from: previousPageOuts, to: stats.cumulativePageOuts)
            let aiUsage: AIUsageSnapshot? = shouldRecordActivity
                ? AIUsageReader.recordAndRead(
                    memory: displayStats,
                    cpuGPU: currentCPUGPU,
                    llmUsage: currentLLMUsage
                )
                : nil

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.previousCumulativePageIns = stats.cumulativePageIns
                self.previousCumulativePageOuts = stats.cumulativePageOuts
                self.snapshot = displayStats
                if let aiUsage {
                    self.aiUsage = aiUsage
                }
                self.history.append(stats.breakdown)
                if self.history.count > 60 {
                    self.history.removeFirst(self.history.count - 60)
                }
                self.isRefreshingStatus = false
                completion?()
            }
        }
    }

    /// "Check now" on the Claude card: an immediate usage read (the reader still honors 429 cooldowns).
    /// Reads only the Claude usage endpoint, independent of the full (slow) usage refresh, and always ends the
    /// "Checking…" state: with fresh numbers, a reason no request was made, or after a 20-second limit.
    func checkClaudeUsageNow() {
        guard !isCheckingClaude else { return }
        let id = UUID()
        claudeCheckID = id
        isCheckingClaude = true
        claudeCheckNote = nil
        let started = Date()
        let base = llmUsage
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.claudeCheckID == id else { return }
            self.finishClaudeCheck(note: "Still waiting for Claude; the card will update when it answers.")
        }
        claudeCheckQueue.async {
            let result = LLMUsageReader.checkClaudeNow(in: base)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.claudeCheckID == id else { return }
                let published = self.mergeClaudeCheck(result.snapshot)
                let closedWindows = Self.feedClosedWindows(self.quotaWindowLedger)
                DispatchQueue.global(qos: .utility).async {
                    _ = UsageFeedWriter.publish(published, closedWindows: closedWindows)
                }
                // Keep "Checking…" visible briefly so an instant answer still reads as a response.
                let remaining = max(0, 0.6 - Date().timeIntervalSince(started))
                DispatchQueue.main.asyncAfter(deadline: .now() + remaining) { [weak self] in
                    guard let self, self.claudeCheckID == id else { return }
                    self.finishClaudeCheck(note: result.skipped)
                }
            }
        }
    }

    /// Takes the Claude parts of `claudeSnapshot` into the current usage (a full refresh may have landed in the
    /// meantime, so nothing else is replaced) and returns the merged snapshot.
    private func mergeClaudeCheck(_ claudeSnapshot: LLMUsageSnapshot) -> LLMUsageSnapshot {
        var merged = llmUsage
        merged.limits.removeAll { $0.name.hasPrefix("Claude") }
        merged.limits.append(contentsOf: claudeSnapshot.limits.filter { $0.name.hasPrefix("Claude") })
        merged.providerErrors["Claude"] = claudeSnapshot.providerErrors["Claude"]
        merged.claudeSignInEndsAt = claudeSnapshot.claudeSignInEndsAt
        merged.claudeNeedsSignIn = claudeSnapshot.claudeNeedsSignIn
        merged.error = merged.providerErrors.isEmpty
            ? nil
            : merged.providerErrors.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: " ")
        llmUsage = merged
        return merged
    }

    /// The refresh socket's `refresh` command: the same Claude-only read as "Check now" (trigger `.manual`, so the
    /// 429 cooldown, the 60 second gap and the hourly limit all apply), then the usage feed is rewritten with the
    /// new reading time before `completion` runs. Works with the screen locked; it does not touch the popover UI.
    func refreshClaudeForSocket(completion: @escaping @MainActor @Sendable (RefreshSocketProtocol.Reply) -> Void) {
        let base = llmUsage
        claudeCheckQueue.async {
            let result = LLMUsageReader.checkClaudeNow(in: base)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let published = self.mergeClaudeCheck(result.snapshot)
                let closedWindows = Self.feedClosedWindows(self.quotaWindowLedger)
                DispatchQueue.global(qos: .utility).async {
                    UsageFeedWriter.publish(published, closedWindows: closedWindows, force: true)
                    let reply = Self.socketReply(from: published, skipped: result.skipped, requireFresh: true)
                    DispatchQueue.main.async { completion(reply) }
                }
            }
        }
    }

    /// The refresh socket's `status` command: what MaxxBar knows about the Claude reading, no request made.
    func claudeStatusReply() -> RefreshSocketProtocol.Reply {
        Self.socketReply(from: llmUsage, skipped: nil, requireFresh: false)
    }

    nonisolated private static func socketReply(
        from usage: LLMUsageSnapshot, skipped: String?, requireFresh: Bool, now: Date = Date()
    ) -> RefreshSocketProtocol.Reply {
        let claude = usage.limits.first { $0.name == "Claude" }
        let error = usage.providerErrors["Claude"]
        return RefreshSocketProtocol.reply(
            checkedAt: claude?.checkedAt ?? claude?.cachedAt, source: claude?.source, skipped: skipped,
            error: error == skipped ? nil : error, now: now, requireFresh: requireFresh
        )
    }

    /// "Sign in again": runs `claude auth login` in a visible Terminal window (never hidden: a background login
    /// blanked the Keychain once), then re-reads the stored sign-in every 5 seconds for up to 5 minutes. No usage
    /// requests are made while waiting; once a new valid sign-in appears, one Check now runs.
    func signInToClaudeAgain() {
        guard !isWaitingForClaudeSignIn else { return }
        guard let script = ClaudeCredentialManager.writeSignInScript() else {
            claudeSignInNote = "MaxxBar couldn't find claude. Install Claude Code, then try again."
            return
        }
        let id = UUID()
        claudeSignInWaitID = id
        isWaitingForClaudeSignIn = true
        claudeSignInNote = "Finish signing in in your browser."
        claudeCheckQueue.async { [weak self] in
            let baseline = ClaudeCredentialManager.shared.currentSignInFingerprint()
            DispatchQueue.main.async {
                guard let self, self.claudeSignInWaitID == id else { return }
                guard NSWorkspace.shared.open(script) else {
                    self.endClaudeSignInWait(note: "Couldn't open Terminal. Run claude auth login in Terminal to reconnect.")
                    return
                }
                self.pollForClaudeSignIn(id: id, baseline: baseline, deadline: Date().addingTimeInterval(300))
            }
        }
    }

    private func pollForClaudeSignIn(id: UUID, baseline: String?, deadline: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.claudeSignInWaitID == id else { return }
            self.claudeCheckQueue.async { [weak self] in
                let adopted = ClaudeCredentialManager.shared.adoptNewSignIn(replacing: baseline)
                DispatchQueue.main.async {
                    guard let self, self.claudeSignInWaitID == id else { return }
                    if adopted {
                        self.endClaudeSignInWait(note: nil)
                        self.llmUsage.claudeNeedsSignIn = false
                        self.checkClaudeUsageNow()
                    } else if Date() >= deadline {
                        self.endClaudeSignInWait(note: "Didn't see a new Claude Code sign-in. Click Sign in again to try once more.")
                    } else {
                        self.pollForClaudeSignIn(id: id, baseline: baseline, deadline: deadline)
                    }
                }
            }
        }
    }

    private func endClaudeSignInWait(note: String?) {
        claudeSignInWaitID = nil
        isWaitingForClaudeSignIn = false
        claudeSignInNote = note
    }

    private func finishClaudeCheck(note: String?) {
        claudeCheckID = nil
        isCheckingClaude = false
        claudeCheckNote = note
        guard note != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.claudeCheckID == nil, self.claudeCheckNote == note else { return }
            self.claudeCheckNote = nil
        }
    }

    /// `quotaOnly` is for ticks while the screen is locked or off: quotas only, reusing the last local scan
    /// whatever its age (and waiting for a first scan if there is none yet).
    func refreshLLMUsageInBackground(
        force: Bool = false, checkClaudeNow: Bool = false, refreshLocal: Bool = true, quotaOnly: Bool = false,
        claudeTrigger: ClaudePollTrigger = .scheduled,
        completion: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard !isRefreshingLLMUsage else { return }
        if quotaOnly, !LLMUsageReader.hasLocalUsageScan {
            completion?()
            return
        }
        // 30s keeps the reader's 3-minute Claude schedule on time with the 15s app timer.
        if !force,
           let previousLLMUsageRefresh,
           Date().timeIntervalSince(previousLLMUsageRefresh) < 30 {
            completion?()
            return
        }

        isRefreshingLLMUsage = true
        let closedWindows = Self.feedClosedWindows(quotaWindowLedger)
        DispatchQueue.global(qos: .utility).async {
            let usage = LLMUsageReader.read(
                checkClaudeNow: checkClaudeNow, refreshLocal: refreshLocal, claudeTrigger: claudeTrigger,
                quotaOnly: quotaOnly
            )
            Self.logFiveHourUsageWindow(from: usage)
            UsageFeedWriter.publish(usage, closedWindows: closedWindows)
            let refreshedAt = Date()

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.llmUsage = usage
                self.previousLLMUsageRefresh = refreshedAt
                // Forced refreshes (launch, wake, just before a reset) always record a reading.
                self.sampleLLMQuotaIfNeeded(force: force)
                self.isRefreshingLLMUsage = false
                completion?()
            }
        }
    }

    func openAIUsageReport() {
        guard let url = AIUsageReader.prepareReportForOpening() else { return }
        NSWorkspace.shared.open(url)
        guard !isGeneratingAIReport else { return }
        isGeneratingAIReport = true
        Task.detached(priority: .utility) {
            let refreshedURL = AIUsageReader.writeReport()
            _ = await MainActor.run {
                self.isGeneratingAIReport = false
                if let refreshedURL {
                    NSWorkspace.shared.open(refreshedURL)
                }
            }
        }
    }

    /// Writes the full page usage report off the main thread and opens it; a placeholder shows until it is ready.
    func openUsageReport() {
        guard !isGeneratingUsageReport else { return }
        isGeneratingUsageReport = true
        if let url = UsageReport.writePlaceholder() { NSWorkspace.shared.open(url) }
        let ledger = quotaWindowLedger
        let history = llmQuotaHistory
        Task.detached(priority: .utility) {
            _ = UsageReport.write(ledger: ledger, history: history)
            await MainActor.run { self.isGeneratingUsageReport = false }
        }
    }

    func recordClipboardEvent(_ eventType: String) {
        guard eventType == "paste" || eventType == "copy" else { return }
        clipboardProcessingQueue.async { [weak self] in
            // Copies and pastes both come from the ⌘C/⌘V listener; they feed the ai-transfers.jsonl flow records.
            let aiUsage = AIUsageReader.recordClipboardEvent(eventType)
            DispatchQueue.main.async { [weak self] in
                self?.aiUsage = aiUsage
            }
        }
    }

    func startDeepTrace() {
        TraceworkLauncher.openHub()
    }

    private struct RefreshResult {
        let stats: MemorySnapshot
        let displayStats: MemorySnapshot
        let sensors: SensorSnapshot
        let cpuResult: (snapshot: CPUGPUSnapshot, current: CPUReader.CPULoadInfo?)
        let aiUsage: AIUsageSnapshot
    }

    nonisolated private static func collectRefresh(
        previousPageIns: UInt64?,
        previousPageOuts: UInt64?,
        previousCPUInfo: CPUReader.CPULoadInfo?,
        llmUsage: LLMUsageSnapshot,
        includeDetail: Bool
    ) -> RefreshResult {
        let stats = MemoryReader.read()
        var displayStats = stats
        displayStats.pageIns = deltaValue(from: previousPageIns, to: stats.cumulativePageIns)
        displayStats.pageOuts = deltaValue(from: previousPageOuts, to: stats.cumulativePageOuts)
        let sensors = SensorReader.read()
        let cpuResult = CPUReader.read(previous: previousCPUInfo, sensors: sensors, includeDetail: includeDetail)
        let aiUsage = AIUsageReader.recordAndRead(
            memory: displayStats,
            cpuGPU: cpuResult.snapshot,
            llmUsage: llmUsage
        )

        return RefreshResult(
            stats: stats,
            displayStats: displayStats,
            sensors: sensors,
            cpuResult: cpuResult,
            aiUsage: aiUsage
        )
    }

    private func apply(_ result: RefreshResult) {
        previousCumulativePageIns = result.stats.cumulativePageIns
        previousCumulativePageOuts = result.stats.cumulativePageOuts
        snapshot = result.displayStats
        sensors = result.sensors
        previousCPUInfo = result.cpuResult.current
        cpuGPU = result.cpuResult.snapshot
        aiUsage = result.aiUsage
        history.append(result.stats.breakdown)
        if history.count > 60 {
            history.removeFirst(history.count - 60)
        }
    }

    private func delta(from previous: UInt64?, to current: UInt64) -> UInt64 {
        guard let previous, current >= previous else { return 0 }
        return current - previous
    }

    nonisolated private static func deltaValue(from previous: UInt64?, to current: UInt64) -> UInt64 {
        guard let previous, current >= previous else { return 0 }
        return current - previous
    }

    private func sampleLLMQuotaIfNeeded(force: Bool = false) {
        let codex = llmUsage.limits.first { $0.name == "Codex" }
        let claude = llmUsage.limits.first { $0.name == "Claude" }
        guard codex != nil || claude != nil else { return }
        let modelWeeklies = Dictionary(
            llmUsage.limits.compactMap { limit -> (String, LLMUsageWindow)? in
                guard limit.name.hasPrefix("Claude "), let weekly = limit.weeklyWindow else { return nil }
                return (String(limit.name.dropFirst("Claude ".count)), weekly)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let now = Date()
        let activitySignature = LLMQuotaActivitySignature(usage: llmUsage)
        if !force,
           let previousLLMQuotaSample,
           now.timeIntervalSince(previousLLMQuotaSample) < llmQuotaSampleInterval(for: activitySignature) {
            return
        }

        llmQuotaHistory.append(
            LLMQuotaHistorySample(
                sampledAt: now,
                primaryRemainingPercent: codex?.shortWindow?.remainingPercent,
                weeklyRemainingPercent: codex?.weeklyWindow?.remainingPercent,
                planType: codex == nil ? nil : llmUsage.planType,
                // History holds real readings only; an estimate on screen is never saved as one.
                claudeWeeklyRemainingPercent: claude?.weeklyWindow?.measuredRemainingPercent,
                claudeFiveHourRemainingPercent: claude?.shortWindow?.measuredRemainingPercent,
                claudePlanType: claude == nil ? nil : llmUsage.claudePlanType,
                claudeSource: claude?.source,
                codexFiveHourResetAt: codex?.shortWindow?.resetAt,
                codexWeeklyResetAt: codex?.weeklyWindow?.resetAt,
                claudeFiveHourResetAt: claude?.shortWindow?.resetAt,
                claudeWeeklyResetAt: claude?.weeklyWindow?.resetAt,
                claudeModelWeeklyRemaining: modelWeeklies.isEmpty ? nil : modelWeeklies.mapValues(\.remainingPercent),
                claudeModelWeeklyResetAt: modelWeeklies.isEmpty ? nil : modelWeeklies.compactMapValues(\.resetAt)
            )
        )
        previousLLMQuotaSample = now
        previousLLMQuotaActivitySignature = activitySignature

        if llmQuotaHistory.count > Self.llmQuotaHistoryLimit {
            llmQuotaHistory.removeFirst(llmQuotaHistory.count - Self.llmQuotaHistoryLimit)
        }

        saveLLMQuotaHistory()
        updateQuotaWindowLedger(now: now)
    }

    /// Ledger rows in the usage feed's shape (the feed keeps the last 30 days).
    nonisolated static func feedClosedWindows(_ records: [QuotaWindowRecord]) -> [UsageFeed.ClosedWindow] {
        records.map {
            UsageFeed.ClosedWindow(
                provider: "Claude", kind: $0.kind.rawValue, model: $0.model, resetAt: $0.windowResetAt,
                usedPercent: $0.lastUsedPercent, leftPercent: $0.leftPercent, lowConfidence: $0.lowConfidence,
                backfilled: $0.backfilled, plan: $0.plan
            )
        }
    }

    /// Closes windows whose reset has passed into llm-window-ledger.jsonl, then books a fresh reading
    /// two minutes before the next reset so the record holds what was really left.
    private func updateQuotaWindowLedger(now: Date) {
        QuotaWindowLedgerStore.update(history: llmQuotaHistory, now: now) { records in
            DispatchQueue.main.async { [weak self] in
                guard let self, records != self.quotaWindowLedger else { return }
                self.quotaWindowLedger = records
            }
        }
        guard let reset = QuotaWindowLedger.nextReset(in: llmQuotaHistory, after: now.addingTimeInterval(150)) else { return }
        let fireAt = reset.addingTimeInterval(-120)
        guard scheduledResetSampleAt.map({ abs($0.timeIntervalSince(fireAt)) > 60 }) ?? true else { return }
        scheduledResetSampleAt = fireAt
        resetSampleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.scheduledResetSampleAt = nil
            self.refreshLLMUsageInBackground(force: true, checkClaudeNow: true, refreshLocal: false)
        }
        resetSampleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(fireAt.timeIntervalSince(now), 1), execute: work)
    }

    private func llmQuotaSampleInterval(for activitySignature: LLMQuotaActivitySignature) -> TimeInterval {
        if previousLLMQuotaActivitySignature == activitySignature {
            return 3_600
        }

        if llmQuotaHistory.count < 5 {
            return 60
        }
        if llmQuotaHistory.count < 12 {
            return 300
        }
        return 600
    }

    private static var llmQuotaHistoryURL: URL? {
        guard let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return directory
            .appendingPathComponent("MaxxBar", isDirectory: true)
            .appendingPathComponent("llm-quota-history.json")
    }

    nonisolated static var fiveHourUsageLogURL: URL? {
        guard let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return directory
            .appendingPathComponent("MaxxBar", isDirectory: true)
            .appendingPathComponent("llm-5h-usage-windows.jsonl")
    }

    private static func loadLLMQuotaHistory() -> [LLMQuotaHistorySample] {
        guard let url = llmQuotaHistoryURL,
              let data = try? Data(contentsOf: url),
              let samples = try? JSONDecoder().decode([LLMQuotaHistorySample].self, from: data) else {
            return []
        }

        return Array(samples.sorted { $0.sampledAt < $1.sampledAt }.suffix(llmQuotaHistoryLimit))
    }

    private func saveLLMQuotaHistory() {
        guard let url = Self.llmQuotaHistoryURL,
              let data = try? JSONEncoder().encode(llmQuotaHistory) else {
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        } catch {
            // Persistence is best-effort; the live graph should keep working if this write fails.
        }
    }
}
