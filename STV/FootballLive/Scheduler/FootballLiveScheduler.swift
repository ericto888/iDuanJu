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
            // Date/league scrubbing can emit many intermediate selections. Keep the
            // last query only; Store.activate has already switched the visible snapshot.
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled, self?.isVisible == true, self?.isForeground == true else { return }

            // Activation restores the latest snapshot immediately and lets the Store
            // revalidate only stale, active/live-window, or failed date partitions.
            await store.load(leagueSlugs: slugs, date: selectedDate, forceRefresh: false)
            // Snapshot requests are now correction-only and self-select anomalous fixtures.
            await store.refreshLiveMatches(leagueSlugs: slugs, refreshID: store.activeRefreshID)
            var states: [String: LeagueScheduleState] = [:]
            let initialNow = Date()
            let utcDateKeys = Self.utcDateKeysCoveringLocalDate(selectedDate ?? Self.utcEncodedLocalDate(initialNow))
            let failedDateKeys = store.failedDatePartitionsForScheduling(leagueSlugs: slugs)
            for slug in slugs {
                for utcDateKey in utcDateKeys {
                    let partitionMatches = store.matches.filter {
                        $0.leagueSlug == slug && $0.kickoffAt.map { FootballLiveStore.utcDatePartitionKey(for: $0) } == utcDateKey
                    }
                    let stateKey = "\(slug)|\(utcDateKey)"
                    let failed = failedDateKeys.contains(stateKey) ||
                        (store.failedLeagueSlugsForScheduling.contains(slug) && !failedDateKeys.contains(where: { $0.hasPrefix("\(slug)|") }))
                    let serverDeadline = store.retryNotBefore(leagueSlug: slug, utcDateKey: utcDateKey)
                    let nextDue: Date
                    if failed {
                        let streak = max(1, store.datePartitionFailureStreak(leagueSlug: slug, utcDateKey: utcDateKey))
                        nextDue = Self.datePartitionRetryDueAt(
                            retryNotBefore: serverDeadline,
                            failureStreak: streak,
                            now: initialNow
                        )
                    } else if Self.hasDisplayedLiveMatch(partitionMatches, now: initialNow) {
                        nextDue = initialNow.addingTimeInterval(Self.jitteredDelay(
                            Self.refreshInterval(for: partitionMatches, now: initialNow),
                            leagueSlug: slug + utcDateKey
                        ))
                    } else if Self.needsPolling(partitionMatches) {
                        let interval = Self.refreshInterval(for: partitionMatches, now: initialNow)
                        let delay = Self.delayCappedToNextKickoff(
                            in: partitionMatches, baseDelay: interval, now: initialNow
                        )
                        nextDue = initialNow.addingTimeInterval(Self.jitteredDelay(delay, leagueSlug: slug + utcDateKey))
                    } else {
                        nextDue = .distantFuture
                    }
                    states[stateKey] = LeagueScheduleState(
                        nextDueAt: nextDue,
                        lastSuccessAt: failed ? nil : (store.lastReceivedAt ?? initialNow),
                        lastContentChangedAt: partitionMatches.isEmpty ? nil : initialNow,
                        failureStreak: failed ? max(1, store.datePartitionFailureStreak(leagueSlug: slug, utcDateKey: utcDateKey)) : 0,
                        contentFingerprint: Self.contentFingerprint(for: partitionMatches)
                    )
                }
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
                let dueKeys = states.keys.filter { (states[$0]?.nextDueAt ?? .distantFuture) <= now }.sorted()
                guard !dueKeys.isEmpty else { continue }
                var dueSlugs = Set<String>()
                for key in dueKeys {
                    let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
                    if parts.count == 2 { dueSlugs.insert(parts[0]) }
                }

                // Keep the date-level work parallelism aligned with the ESPN Service's
                // existing three-request budget instead of serializing every league.
                let refreshID = UUID().uuidString
                var nextDueIndex = 0
                while nextDueIndex < dueKeys.count, !Task.isCancelled {
                    let batchEnd = min(nextDueIndex + 3, dueKeys.count)
                    let batchKeys = Array(dueKeys[nextDueIndex..<batchEnd])
                    nextDueIndex = batchEnd
                    await withTaskGroup(of: Void.self) { group in
                        for key in batchKeys {
                            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
                            guard parts.count == 2 else { continue }
                            let slug = parts[0], utcDateKey = parts[1]
                            group.addTask {
                                await store.refreshDatePartition(
                                    leagueSlug: slug, utcDateKey: utcDateKey,
                                    selectedLeagueSlugs: slugs, date: selectedDate,
                                    refreshID: refreshID
                                )
                            }
                        }
                        await group.waitForAll()
                    }
                }
                guard !Task.isCancelled else { break }

                for key in dueKeys {
                    let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
                    guard parts.count == 2 else { continue }
                    let slug = parts[0], utcDateKey = parts[1]
                    let partitionMatches = store.matches.filter {
                        $0.leagueSlug == slug && $0.kickoffAt.map { FootballLiveStore.utcDatePartitionKey(for: $0) } == utcDateKey
                    }
                    var state = states[key] ?? LeagueScheduleState(
                        nextDueAt: now, lastSuccessAt: nil, lastContentChangedAt: nil,
                        failureStreak: 0, contentFingerprint: Self.contentFingerprint(for: partitionMatches)
                    )
                    if let retryAt = store.retryNotBefore(leagueSlug: slug, utcDateKey: utcDateKey) {
                        state.failureStreak = max(state.failureStreak + 1, store.datePartitionFailureStreak(leagueSlug: slug, utcDateKey: utcDateKey))
                        state.nextDueAt = Self.datePartitionRetryDueAt(
                            retryNotBefore: retryAt,
                            failureStreak: state.failureStreak,
                            now: Date()
                        )
                    } else {
                        state.lastSuccessAt = Date()
                        let fingerprint = Self.contentFingerprint(for: partitionMatches)
                        if fingerprint != state.contentFingerprint {
                            state.lastContentChangedAt = Date()
                            state.contentFingerprint = fingerprint
                        }
                        state.failureStreak = 0
                        if Self.needsPolling(partitionMatches) {
                            let interval = Self.refreshInterval(for: partitionMatches, now: Date())
                            let delay = Self.delayCappedToNextKickoff(in: partitionMatches, baseDelay: interval, now: Date())
                            state.nextDueAt = Date().addingTimeInterval(Self.jitteredDelay(delay, leagueSlug: slug + utcDateKey))
                        } else {
                            state.nextDueAt = .distantFuture
                        }
                    }
                    states[key] = state
                }
                if !dueSlugs.isEmpty {
                    await store.refreshLiveMatches(leagueSlugs: Array(dueSlugs), refreshID: refreshID)
                }
            }
        }
    }

    static func datePartitionRetryDueAt(
        retryNotBefore: Date?,
        failureStreak: Int,
        now: Date
    ) -> Date {
        guard let retryNotBefore else {
            return now.addingTimeInterval(FootballLiveStore.datePartitionBackoff(for: failureStreak))
        }
        // Store already folds local backoff and any provider Retry-After into this
        // deadline. Do not add a second backoff after it expires.
        return max(now, retryNotBefore)
    }

    private static func utcEncodedLocalDate(_ date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> Date {
        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = timeZone
        let components = localCalendar.dateComponents([.year, .month, .day], from: date)
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return utcCalendar.date(from: components) ?? date
    }

    /// UTC partitions intersecting one device-local calendar day. Calendar arithmetic,
    /// rather than adding 86,400 seconds, preserves 23/25-hour DST days.
    static func utcDateKeysCoveringLocalDate(_ date: Date, timeZone: TimeZone = .autoupdatingCurrent) -> [String] {
        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = timeZone
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        // The home view passes its selected local calendar date encoded at UTC midnight.
        // Decode those Y/M/D components in the device timezone, matching the Provider.
        let localDateComponents = utcCalendar.dateComponents([.year, .month, .day], from: date)
        guard let start = localCalendar.date(from: localDateComponents),
              let end = localCalendar.date(byAdding: .day, value: 1, to: start) else { return [] }
        var cursor = utcCalendar.startOfDay(for: start)
        var keys: [String] = []
        while cursor < end {
            let parts = utcCalendar.dateComponents([.year, .month, .day], from: cursor)
            let key = String(format: "%04d%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            if keys.last != key { keys.append(key) }
            guard let next = utcCalendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }
        return keys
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

    /// Stable per-league jitter spreads otherwise synchronized polling without changing kickoff deadlines.
    static func jitteredDelay(_ delay: TimeInterval, leagueSlug: String) -> TimeInterval {
        guard delay >= 35 else { return delay }
        var hash: UInt64 = 1_469_598_103_934_665_603
        for byte in leagueSlug.utf8 {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        let jitter = Double(hash % 5_001) / 1_000
        return max(30, delay - jitter)
    }

    static func refreshInterval(for matches: [FootballLiveMatch], now: Date = Date()) -> TimeInterval {
        // 轮询节奏按展示态判定：普通直播保持 45s，加时/点球 35s，避免 20s 高频请求。
        // 避免被固定 180s 间隔拖住，比分卡迟迟切不到直播态。
        let states = matches.map { $0.displayState(now: now) }
        if states.contains(where: { [.extraTime, .penalties].contains($0) }) { return 35 }
        if states.contains(.live) { return 45 }
        if states.contains(.halftime) { return 60 }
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
