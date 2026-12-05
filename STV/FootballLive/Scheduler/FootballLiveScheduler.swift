import Foundation

@MainActor
final class FootballLiveScheduler {
    private let store: FootballLiveStore
    private var loopTask: Task<Void, Never>?
    private var leagueSlugs: [String] = []
    private var date: Date?
    private var isVisible = false
    private var isForeground = true

    init(store: FootballLiveStore) { self.store = store }

    func configure(leagueSlugs: [String], date: Date? = nil) {
        // 参数未变化且轮询仍在运行时不重启；若上一轮自然结束，则允许重新启动。
        if self.leagueSlugs == leagueSlugs, self.date == date {
            guard isVisible, isForeground, loopTask == nil else { return }
            restartIfNeeded()
            return
        }
        self.leagueSlugs = leagueSlugs
        self.date = date
        restartIfNeeded()
    }

    func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
        restartIfNeeded()
    }

    func setForeground(_ foreground: Bool) {
        guard isForeground != foreground else { return }
        isForeground = foreground
        restartIfNeeded()
    }

    func stop() {
        isVisible = false
        loopTask?.cancel()
        loopTask = nil
        store.cancelPendingRefresh()
    }

    private struct LeagueScheduleState {
        var nextDueAt: Date
        var lastSuccessAt: Date?
        var lastContentChangedAt: Date?
        var failureStreak: Int
        var contentFingerprint: String
    }

    private func restartIfNeeded() {
        loopTask?.cancel()
        loopTask = nil
        guard isVisible, isForeground, !leagueSlugs.isEmpty else {
            store.cancelPendingRefresh()
            return
        }
        let slugs = leagueSlugs
        let selectedDate = date
        loopTask = Task { [weak self, weak store] in
            guard let store else { return }
            defer {
                // A naturally completed loop must not leave a non-nil task handle
                // that prevents configure() from restarting polling later.
                if !Task.isCancelled { self?.loopTask = nil }
            }
            await store.load(leagueSlugs: slugs, date: selectedDate)
            let initiallyRefreshableSlugs = slugs.filter { slug in
                Self.hasRefreshableMatch(store.matches.filter { $0.leagueSlug == slug }, now: Date())
            }
            if !initiallyRefreshableSlugs.isEmpty {
                // Refresh persisted live fixtures and matches reaching kickoff immediately on activation.
                await store.refreshLiveMatches(leagueSlugs: initiallyRefreshableSlugs)
            }
            var states: [String: LeagueScheduleState] = [:]
            let initialNow = Date()
            for slug in slugs {
                let leagueMatches = store.matches.filter { $0.leagueSlug == slug }
                let fingerprint = Self.contentFingerprint(for: leagueMatches)
                let hasDynamicMatches = Self.hasRefreshableMatch(leagueMatches, now: initialNow)
                let failed = hasDynamicMatches
                    ? store.failedLiveSnapshotLeagueSlugs.contains(slug)
                    : store.failedLeagueSlugsForScheduling.contains(slug)
                let serverDeadline = store.retryNotBefore(for: slug)
                let nextDue: Date
                if failed {
                    nextDue = max(initialNow.addingTimeInterval(Self.backoffDelay(for: 1)), serverDeadline ?? .distantPast)
                } else if Self.hasDisplayedLiveMatch(leagueMatches, now: initialNow) {
                    nextDue = initialNow.addingTimeInterval(Self.refreshInterval(for: leagueMatches, now: initialNow))
                } else if Self.needsPolling(leagueMatches) {
                    let interval = Self.refreshInterval(for: leagueMatches, now: initialNow)
                    let delay = Self.delayCappedToNextKickoff(
                        in: leagueMatches, baseDelay: interval, now: initialNow
                    )
                    nextDue = initialNow.addingTimeInterval(delay)
                } else {
                    nextDue = .distantFuture
                }
                states[slug] = LeagueScheduleState(
                    nextDueAt: nextDue,
                    lastSuccessAt: failed ? nil : (store.lastReceivedAt ?? initialNow),
                    lastContentChangedAt: leagueMatches.isEmpty ? nil : initialNow,
                    failureStreak: failed ? 1 : 0,
                    contentFingerprint: fingerprint
                )
            }

            while !Task.isCancelled {
                guard self?.isVisible == true, self?.isForeground == true else { break }
                guard let nextDue = states.values.map(\.nextDueAt).min(),
                      nextDue != .distantFuture else { break }
                do {
                    let seconds = max(0, nextDue.timeIntervalSinceNow)
                    let maximumSleepSeconds = Double(UInt64.max / 1_000_000_000)
                    try await Task.sleep(nanoseconds: UInt64(min(seconds, maximumSleepSeconds) * 1_000_000_000))
                } catch { break }
                guard !Task.isCancelled, self?.isVisible == true, self?.isForeground == true else { break }

                let now = Date()
                let dueSlugs = slugs.filter { (states[$0]?.nextDueAt ?? .distantFuture) <= now }
                guard !dueSlugs.isEmpty else { continue }
                // Daily fixtures are effectively static after the first scoreboard load.
                // For leagues with displayed-live or kickoff-window matches, refresh each event through
                // its lightweight snapshot endpoint instead of re-downloading the whole league schedule.
                let dynamicDueSlugs = dueSlugs.filter { slug in
                    Self.hasRefreshableMatch(store.matches.filter { $0.leagueSlug == slug }, now: now)
                }
                let scoreboardDueSlugs = dueSlugs.filter { !dynamicDueSlugs.contains($0) }
                if !scoreboardDueSlugs.isEmpty {
                    await store.refreshLeaguePartitions(
                        scoreboardDueSlugs,
                        selectedLeagueSlugs: slugs,
                        date: selectedDate
                    )
                }
                if !dynamicDueSlugs.isEmpty {
                    // This includes scheduled fixtures entering kickoff, not only matches
                    // already classified as live by the display-state threshold.
                    await store.refreshLiveMatches(leagueSlugs: dynamicDueSlugs)
                }
                guard !Task.isCancelled else { break }

                let refreshedAt = Date()
                for slug in dueSlugs {
                    let leagueMatches = store.matches.filter { $0.leagueSlug == slug }
                    let fingerprint = Self.contentFingerprint(for: leagueMatches)
                    var state = states[slug] ?? LeagueScheduleState(
                        nextDueAt: refreshedAt, lastSuccessAt: nil,
                        lastContentChangedAt: nil, failureStreak: 0,
                        contentFingerprint: fingerprint
                    )
                    let hasDisplayedLive = Self.hasDisplayedLiveMatch(leagueMatches, now: refreshedAt)
                    let hasLiveSnapshotFailure = dynamicDueSlugs.contains(slug)
                        && store.failedLiveSnapshotLeagueSlugs.contains(slug)
                    if hasLiveSnapshotFailure {
                        state.failureStreak += 1
                        let backoff = Self.backoffDelay(for: state.failureStreak)
                        let serverDeadline = store.retryNotBefore(for: slug) ?? .distantPast
                        state.nextDueAt = max(
                            refreshedAt.addingTimeInterval(backoff),
                            serverDeadline.addingTimeInterval(1)
                        )
                    } else if hasDisplayedLive {
                        // Single-event snapshot polling is independent of scoreboard failures.
                        // Keep every displayed-live fixture on the short refresh cadence.
                        state.lastSuccessAt = refreshedAt
                        if fingerprint != state.contentFingerprint {
                            state.lastContentChangedAt = refreshedAt
                            state.contentFingerprint = fingerprint
                        }
                        state.failureStreak = 0
                        state.nextDueAt = refreshedAt.addingTimeInterval(
                            Self.refreshInterval(for: leagueMatches, now: refreshedAt)
                        )
                    } else if store.failedLeagueSlugsForScheduling.contains(slug) {
                        state.failureStreak += 1
                        let backoff = Self.backoffDelay(for: state.failureStreak)
                        let serverDeadline = store.retryNotBefore(for: slug) ?? .distantPast
                        state.nextDueAt = max(
                            refreshedAt.addingTimeInterval(backoff),
                            serverDeadline.addingTimeInterval(1)
                        )
                    } else {
                        state.lastSuccessAt = refreshedAt
                        if fingerprint != state.contentFingerprint {
                            state.lastContentChangedAt = refreshedAt
                            state.contentFingerprint = fingerprint
                        }
                        state.failureStreak = 0
                        if Self.needsPolling(leagueMatches) {
                            let interval = Self.refreshInterval(for: leagueMatches, now: refreshedAt)
                            let delay = Self.delayCappedToNextKickoff(
                                in: leagueMatches, baseDelay: interval, now: refreshedAt
                            )
                            state.nextDueAt = refreshedAt.addingTimeInterval(delay)
                        } else {
                            state.nextDueAt = .distantFuture
                        }
                    }
                    states[slug] = state
                }

            }
        }
    }

    private static func hasRefreshableMatch(_ matches: [FootballLiveMatch], now: Date) -> Bool {
        matches.contains { match in
            if hasDisplayedLiveMatch([match], now: now) { return true }
            guard match.state == .scheduled, let kickoff = match.kickoffAt else { return false }
            let elapsed = now.timeIntervalSince(kickoff)
            return elapsed >= -10 && elapsed <= 4 * 3600
        }
    }

    private static func hasDisplayedLiveMatch(_ matches: [FootballLiveMatch], now: Date) -> Bool {
        matches.contains {
            [.live, .halftime, .extraTime, .penalties].contains($0.displayState(now: now))
        }
    }

    private static func contentFingerprint(for matches: [FootballLiveMatch]) -> String {
        matches.sorted { $0.id < $1.id }.map { match in
            [
                match.id, String(describing: match.state),
                String(match.homeScore ?? -1), String(match.awayScore ?? -1),
                String(match.periodNumber ?? -1), String(match.elapsedSeconds ?? -1),
                match.displayClock ?? ""
            ].joined(separator: "|")
        }.joined(separator: ";")
    }

    /// Refresh detailed commentary/events while a match is active; stop polling completed fixtures.
    static func detailRefreshInterval(for state: FootballLiveMatchState) -> TimeInterval? {
        switch state {
        case .live, .extraTime, .penalties, .suspended: return 60
        case .halftime: return 120
        default: return nil
        }
    }

    /// 首页调度器刷新后，详情页在该时长内直接复用比分数据，避免重复请求同一份 scoreboard。
    static let sharedScoreboardFreshness: TimeInterval = 30

    static func refreshInterval(for matches: [FootballLiveMatch], now: Date = Date()) -> TimeInterval {
        // 轮询节奏按展示态判定：接口停在“未开始”但开球时间已过的比赛按进行中频率刷新，
        // 避免被固定 180s 间隔拖住，比分卡迟迟切不到直播态。
        let states = matches.map { $0.displayState(now: now) }
        if states.contains(where: { [.extraTime, .penalties].contains($0) }) { return 10 }
        if states.contains(.live) { return 20 }
        if states.contains(.halftime) { return 45 }
        if states.contains(.scheduled) { return 1_800 }
        return 600
    }

    /// 连续刷新失败时的轮询退避：30s → 60 → 120 → 240 → 300（封顶）。
    /// 成功一次即清零。ESPN 限流窗口通常持续数分钟，退避能让窗口自然过期，
    /// 而不是被固定间隔重试持续命中、把冻结时间拉长到十几分钟。
    static func backoffDelay(for failureStreak: Int) -> TimeInterval {
        switch max(0, failureStreak) {
        case 0: return 30
        case 1: return 60
        case 2: return 120
        case 3: return 240
        default: return 300
        }
    }

    /// 只有直播或未开始的赛程才需要持续轮询；全部完场/延期时停止。
    /// 空结果保持轮询，避免首次请求失败或赛程尚未发布时不再重试。
    /// `.unknown` 也保留轮询，让状态解析暂时失败的比赛有机会自愈。
    static func needsPolling(_ matches: [FootballLiveMatch]) -> Bool {
        guard !matches.isEmpty else { return true }
        return matches.contains {
            [.live, .halftime, .extraTime, .penalties, .scheduled, .suspended, .unknown].contains($0.state)
        }
    }

    /// 把本轮休眠截止到最近一场未开球比赛的开球时刻 +10s。
    /// 全部未开始时赛程兜底刷新间隔为 30 分钟，开球恰好落在休眠途中时，比分卡会滞后到下一轮才纠正；
    /// 截断后开球后 ~10s 内必有一次刷新把卡片切到直播态并带出比分。
    static func delayCappedToNextKickoff(
        in matches: [FootballLiveMatch],
        baseDelay: TimeInterval,
        now: Date = Date()
    ) -> TimeInterval {
        var cap = baseDelay
        for match in matches where match.state == .scheduled {
            guard let kickoff = match.kickoffAt else { continue }
            if kickoff > now {
                // Wake shortly after the scheduled kickoff and request the single-event endpoint.
                cap = min(cap, max(10, kickoff.timeIntervalSince(now) + 10))
            } else {
                // If ESPN still reports scheduled, check again as soon as the 30s
                // display-state grace window expires; do not wait for a full schedule interval.
                let untilDisplayLive = kickoff.addingTimeInterval(35).timeIntervalSince(now)
                if untilDisplayLive > 0 {
                    cap = min(cap, max(5, untilDisplayLive))
                }
            }
        }
        return cap
    }
}
