import Combine
import Foundation

@MainActor
final class FootballLiveDetailState: ObservableObject {
    @Published var matchDetails: [String: FootballLiveMatchDetail] = [:]
    @Published var detailLoadingIDs: Set<String> = []
    @Published var detailErrors: [String: String] = [:]
}

@MainActor
final class FootballLiveMatchObservation: ObservableObject {
    @Published private(set) var match: FootballLiveMatch

    init(match: FootballLiveMatch) {
        self.match = match
    }

    func update(_ match: FootballLiveMatch) {
        guard !self.match.hasSamePresentation(as: match) else { return }
        self.match = match
    }
}

@MainActor
private final class WeakFootballLiveMatchObservation {
    weak var value: FootballLiveMatchObservation?

    init(_ value: FootballLiveMatchObservation) {
        self.value = value
    }
}

@MainActor
final class FootballLiveStore: ObservableObject {
    /// Shared ESPN snapshot for match center, detail and live playback.
    static let shared = FootballLiveStore(service: FootballLiveStore.makeSharedService())

    private static func makeSharedService() -> ESPNFootballService {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-football-ui-test-fixture") {
            return ESPNFootballService(provider: FootballLiveUITestFixtureProvider())
        }
#endif
        return ESPNFootballService()
    }

#if DEBUG
    /// Deterministic scoreboard data for UI tests; never used in normal app launches.
    private struct FootballLiveUITestFixtureProvider: FootballLiveScoreboardProviding, FootballLiveTraceableScoreboardProviding {
        func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
            .success(try await fetchScoreboard(leagueSlug: leagueSlug, date: date))
        }

        func fetchScoreboardResult(leagueSlug: String, date: Date?, refreshID: String) async throws -> FootballLeagueScoreboardResult {
            .success(try await fetchScoreboard(leagueSlug: leagueSlug, date: date))
        }

        func fetchScoreboardResult(leagueSlug: String, utcDateKey: String) async throws -> FootballLeagueScoreboardResult {
            .success(
                try await fetchScoreboard(leagueSlug: leagueSlug, date: nil),
                successfulDateKeys: [utcDateKey]
            )
        }

        func fetchScoreboardResult(leagueSlug: String, utcDateKey: String, refreshID: String) async throws -> FootballLeagueScoreboardResult {
            .success(
                try await fetchScoreboard(leagueSlug: leagueSlug, date: nil),
                successfulDateKeys: [utcDateKey]
            )
        }

        func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
            guard leagueSlug == "eng.1" else { return [] }
            let now = Date()
            return (0..<8).map { index in
                let eventID = String(401879227 + index)
                return FootballLiveMatch(
                    id: "espn:\(eventID)", providerID: "espn", providerEventID: eventID,
                    leagueSlug: "eng.1",
                    competition: FootballLiveCompetition(
                        id: "eng.1", name: "Premier League", abbreviation: "EPL",
                        logoURL: nil, seasonYear: Calendar.current.component(.year, from: now)
                    ),
                    kickoffAt: now.addingTimeInterval(Double(index * 90)),
                    homeTeam: FootballLiveTeam(
                        id: "fixture-home-\(index)", name: "Northbridge FC \(index + 1)",
                        shortName: "Northbridge", abbreviation: "NBR", logoURL: nil
                    ),
                    awayTeam: FootballLiveTeam(
                        id: "fixture-away-\(index)", name: "Riverside United \(index + 1)",
                        shortName: "Riverside", abbreviation: "RSU", logoURL: nil
                    ),
                    homeScore: 1, awayScore: 0, state: .live,
                    periodNumber: 2, period: .secondHalf, elapsedSeconds: 2_700,
                    displayClock: "45′", events: [], homeStatistics: [], awayStatistics: [],
                    venueName: "Test Stadium", venueCity: "London", rawStatus: "In Progress",
                    sourceUpdatedAt: now, receivedAt: now
                )
            }
        }
    }
#endif

    private var matchObservations: [String: WeakFootballLiveMatchObservation] = [:]
    @Published private(set) var matches: [FootballLiveMatch] = [] {
        didSet { synchronizeMatchObservations() }
    }
    let detailState = FootballLiveDetailState()
    var matchDetails: [String: FootballLiveMatchDetail] { detailState.matchDetails }
    var detailLoadingIDs: Set<String> { detailState.detailLoadingIDs }
    var detailErrors: [String: String] { detailState.detailErrors }
    @Published private(set) var isLoading = false
    /// 用户主动触发的加载（下拉刷新/失败重试/点击图标）：仅此期间首页足球图标旋转，
    /// 后台轮询不点亮图标，避免“没在加载也一直转”的感知。
    /// 以计数支撑：多次用户刷新重叠时，最后一个结束才熄灭，避免先返回的一次提前清零。
    @Published private(set) var isUserLoading = false
    private var userLoadingCount = 0
    @Published private(set) var lastError: String?
    @Published private(set) var lastReceivedAt: Date?
    @Published private(set) var isStale = false
    /// Freshness is tracked by responsibility so an event correction failure cannot poison schedule caching.
    @Published private(set) var scheduleStale = false
    @Published private(set) var liveSnapshotStale = false
    /// Last observed HTTP cache headers per league, retained for diagnosing stale CDN responses.
    /// Diagnostic history is intentionally not published: it is not UI state and
    /// must not invalidate the match list on every HTTP response.
    private(set) var responseMetadataByLeague: [String: [ESPNResponseMetadata]] = [:]
    private(set) var responseMetadataByDatePartition: [String: [ESPNResponseMetadata]] = [:]

    private let service: ESPNFootballService
    private let cache: FootballLiveCache
    private let providerID = ESPNFootballProvider.providerID
    private var generation: UInt64 = 0
    private(set) var activeRefreshID = UUID().uuidString
    /// Per-fixture revisions prevent an older full-scoreboard response from overwriting
    /// a newer single-fixture refresh that completed while the full request was in flight.
    private var matchUpdateRevisions: [String: UInt64] = [:]
    private var refreshTask: Task<Void, Never>?
    private var refreshTaskCacheKey: String?
    private var initialBatchPublicationKey: String?
    private var stagedInitialBatchMatches: [FootballLiveMatch]?
    private var initialBatchPublishTask: Task<Void, Never>?
    private var refreshFollowUpRequested = false
    private var detailTasks: [String: Task<Void, Never>] = [:]
    private var detailTaskTokens: [String: UUID] = [:]
    /// 同一场比赛的并发刷新合并成一个请求，避免下拉刷新与定时刷新重复请求。
    private var matchRefreshTasks: [String: Task<Void, Never>] = [:]
    /// Event snapshots that most recently failed; keyed by league + event.
    private var liveSnapshotFailures: Set<String> = []
    private var liveSnapshotFailureAt: [String: Date] = [:]
    private let snapshotFailureVisibilityLifetime: TimeInterval = 15 * 60
    private enum EventObservationSource {
        case scoreboard
        case snapshot
    }
    private struct EventRefreshState {
        var lastObservedAt: Date?
        var lastChangedAt: Date?
        var lastSource: EventObservationSource?
        var lastAttemptAt: Date?
        var failureStreak = 0
        var nextDueAt: Date?
    }
    private var eventRefreshStates: [String: EventRefreshState] = [:]
    private var activeCacheKey: String?
    /// 跨查询、跨日期保留每场比赛首次确认完场的时间，避免切换赛事/日期后重新计时。
    private var finishObservations: [String: Date] = [:]

    /// 首页按日期保留的内存快照：切换回已请求过的日期时直接展示，避免重复请求。
    private struct MemorySnapshot {
        var matches: [FootballLiveMatch]
        var savedAt: Date
        var failedLeagueSlugs: Set<String>
        var retryNotBeforeByLeague: [String: Date]
        var datePartitionSuccessAt: [String: Date]
    }
    private var memorySnapshots: [String: MemorySnapshot] = [:]
    private var failedLeagueSlugs: Set<String> = []
    private var leagueFailureMessages: [String: String] = [:]
    private var leagueRetryNotBefore: [String: Date] = [:]
    private struct DatePartitionFailureState {
        var failureStreak: Int
        var message: String
        var retryNotBefore: Date
    }
    private var datePartitionFailures: [String: DatePartitionFailureState] = [:]
    /// Last successful scoreboard response per league + UTC date partition.
    private var datePartitionSuccessAt: [String: Date] = [:]
    private var datePartitionRefreshCounts: [UInt64: Int] = [:]
    private var persistedDatePartitionFailures: [String: FootballLiveDatePartitionFailureSnapshot] {
        datePartitionFailures.mapValues {
            FootballLiveDatePartitionFailureSnapshot(
                failureStreak: $0.failureStreak,
                message: $0.message,
                retryNotBefore: $0.retryNotBefore
            )
        }
    }

    private func restoreDatePartitionFailures(
        _ persisted: [String: FootballLiveDatePartitionFailureSnapshot],
        leagueSlugs: [String],
        date: Date?,
        isStale: Bool
    ) {
        guard let date else { return }
        let dateKeys = Set(ESPNFootballProvider.utcDaysCovering(localDate: date).map { Self.utcDatePartitionKey(for: $0) })
        for slug in leagueSlugs {
            for dateKey in dateKeys {
                datePartitionFailures[Self.datePartitionStateKey(leagueSlug: slug, utcDateKey: dateKey)] = nil
            }
        }
        for (key, value) in persisted {
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, leagueSlugs.contains(parts[0]), dateKeys.contains(parts[1]) else { continue }
            datePartitionFailures[key] = DatePartitionFailureState(
                failureStreak: value.failureStreak,
                message: value.message,
                retryNotBefore: value.retryNotBefore
            )
        }
        for slug in leagueSlugs {
            let failures = datePartitionFailures.filter { entry in
                guard entry.key.hasPrefix("\(slug)|") else { return false }
                let dateKey = String(entry.key.dropFirst(slug.count + 1))
                return dateKeys.contains(dateKey)
            }
            if isStale {
                let retryAt = Date()
                for dateKey in dateKeys {
                    let stateKey = Self.datePartitionStateKey(leagueSlug: slug, utcDateKey: dateKey)
                    guard datePartitionFailures[stateKey] == nil else { continue }
                    datePartitionFailures[stateKey] = DatePartitionFailureState(
                        failureStreak: 1,
                        message: "Cached schedule is stale; refresh required",
                        retryNotBefore: retryAt
                    )
                }
            }
            let currentFailures = datePartitionFailureStates(for: slug, localDate: date)
            if currentFailures.isEmpty {
                failedLeagueSlugs.remove(slug)
                leagueFailureMessages[slug] = nil
                leagueRetryNotBefore[slug] = nil
            } else {
                failedLeagueSlugs.insert(slug)
                leagueFailureMessages[slug] = currentFailures.values.map(\.message).sorted().joined(separator: "; ")
                leagueRetryNotBefore[slug] = currentFailures.values.map(\.retryNotBefore).max()
            }
        }
    }

    private func datePartitionFailureStates(
        for leagueSlug: String,
        localDate: Date?
    ) -> [String: DatePartitionFailureState] {
        let prefix = "\(leagueSlug)|"
        let selectedDateKeys = localDate.map {
            Set(ESPNFootballProvider.utcDaysCovering(localDate: $0).map {
                Self.utcDatePartitionKey(for: $0)
            })
        }
        return datePartitionFailures.filter { entry in
            guard entry.key.hasPrefix(prefix) else { return false }
            guard let selectedDateKeys else { return true }
            return selectedDateKeys.contains(String(entry.key.dropFirst(prefix.count)))
        }
    }

    private func mergeDatePartitionFailuresIntoLeagueSummary(
        leagueSlugs: [String],
        fetchedFailedLeagueSlugs: Set<String>,
        date: Date?
    ) {
        for slug in leagueSlugs {
            let failures = datePartitionFailureStates(for: slug, localDate: date)
            if failures.isEmpty {
                if !fetchedFailedLeagueSlugs.contains(slug) {
                    failedLeagueSlugs.remove(slug)
                    leagueFailureMessages[slug] = nil
                    leagueRetryNotBefore[slug] = nil
                }
                continue
            }
            failedLeagueSlugs.insert(slug)
            leagueFailureMessages[slug] = failures.values
                .map(\.message).sorted().joined(separator: "; ")
            leagueRetryNotBefore[slug] = failures.values.map(\.retryNotBefore).max()
        }
    }

    private func writeCacheSnapshot(
        matches: [FootballLiveMatch],
        cacheKey: String,
        ttl: TimeInterval,
        now: Date
    ) async {
        await cache.write(
            matches: matches,
            providerID: providerID,
            cacheKey: cacheKey,
            ttl: ttl,
            datePartitionFailures: persistedDatePartitionFailures,
            datePartitionSuccessAt: datePartitionSuccessAt,
            now: now
        )
    }

    private static func datePartitionStateKey(leagueSlug: String, utcDateKey: String) -> String {
        "\(leagueSlug)|\(utcDateKey)"
    }
    func failedDatePartitionsForScheduling(leagueSlugs: [String]) -> Set<String> {
        let prefixSet = Set(leagueSlugs)
        return Set(datePartitionFailures.keys.filter { key in
            guard let slug = key.split(separator: "|", maxSplits: 1).first.map(String.init) else { return false }
            return prefixSet.contains(slug)
        })
    }
    func retryNotBefore(leagueSlug: String, utcDateKey: String) -> Date? {
        if let exact = datePartitionFailures[Self.datePartitionStateKey(leagueSlug: leagueSlug, utcDateKey: utcDateKey)] {
            return exact.retryNotBefore
        }
        let hasDateFailures = datePartitionFailures.keys.contains { $0.hasPrefix("\(leagueSlug)|") }
        return hasDateFailures ? nil : leagueRetryNotBefore[leagueSlug]
    }
    func datePartitionFailureStreak(leagueSlug: String, utcDateKey: String) -> Int {
        datePartitionFailures[Self.datePartitionStateKey(leagueSlug: leagueSlug, utcDateKey: utcDateKey)]?.failureStreak ?? 0
    }


    var retryNotBefore: Date? { leagueRetryNotBefore.values.max() }
    var failedLeagueSlugsForScheduling: Set<String> { failedLeagueSlugs }
    var failedLiveSnapshotLeagueSlugs: Set<String> {
        let now = Date()
        return Set(matches.compactMap { match in
            guard let slug = match.leagueSlug else { return nil }
            let key = Self.liveSnapshotFailureKey(leagueSlug: slug, eventID: match.providerEventID)
            guard liveSnapshotFailures.contains(key),
                  let failedAt = liveSnapshotFailureAt[key],
                  Self.isSnapshotFailureVisible(failedAt: failedAt, now: now, lifetime: snapshotFailureVisibilityLifetime) else { return nil }
            return slug
        })
    }
    private static func liveSnapshotFailureKey(leagueSlug: String, eventID: String) -> String {
        "\(leagueSlug)#\(eventID)"
    }

    /// A complete league scoreboard supersedes every earlier event-level correction failure in that league.
    static func clearingSnapshotFailures(forLeagueSlug leagueSlug: String, from failures: Set<String>) -> Set<String> {
        let prefix = "\(leagueSlug)#"
        return Set(failures.filter { !$0.hasPrefix(prefix) })
    }

    private func clearSnapshotFailures(forLeagueSlug leagueSlug: String, successfulDateKeys: Set<String>? = nil) {
        // Clear only failures superseded by the successful league/date partitions.
        // Event retry streaks remain independent until that event progresses or succeeds.
        let prefix = "\(leagueSlug)#"
        func isSuperseded(_ key: String) -> Bool {
            guard key.hasPrefix(prefix) else { return false }
            guard let successfulDateKeys else { return true }
            if successfulDateKeys.contains("all") { return true }
            let eventID = String(key.dropFirst(prefix.count))
            guard let match = matches.first(where: {
                $0.leagueSlug == leagueSlug && $0.providerEventID == eventID
            }), let kickoff = match.kickoffAt else { return false }
            return successfulDateKeys.contains(Self.utcDatePartitionKey(for: kickoff))
        }
        liveSnapshotFailures = Set(liveSnapshotFailures.filter { !isSuperseded($0) })
        liveSnapshotFailureAt = liveSnapshotFailureAt.filter { !isSuperseded($0.key) }
    }

    static func isSnapshotFailureVisible(
        failedAt: Date,
        now: Date,
        lifetime: TimeInterval = 15 * 60
    ) -> Bool {
        now.timeIntervalSince(failedAt) < lifetime
    }

    static func snapshotFailureBackoff(for failureStreak: Int) -> TimeInterval {
        switch max(1, failureStreak) {
        case 1: return 120
        case 2: return 240
        case 3: return 480
        default: return 900
        }
    }

    /// Keep the compatibility flag as the aggregate of independently tracked failure scopes.
    /// Avoid redundant ObservableObject publications when parallel partition requests
    /// all enter/leave the same loading phase.
    private func setLoading(_ loading: Bool) {
        guard isLoading != loading else { return }
        isLoading = loading
    }

    private func updateFreshnessState() {
        let now = Date()
        let expiredFailureKeys = liveSnapshotFailureAt.compactMap { key, failedAt in
            !Self.isSnapshotFailureVisible(failedAt: failedAt, now: now, lifetime: snapshotFailureVisibilityLifetime) ? key : nil
        }
        for key in expiredFailureKeys {
            liveSnapshotFailureAt[key] = nil
            liveSnapshotFailures.remove(key)
        }
        scheduleStale = !failedLeagueSlugs.isEmpty
        liveSnapshotStale = !failedLiveSnapshotLeagueSlugs.isEmpty
        isStale = scheduleStale || liveSnapshotStale
        if !scheduleStale, !liveSnapshotStale, lastError?.contains("单场纠偏失败") == true {
            lastError = nil
        }
    }
    func retryNotBefore(for leagueSlug: String) -> Date? { leagueRetryNotBefore[leagueSlug] }
    init(service: ESPNFootballService = ESPNFootballService(), cache: FootballLiveCache = FootballLiveCache()) {
        self.service = service
        self.cache = cache
    }

    func load(leagueSlugs: [String], date: Date? = nil, forceRefresh: Bool = false, userInitiated: Bool = false) async {
        var seenSlugs = Set<String>()
        let slugs = leagueSlugs.filter { ESPNFootballProvider.isValidLeagueSlug($0) && seenSlugs.insert($0).inserted }
        guard !slugs.isEmpty else {
            generation &+= 1
            datePartitionRefreshCounts.removeAll()
            refreshTask?.cancel()
            refreshTask = nil
            refreshTaskCacheKey = nil
            refreshFollowUpRequested = false
            matches = []; matchUpdateRevisions.removeAll(); activeCacheKey = nil; lastReceivedAt = nil
            failedLeagueSlugs = []; leagueFailureMessages = [:]; leagueRetryNotBefore = [:]; liveSnapshotFailures.removeAll(); liveSnapshotFailureAt.removeAll(); lastError = nil; updateFreshnessState(); setLoading(false)
            return
        }
        let key = Self.makeCacheKey(slugs: slugs, date: date)

        // Coalesce overlapping refreshes for the same query. Repeated manual refreshes
        // request at most one follow-up after the current request finishes.
        if userInitiated {
            userLoadingCount += 1
            if !isUserLoading { isUserLoading = true }
        }
        defer {
            if userInitiated {
                userLoadingCount = max(0, userLoadingCount - 1)
                if userLoadingCount == 0, isUserLoading { isUserLoading = false }
            }
        }
        if activeCacheKey == key, refreshTaskCacheKey == key, let running = refreshTask {
            if forceRefresh { refreshFollowUpRequested = true }
            await running.value
            if refreshFollowUpRequested, !Task.isCancelled, activeCacheKey == key {
                refreshFollowUpRequested = false
                await load(leagueSlugs: slugs, date: date, forceRefresh: true)
            }
            return
        }

        generation &+= 1
        // All date-partition work from the previous query is now stale. Drop its
        // loading references; late completions are generation-guarded and cannot
        // decrement or clear the new query's loading state.
        datePartitionRefreshCounts.removeAll()
        let requestGeneration = generation
        let refreshID = UUID().uuidString
        activeRefreshID = refreshID
        let matchRevisionsAtRequestStart = matchUpdateRevisions
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskCacheKey = nil
        refreshFollowUpRequested = false
        initialBatchPublishTask?.cancel()
        initialBatchPublishTask = nil
        initialBatchPublicationKey = nil
        stagedInitialBatchMatches = nil
        let queryChanged = activeCacheKey != key
        activeCacheKey = key
        if queryChanged {
            if let snapshot = memorySnapshots[key] {
                matches = snapshot.matches
                lastReceivedAt = snapshot.savedAt
                failedLeagueSlugs = snapshot.failedLeagueSlugs
                leagueFailureMessages = [:]
                leagueRetryNotBefore = snapshot.retryNotBeforeByLeague
                datePartitionSuccessAt = snapshot.datePartitionSuccessAt
                updateFreshnessState()
            } else {
                matches = []; lastReceivedAt = nil; failedLeagueSlugs = []; leagueFailureMessages = [:]; leagueRetryNotBefore = [:]; datePartitionSuccessAt = [:]; updateFreshnessState()
            }
        }

        // 已请求过的日期直接使用内存快照：直播中的比分和进行时间仍需刷新，
        // 已完场等不再变化的赛程不再重复请求。
        if !forceRefresh, let snapshot = memorySnapshots[key], !snapshot.matches.isEmpty,
           Self.canServeFromMemory(snapshot, leagueSlugs: slugs, date: date) {
            matches = snapshot.matches
            lastReceivedAt = snapshot.savedAt
            updateFreshnessState()
            setLoading(false)
            lastError = nil
            return
        }

        if matches.isEmpty, let cached = await cache.read(providerID: providerID, cacheKey: key) {
            guard requestGeneration == generation else { return }
            matches = cached.matches
            lastReceivedAt = cached.savedAt
            let cachePartitionKeys = date.map { ESPNFootballProvider.utcDaysCovering(localDate: $0).map { Self.utcDatePartitionKey(for: $0) } } ?? ["all"]
            var restoredSuccessAt = cached.datePartitionSuccessAt ?? [:]
            if restoredSuccessAt.isEmpty {
                // Legacy caches had no per-partition freshness. Seed only leagues that
                // actually have cached fixtures; a league missing from this snapshot must
                // stay due instead of inheriting the whole cache's timestamp.
                let cachedLeagueSlugs = Set(cached.matches.compactMap(\.leagueSlug))
                for slug in slugs where cachedLeagueSlugs.contains(slug) {
                    for dateKey in cachePartitionKeys {
                        restoredSuccessAt[Self.datePartitionStateKey(leagueSlug: slug, utcDateKey: dateKey)] = cached.savedAt
                    }
                }
            }
            datePartitionSuccessAt = restoredSuccessAt
            failedLeagueSlugs = cached.isStale ? Set(slugs) : []
            restoreDatePartitionFailures(cached.datePartitionFailures, leagueSlugs: slugs, date: date, isStale: cached.isStale)
            updateFreshnessState()
            let diskSnapshot = MemorySnapshot(matches: cached.matches, savedAt: cached.savedAt,
                failedLeagueSlugs: failedLeagueSlugs, retryNotBeforeByLeague: leagueRetryNotBefore,
                datePartitionSuccessAt: datePartitionSuccessAt)
            if !forceRefresh, !cached.matches.isEmpty,
               !Self.shouldRevalidate(diskSnapshot, leagueSlugs: slugs, date: date, now: Date()) {
                // A cached snapshot is displayed immediately; only stale/active/failed partitions revalidate.
                storeMemorySnapshot(cached.matches, key: key, savedAt: cached.savedAt)
                setLoading(false)
                lastError = nil
                return
            }
        }

        // A restored snapshot is the serving dataset. Revalidate only the UTC date
        // partitions that are stale, active/near kickoff, or past their failure backoff.
        // The initial no-cache path below still loads the selected leagues as a batch.
        if !forceRefresh, date != nil,
           (!matches.isEmpty || hasKnownDatePartitions(leagueSlugs: slugs, date: date)) {
            let duePartitions = dueDatePartitions(leagueSlugs: slugs, date: date, now: Date())
            guard !duePartitions.isEmpty else {
                setLoading(false)
                return
            }
            setLoading(false)
            var offset = 0
            while offset < duePartitions.count, !Task.isCancelled {
                let end = min(offset + 3, duePartitions.count)
                let batch = Array(duePartitions[offset..<end])
                offset = end
                await withTaskGroup(of: Void.self) { group in
                    for (slug, utcDateKey) in batch {
                        group.addTask { [weak self] in
                            await self?.refreshDatePartition(
                                leagueSlug: slug,
                                utcDateKey: utcDateKey,
                                selectedLeagueSlugs: slugs,
                                date: date,
                                refreshID: refreshID
                            )
                        }
                    }
                    await group.waitForAll()
                }
            }
            return
        }

        setLoading(true)
        lastError = nil
        let batchInitialResults = matches.isEmpty
        if batchInitialResults {
            initialBatchPublicationKey = key
            stagedInitialBatchMatches = matches
            initialBatchPublishTask?.cancel()
            initialBatchPublishTask = nil
        }
        let service = self.service
        let task = Task { [weak self] in
            do {
                let fetched = try await service.fetchScoreboards(
                    leagueSlugs: slugs,
                    date: date,
                    refreshID: refreshID,
                    onLeagueResult: { [weak self] slug, result, failure in
                        await self?.applyLeagueRefreshAndPersist(
                            result,
                            failure: failure,
                            leagueSlug: slug,
                            key: key,
                            requestGeneration: requestGeneration,
                            date: date,
                            refreshID: refreshID,
                            revisionsAtRequestStart: matchRevisionsAtRequestStart,
                            batchInitialPublication: batchInitialResults
                        )
                    }
                )
                try Task.checkCancellation()
                guard let self, self.generation == requestGeneration, self.activeCacheKey == key else { return }
                // Each league callback has already applied its complete or successful
                // UTC-date partitions. Do not re-apply the aggregate batch here: doing so
                // would reintroduce old fixtures from a failed date into a successful date.
                let now = Date()
                if batchInitialResults {
                    self.finishInitialBatchPublication(key: key, requestGeneration: requestGeneration)
                }
                self.lastReceivedAt = now
                self.failedLeagueSlugs = fetched.failedLeagueSlugs
                self.leagueFailureMessages = fetched.failureMessages
                self.leagueRetryNotBefore = self.leagueRetryNotBefore.filter { fetched.failedLeagueSlugs.contains($0.key) }
                self.mergeDatePartitionFailuresIntoLeagueSummary(
                    leagueSlugs: slugs,
                    fetchedFailedLeagueSlugs: fetched.failedLeagueSlugs,
                    date: date
                )
                self.updateFreshnessState()
                self.lastError = self.leagueFailureMessages.isEmpty ? nil : self.leagueFailureMessages
                    .sorted { $0.key < $1.key }
                    .map { "\($0.key): \($0.value)" }
                    .joined(separator: "; ")
                self.setLoading(false)
                self.refreshTask = nil
                self.refreshTaskCacheKey = nil
                self.storeMemorySnapshot(self.matches, key: key, savedAt: now, failedLeagueSlugs: self.failedLeagueSlugs, retryNotBeforeByLeague: self.leagueRetryNotBefore)
                await self.writeCacheSnapshot(matches: self.matches, cacheKey: key,
                                               ttl: Self.cacheTTL(for: self.matches), now: now)
            } catch is CancellationError {
                if let self, batchInitialResults, self.generation == requestGeneration, self.activeCacheKey == key {
                    self.finishInitialBatchPublication(key: key, requestGeneration: requestGeneration)
                }
                // Superseded request.
            } catch {
                guard let self, self.generation == requestGeneration else { return }
                if batchInitialResults {
                    self.finishInitialBatchPublication(key: key, requestGeneration: requestGeneration)
                }
                let failureMessage = String(describing: error)
                if self.lastError == nil { self.lastError = failureMessage }
                self.failedLeagueSlugs.formUnion(slugs)
                let failedDateKeys = Self.expandedFailedDateKeys(
                    failedDateKeys: ["all"], successfulDateKeys: [],
                    isComplete: false, localDate: date
                )
                let failedAt = Date()
                for slug in slugs {
                    self.leagueFailureMessages[slug] = failureMessage
                    for dateKey in failedDateKeys {
                        let stateKey = Self.datePartitionStateKey(leagueSlug: slug, utcDateKey: dateKey)
                        let streak = (self.datePartitionFailures[stateKey]?.failureStreak ?? 0) + 1
                        self.datePartitionFailures[stateKey] = DatePartitionFailureState(
                            failureStreak: streak,
                            message: failureMessage,
                            retryNotBefore: failedAt.addingTimeInterval(Self.datePartitionBackoff(for: streak))
                        )
                    }
                    let failures = self.datePartitionFailureStates(for: slug, localDate: date)
                    self.leagueRetryNotBefore[slug] = failures.values.map(\.retryNotBefore).max()
                }
                self.updateFreshnessState()
                self.setLoading(false); self.refreshTask = nil; self.refreshTaskCacheKey = nil
                self.storeMemorySnapshot(self.matches, key: key, savedAt: failedAt, failedLeagueSlugs: self.failedLeagueSlugs, retryNotBeforeByLeague: self.leagueRetryNotBefore)
                await self.writeCacheSnapshot(matches: self.matches, cacheKey: key, ttl: Self.cacheTTL(for: self.matches), now: failedAt)
            }
        }
        refreshTask = task
        refreshTaskCacheKey = key
        await task.value
    }

    /// Refresh due league partitions without changing the active all-league query.
    func refreshLeaguePartitions(
        _ dueLeagueSlugs: [String],
        selectedLeagueSlugs: [String],
        date: Date? = nil
    ) async {
        var seen = Set<String>()
        let selected = selectedLeagueSlugs.filter {
            ESPNFootballProvider.isValidLeagueSlug($0) && seen.insert($0).inserted
        }
        let due = Array(Set(dueLeagueSlugs.filter { selected.contains($0) })).sorted()
        guard !due.isEmpty else { return }
        let key = Self.makeCacheKey(slugs: selected, date: date)
        guard activeCacheKey == key else {
            await load(leagueSlugs: selected, date: date)
            return
        }

        let requestGeneration = generation
        let refreshID = UUID().uuidString
        activeRefreshID = refreshID
        let revisionsAtRequestStart = matchUpdateRevisions
        setLoading(true)
        do {
            let fetched = try await service.fetchScoreboards(
                leagueSlugs: due,
                date: date,
                refreshID: refreshID,
                onLeagueResult: { [weak self] slug, result, failure in
                    await self?.applyLeagueRefreshAndPersist(
                        result,
                        failure: failure,
                        leagueSlug: slug,
                        key: key,
                        requestGeneration: requestGeneration,
                        date: date,
                        refreshID: refreshID,
                        revisionsAtRequestStart: revisionsAtRequestStart
                    )
                }
            )
            try Task.checkCancellation()
            guard generation == requestGeneration, activeCacheKey == key else { return }
            failedLeagueSlugs = failedLeagueSlugs.subtracting(due).union(fetched.failedLeagueSlugs)
            leagueFailureMessages = leagueFailureMessages.filter { !due.contains($0.key) }
            leagueFailureMessages.merge(fetched.failureMessages) { _, new in new }
            leagueRetryNotBefore = leagueRetryNotBefore.filter { failedLeagueSlugs.contains($0.key) }
            mergeDatePartitionFailuresIntoLeagueSummary(
                leagueSlugs: due,
                fetchedFailedLeagueSlugs: fetched.failedLeagueSlugs,
                date: date
            )
            updateFreshnessState()
            let partitionError = leagueFailureMessages
                .sorted { $0.key < $1.key }
                .map { "\($0.key): \($0.value)" }
                .joined(separator: "; ")
            lastError = !partitionError.isEmpty
                ? partitionError
                : (liveSnapshotStale ? "个别比赛单场纠偏失败，仍保留联赛 Scoreboard 数据。" : nil)
            let now = Date()
            lastReceivedAt = now
            setLoading(false)
            storeMemorySnapshot(
                matches, key: key, savedAt: now,
                failedLeagueSlugs: failedLeagueSlugs,
                retryNotBeforeByLeague: leagueRetryNotBefore
            )
            await writeCacheSnapshot(
                matches: matches, cacheKey: key,
                ttl: Self.cacheTTL(for: matches), now: now
            )
        } catch is CancellationError {
            // A newer query may already own the loading indicator. A cancelled older
            // partition refresh must not clear the newer request's state.
            guard generation == requestGeneration, activeCacheKey == key else { return }
            setLoading(false)
        } catch {
            guard generation == requestGeneration, activeCacheKey == key else { return }
            let failureMessage = String(describing: error)
            let failedDateKeys = Self.expandedFailedDateKeys(
                failedDateKeys: ["all"], successfulDateKeys: [],
                isComplete: false, localDate: date
            )
            let failedAt = Date()
            for slug in due {
                failedLeagueSlugs.insert(slug)
                leagueFailureMessages[slug] = failureMessage
                for dateKey in failedDateKeys {
                    let stateKey = Self.datePartitionStateKey(leagueSlug: slug, utcDateKey: dateKey)
                    let streak = (datePartitionFailures[stateKey]?.failureStreak ?? 0) + 1
                    datePartitionFailures[stateKey] = DatePartitionFailureState(
                        failureStreak: streak,
                        message: failureMessage,
                        retryNotBefore: failedAt.addingTimeInterval(Self.datePartitionBackoff(for: streak))
                    )
                }
                let failures = datePartitionFailureStates(for: slug, localDate: date)
                leagueRetryNotBefore[slug] = failures.values.map(\.retryNotBefore).max()
            }
            updateFreshnessState()
            lastError = leagueFailureMessages.values.sorted().joined(separator: "; ")
            setLoading(false)
            // Keep the last confirmed data available across view changes and app
            // restarts even when the partition request fails before callbacks arrive.
            let now = Date()
            storeMemorySnapshot(
                matches, key: key, savedAt: now,
                failedLeagueSlugs: failedLeagueSlugs,
                retryNotBeforeByLeague: leagueRetryNotBefore
            )
            await writeCacheSnapshot(matches: matches, cacheKey: key, ttl: Self.cacheTTL(for: matches), now: now)
        }
    }

    /// Refresh one UTC date partition. Only that league/date slice is replaced on success;
    /// failures retain the previous slice and update only that partition's retry state.
    func refreshDatePartition(leagueSlug: String, utcDateKey: String, selectedLeagueSlugs: [String], date: Date? = nil, refreshID: String = UUID().uuidString) async {
        guard ESPNFootballProvider.isValidLeagueSlug(leagueSlug),
              selectedLeagueSlugs.contains(leagueSlug),
              utcDateKey.count == 8,
              utcDateKey.allSatisfy({ $0.isNumber }) else { return }
        let key = Self.makeCacheKey(slugs: selectedLeagueSlugs, date: date)
        guard activeCacheKey == key else { return }
        let requestKey = Self.datePartitionStateKey(leagueSlug: leagueSlug, utcDateKey: utcDateKey)
        let revisionsAtStart = matchUpdateRevisions
        let requestGeneration = generation
        setLoading(true)
        datePartitionRefreshCounts[requestGeneration, default: 0] += 1
        defer {
            let remaining = max(0, (datePartitionRefreshCounts[requestGeneration] ?? 1) - 1)
            if remaining == 0 {
                datePartitionRefreshCounts[requestGeneration] = nil
                if generation == requestGeneration, activeCacheKey == key {
                    // Only the final date request in the current generation clears loading.
                    setLoading(false)
                }
            } else {
                datePartitionRefreshCounts[requestGeneration] = remaining
            }
        }
        do {
            let result = try await service.fetchScoreboardPartition(leagueSlug: leagueSlug, utcDateKey: utcDateKey, refreshID: refreshID)
            try Task.checkCancellation()
            guard generation == requestGeneration, activeCacheKey == key else { return }
            recordResponseMetadata(result.responseMetadata, leagueSlug: leagueSlug)
            guard result.isComplete, result.successfulDateKeys.contains(utcDateKey) else {
                let old = datePartitionFailures[requestKey]?.failureStreak ?? 0
                let streak = old + 1
                let delay = Self.datePartitionBackoff(for: streak)
                let retryAt = max(
                    Date().addingTimeInterval(delay),
                    result.retryNotBeforeByDateKey[utcDateKey] ?? result.retryNotBefore ?? .distantPast
                )
                datePartitionFailures[requestKey] = DatePartitionFailureState(
                    failureStreak: streak,
                    message: result.failureMessagesByDateKey[utcDateKey] ?? result.failureMessage ?? "UTC date \(utcDateKey) refresh incomplete",
                    retryNotBefore: retryAt
                )
                failedLeagueSlugs.insert(leagueSlug)
                let leagueFailures = datePartitionFailureStates(for: leagueSlug, localDate: date)
                leagueFailureMessages[leagueSlug] = leagueFailures.values.map(\.message).sorted().joined(separator: "; ")
                leagueRetryNotBefore[leagueSlug] = leagueFailures.values.map(\.retryNotBefore).max()
                updateFreshnessState()

                lastError = leagueFailureMessages[leagueSlug]
                let failedAt = Date()
                storeMemorySnapshot(matches, key: key, savedAt: failedAt, failedLeagueSlugs: failedLeagueSlugs, retryNotBeforeByLeague: leagueRetryNotBefore)
                await writeCacheSnapshot(matches: matches, cacheKey: key, ttl: Self.cacheTTL(for: matches), now: failedAt)
                return
            }
            let incoming = result.matches.filter { $0.leagueSlug == leagueSlug }
            let preserved = Self.preservingNewerFixtureUpdates(
                incoming, current: matches,
                revisionsAtRequestStart: revisionsAtStart,
                revisionsNow: matchUpdateRevisions
            )
            // Apply the same stale-response guard used by whole-league refreshes.
            // Partition requests may overlap or return from a lagging ESPN cache;
            // a lower state/period/clock must never roll back the visible fixture.
            let accepted = preserved.compactMap { candidate -> FootballLiveMatch? in
                guard let current = matches.first(where: { $0.id == candidate.id }) else {
                    return candidate
                }
                guard !Self.isStale(
                    state: candidate.state,
                    periodNumber: candidate.periodNumber,
                    elapsedSeconds: candidate.elapsedSeconds,
                    receivedAt: candidate.receivedAt,
                    against: current
                ) else {
                    return current
                }
                return current.mergingScoreboardUpdate(candidate)
            }
            let previous = matches
            let previousPartition = previous.filter {
                $0.leagueSlug == leagueSlug && $0.kickoffAt.map { Self.utcDatePartitionKey(for: $0) } == utcDateKey
            }
            let previousByID = Dictionary(uniqueKeysWithValues: previousPartition.map { ($0.id, $0) })
            let acceptedIDs = Set(accepted.map(\.id))
            let addedCount = accepted.filter { previousByID[$0.id] == nil }.count
            let updatedCount = accepted.filter { old in
                guard let prior = previousByID[old.id] else { return false }
                return prior.homeScore != old.homeScore || prior.awayScore != old.awayScore ||
                    prior.state != old.state || prior.periodNumber != old.periodNumber ||
                    prior.elapsedSeconds != old.elapsedSeconds || prior.displayClock != old.displayClock
            }.count
            let removedCount = previousPartition.filter { !acceptedIDs.contains($0.id) }.count
            let merged = Self.mergingLeagueDatePartitions(
                accepted: accepted, current: matches, leagueSlug: leagueSlug,
                successfulDateKeys: [utcDateKey], replaceWholeLeague: false
            )
            let diagnosticRefreshID = result.responseMetadata.compactMap(\.refreshID).first ?? refreshID
            print("[FootballLive][Store] refreshID=\(diagnosticRefreshID) league=\(leagueSlug) utcDate=\(utcDateKey) added=\(addedCount) updated=\(updatedCount) removed=\(removedCount) total=\(accepted.count)")
            matches = Self.recordingFinishObservation(merged, previous: previous, known: finishObservations)
                .sorted(by: Self.isOrderedBefore)
            recordLiveProgressObservations(incoming: accepted, previous: previous)
            for updated in matches { recordFinishObservation(updated) }
            datePartitionFailures[requestKey] = nil
            datePartitionSuccessAt[requestKey] = Date()
            let remainingFailures = datePartitionFailureStates(for: leagueSlug, localDate: date)
            if remainingFailures.isEmpty {
                failedLeagueSlugs.remove(leagueSlug)
                leagueFailureMessages[leagueSlug] = nil
                leagueRetryNotBefore[leagueSlug] = nil
            } else {
                failedLeagueSlugs.insert(leagueSlug)
                leagueFailureMessages[leagueSlug] = remainingFailures.values.map(\.message).sorted().joined(separator: "; ")
                leagueRetryNotBefore[leagueSlug] = remainingFailures.values.map(\.retryNotBefore).max()
            }
            clearSnapshotFailures(forLeagueSlug: leagueSlug, successfulDateKeys: [utcDateKey])
            updateFreshnessState()
            lastReceivedAt = Date()

            lastError = failedLeagueSlugs.isEmpty ? nil : leagueFailureMessages.values.sorted().joined(separator: "; ")
            storeMemorySnapshot(matches, key: key, savedAt: Date(), failedLeagueSlugs: failedLeagueSlugs, retryNotBeforeByLeague: leagueRetryNotBefore)
            await writeCacheSnapshot(matches: matches, cacheKey: key,
                                       ttl: Self.cacheTTL(for: matches), now: Date())
        } catch is CancellationError {
            guard generation == requestGeneration, activeCacheKey == key else { return }

        } catch {
            guard generation == requestGeneration, activeCacheKey == key else { return }
            let old = datePartitionFailures[requestKey]?.failureStreak ?? 0
            let streak = old + 1
            let retryAt = Date().addingTimeInterval(Self.datePartitionBackoff(for: streak))
            datePartitionFailures[requestKey] = DatePartitionFailureState(
                failureStreak: streak, message: String(describing: error), retryNotBefore: retryAt
            )
            failedLeagueSlugs.insert(leagueSlug)
            let leagueFailures = datePartitionFailureStates(for: leagueSlug, localDate: date)
            leagueFailureMessages[leagueSlug] = leagueFailures.values.map(\.message).sorted().joined(separator: "; ")
            leagueRetryNotBefore[leagueSlug] = leagueFailures.values.map(\.retryNotBefore).max()
            updateFreshnessState()

            lastError = leagueFailureMessages[leagueSlug]
            let failedAt = Date()
            storeMemorySnapshot(matches, key: key, savedAt: failedAt, failedLeagueSlugs: failedLeagueSlugs, retryNotBeforeByLeague: leagueRetryNotBefore)
            await writeCacheSnapshot(matches: matches, cacheKey: key, ttl: Self.cacheTTL(for: matches), now: failedAt)
        }
    }

    static func shouldReplaceWholeLeague(successfulDateKeys: Set<String>) -> Bool {
        successfulDateKeys.contains("all")
    }

    static func expandedFailedDateKeys(
        failedDateKeys: Set<String>,
        successfulDateKeys: Set<String>,
        isComplete: Bool,
        localDate: Date?,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> Set<String> {
        guard !isComplete, !successfulDateKeys.contains("all") else { return [] }
        if failedDateKeys.contains("all") || failedDateKeys.isEmpty {
            guard let localDate else { return [] }
            let localDateKeys = Set(
                ESPNFootballProvider.utcDaysCovering(localDate: localDate, timeZone: timeZone).map {
                    Self.utcDatePartitionKey(for: $0)
                }
            )
            return localDateKeys.subtracting(successfulDateKeys)
        }
        return failedDateKeys.subtracting(successfulDateKeys)
    }

    static func datePartitionBackoff(for failureStreak: Int) -> TimeInterval {
        switch max(1, failureStreak) {
        case 1: return 30
        case 2: return 60
        case 3: return 120
        case 4: return 240
        default: return 300
        }
    }

    static func responseDatePartitionKey(leagueSlug: String, requestLabel: String?) -> String? {
        guard let requestLabel else { return nil }
        let prefix = "scoreboard:\(leagueSlug):"
        guard requestLabel.hasPrefix(prefix) else { return nil }
        let dateKey = String(requestLabel.dropFirst(prefix.count))
        guard dateKey.count == 8, dateKey.allSatisfy(\.isNumber) else { return nil }
        return "\(leagueSlug)|\(dateKey)"
    }

    private func recordResponseMetadata(_ metadata: [ESPNResponseMetadata], leagueSlug: String) {
        guard !metadata.isEmpty else { return }
        var history = Array((responseMetadataByLeague[leagueSlug] ?? []).suffix(50))
        for item in metadata where !history.contains(item) {
            history.append(item)
        }
        let boundedHistory = Array(history.suffix(50))
        responseMetadataByLeague[leagueSlug] = boundedHistory

        let durations = boundedHistory.compactMap(\.durationMilliseconds).sorted()
        let refreshIDs = Set(metadata.compactMap(\.refreshID)).sorted()
        if !durations.isEmpty {
            let p50 = durations[max(0, Int(ceil(Double(durations.count) * 0.50)) - 1)]
            let p95 = durations[max(0, Int(ceil(Double(durations.count) * 0.95)) - 1)]
            let cached = boundedHistory.filter(\.isLikelyCached).count
            print("[FootballLive][Diagnostics] league=\(leagueSlug) refreshIDs=\(refreshIDs.joined(separator: ",")) samples=\(durations.count) p50Ms=\(p50) p95Ms=\(p95) cacheBacked=\(cached)")
        }

        for item in metadata {
            guard let partitionKey = Self.responseDatePartitionKey(
                leagueSlug: leagueSlug, requestLabel: item.requestLabel
            ) else { continue }
            var partitionHistory = Array((responseMetadataByDatePartition[partitionKey] ?? []).suffix(50))
            if !partitionHistory.contains(item) { partitionHistory.append(item) }
            let boundedPartitionHistory = Array(partitionHistory.suffix(50))
            responseMetadataByDatePartition[partitionKey] = boundedPartitionHistory
            let partitionDurations = boundedPartitionHistory.compactMap(\.durationMilliseconds).sorted()
            guard !partitionDurations.isEmpty else { continue }
            let p50 = partitionDurations[max(0, Int(ceil(Double(partitionDurations.count) * 0.50)) - 1)]
            let p95 = partitionDurations[max(0, Int(ceil(Double(partitionDurations.count) * 0.95)) - 1)]
            let cacheBacked = boundedPartitionHistory.filter(\.isLikelyCached).count
            print("[FootballLive][Diagnostics] partition=\(partitionKey) refreshID=\(item.refreshID ?? "unknown") samples=\(partitionDurations.count) p50Ms=\(p50) p95Ms=\(p95) cacheBacked=\(cacheBacked)")
        }
    }

    /// Publish a league partition immediately when its request completes. Other
    /// leagues remain visible and are replaced independently; a slow league can no
    /// longer hold successful league scoreboards behind the whole-batch barrier.
    private func applyLeagueRefresh(
        _ result: FootballLeagueScoreboardResult?,
        failure: String?,
        leagueSlug: String,
        key: String,
        requestGeneration: UInt64,
        date: Date?,
        refreshID: String,
        revisionsAtRequestStart: [String: UInt64]
    ) {
        guard generation == requestGeneration, activeCacheKey == key else { return }

        if let result { recordResponseMetadata(result.responseMetadata, leagueSlug: leagueSlug) }

        guard let result else {
            let message = failure ?? "Scoreboard response incomplete"
            // Cancellation is a control-flow outcome, not a provider failure.
            // Keep the existing partition snapshot and its retry metadata untouched.
            guard message != "cancelled" else { return }
            print("[FootballLive][Store] refreshID=\(refreshID) league=\(leagueSlug) failed=\(message)")
            if message != "cancelled", let date {
                let dateKeys = ESPNFootballProvider.utcDaysCovering(localDate: date).map { Self.utcDatePartitionKey(for: $0) }
                for dateKey in dateKeys {
                    let stateKey = Self.datePartitionStateKey(leagueSlug: leagueSlug, utcDateKey: dateKey)
                    let streak = (datePartitionFailures[stateKey]?.failureStreak ?? 0) + 1
                    datePartitionFailures[stateKey] = DatePartitionFailureState(
                        failureStreak: streak,
                        message: message,
                        retryNotBefore: Date().addingTimeInterval(Self.datePartitionBackoff(for: streak))
                    )
                }
                let failures = datePartitionFailureStates(for: leagueSlug, localDate: date)
                leagueRetryNotBefore[leagueSlug] = failures.values.map(\.retryNotBefore).max()
            } else {
                leagueRetryNotBefore[leagueSlug] = nil
            }
            failedLeagueSlugs.insert(leagueSlug)
            leagueFailureMessages[leagueSlug] = message
            updateFreshnessState()
            lastError = leagueFailureMessages
                .sorted { $0.key < $1.key }
                .map { "\($0.key): \($0.value)" }
                .joined(separator: "; ")
            return
        }

        for dateKey in result.successfulDateKeys {
            let stateKey = Self.datePartitionStateKey(leagueSlug: leagueSlug, utcDateKey: dateKey)
            datePartitionFailures[stateKey] = nil
            datePartitionSuccessAt[stateKey] = Date()
        }
        let failedDateKeysToRecord = Self.expandedFailedDateKeys(
            failedDateKeys: result.failedDateKeys,
            successfulDateKeys: result.successfulDateKeys,
            isComplete: result.isComplete,
            localDate: date
        )
        for dateKey in failedDateKeysToRecord where dateKey != "all" {
            let stateKey = Self.datePartitionStateKey(leagueSlug: leagueSlug, utcDateKey: dateKey)
            let streak = (datePartitionFailures[stateKey]?.failureStreak ?? 0) + 1
            datePartitionFailures[stateKey] = DatePartitionFailureState(
                failureStreak: streak,
                message: result.failureMessagesByDateKey[dateKey] ?? result.failureMessage ?? "UTC date \(dateKey) refresh incomplete",
                retryNotBefore: max(
                    Date().addingTimeInterval(Self.datePartitionBackoff(for: streak)),
                    result.retryNotBeforeByDateKey[dateKey] ?? result.retryNotBefore ?? .distantPast
                )
            )
        }
        if Self.shouldReplaceWholeLeague(successfulDateKeys: result.successfulDateKeys) {
            datePartitionFailures = datePartitionFailures.filter { !$0.key.hasPrefix("\(leagueSlug)|") }
        }

        let replacesWholeLeague = Self.shouldReplaceWholeLeague(successfulDateKeys: result.successfulDateKeys)
        guard replacesWholeLeague || !result.successfulDateKeys.isEmpty else {
            failedLeagueSlugs.insert(leagueSlug)
            leagueFailureMessages[leagueSlug] = result.failureMessage ?? failure ?? "Scoreboard response incomplete"
            leagueRetryNotBefore[leagueSlug] = result.retryNotBefore
            updateFreshnessState()
            lastError = leagueFailureMessages
                .sorted { $0.key < $1.key }
                .map { "\($0.key): \($0.value)" }
                .joined(separator: "; ")
            return
        }

        let workingMatches = stagedInitialBatchMatches ?? matches
        let incoming = result.matches.filter { $0.leagueSlug == leagueSlug }
        let preserved = Self.preservingNewerFixtureUpdates(
            incoming,
            current: workingMatches,
            revisionsAtRequestStart: revisionsAtRequestStart,
            revisionsNow: matchUpdateRevisions
        )
        let accepted = preserved.compactMap { candidate -> FootballLiveMatch? in
            guard candidate.leagueSlug == leagueSlug else { return nil }
            guard let current = workingMatches.first(where: { $0.id == candidate.id }) else { return candidate }
            guard !Self.isStale(
                state: candidate.state,
                periodNumber: candidate.periodNumber,
                elapsedSeconds: candidate.elapsedSeconds,
                receivedAt: candidate.receivedAt,
                against: current
            ) else { return current }
            return current.mergingScoreboardUpdate(candidate)
        }

        // Only an unpartitioned all-date response replaces the whole league. A complete
        // local-day response still replaces only its successful UTC-date partitions.
        let previous = workingMatches
        let replacedPrevious = previous.filter { match in
            guard match.leagueSlug == leagueSlug else { return false }
            if replacesWholeLeague { return true }
            guard let kickoff = match.kickoffAt else { return false }
            return result.successfulDateKeys.contains(Self.utcDatePartitionKey(for: kickoff))
        }
        let previousByID = Dictionary(uniqueKeysWithValues: replacedPrevious.map { ($0.id, $0) })
        let acceptedIDs = Set(accepted.map(\.id))
        let addedCount = accepted.filter { previousByID[$0.id] == nil }.count
        let updatedCount = accepted.filter { candidate in
            guard let old = previousByID[candidate.id] else { return false }
            return old.homeScore != candidate.homeScore || old.awayScore != candidate.awayScore ||
                old.state != candidate.state || old.periodNumber != candidate.periodNumber ||
                old.elapsedSeconds != candidate.elapsedSeconds || old.displayClock != candidate.displayClock
        }.count
        let removedCount = replacedPrevious.filter { !acceptedIDs.contains($0.id) }.count
        let diagnosticRefreshID = result.responseMetadata.compactMap(\.refreshID).first ?? refreshID
        print("[FootballLive][Store] refreshID=\(diagnosticRefreshID) league=\(leagueSlug) dates=\(result.successfulDateKeys.sorted().joined(separator: ",")) added=\(addedCount) updated=\(updatedCount) removed=\(removedCount) total=\(accepted.count)")
        let merged = Self.mergingLeagueDatePartitions(
            accepted: accepted,
            current: workingMatches,
            leagueSlug: leagueSlug,
            successfulDateKeys: result.successfulDateKeys,
            replaceWholeLeague: replacesWholeLeague
        )
        let publishedCandidate = Self.recordingFinishObservation(
            merged,
            previous: previous,
            known: finishObservations
        ).sorted(by: Self.isOrderedBefore)
        if initialBatchPublicationKey == key {
            stagedInitialBatchMatches = publishedCandidate
        } else {
            matches = publishedCandidate
        }
        recordLiveProgressObservations(incoming: accepted, previous: previous)
        for updated in publishedCandidate { recordFinishObservation(updated) }
        let retainedIDs = Set(publishedCandidate.map(\.id))
        matchUpdateRevisions = matchUpdateRevisions.filter { retainedIDs.contains($0.key) }
        eventRefreshStates = eventRefreshStates.filter { id, state in
            retainedIDs.contains(id) &&
                (state.lastAttemptAt.map { Date().timeIntervalSince($0) < 4 * 3600 } ?? true)
        }

        let remainingDateFailures = datePartitionFailureStates(for: leagueSlug, localDate: date)
        let hasUnpartitionedFailure = date == nil && !result.isComplete && (result.failedDateKeys.contains("all") || result.failedDateKeys.isEmpty)
        if remainingDateFailures.isEmpty && !hasUnpartitionedFailure {
            failedLeagueSlugs.remove(leagueSlug)
            leagueFailureMessages[leagueSlug] = nil
            leagueRetryNotBefore[leagueSlug] = nil
        } else {
            failedLeagueSlugs.insert(leagueSlug)
            let remainingMessages = remainingDateFailures.values
                .map(\.message).sorted().joined(separator: "; ")
            leagueFailureMessages[leagueSlug] = remainingMessages.isEmpty
                ? (result.failureMessage ?? "部分 UTC 日期赛程刷新失败")
                : remainingMessages
            leagueRetryNotBefore[leagueSlug] = remainingDateFailures.values
                .map(\.retryNotBefore).max() ?? result.retryNotBefore
        }
        clearSnapshotFailures(
            forLeagueSlug: leagueSlug,
            successfulDateKeys: result.successfulDateKeys.contains("all") ? nil : result.successfulDateKeys
        )
        updateFreshnessState()
        let partitionError = leagueFailureMessages
            .sorted { $0.key < $1.key }
            .map { "\($0.key): \($0.value)" }
            .joined(separator: "; ")
        lastError = !partitionError.isEmpty
            ? partitionError
            : (liveSnapshotStale ? "个别比赛单场纠偏失败，仍保留联赛 Scoreboard 数据。" : nil)
        lastReceivedAt = Date()
    }

    /// 切换日期/联赛时同步换上内存快照，避免先闪出“暂无赛事”再异步加载。
    /// Apply each completed league result and persist its successful partitions immediately.
    /// This keeps confirmed data durable if a later league is cancelled or the user
    /// switches dates before the aggregate request finishes.
    private func applyLeagueRefreshAndPersist(
        _ result: FootballLeagueScoreboardResult?,
        failure: String?,
        leagueSlug: String,
        key: String,
        requestGeneration: UInt64,
        date: Date?,
        refreshID: String,
        revisionsAtRequestStart: [String: UInt64],
        batchInitialPublication: Bool = false
    ) async {
        applyLeagueRefresh(
            result,
            failure: failure,
            leagueSlug: leagueSlug,
            key: key,
            requestGeneration: requestGeneration,
            date: date,
            refreshID: refreshID,
            revisionsAtRequestStart: revisionsAtRequestStart
        )
        guard generation == requestGeneration, activeCacheKey == key else { return }
        if batchInitialPublication {
            scheduleInitialBatchPublication(key: key, requestGeneration: requestGeneration)
        }
        let now = Date()
        let snapshotMatches = stagedInitialBatchMatches ?? matches
        storeMemorySnapshot(
            snapshotMatches, key: key, savedAt: now,
            failedLeagueSlugs: failedLeagueSlugs,
            retryNotBeforeByLeague: leagueRetryNotBefore
        )
        await writeCacheSnapshot(
            matches: snapshotMatches, cacheKey: key,
            ttl: Self.cacheTTL(for: snapshotMatches), now: now
        )
    }

    private func scheduleInitialBatchPublication(key: String, requestGeneration: UInt64) {
        guard initialBatchPublicationKey == key else { return }
        // Start the 300ms window when the first successful partition is staged.
        // Later results must not push the deadline out into repeated partial publishes.
        guard initialBatchPublishTask == nil else { return }
        initialBatchPublishTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 300_000_000) } catch { return }
            guard let self, self.generation == requestGeneration,
                  self.activeCacheKey == key, self.initialBatchPublicationKey == key else { return }
            if let staged = self.stagedInitialBatchMatches { self.matches = staged }
            // After the fixed window, publish the remaining partitions incrementally
            // instead of holding them behind another 300ms debounce.
            self.stagedInitialBatchMatches = nil
            self.initialBatchPublicationKey = nil
            self.initialBatchPublishTask = nil
        }
    }

    private func finishInitialBatchPublication(key: String, requestGeneration: UInt64) {
        guard generation == requestGeneration, activeCacheKey == key,
              initialBatchPublicationKey == key else { return }
        initialBatchPublishTask?.cancel()
        initialBatchPublishTask = nil
        if let staged = stagedInitialBatchMatches { matches = staged }
        initialBatchPublicationKey = nil
        stagedInitialBatchMatches = nil
    }

    func activate(leagueSlugs: [String], date: Date? = nil) {
        var seenSlugs = Set<String>()
        let slugs = leagueSlugs.filter { ESPNFootballProvider.isValidLeagueSlug($0) && seenSlugs.insert($0).inserted }
        guard !slugs.isEmpty else { return }
        let key = Self.makeCacheKey(slugs: slugs, date: date)
        guard activeCacheKey != key else { return }

        // Switch the active query immediately so callbacks from the previous date
        // cannot publish into the newly selected screen while its snapshot is restored.
        activeCacheKey = key
        guard let snapshot = memorySnapshots[key] else {
            matches = []
            lastReceivedAt = nil
            failedLeagueSlugs = []
            leagueFailureMessages = [:]
            leagueRetryNotBefore = [:]
            datePartitionSuccessAt = [:]
            updateFreshnessState()
            setLoading(false)
            lastError = nil
            return
        }
        matches = snapshot.matches
        lastReceivedAt = snapshot.savedAt
        failedLeagueSlugs = snapshot.failedLeagueSlugs
        leagueFailureMessages = [:]
        leagueRetryNotBefore = snapshot.retryNotBeforeByLeague
        datePartitionSuccessAt = snapshot.datePartitionSuccessAt
        updateFreshnessState()
        setLoading(false)
        lastError = !failedLeagueSlugs.isEmpty ? "部分联赛上次刷新失败" : (liveSnapshotStale ? "个别比赛单场纠偏失败，仍保留联赛 Scoreboard 数据" : nil)
    }

    /// 写入内存快照，并对旧日期做上限淘汰，避免长时间使用后无限增长。
    private func storeMemorySnapshot(
        _ matches: [FootballLiveMatch],
        key: String,
        savedAt: Date,
        failedLeagueSlugs: Set<String> = [],
        retryNotBeforeByLeague: [String: Date] = [:]
    ) {
        memorySnapshots[key] = MemorySnapshot(
            matches: matches,
            savedAt: savedAt,
            failedLeagueSlugs: failedLeagueSlugs,
            retryNotBeforeByLeague: retryNotBeforeByLeague,
            datePartitionSuccessAt: datePartitionSuccessAt
        )
        let limit = 16
        guard memorySnapshots.count > limit else { return }
        let overflow = memorySnapshots.count - limit
        let staleKeys = memorySnapshots
            .sorted { $0.value.savedAt < $1.value.savedAt }
            .prefix(overflow)
            .map { $0.key }
        for staleKey in staleKeys {
            memorySnapshots[staleKey] = nil
        }
    }

    /// The task is registered before the first suspension, so simultaneous callers coalesce.
    func loadDetail(leagueSlug: String, eventID: String, forceRefresh: Bool = false) async {
        guard ESPNFootballProvider.isValidLeagueSlug(leagueSlug),
              ESPNFootballProvider.isValidEventID(eventID) else {
            detailState.detailErrors[eventID] = "Invalid match identifier"
            return
        }
        let detailFreshnessInterval: TimeInterval = 15 * 60
        if !forceRefresh,
           let existing = detailState.matchDetails[eventID],
           Date().timeIntervalSince(existing.receivedAt) < detailFreshnessInterval {
            return
        }
        if let existing = detailTasks[eventID] { await existing.value; return }

        detailState.detailLoadingIDs.insert(eventID)
        detailState.detailErrors[eventID] = nil
        let service = self.service
        let cache = self.cache
        let providerID = self.providerID
        let token = UUID()
        let task = Task { [weak self] in
            do {
                if !forceRefresh, let cached = await cache.readDetail(providerID: providerID, eventID: eventID) {
                    // 已被取消/替换的旧任务不得用磁盘缓存覆盖更新的详情。
                    try Task.checkCancellation()
                    guard self?.detailTaskTokens[eventID] == token else { throw CancellationError() }
                    self?.detailState.matchDetails[eventID] = cached.detail
                    if !cached.isStale {
                        if self?.detailTaskTokens[eventID] == token {
                            self?.detailState.detailLoadingIDs.remove(eventID)
                            self?.detailTasks[eventID] = nil
                            self?.detailTaskTokens[eventID] = nil
                        }
                        return
                    }
                }
                try Task.checkCancellation()
                let payload = try await service.fetchMatchDetail(leagueSlug: leagueSlug, eventID: eventID, refreshID: token.uuidString)
                try Task.checkCancellation()
                guard let self else { return }
                self.detailState.matchDetails[eventID] = payload.detail; self.detailState.detailErrors[eventID] = nil
                // 详情 summary 只负责详情内容；首页比分与状态由 scoreboard / 单场 scoreboard 接口维护。
                // 不允许详情请求与首页轮询并发写入同一份比分状态。
                await cache.writeDetail(payload.detail, ttl: detailFreshnessInterval, now: payload.detail.receivedAt)
            } catch is CancellationError {
                // Explicit cancellation or module shutdown.
            } catch {
                self?.detailState.detailErrors[eventID] = String(describing: error)
            }
            if self?.detailTaskTokens[eventID] == token {
                self?.detailState.detailLoadingIDs.remove(eventID)
                self?.detailTasks[eventID] = nil
                self?.detailTaskTokens[eventID] = nil
            }
        }
        detailTaskTokens[eventID] = token
        detailTasks[eventID] = task
        await task.value
    }

    /// Refresh only one fixture without replacing the match-center's selected league query.
    /// `force` 跳过“刚整批刷新过就直接复用”的短路，用于整批结果明显滞后时对单场硬查一次。
    func refreshMatch(leagueSlug: String, eventID: String, date: Date? = nil, force: Bool = false, refreshID: String = UUID().uuidString) async {
        guard ESPNFootballProvider.isValidLeagueSlug(leagueSlug), ESPNFootballProvider.isValidEventID(eventID) else { return }
        let requestGeneration = generation
        let requestCacheKey = activeCacheKey
        // Scope in-flight coalescing to the active query generation. A stale request
        // from the previous date/league must not suppress the current query's correction.
        let key = "\(leagueSlug)#\(eventID)#\(requestGeneration)"
        if let running = matchRefreshTasks[key] {
            await running.value
            guard generation == requestGeneration, activeCacheKey == requestCacheKey else { return }
            return
        }
        if !force, canReuseRecentBatch(for: eventID) { return }
        if let running = refreshTask {
            await running.value
            guard generation == requestGeneration, activeCacheKey == requestCacheKey else { return }
            if !force, canReuseRecentBatch(for: eventID) { return }
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.performRefreshMatch(
                leagueSlug: leagueSlug,
                eventID: eventID,
                refreshID: refreshID,
                requestGeneration: requestGeneration,
                requestCacheKey: requestCacheKey
            )
        }
        matchRefreshTasks[key] = task
        await task.value
        matchRefreshTasks[key] = nil
    }

    /// Scoreboard is the primary live-data path. This method is only a correction layer:
    /// probe kickoff fixtures that remain scheduled after the display grace window, and
    /// live fixtures whose scoreboard clock/score has stopped making meaningful progress.
    /// The shared ESPN transport limiter still caps all requests at three.
    func refreshLiveMatches(
        leagueSlugs: [String]? = nil,
        force: Bool = false,
        userInitiated: Bool = false,
        refreshID: String = UUID().uuidString
    ) async {
        if userInitiated {
            userLoadingCount += 1
            if !isUserLoading { isUserLoading = true }
        }
        defer {
            if userInitiated {
                userLoadingCount = max(0, userLoadingCount - 1)
                if userLoadingCount == 0, isUserLoading { isUserLoading = false }
            }
        }

        let now = Date()
        let selectedSlugs = leagueSlugs.map { Set($0) }
        let correctionCooldown: TimeInterval = 120
        let candidates = matches.filter { match in
            if let selectedSlugs, !selectedSlugs.contains(match.leagueSlug ?? "") { return false }

            let isKickoffMismatch: Bool
            if match.state == .scheduled, let kickoff = match.kickoffAt {
                let elapsed = now.timeIntervalSince(kickoff)
                // The home card switches to live at +30s. Only then probe a lagging
                // scoreboard fixture; do not snapshot every scheduled match in advance.
                isKickoffMismatch = elapsed >= 30 && elapsed <= 15 * 60
            } else {
                isKickoffMismatch = false
            }

            let eventState = eventRefreshStates[match.id] ?? EventRefreshState()
            let isStagnantLive: Bool
            if [.live, .halftime, .extraTime, .penalties].contains(match.state) {
                let lastProgress = eventState.lastChangedAt ?? match.receivedAt
                isStagnantLive = now.timeIntervalSince(lastProgress) >= correctionCooldown
            } else {
                isStagnantLive = false
            }

            guard isKickoffMismatch || isStagnantLive else { return false }
            guard (eventState.nextDueAt ?? .distantPast) <= now else { return false }
            return force || now.timeIntervalSince(eventState.lastAttemptAt ?? .distantPast) >= correctionCooldown
        }.sorted {
            let lhsAttempt = eventRefreshStates[$0.id]?.lastAttemptAt ?? .distantPast
            let rhsAttempt = eventRefreshStates[$1.id]?.lastAttemptAt ?? .distantPast
            if lhsAttempt != rhsAttempt { return lhsAttempt < rhsAttempt }
            // Deterministic tie-break prevents the same small subset being selected
            // repeatedly when many fixtures first become eligible together.
            return $0.id < $1.id
        }

        let passLimit = userInitiated ? 5 : 2
        let selectedCandidates = candidates.prefix(passLimit)
        guard !selectedCandidates.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for match in selectedCandidates {
                guard let slug = match.leagueSlug else { continue }
                var state = eventRefreshStates[match.id] ?? EventRefreshState()
                state.lastAttemptAt = now
                state.nextDueAt = now.addingTimeInterval(correctionCooldown)
                eventRefreshStates[match.id] = state
                group.addTask { [weak self] in
                    guard let self else { return }
                    await self.refreshMatch(
                        leagueSlug: slug,
                        eventID: match.providerEventID,
                        date: match.kickoffAt,
                        force: true,
                        refreshID: refreshID
                    )
                }
            }
            await group.waitForAll()
        }
        guard !Task.isCancelled else { return }

        let retainedIDs = Set(matches.map(\.id))
        eventRefreshStates = eventRefreshStates.filter { id, state in
            retainedIDs.contains(id) &&
                (state.lastAttemptAt.map { now.timeIntervalSince($0) < 4 * 3600 } ?? true)
        }
    }

    private func performRefreshMatch(leagueSlug: String, eventID: String, refreshID: String, requestGeneration: UInt64, requestCacheKey: String?) async {
        let failureKey = Self.liveSnapshotFailureKey(leagueSlug: leagueSlug, eventID: eventID)
        do {
            // 真正的单场接口：只拉这一场的轻量载荷（实测 ~7KB），不再整联赛 scoreboard 假装单场刷新。
            let snapshot = try await service.fetchMatchSnapshot(leagueSlug: leagueSlug, eventID: eventID, refreshID: refreshID)
            guard !Task.isCancelled, generation == requestGeneration, activeCacheKey == requestCacheKey else { return }
            liveSnapshotFailures.remove(failureKey)
            liveSnapshotFailureAt[failureKey] = nil
            // 只更新当前查询里正在展示的比赛，避免把其他日期/联赛的数据写进活动快照。
            // 旧响应保护在 applySnapshot 内统一处理，不在这里丢弃合法的详情页刷新。
            let previousMatch = matches.first { $0.leagueSlug == leagueSlug && $0.providerEventID == snapshot.providerEventID }
            let accepted = applySnapshot(snapshot, leagueSlug: leagueSlug)
            if let matchID = previousMatch?.id {
                var state = eventRefreshStates[matchID] ?? EventRefreshState()
                let isNewestObservation = snapshot.receivedAt >= (state.lastObservedAt ?? .distantPast)
                if isNewestObservation {
                    state.lastObservedAt = snapshot.receivedAt
                    state.lastSource = .snapshot
                }
                state.failureStreak = 0
                state.nextDueAt = Date().addingTimeInterval(120)
                if accepted,
                   let previousMatch,
                   snapshot.receivedAt >= previousMatch.receivedAt,
                   let updatedMatch = matches.first(where: { $0.id == matchID }),
                   Self.hasMeaningfulProgress(from: previousMatch, to: updatedMatch) {
                    state.lastChangedAt = snapshot.receivedAt
                }
                eventRefreshStates[matchID] = state
            }
            updateFreshnessState()
            if !isStale { lastError = nil }
            guard accepted else { return }

            // Keep every subscriber (home cards, match detail and player) on the same freshness
            // boundary after a single-fixture refresh. Persist the merged snapshot for the active query.
            let now = Date()
            lastReceivedAt = now
            updateFreshnessState()
            if let requestCacheKey = activeCacheKey {
                storeMemorySnapshot(matches, key: requestCacheKey, savedAt: now, failedLeagueSlugs: failedLeagueSlugs, retryNotBeforeByLeague: leagueRetryNotBefore)
                await writeCacheSnapshot(
                    matches: matches, cacheKey: requestCacheKey,
                    ttl: Self.cacheTTL(for: matches), now: now
                )
            }
        } catch is CancellationError {
            // Leave the last confirmed ESPN snapshot visible.
        } catch {
            guard generation == requestGeneration, activeCacheKey == requestCacheKey else { return }
            // Keep the last confirmed data, but report this event failure to the scheduler/UI.
            liveSnapshotFailures.insert(failureKey)
            liveSnapshotFailureAt[failureKey] = Date()
            if let match = matches.first(where: { $0.leagueSlug == leagueSlug && $0.providerEventID == eventID }) {
                var state = eventRefreshStates[match.id] ?? EventRefreshState()
                state.failureStreak += 1
                state.nextDueAt = Date().addingTimeInterval(Self.snapshotFailureBackoff(for: state.failureStreak))
                eventRefreshStates[match.id] = state
            }
            updateFreshnessState()
            lastError = "个别比赛单场纠偏失败，暂时保留上次有效数据。"
        }
    }

    /// 单场快照写入入口：单场接口与详情页 header 都走这里，保证两条通道的合并规则一致。
    /// 返回是否真正写入（比赛不在当前查询或响应已被判定陈旧时为 false）。
    @discardableResult
    private func applySnapshot(_ snapshot: FootballLiveMatchSnapshot, leagueSlug: String) -> Bool {
        guard let current = matches.first(where: { $0.leagueSlug == leagueSlug && $0.providerEventID == snapshot.providerEventID }) else { return false }
        return apply([current.applying(snapshot)], source: .single)
    }

    private enum UpdateSource {
        /// 整批 scoreboard：替换成功联赛分区，保留失败联赛旧数据及请求期间更新的单场结果。
        case batch
        /// 单场接口 / 详情页 header：只 upsert 这一场，并提升其版本号。
        case single
    }

    /// 统一写入口：整批刷新与单场刷新都通过这里落库。
    /// - `batch`: 只替换成功联赛分区，按请求开始时的版本快照保留更新的单场写入，
    ///   并挡掉状态/时钟回退的旧响应。
    /// - `single`: 只更新传入的场次，不触碰其他比赛与当前查询。
    /// 返回是否至少写入了一场（整批为 true）。
    @discardableResult
    private func apply(
        _ incoming: [FootballLiveMatch],
        source: UpdateSource,
        revisionsAtRequestStart: [String: UInt64] = [:],
        successfulLeagueSlugs: Set<String> = [],
        failedLeagueSlugs: Set<String> = []
    ) -> Bool {
        switch source {
        case .batch:
            let preserved = Self.preservingNewerFixtureUpdates(
                incoming,
                current: matches,
                revisionsAtRequestStart: revisionsAtRequestStart,
                revisionsNow: matchUpdateRevisions
            )
            // 被判定为陈旧的响应保留现有数据，而不是把这场比赛从列表里删掉。
            let accepted = preserved.map { candidate -> FootballLiveMatch in
                guard let current = match(id: candidate.id) else { return candidate }
                guard !Self.isStale(
                    state: candidate.state,
                    periodNumber: candidate.periodNumber,
                    elapsedSeconds: candidate.elapsedSeconds,
                    receivedAt: candidate.receivedAt,
                    against: current
                ) else { return current }
                return current.mergingScoreboardUpdate(candidate)
            }
            // Retain only the failed league partitions from the previous snapshot.
            // Successful leagues are authoritative even when their valid response is empty.
            // A single-event snapshot may have completed while the batch request was
            // in flight. It must win over the retained old copy even when that league
            // scoreboard subsequently failed.
            var mergedByID = Dictionary(
                Self.mergingFailedLeaguePartitions(
                    accepted: accepted,
                    current: matches,
                    failedLeagueSlugs: failedLeagueSlugs
                ).map { ($0.id, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
            // When called by a legacy/internal path without partition metadata, preserve
            // the previous whole-snapshot behavior rather than unexpectedly dropping data.
            for slug in successfulLeagueSlugs {
                clearSnapshotFailures(forLeagueSlug: slug)
            }
            if successfulLeagueSlugs.isEmpty && failedLeagueSlugs.isEmpty {
                for item in matches where mergedByID[item.id] == nil { mergedByID[item.id] = item }
            }
            let previousMatches = matches
            let merged = Self.recordingFinishObservation(Array(mergedByID.values), previous: previousMatches, known: finishObservations)
            matches = merged.sorted(by: Self.isOrderedBefore)
            recordLiveProgressObservations(incoming: incoming, previous: previousMatches)
            // Keep event-level cooldown state for retained fixtures, including delayed kickoff fixtures.
            let retainedMatchIDs = Set(matches.map(\.id))
            eventRefreshStates = eventRefreshStates.filter { id, state in
                retainedMatchIDs.contains(id) &&
                    (state.lastAttemptAt.map { Date().timeIntervalSince($0) < 4 * 3600 } ?? true)
            }
            for updated in merged { recordFinishObservation(updated) }
            let mergedIDs = Set(merged.map(\.id))
            matchUpdateRevisions = matchUpdateRevisions.filter { mergedIDs.contains($0.key) }
            updateFreshnessState()
            return true
        case .single:
            var written: [FootballLiveMatch] = []
            for candidate in incoming {
                guard let current = match(id: candidate.id),
                      !Self.isStale(
                          state: candidate.state,
                          periodNumber: candidate.periodNumber,
                          elapsedSeconds: candidate.elapsedSeconds,
                          receivedAt: candidate.receivedAt,
                          against: current
                      ),
                      let index = matches.firstIndex(where: { $0.id == candidate.id }) else { continue }
                let updated = Self.recordingFinishObservation([candidate], previous: [current], known: finishObservations).first ?? candidate
                matches[index] = updated
                matchUpdateRevisions[updated.id, default: 0] &+= 1
                written.append(updated)
            }
            for updated in written { recordFinishObservation(updated) }
            return !written.isEmpty
        }
    }

    private func recordFinishObservation(_ match: FootballLiveMatch) {
        switch match.state {
        case .finished: finishObservations[match.id] = match.finishedAt
        case .unknown: break
        default: finishObservations[match.id] = nil
        }
    }

    private static func isOrderedBefore(_ lhs: FootballLiveMatch, _ rhs: FootballLiveMatch) -> Bool {
        switch (lhs.kickoffAt, rhs.kickoffAt) {
        case let (a?, b?) where a != b: return a < b
        case (_?, nil): return true
        case (nil, _?): return false
        default: return lhs.id < rhs.id
        }
    }

    /// 旧响应保护：早发出、晚返回的响应不得把比分/状态写回旧值。
    /// 整批 scoreboard 与单场接口共用同一判定，防止详情页刚写入的新比分被滞后响应覆盖。
    static func isStale(
        state incomingState: FootballLiveMatchState,
        periodNumber incomingPeriodNumber: Int?,
        elapsedSeconds incomingClock: Int?,
        receivedAt: Date,
        against current: FootballLiveMatch
    ) -> Bool {
        // 未知状态通常代表响应字段缺失；不允许它覆盖任何已知状态。
        if incomingState == .unknown, current.state != .unknown { return true }
        // 已完场的比赛不允许回退到任何未结束状态。
        if current.state == .finished, incomingState != .finished { return true }
        // 进行中的比赛不允许被“未开始”回退（ESPN CDN 常见滞后批次）。
        if current.isLiveLike, incomingState == .scheduled { return true }

        let incomingIsLiveLike = [.live, .halftime, .extraTime, .penalties].contains(incomingState)
        // ESPN 的 period 编号在常规时间、加时和点球阶段递增。
        // 两边都有明确 period 时，以 period 为准识别跨状态回退；不依赖状态枚举排序，
        // 因为 halftime -> live 是正常的下半场开球。
        if current.isLiveLike, incomingIsLiveLike,
           let currentPeriod = current.periodNumber,
           let incomingPeriod = incomingPeriodNumber,
           incomingPeriod < currentPeriod {
            return true
        }
        // 某些响应缺少 period：仍保护明确的加时/点球阶段，避免回到常规时间。
        if current.state == .penalties,
           [.live, .halftime, .extraTime, .scheduled].contains(incomingState) {
            return true
        }
        if current.state == .extraTime,
           [.live, .halftime, .scheduled].contains(incomingState) {
            return true
        }

        // 同一比赛 period 内累计比赛时钟明显回退，说明是旧响应；允许 60s 的抖动。
        // period 已推进时钟可能重置，因此不跨 period 比较 elapsedSeconds。
        if incomingState == current.state,
           current.isLiveLike,
           let currentClock = current.elapsedSeconds,
           let incomingClock = incomingClock,
           incomingClock + 60 < currentClock { return true }
        // 状态没有推进且观测时间更早：后到的旧响应不能覆盖已写入的数据。
        if incomingState == current.state, receivedAt < current.receivedAt { return true }
        return false
    }

    func cancelPendingRefresh() {
        // Publish any already-confirmed cold-start partitions before invalidating the
        // generation. Otherwise a background transition can strand staged data until
        // another network callback happens to arrive.
        if let key = initialBatchPublicationKey {
            finishInitialBatchPublication(key: key, requestGeneration: generation)
        }
        generation &+= 1
        datePartitionRefreshCounts.removeAll()
        refreshTask?.cancel()
        refreshTask = nil
        refreshTaskCacheKey = nil
        refreshFollowUpRequested = false
        // Single-event correction uses coalesced unstructured tasks; cancelling the
        // scheduler parent alone does not propagate cancellation into those tasks.
        for task in matchRefreshTasks.values { task.cancel() }
        matchRefreshTasks.removeAll()
        setLoading(false)
    }

    func cancelDetail(eventID: String) {
        detailTasks[eventID]?.cancel()
        detailTasks[eventID] = nil
        detailTaskTokens[eventID] = nil
        detailState.detailLoadingIDs.remove(eventID)
    }

    func match(id: String) -> FootballLiveMatch? { matches.first { $0.id == id } }

    /// A detail screen observes only its own fixture instead of the entire Store.
    /// Weak storage avoids retaining observations after their detail view is dismissed.
    func matchObservation(for match: FootballLiveMatch) -> FootballLiveMatchObservation {
        let current = matches.first(where: { $0.id == match.id }) ?? match
        if let existing = matchObservations[match.id]?.value {
            existing.update(current)
            return existing
        }
        let observation = FootballLiveMatchObservation(match: current)
        matchObservations[match.id] = WeakFootballLiveMatchObservation(observation)
        return observation
    }

    private func synchronizeMatchObservations() {
        guard !matchObservations.isEmpty else { return }
        for match in matches {
            matchObservations[match.id]?.value?.update(match)
        }
        matchObservations = matchObservations.filter { $0.value.value != nil }
    }

    /// 最近一次整批刷新是否已能代表这场比赛的当前状态。
    /// 若这场仍处于“开球时间已过、接口却还是未开始”的滞后状态，则不能复用，必须单场补查。
    private func canReuseRecentBatch(for eventID: String) -> Bool {
        guard let receivedAt = lastReceivedAt,
              Date().timeIntervalSince(receivedAt) < FootballLiveScheduler.sharedScoreboardFreshness,
              let current = matches.first(where: { $0.providerEventID == eventID }) else { return false }
        return current.displayState() == current.state
    }

    /// 判断某个日期能否直接用内存快照展示而不发起请求。
    /// 直播中的比分与进行时间必须继续刷新；含未开始比赛的日期在有效期内直接复用。
    private func hasKnownDatePartitions(leagueSlugs: [String], date: Date?) -> Bool {
        guard let date else { return false }
        let dateKeys = ESPNFootballProvider.utcDaysCovering(localDate: date).map { Self.utcDatePartitionKey(for: $0) }
        return leagueSlugs.allSatisfy { slug in
            dateKeys.allSatisfy { dateKey in
                let key = Self.datePartitionStateKey(leagueSlug: slug, utcDateKey: dateKey)
                return datePartitionSuccessAt[key] != nil || datePartitionFailures[key] != nil
            }
        }
    }

    /// A partition is settled only when every known fixture is finished or cancelled.
    /// Postponed/suspended fixtures stay eligible for revalidation because they can be rescheduled.
    private static func isSettledPartition(_ matches: [FootballLiveMatch]) -> Bool {
        !matches.isEmpty && matches.allSatisfy {
            [FootballLiveMatchState.finished, .cancelled].contains($0.state)
        }
    }

    /// Select only partitions that are eligible for revalidation. Failed partitions
    /// respect their independent Retry-After/backoff deadline instead of retrying on every activation.
    private func dueDatePartitions(leagueSlugs: [String], date: Date?, now: Date) -> [(String, String)] {
        guard let date else { return [] }
        let dateKeys = ESPNFootballProvider.utcDaysCovering(localDate: date).map { Self.utcDatePartitionKey(for: $0) }
        var due: [(String, String)] = []
        for slug in leagueSlugs {
            for dateKey in dateKeys {
                let key = Self.datePartitionStateKey(leagueSlug: slug, utcDateKey: dateKey)
                if let failure = datePartitionFailures[key] {
                    if failure.retryNotBefore <= now { due.append((slug, dateKey)) }
                    continue
                }
                // A partition with no success record has never been loaded for this query.
                // Do not borrow another league's lastReceivedAt, or a newly enabled league
                // can be treated as fresh and skipped until the scheduler's slow interval.
                let lastSuccess = datePartitionSuccessAt[key]
                let partitionMatches = matches.filter {
                    $0.leagueSlug == slug && $0.kickoffAt.map { Self.utcDatePartitionKey(for: $0) } == dateKey
                }
                // A partition whose known fixtures are all finished/cancelled does not need
                // routine activation revalidation. Postponed/suspended fixtures remain eligible
                // because they can be rescheduled. Manual/force refresh bypasses this gate.
                if Self.isSettledPartition(partitionMatches) {
                    continue
                }
                let activeOrNearKickoff = partitionMatches.contains { match in
                    if [.live, .halftime, .extraTime, .penalties].contains(match.displayState(now: now)) { return true }
                    guard match.state == .scheduled, let kickoff = match.kickoffAt else { return false }
                    let untilKickoff = kickoff.timeIntervalSince(now)
                    return untilKickoff <= 15 * 60 && untilKickoff >= -15 * 60
                }
                let isStale = lastSuccess.map { now.timeIntervalSince($0) >= 60 } ?? true
                if isStale || activeOrNearKickoff {
                    due.append((slug, dateKey))
                }
            }
        }
        return due
    }

    /// Revalidate stale, active/live-window, or failed partitions while keeping the snapshot visible.
    private static func canServeFromMemory(_ snapshot: MemorySnapshot, leagueSlugs: [String], date: Date?) -> Bool {
        !shouldRevalidate(snapshot, leagueSlugs: leagueSlugs, date: date, now: Date())
    }

    private static func shouldRevalidate(_ snapshot: MemorySnapshot, leagueSlugs: [String], date: Date?, now: Date) -> Bool {
        guard snapshot.failedLeagueSlugs.isEmpty else { return true }
        let dateKeys = date.map { ESPNFootballProvider.utcDaysCovering(localDate: $0).map { utcDatePartitionKey(for: $0) } } ?? ["all"]
        for slug in leagueSlugs {
            for dateKey in dateKeys {
                let key = "\(slug)|\(dateKey)"
                // Missing per-partition success means this league/date was never loaded.
                // Revalidate it immediately instead of inheriting the whole snapshot's age.
                guard let successAt = snapshot.datePartitionSuccessAt[key] else { return true }
                if now.timeIntervalSince(successAt) >= 60 {
                    let partitionMatches = snapshot.matches.filter {
                        $0.leagueSlug == slug && $0.kickoffAt.map { utcDatePartitionKey(for: $0) } == dateKey
                    }
                    if isSettledPartition(partitionMatches) {
                        continue
                    }
                    return true
                }
            }
        }
        return snapshot.matches.contains { match in
            let state = match.displayState(now: now)
            if [.live, .halftime, .extraTime, .penalties].contains(state) { return true }
            guard match.state == .scheduled, let kickoff = match.kickoffAt else { return false }
            let untilKickoff = kickoff.timeIntervalSince(now)
            return untilKickoff <= 15 * 60 && untilKickoff >= -15 * 60
        }
    }

    static func utcDatePartitionKey(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d%02d%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Replace only successful UTC date partitions from a partial league response.
    /// Failed-date fixtures and undated fixtures remain visible until their partition succeeds.
    static func mergingLeagueDatePartitions(
        accepted: [FootballLiveMatch],
        current: [FootballLiveMatch],
        leagueSlug: String,
        successfulDateKeys: Set<String>,
        replaceWholeLeague: Bool
    ) -> [FootballLiveMatch] {
        let retained = current.filter { match in
            guard match.leagueSlug == leagueSlug else { return true }
            guard !replaceWholeLeague else { return false }
            guard let kickoff = match.kickoffAt else { return true }
            return !successfulDateKeys.contains(utcDatePartitionKey(for: kickoff))
        }
        let incoming = accepted.filter { match in
            guard match.leagueSlug == leagueSlug else { return false }
            guard !replaceWholeLeague else { return true }
            guard let kickoff = match.kickoffAt else { return false }
            return successfulDateKeys.contains(utcDatePartitionKey(for: kickoff))
        }
        return Array(
            Dictionary((retained + incoming).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest }).values
        )
    }

    static func matches(onLocalDate date: Date, from matches: [FootballLiveMatch], calendar: Calendar = .current) -> [FootballLiveMatch] {
        matches.filter { match in
            guard let kickoff = match.kickoffAt else { return true }
            return calendar.isDate(kickoff, inSameDayAs: date)
        }
    }

    /// Merge a full scoreboard response with fixture updates that completed after that request began.
    /// The revision snapshot is captured when load() starts; only newer single-fixture writes win.
    /// Keep the last confirmed snapshot only for leagues whose latest fetch failed.
    /// Old entries from successful leagues are intentionally omitted, including valid empty feeds.
    static func preservingFailedLeaguePartitions(
        _ current: [FootballLiveMatch],
        failedLeagueSlugs: Set<String>
    ) -> [FootballLiveMatch] {
        current.filter { match in
            guard let slug = match.leagueSlug else { return false }
            return failedLeagueSlugs.contains(slug)
        }
    }

    /// Merge accepted batch/single updates over the retained snapshots of failed leagues.
    /// Accepted updates intentionally come last so a newer single-event correction is not
    /// overwritten by the older league snapshot retained after a partial failure.
    static func mergingFailedLeaguePartitions(
        accepted: [FootballLiveMatch],
        current: [FootballLiveMatch],
        failedLeagueSlugs: Set<String>
    ) -> [FootballLiveMatch] {
        let retained = preservingFailedLeaguePartitions(current, failedLeagueSlugs: failedLeagueSlugs)
        return Array(
            Dictionary((retained + accepted).map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest }).values
        )
    }

    static func preservingNewerFixtureUpdates(
        _ fetched: [FootballLiveMatch],
        current: [FootballLiveMatch],
        revisionsAtRequestStart: [String: UInt64],
        revisionsNow: [String: UInt64]
    ) -> [FootballLiveMatch] {
        var result = Dictionary(fetched.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let currentByID = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for (id, revision) in revisionsNow where revision > revisionsAtRequestStart[id, default: 0] {
            if let newerMatch = currentByID[id] { result[id] = newerMatch }
        }
        return result.values.sorted { $0.id < $1.id }
    }

    static func hasMeaningfulProgress(from current: FootballLiveMatch, to incoming: FootballLiveMatch) -> Bool {
        current.state != incoming.state ||
        current.kickoffAt != incoming.kickoffAt ||
        current.homeScore != incoming.homeScore ||
        current.awayScore != incoming.awayScore ||
        current.periodNumber != incoming.periodNumber ||
        current.period != incoming.period ||
        current.elapsedSeconds != incoming.elapsedSeconds ||
        current.displayClock != incoming.displayClock
    }

    private func recordLiveProgressObservations(
        incoming: [FootballLiveMatch],
        previous: [FootballLiveMatch]
    ) {
        let previousByID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        for candidate in incoming {
            var state = eventRefreshStates[candidate.id] ?? EventRefreshState()
            let isNewestObservation = candidate.receivedAt >= (state.lastObservedAt ?? .distantPast)
            if isNewestObservation {
                state.lastObservedAt = candidate.receivedAt
                state.lastSource = .scoreboard
            }
            if let old = previousByID[candidate.id] {
                let responseIsAcceptable = candidate.receivedAt >= old.receivedAt && !Self.isStale(
                    state: candidate.state,
                    periodNumber: candidate.periodNumber,
                    elapsedSeconds: candidate.elapsedSeconds,
                    receivedAt: candidate.receivedAt,
                    against: old
                )
                if responseIsAcceptable, Self.hasMeaningfulProgress(from: old, to: candidate) {
                    state.lastChangedAt = candidate.receivedAt
                    state.failureStreak = 0
                    state.nextDueAt = nil
                } else if state.lastChangedAt == nil {
                    state.lastChangedAt = old.receivedAt
                }
            } else {
                state.lastChangedAt = max(state.lastChangedAt ?? .distantPast, candidate.receivedAt)
            }
            eventRefreshStates[candidate.id] = state
        }
    }

    /// When the league feed stops advancing a live clock/score, probe a small rotating
    /// number of event snapshots. A meaningful scoreboard change resets the progress timestamp.
    func refreshStagnantLiveMatches(limit: Int = 1, staleAfter: TimeInterval = 120) async {
        let now = Date()
        let cooldown: TimeInterval = 120
        let candidates = matches.filter { match in
            guard [.live, .extraTime, .penalties].contains(match.state),
                  match.elapsedSeconds != nil || match.displayClock != nil || match.periodNumber != nil else { return false }
            let state = eventRefreshStates[match.id] ?? EventRefreshState()
            let lastProgress = state.lastChangedAt ?? match.receivedAt
            guard now.timeIntervalSince(lastProgress) >= staleAfter else { return false }
            return (state.nextDueAt ?? .distantPast) <= now &&
                now.timeIntervalSince(state.lastAttemptAt ?? .distantPast) >= cooldown
        }.sorted {
            (eventRefreshStates[$0.id]?.lastChangedAt ?? $0.receivedAt) <
                (eventRefreshStates[$1.id]?.lastChangedAt ?? $1.receivedAt)
        }

        for match in candidates.prefix(max(0, limit)) {
            guard let slug = match.leagueSlug else { continue }
            var state = eventRefreshStates[match.id] ?? EventRefreshState()
            state.lastAttemptAt = now
            state.nextDueAt = now.addingTimeInterval(cooldown)
            eventRefreshStates[match.id] = state
            await refreshMatch(leagueSlug: slug, eventID: match.providerEventID, force: true)
            guard !Task.isCancelled else { return }
        }
        let retainedIDs = Set(matches.map(\.id))
        eventRefreshStates = eventRefreshStates.filter { id, state in
            retainedIDs.contains(id) &&
                (state.lastAttemptAt.map { now.timeIntervalSince($0) < 4 * 3600 } ?? true)
        }
    }

    /// 记录赛事接口首次确认完场的时间，后续刷新沿用该时间，供完场 1 小时后停止线路请求。
    static func recordingFinishObservation(
        _ fetched: [FootballLiveMatch],
        previous: [FootballLiveMatch],
        known: [String: Date] = [:]
    ) -> [FootballLiveMatch] {
        let previousByID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return fetched.map { match in
            var match = match
            switch match.state {
            case .finished:
                let previousFinishedAt = previousByID[match.id].flatMap { previousMatch in
                    previousMatch.finishedAt ?? (previousMatch.state == .finished ? previousMatch.receivedAt : nil)
                }
                match.finishedAt = known[match.id] ?? previousFinishedAt ?? match.receivedAt
            case .unknown:
                // 状态暂不可解析时沿用已知完场时间，避免短暂异常重置 1 小时窗口。
                match.finishedAt = known[match.id] ?? previousByID[match.id]?.finishedAt
            default:
                match.finishedAt = nil
            }
            return match
        }
    }

    /// 任意时刻 → “设备本地日历日 + UTC 零点”，与首页 queryDate 的编码保持一致。
    static func localQueryDate(containing instant: Date, calendar: Calendar = .current) -> Date {
        let parts = calendar.dateComponents([.year, .month, .day], from: instant)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        return utc.date(from: parts) ?? instant
    }

    static func makeCacheKey(
        slugs: [String],
        date: Date?,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        let sorted = Array(Set(slugs)).sorted().joined(separator: ",")
        let zoneKey = timeZone.identifier
        guard let date else { return sorted + "|all|tz=" + zoneKey }
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        // The selected local calendar date is encoded as UTC midnight by the view.
        // Keep that stable date label while namespacing cached data by device timezone.
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd"
        return sorted + "|" + formatter.string(from: date) + "|tz=" + zoneKey
    }

    static func cacheTTL(for matches: [FootballLiveMatch]) -> TimeInterval {
        // Match lists are day-scoped and effectively static. Live scores and clocks
        // are refreshed through single-event snapshots, not by expiring the schedule.
        guard !matches.isEmpty else { return 900 }
        return 24 * 60 * 60
    }
}
