import Combine
import XCTest
@testable import STV

final class FootballLiveStoreTests: XCTestCase {
    private func makeMatch(_ id: String, leagueSlug: String = "eng.1", state: FootballLiveMatchState = .live) -> FootballLiveMatch {
        FootballLiveMatch(
            id: id, providerID: "espn", providerEventID: id, leagueSlug: leagueSlug,
            competition: FootballLiveCompetition(id: leagueSlug, name: "League", abbreviation: nil, logoURL: nil, seasonYear: nil),
            kickoffAt: nil,
            homeTeam: FootballLiveTeam(id: "home", name: "Home", shortName: nil, abbreviation: nil, logoURL: nil),
            awayTeam: FootballLiveTeam(id: "away", name: "Away", shortName: nil, abbreviation: nil, logoURL: nil),
            homeScore: nil, awayScore: nil, state: state, periodNumber: nil, period: .unknown,
            elapsedSeconds: nil, displayClock: nil, events: [], homeStatistics: [], awayStatistics: [],
            venueName: nil, venueCity: nil, rawStatus: nil, sourceUpdatedAt: nil,
            receivedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
    }

    @MainActor
    func testStoreReusesTheSameObservationForAnActiveFixture() {
        let store = FootballLiveStore()
        let match = makeMatch("shared-observation")
        let first = store.matchObservation(for: match)

        var updated = match
        updated.homeScore = 1
        let second = store.matchObservation(for: updated)

        XCTAssertTrue(first === second)
        XCTAssertEqual(first.match.homeScore, 1)
    }

    @MainActor
    func testMatchObservationPublishesOnlyWhenItsFixtureChanges() {
        let match = makeMatch("observed-fixture")
        let observation = FootballLiveMatchObservation(match: match)
        var publicationCount = 0
        let cancellable = observation.objectWillChange.sink { publicationCount += 1 }

        observation.update(match)
        XCTAssertEqual(publicationCount, 0, "相同比分不应触发详情页重绘")

        var metadataOnly = match
        metadataOnly.receivedAt = match.receivedAt.addingTimeInterval(5)
        metadataOnly.sourceUpdatedAt = match.receivedAt.addingTimeInterval(5)
        observation.update(metadataOnly)
        XCTAssertEqual(publicationCount, 0, "仅网络接收时间变化不应触发详情页重绘")

        var progressOnly = metadataOnly
        progressOnly.elapsedSeconds = 90
        progressOnly.periodNumber = 1
        progressOnly.period = .firstHalf
        observation.update(progressOnly)
        XCTAssertEqual(publicationCount, 0, "详情页未展示的原始时钟字段变化不应触发整页重绘")

        var changed = progressOnly
        changed.homeScore = 2
        observation.update(changed)
        XCTAssertEqual(publicationCount, 1, "只有当前比赛实际变化时才发布观察更新")
        withExtendedLifetime(cancellable) {}
    }

    func testMatchCardEquatableIgnoresTransportTimestampsButTracksVisibleScore() {
        let match = makeMatch("card-equatable")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var metadataOnly = match
        metadataOnly.receivedAt = match.receivedAt.addingTimeInterval(10)
        metadataOnly.sourceUpdatedAt = match.receivedAt.addingTimeInterval(10)

        XCTAssertEqual(
            FootballMatchCard(match: match, now: now),
            FootballMatchCard(match: metadataOnly, now: now)
        )
        XCTAssertEqual(
            FootballMatchCard(match: match, now: now),
            FootballMatchCard(match: match, now: now.addingTimeInterval(5)),
            "同一展示状态内的 5 秒 tick 不应重绘整行"
        )

        var scheduled = makeMatch("card-kickoff-boundary", state: .scheduled)
        scheduled.kickoffAt = now.addingTimeInterval(-25)
        XCTAssertNotEqual(
            FootballMatchCard(match: scheduled, now: now),
            FootballMatchCard(match: scheduled, now: now.addingTimeInterval(5)),
            "跨过开球展示阈值时卡片必须更新"
        )

        var scoreChanged = metadataOnly
        scoreChanged.homeScore = 1
        XCTAssertNotEqual(
            FootballMatchCard(match: match, now: now),
            FootballMatchCard(match: scoreChanged, now: now)
        )
    }

    func testOlderPeriodSnapshotIsRejectedEvenWhenStateRemainsLive() {
        var current = makeMatch("period-regression", state: .live)
        current.periodNumber = 2
        current.period = .secondHalf
        current.elapsedSeconds = 2_700
        current.receivedAt = Date(timeIntervalSince1970: 1_800_000_000)

        XCTAssertTrue(FootballLiveStore.isStale(
            state: .live,
            periodNumber: 1,
            elapsedSeconds: 1_700,
            receivedAt: current.receivedAt.addingTimeInterval(5),
            against: current
        ))
    }

    @MainActor
    func testKickoffRescheduleCountsAsMeaningfulEventProgress() {
        var current = makeMatch("rescheduled", state: .scheduled)
        current.kickoffAt = Date(timeIntervalSince1970: 1_800_000_000)
        var updated = current
        updated.kickoffAt = current.kickoffAt?.addingTimeInterval(3_600)

        XCTAssertTrue(FootballLiveStore.hasMeaningfulProgress(from: current, to: updated))
    }

    func testDelayedKickoffIsAwaitingConfirmationNotConfirmedLive() {
        var match = makeMatch("awaiting", state: .scheduled)
        let kickoff = Date(timeIntervalSince1970: 1_800_000_000)
        match.kickoffAt = kickoff

        XCTAssertTrue(match.isAwaitingUpstreamConfirmation(now: kickoff.addingTimeInterval(30)))
        XCTAssertEqual(match.displayState(now: kickoff.addingTimeInterval(30)), .live)
        XCTAssertFalse(match.isAwaitingUpstreamConfirmation(now: kickoff.addingTimeInterval(4 * 3600 + 1)))
    }

    func testOverlappingScoreboardCallsCoalescePerLeagueAndDate() async throws {
        actor Counter {
            private(set) var calls = 0
            func record() { calls += 1 }
            func value() -> Int { calls }
        }
        struct Stub: FootballLiveScoreboardProviding {
            let counter: Counter
            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
                await counter.record()
                try await Task.sleep(nanoseconds: 80_000_000)
                return []
            }
        }

        let counter = Counter()
        let service = ESPNFootballService(provider: Stub(counter: counter))
        async let first = service.fetchScoreboards(leagueSlugs: ["eng.1"])
        async let second = service.fetchScoreboards(leagueSlugs: ["eng.1"])
        let _ = try await (first, second)

        let calls = await counter.value()
        XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testLeaguePollingJitterIsDeterministicAndDoesNotDelayDeadline() {
        let first = FootballLiveScheduler.jitteredDelay(45, leagueSlug: "eng.1")
        let second = FootballLiveScheduler.jitteredDelay(45, leagueSlug: "eng.1")

        XCTAssertEqual(first, second)
        XCTAssertLessThanOrEqual(first, 45)
        XCTAssertGreaterThan(first, 39.999)
    }

    @MainActor
    func testSnapshotFailureVisibilityExpiresAfterFifteenMinutes() {
        let failedAt = Date(timeIntervalSince1970: 1_800_000_000)

        XCTAssertTrue(FootballLiveStore.isSnapshotFailureVisible(
            failedAt: failedAt,
            now: failedAt.addingTimeInterval(14 * 60 + 59)
        ))
        XCTAssertFalse(FootballLiveStore.isSnapshotFailureVisible(
            failedAt: failedAt,
            now: failedAt.addingTimeInterval(15 * 60)
        ))
    }

    @MainActor
    func testSnapshotFailureBackoffGrowsAndCaps() {
        XCTAssertEqual(FootballLiveStore.snapshotFailureBackoff(for: 1), 120)
        XCTAssertEqual(FootballLiveStore.snapshotFailureBackoff(for: 2), 240)
        XCTAssertEqual(FootballLiveStore.snapshotFailureBackoff(for: 3), 480)
        XCTAssertEqual(FootballLiveStore.snapshotFailureBackoff(for: 8), 900)
    }

    @MainActor
    func testSnapshotFailureCleanupIsScopedToSuccessfulLeague() {
        let failures: Set<String> = ["eng.1#event-a", "eng.1#event-b", "esp.1#event-c"]

        let remaining = FootballLiveStore.clearingSnapshotFailures(
            forLeagueSlug: "eng.1",
            from: failures
        )

        XCTAssertEqual(remaining, ["esp.1#event-c"])
    }

    func testForwardPeriodSnapshotIsNotRejectedAsStale() {
        var current = makeMatch("period-forward", state: .live)
        current.periodNumber = 1
        current.period = .firstHalf
        current.elapsedSeconds = 2_600
        current.receivedAt = Date(timeIntervalSince1970: 1_800_000_000)

        XCTAssertFalse(FootballLiveStore.isStale(
            state: .live,
            periodNumber: 2,
            elapsedSeconds: 2_700,
            receivedAt: current.receivedAt.addingTimeInterval(5),
            against: current
        ))
    }

    func testIncompleteScoreboardBatchPreservesLastKnownScoreAndClock() {
        var current = makeMatch("fixture", state: .live)
        current.homeScore = 2
        current.awayScore = 1
        current.periodNumber = 2
        current.period = .secondHalf
        current.elapsedSeconds = 2_700
        current.displayClock = "45′"
        current.rawStatus = "In Progress"

        var incoming = makeMatch("fixture", state: .live)
        incoming.homeScore = nil
        incoming.awayScore = nil
        incoming.periodNumber = nil
        incoming.period = .unknown
        incoming.elapsedSeconds = nil
        incoming.displayClock = nil
        incoming.rawStatus = nil

        let merged = current.mergingScoreboardUpdate(incoming)

        XCTAssertEqual(merged.homeScore, 2)
        XCTAssertEqual(merged.awayScore, 1)
        XCTAssertEqual(merged.periodNumber, 2)
        XCTAssertEqual(merged.period, .secondHalf)
        XCTAssertEqual(merged.elapsedSeconds, 2_700)
        XCTAssertEqual(merged.displayClock, "45′")
        XCTAssertEqual(merged.rawStatus, "In Progress")
    }

    func testUnknownSingleSnapshotCannotEraseKnownScoreboardState() {
        var current = makeMatch("fixture", state: .live)
        current.homeScore = 3
        current.awayScore = 2
        current.periodNumber = 2
        current.period = .secondHalf
        current.elapsedSeconds = 3_000
        current.displayClock = "50′"
        current.rawStatus = "In Progress"

        let snapshot = FootballLiveMatchSnapshot(
            providerEventID: "fixture",
            kickoffAt: nil,
            homeScore: nil,
            awayScore: nil,
            state: .unknown,
            periodNumber: nil,
            period: .unknown,
            elapsedSeconds: nil,
            displayClock: nil,
            venueName: nil,
            venueCity: nil,
            rawStatus: nil,
            receivedAt: Date()
        )

        let merged = current.applying(snapshot)

        XCTAssertEqual(merged.state, .live)
        XCTAssertEqual(merged.homeScore, 3)
        XCTAssertEqual(merged.awayScore, 2)
        XCTAssertEqual(merged.periodNumber, 2)
        XCTAssertEqual(merged.period, .secondHalf)
        XCTAssertEqual(merged.elapsedSeconds, 3_000)
        XCTAssertEqual(merged.displayClock, "50′")
        XCTAssertEqual(merged.rawStatus, "In Progress")
    }

    @MainActor
    func testOlderFullScoreboardCannotOverwriteNewerSingleFixtureRefresh() {
        var stale = makeMatch("fixture", state: .scheduled)
        stale.homeScore = nil
        var fresh = makeMatch("fixture", state: .live)
        fresh.homeScore = 2
        fresh.awayScore = 1

        let merged = FootballLiveStore.preservingNewerFixtureUpdates(
            [stale],
            current: [fresh],
            revisionsAtRequestStart: ["fixture": 4],
            revisionsNow: ["fixture": 5]
        )

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.state, .live)
        XCTAssertEqual(merged.first?.homeScore, 2)
        XCTAssertEqual(merged.first?.awayScore, 1)
    }

    @MainActor
    func testNewerSingleFixtureUpdateMissingFromFullResponseIsPreserved() {
        let staleOther = makeMatch("other", state: .scheduled)
        let fresh = makeMatch("new-fixture", state: .live)

        let merged = FootballLiveStore.preservingNewerFixtureUpdates(
            [staleOther],
            current: [staleOther, fresh],
            revisionsAtRequestStart: [:],
            revisionsNow: ["new-fixture": 1]
        )

        XCTAssertEqual(Set(merged.map(\.id)), Set(["other", "new-fixture"]))
        XCTAssertEqual(merged.first(where: { $0.id == "new-fixture" })?.state, .live)
    }

    func testCacheRoundTripsAndSeparatesProviderAndQueryKeys() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FootballLiveCache(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        await cache.write(matches: [makeMatch("m1")], providerID: "espn", cacheKey: "eng.1|20261129", ttl: 30, now: now)

        let hitValue = await cache.read(providerID: "espn", cacheKey: "eng.1|20261129", now: now.addingTimeInterval(10))
        let hit = try XCTUnwrap(hitValue)
        XCTAssertEqual(hit.matches.map(\.id), ["m1"])
        XCTAssertFalse(hit.isStale)
        let otherProvider = await cache.read(providerID: "other", cacheKey: "eng.1|20261129", now: now)
        let otherQuery = await cache.read(providerID: "espn", cacheKey: "esp.1|20261129", now: now)
        XCTAssertNil(otherProvider)
        XCTAssertNil(otherQuery)
    }

    func testCacheCleanupRemovesEntriesOlderThanRetentionWindow() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FootballLiveCache(directory: directory)
        let savedAt = Date(timeIntervalSince1970: 1_800_000_000)
        await cache.write(matches: [makeMatch("old")], providerID: "espn", cacheKey: "eng.1|old", ttl: 60, now: savedAt)

        await cache.cleanup(now: savedAt.addingTimeInterval(8 * 24 * 60 * 60))
        let entry = await cache.read(providerID: "espn", cacheKey: "eng.1|old", now: savedAt.addingTimeInterval(8 * 24 * 60 * 60))
        XCTAssertNil(entry)
    }

    func testCacheSizeLimitEvictsOldStaleEntriesButPreservesFreshEntries() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FootballLiveCache(directory: directory, maximumCacheBytes: 1)
        let savedAt = Date(timeIntervalSince1970: 1_800_000_000)
        await cache.write(matches: [makeMatch("stale")], providerID: "espn", cacheKey: "eng.1|stale", ttl: 1, now: savedAt)
        await cache.write(matches: [makeMatch("fresh")], providerID: "espn", cacheKey: "eng.1|fresh", ttl: 600, now: savedAt)

        await cache.cleanup(now: savedAt.addingTimeInterval(2))
        let stale = await cache.read(providerID: "espn", cacheKey: "eng.1|stale", now: savedAt.addingTimeInterval(2))
        let fresh = await cache.read(providerID: "espn", cacheKey: "eng.1|fresh", now: savedAt.addingTimeInterval(2))
        XCTAssertNil(stale)
        XCTAssertNotNil(fresh)
    }

    func testExpiredCacheIsReturnedAsStaleRatherThanDiscarded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FootballLiveCache(directory: directory)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        await cache.write(matches: [makeMatch("old")], providerID: "espn", cacheKey: "eng.1|all", ttl: 1, now: now)
        let hitValue = await cache.read(providerID: "espn", cacheKey: "eng.1|all", now: now.addingTimeInterval(5))
        let hit = try XCTUnwrap(hitValue)
        XCTAssertTrue(hit.isStale)
        XCTAssertEqual(hit.matches.first?.id, "old")
    }

    @MainActor
    func testMatchesAreBucketedByDeviceLocalKickoffDate() throws {
        func match(_ id: String, kickoff: String?) -> FootballLiveMatch {
            let date = kickoff.flatMap { FootballLiveDateParser.parse($0) }
            var value = makeMatch(id)
            value.kickoffAt = date
            return value
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let selectedDay = try XCTUnwrap(FootballLiveDateParser.parse("2026-11-29T00:00:00+08:00"))
        let lafc = match("lafc-stl", kickoff: "2026-11-29T01:30:00Z")
        let previousDay = match("previous", kickoff: "2026-11-28T15:00:00Z")
        let noKickoff = match("unknown-time", kickoff: nil)
        let result = FootballLiveStore.matches(onLocalDate: selectedDay, from: [lafc, previousDay, noKickoff], calendar: calendar)
        XCTAssertEqual(result.map(\.id), ["lafc-stl", "unknown-time"])
    }

    @MainActor
    func testMatchesAreBucketedByLondonLocalDateAcrossBritishSummerTime() throws {
        func match(_ id: String, kickoff: String) -> FootballLiveMatch {
            var value = makeMatch(id)
            value.kickoffAt = FootballLiveDateParser.parse(kickoff)
            return value
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Europe/London"))
        let selectedDay = try XCTUnwrap(FootballLiveDateParser.parse("2026-06-01T00:00:00+01:00"))
        let justAfterLocalMidnight = match("included-before-utc-midnight", kickoff: "2026-05-31T23:30:00Z")
        let lateSameDay = match("included-late", kickoff: "2026-06-01T22:30:00Z")
        let nextLocalDay = match("excluded-next-day", kickoff: "2026-06-01T23:30:00Z")
        let result = FootballLiveStore.matches(
            onLocalDate: selectedDay,
            from: [justAfterLocalMidnight, lateSameDay, nextLocalDay],
            calendar: calendar
        )
        XCTAssertEqual(result.map(\.id), ["included-before-utc-midnight", "included-late"])
    }

    @MainActor
    func testCacheKeyAndRefreshIntervalsReflectMatchState() {
        XCTAssertEqual(
            FootballLiveStore.makeCacheKey(slugs: ["esp.1", "eng.1", "eng.1"], date: nil),
            "eng.1,esp.1|all|tz=\(TimeZone.autoupdatingCurrent.identifier)"
        )
        XCTAssertEqual(FootballLiveStore.cacheTTL(for: [makeMatch("live")]), 86_400)
        XCTAssertEqual(FootballLiveStore.cacheTTL(for: [makeMatch("scheduled", state: .scheduled)]), 86_400)
        XCTAssertEqual(FootballLiveScheduler.refreshInterval(for: [makeMatch("extra", state: .extraTime)]), 35)
        XCTAssertEqual(FootballLiveScheduler.refreshInterval(for: [makeMatch("live")]), 45)
        XCTAssertEqual(FootballLiveScheduler.refreshInterval(for: [makeMatch("half", state: .halftime)]), 60)
        XCTAssertEqual(FootballLiveScheduler.refreshInterval(for: [makeMatch("done", state: .finished)]), 600)
        XCTAssertEqual(FootballLiveScheduler.detailRefreshInterval(for: .live), 60)
        XCTAssertEqual(FootballLiveScheduler.detailRefreshInterval(for: .halftime), 120)
        XCTAssertNil(FootballLiveScheduler.detailRefreshInterval(for: .finished))
        XCTAssertNil(FootballLiveScheduler.detailRefreshInterval(for: .scheduled))
        XCTAssertTrue(FootballLiveScheduler.needsPolling([makeMatch("unknown", state: .unknown)]),
                      "未知状态需要保留轮询以便自愈")
        XCTAssertFalse(FootballLiveScheduler.needsPolling([makeMatch("done", state: .finished)]))
    }

    @MainActor
    func testScheduledMatchDisplaysLiveAfterThirtySecondGracePeriod() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var match = makeMatch("kickoff-grace", state: .scheduled)
        match.kickoffAt = now.addingTimeInterval(-29)
        XCTAssertEqual(match.displayState(now: now), .scheduled)
        XCTAssertEqual(match.displayState(now: now.addingTimeInterval(1)), .live)
    }

    @MainActor
    func testOverdueScheduledMatchPollsFasterThanScheduled() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var overdue = makeMatch("overdue", state: .scheduled)
        overdue.kickoffAt = now.addingTimeInterval(-15 * 60)
        // 开球已过、接口仍停在“未开始”：按展示态以进行中的频率轮询。
        XCTAssertEqual(FootballLiveScheduler.refreshInterval(for: [overdue], now: now), 45)

        var upcoming = makeMatch("upcoming", state: .scheduled)
        upcoming.kickoffAt = now.addingTimeInterval(2 * 60 * 60)
        XCTAssertEqual(FootballLiveScheduler.refreshInterval(for: [upcoming], now: now), 1_800)
    }

    @MainActor
    func testPollingDelayIsCappedToNextKickoff() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func scheduledIn(_ seconds: TimeInterval) -> FootballLiveMatch {
            var value = makeMatch("scheduled", state: .scheduled)
            value.kickoffAt = now.addingTimeInterval(seconds)
            return value
        }
        // 开球还远：沿用 30 分钟赛程兜底间隔，不提前拉快轮询。
        XCTAssertEqual(
            FootballLiveScheduler.delayCappedToNextKickoff(
                in: [scheduledIn(2 * 60 * 60)], baseDelay: 1_800, now: now
            ), 1_800
        )
        // 开球在 70s 后：休眠截断为开球 +10s，开球后立即纠正“未开始”卡片。
        XCTAssertEqual(
            FootballLiveScheduler.delayCappedToNextKickoff(
                in: [scheduledIn(70)], baseDelay: 1_800, now: now
            ), 80
        )
        // 开球就在眼前：在开球后约 10s 唤醒，优先请求单场 Snapshot。
        XCTAssertEqual(
            FootballLiveScheduler.delayCappedToNextKickoff(
                in: [scheduledIn(3)], baseDelay: 1_800, now: now
            ), 13
        )
        // 开球后 10s、尚未达到 30s 展示阈值：在开球 +35s 的切换点附近再次唤醒。
        XCTAssertEqual(
            FootballLiveScheduler.delayCappedToNextKickoff(
                in: [scheduledIn(-10)], baseDelay: 1_800, now: now
            ), 25
        )
        // 已过展示态切换点：不再额外截断，沿用基础间隔。
        XCTAssertEqual(
            FootballLiveScheduler.delayCappedToNextKickoff(
                in: [scheduledIn(-5 * 60)], baseDelay: 20, now: now
            ), 20
        )
        // 基础间隔更短时取更短者；无未开球赛程时原样返回。
        XCTAssertEqual(
            FootballLiveScheduler.delayCappedToNextKickoff(
                in: [scheduledIn(70)], baseDelay: 30, now: now
            ), 30
        )
        XCTAssertEqual(
            FootballLiveScheduler.delayCappedToNextKickoff(
                in: [makeMatch("live")], baseDelay: 20, now: now
            ), 20
        )
    }

    @MainActor
    func testBackoffEscalatesOnConsecutiveFailures() {
        XCTAssertEqual(FootballLiveScheduler.backoffDelay(for: 0), 30)
        XCTAssertEqual(FootballLiveScheduler.backoffDelay(for: 1), 60)
        XCTAssertEqual(FootballLiveScheduler.backoffDelay(for: 2), 120)
        XCTAssertEqual(FootballLiveScheduler.backoffDelay(for: 3), 240)
        XCTAssertEqual(FootballLiveScheduler.backoffDelay(for: 10), 300)
        XCTAssertEqual(FootballLiveScheduler.backoffDelay(for: -1), 30)
    }

    func testPartialLeagueFailureDoesNotFailWholeScoreboard() async throws {
        struct PartialStub: FootballLiveScoreboardProviding {
            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
                if leagueSlug == "esp.1" { throw URLError(.timedOut) }
                return []
            }
        }
        let service = ESPNFootballService(provider: PartialStub())
        let matches = try await service.fetchScoreboards(leagueSlugs: ["eng.1", "esp.1"])
        XCTAssertTrue(matches.isEmpty)
    }

    func testAllLeagueFailuresSurfaceError() async {
        struct FailingStub: FootballLiveScoreboardProviding {
            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
                throw URLError(.timedOut)
            }
        }
        let service = ESPNFootballService(provider: FailingStub())
        do {
            _ = try await service.fetchScoreboards(leagueSlugs: ["eng.1", "esp.1"])
            XCTFail("所有联赛失败时应向上抛出错误")
        } catch {
            // Expected.
        }
    }

    @MainActor
    func testFinishObservationTimeStartsAtFirstConfirmedFinishedSnapshot() {
        let firstSeen = Date(timeIntervalSince1970: 1_800_000_000)
        var live = makeMatch("m1", state: .live)
        live.receivedAt = firstSeen.addingTimeInterval(-600)
        var finished = makeMatch("m1", state: .finished)
        finished.receivedAt = firstSeen

        let merged = FootballLiveStore.recordingFinishObservation([finished], previous: [live])
        XCTAssertEqual(merged.first?.finishedAt, firstSeen)

        var refreshed = makeMatch("m1", state: .finished)
        refreshed.receivedAt = firstSeen.addingTimeInterval(600)
        let mergedAgain = FootballLiveStore.recordingFinishObservation([refreshed], previous: merged)
        XCTAssertEqual(mergedAgain.first?.finishedAt, firstSeen)

        var resumed = makeMatch("m1", state: .live)
        resumed.receivedAt = firstSeen.addingTimeInterval(1200)
        let mergedBack = FootballLiveStore.recordingFinishObservation([resumed], previous: mergedAgain)
        XCTAssertNil(mergedBack.first?.finishedAt)

        // 切换日期/赛事会清空当前快照，但已知完场时间应继续沿用。
        var afterQueryChange = makeMatch("m1", state: .finished)
        afterQueryChange.receivedAt = firstSeen.addingTimeInterval(1800)
        let mergedAcrossQueries = FootballLiveStore.recordingFinishObservation(
            [afterQueryChange],
            previous: [],
            known: ["m1": firstSeen]
        )
        XCTAssertEqual(mergedAcrossQueries.first?.finishedAt, firstSeen)
    }

    func testStorePublishesFetchedSnapshotAndCancelsOldQueryGeneration() async throws {
        struct Stub: FootballLiveScoreboardProviding {
            let result: [FootballLiveMatch]
            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] { result }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let liveMatch = makeMatch("live")
        let store = await MainActor.run {
            FootballLiveStore(service: ESPNFootballService(provider: Stub(result: [liveMatch])),
                              cache: FootballLiveCache(directory: directory))
        }
        await store.load(leagueSlugs: ["eng.1"])
        let snapshot = await MainActor.run { store.matches.map(\.id) }
        XCTAssertEqual(snapshot, ["live"])
        await store.cancelPendingRefresh()
    }

    func testSingleMatchRefreshIsDiscardedAfterActiveLeagueChanges() async throws {
        actor ControlledProvider: FootballLiveScoreboardProviding, FootballLiveMatchSnapshotProviding {
            let initial: FootballLiveMatch
            let replacement: FootballLiveMatch
            private var pending: CheckedContinuation<FootballLiveMatchSnapshot, Error>?
            private var startedWaiters: [CheckedContinuation<Void, Never>] = []

            init(initial: FootballLiveMatch, replacement: FootballLiveMatch) {
                self.initial = initial
                self.replacement = replacement
            }

            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
                leagueSlug == "esp.1" ? [replacement] : [initial]
            }

            func fetchMatchSnapshot(leagueSlug: String, eventID: String) async throws -> FootballLiveMatchSnapshot {
                try await withCheckedThrowingContinuation { continuation in
                    pending = continuation
                    let waiters = startedWaiters
                    startedWaiters.removeAll()
                    waiters.forEach { $0.resume() }
                }
            }

            func waitForRefreshToStart() async {
                if pending != nil { return }
                await withCheckedContinuation { startedWaiters.append($0) }
            }

            func releaseStaleResponse() {
                pending?.resume(returning: Self.snapshot(from: initial))
                pending = nil
            }

            private static func snapshot(from match: FootballLiveMatch) -> FootballLiveMatchSnapshot {
                FootballLiveMatchSnapshot(
                    providerEventID: match.providerEventID,
                    kickoffAt: match.kickoffAt,
                    homeScore: match.homeScore,
                    awayScore: match.awayScore,
                    state: match.state,
                    periodNumber: match.periodNumber,
                    period: match.period,
                    elapsedSeconds: match.elapsedSeconds,
                    displayClock: match.displayClock,
                    venueName: match.venueName,
                    venueCity: match.venueCity,
                    rawStatus: match.rawStatus,
                    receivedAt: match.receivedAt.addingTimeInterval(1)
                )
            }
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var initial = makeMatch("english-match")
        initial.providerEventID = "401879227"
        var replacement = makeMatch("spanish-match")
        replacement.providerEventID = "401879228"
        let provider = ControlledProvider(initial: initial, replacement: replacement)
        let store = await MainActor.run {
            FootballLiveStore(
                service: ESPNFootballService(provider: provider),
                cache: FootballLiveCache(directory: directory)
            )
        }

        await store.load(leagueSlugs: ["eng.1"])
        let refresh = Task {
            await store.refreshMatch(leagueSlug: "eng.1", eventID: "401879227", force: true)
        }
        await provider.waitForRefreshToStart()

        await store.load(leagueSlugs: ["esp.1"])
        await provider.releaseStaleResponse()
        await refresh.value

        let snapshot = await MainActor.run { store.matches.map(\.id) }
        XCTAssertEqual(snapshot, ["spanish-match"],
                       "旧联赛的播放器刷新不得写入新联赛的活动快照")
        await store.cancelPendingRefresh()
    }

    func testDetailCacheRoundTripsAndUsesIndependentNamespace() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = FootballLiveCache(directory: directory)
        let detail = FootballLiveMatchDetail(
            id: "espn:123", providerID: "espn", providerEventID: "123",
            summary: nil, venueName: "Ground", attendance: nil,
            teamStatistics: [], players: [], events: [], receivedAt: Date(timeIntervalSince1970: 100)
        )
        await cache.writeDetail(detail, ttl: 60, now: Date(timeIntervalSince1970: 100))
        let entryValue = await cache.readDetail(providerID: "espn", eventID: "123", now: Date(timeIntervalSince1970: 120))
        let entry = try XCTUnwrap(entryValue)
        XCTAssertEqual(entry.detail.id, "espn:123")
        XCTAssertFalse(entry.isStale)
        let missing = await cache.readDetail(providerID: "other", eventID: "123", now: Date(timeIntervalSince1970: 120))
        XCTAssertNil(missing)
    }

    func testExpiredInMemoryDetailDoesNotSuppressRefresh() async throws {
        actor Counter {
            private(set) var value = 0
            func increment() { value += 1 }
        }
        struct Stub: FootballLiveScoreboardProviding, FootballLiveMatchDetailProviding {
            let counter: Counter
            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] { [] }
            func fetchMatchDetail(leagueSlug: String, eventID: String) async throws -> FootballLiveMatchDetailPayload {
                await counter.increment()
                return FootballLiveMatchDetailPayload(
                    detail: FootballLiveMatchDetail(
                        id: "espn:\(eventID)", providerID: "espn", providerEventID: eventID,
                        summary: nil, venueName: nil, attendance: nil,
                        teamStatistics: [], players: [], events: [],
                        receivedAt: Date(timeIntervalSinceNow: -901)
                    ),
                    snapshot: nil
                )
            }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let counter = Counter()
        let store = await MainActor.run {
            FootballLiveStore(
                service: ESPNFootballService(provider: Stub(counter: counter)),
                cache: FootballLiveCache(directory: directory)
            )
        }
        await store.loadDetail(leagueSlug: "eng.1", eventID: "123456")
        await store.loadDetail(leagueSlug: "eng.1", eventID: "123456")
        let requestCount = await counter.value
        XCTAssertEqual(requestCount, 2)
    }

    func testConcurrentDetailLoadsForSameEventShareOneRequest() async throws {
        actor Counter {
            private(set) var value = 0
            func increment() { value += 1 }
        }
        struct Stub: FootballLiveScoreboardProviding, FootballLiveMatchDetailProviding {
            let counter = Counter()
            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] { [] }
            func fetchMatchDetail(leagueSlug: String, eventID: String) async throws -> FootballLiveMatchDetailPayload {
                await counter.increment()
                try await Task.sleep(nanoseconds: 30_000_000)
                return FootballLiveMatchDetailPayload(
                    detail: FootballLiveMatchDetail(
                        id: "espn:\(eventID)", providerID: "espn", providerEventID: eventID,
                        summary: nil, venueName: nil, attendance: nil,
                        teamStatistics: [], players: [], events: [], receivedAt: Date()
                    ),
                    snapshot: nil
                )
            }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let stub = Stub()
        let store = await MainActor.run {
            FootballLiveStore(service: ESPNFootballService(provider: stub), cache: FootballLiveCache(directory: directory))
        }
        async let first: Void = store.loadDetail(leagueSlug: "eng.1", eventID: "123")
        async let second: Void = store.loadDetail(leagueSlug: "eng.1", eventID: "123")
        _ = await (first, second)
        let requestCount = await stub.counter.value
        XCTAssertEqual(requestCount, 1)
        let detailID = await MainActor.run { store.matchDetails["123"]?.id }
        XCTAssertEqual(detailID, "espn:123")
    }
    func testEmptyLeagueSelectionClearsPreviousMatchSnapshot() async throws {
        struct Stub: FootballLiveScoreboardProviding {
            let result: [FootballLiveMatch]
            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] { result }
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = await MainActor.run {
            FootballLiveStore(
                service: ESPNFootballService(provider: Stub(result: [makeMatch("previous")])),
                cache: FootballLiveCache(directory: directory)
            )
        }
        await store.load(leagueSlugs: ["eng.1"])
        let initialIDs = await MainActor.run { store.matches.map(\.id) }
        XCTAssertEqual(initialIDs, ["previous"])

        await store.load(leagueSlugs: [])
        let snapshot = await MainActor.run { (store.matches, store.isLoading, store.lastReceivedAt) }
        XCTAssertTrue(snapshot.0.isEmpty)
        XCTAssertFalse(snapshot.1)
        XCTAssertNil(snapshot.2)
    }
    @MainActor
    func testLiveProgressDetectionRecognizesClockAndScoreChanges() {
        var current = makeMatch("progress", state: .live)
        current.homeScore = 1
        current.awayScore = 0
        current.elapsedSeconds = 1_200
        current.displayClock = "20′"

        var clockAdvanced = current
        clockAdvanced.elapsedSeconds = 1_260
        clockAdvanced.displayClock = "21′"
        XCTAssertTrue(FootballLiveStore.hasMeaningfulProgress(from: current, to: clockAdvanced))

        var scoreChanged = current
        scoreChanged.homeScore = 2
        XCTAssertTrue(FootballLiveStore.hasMeaningfulProgress(from: current, to: scoreChanged))

        XCTAssertFalse(FootballLiveStore.hasMeaningfulProgress(from: current, to: current))
    }

    @MainActor
    func testFailedLeaguePartitionRetainsOldMatchesButSuccessfulEmptyLeagueDoesNot() {
        var failedLeagueMatch = makeMatch("failed-league-match")
        failedLeagueMatch.leagueSlug = "eng.1"
        var successfulLeagueMatch = makeMatch("successful-old-match")
        successfulLeagueMatch.leagueSlug = "esp.1"

        let retained = FootballLiveStore.preservingFailedLeaguePartitions(
            [failedLeagueMatch, successfulLeagueMatch],
            failedLeagueSlugs: ["eng.1"]
        )

        XCTAssertEqual(retained.map(\.id), ["failed-league-match"])
    }

    @MainActor
    func testNewerSingleMatchCorrectionWinsOverRetainedFailedLeagueSnapshot() {
        var retained = makeMatch("espn:123", state: .live)
        retained.providerEventID = "123"
        retained.leagueSlug = "eng.1"
        retained.homeScore = 1

        var corrected = retained
        corrected.homeScore = 2
        corrected.receivedAt = Date().addingTimeInterval(5)

        let merged = FootballLiveStore.mergingFailedLeaguePartitions(
            accepted: [corrected],
            current: [retained],
            failedLeagueSlugs: ["eng.1"]
        )

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.homeScore, 2)
    }

    func testServiceReportsPartialLeagueFailureWithoutLosingSuccessfulLeague() async throws {
        let provider = StaticLeagueScoreboardProvider(results: [
            "eng.1": .success([]),
            "esp.1": .incomplete([], reason: "temporary upstream failure")
        ])

        let batch = try await ESPNFootballService(provider: provider)
            .fetchScoreboards(leagueSlugs: ["eng.1", "esp.1"])

        XCTAssertEqual(batch.successfulLeagueSlugs, ["eng.1"])
        XCTAssertEqual(batch.failedLeagueSlugs, ["esp.1"])
        XCTAssertTrue(batch.matches.isEmpty)
        XCTAssertFalse(batch.isComplete)
        XCTAssertNotNil(batch.failureMessages["esp.1"])
    }

    @MainActor
    func testPartialRefreshReplacesSuccessfulLeagueAndRetainsFailedLeague() async throws {
        var oldEnglish = makeMatch("eng-old")
        oldEnglish.leagueSlug = "eng.1"
        var oldSpanish = makeMatch("esp-old")
        oldSpanish.leagueSlug = "esp.1"
        var newSpanish = makeMatch("esp-new")
        newSpanish.leagueSlug = "esp.1"

        let provider = SequencedLeagueScoreboardProvider(results: [
            "eng.1": [.success([oldEnglish]), .incomplete([], reason: "temporary failure"), .incomplete([], reason: "temporary failure")],
            "esp.1": [.success([oldSpanish]), .success([newSpanish])]
        ])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FootballLiveStore(
            service: ESPNFootballService(provider: provider),
            cache: FootballLiveCache(directory: directory)
        )

        await store.load(leagueSlugs: ["eng.1", "esp.1"], forceRefresh: true)
        await store.load(leagueSlugs: ["eng.1", "esp.1"], forceRefresh: true)

        let snapshot = await MainActor.run { (Set(store.matches.map(\.id)), store.isStale, store.lastError) }
        XCTAssertEqual(snapshot.0, ["eng-old", "esp-new"])
        XCTAssertTrue(snapshot.1)
        XCTAssertNotNil(snapshot.2)
    }

    func testServicePublishesFastLeagueBeforeSlowLeagueCompletes() async throws {
        let recorder = LeagueCompletionRecorder()
        let provider = DelayedLeagueCompletionProvider()
        _ = try await ESPNFootballService(provider: provider).fetchScoreboards(
            leagueSlugs: ["eng.1", "esp.1"],
            onLeagueResult: { slug, _, _ in
                await recorder.record(slug)
            }
        )
        let completed = await recorder.values
        XCTAssertEqual(completed.first, "esp.1")
        XCTAssertEqual(Set(completed), ["eng.1", "esp.1"])
    }

    func testESPNResponseMetadataFlagsCachedResponses() {
        let now = Date()
        let cached = ESPNResponseMetadata(
            host: "site.api.espn.com",
            receivedAt: now,
            serverDate: nil,
            lastModified: nil,
            ageSeconds: 18,
            entityTag: "\"scoreboard-v1\"",
            cacheControl: "public, max-age=60",
            cacheStatus: "HIT",
            refreshID: nil,
            durationMilliseconds: nil,
            statusCode: nil,
            responseBytes: nil,
            cacheDisposition: nil,
            requestLabel: nil
        )
        XCTAssertTrue(cached.isLikelyCached)

        let miss = ESPNResponseMetadata(
            host: "site.web.api.espn.com",
            receivedAt: now,
            serverDate: nil,
            lastModified: nil,
            ageSeconds: 0,
            entityTag: nil,
            cacheControl: "no-cache",
            cacheStatus: "MISS",
            refreshID: nil,
            durationMilliseconds: nil,
            statusCode: nil,
            responseBytes: nil,
            cacheDisposition: nil,
            requestLabel: nil
        )
        XCTAssertFalse(miss.isLikelyCached)
    }

    func testRetryAfterParsesSecondsAndHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(
            ESPNFootballProvider.retryDate("45", now: now),
            now.addingTimeInterval(45)
        )
        let httpDate = ESPNFootballProvider.retryDate("Wed, 21 Oct 2015 07:28:00 GMT")
        XCTAssertNotNil(httpDate)
        XCTAssertEqual(httpDate?.timeIntervalSince1970 ?? 0, 1_445_412_480, accuracy: 1)
    }

    func testServiceDoesNotImmediatelyRetryRateLimitedLeague() async {
        let provider = RateLimitedLeagueScoreboardProvider()
        do {
            _ = try await ESPNFootballService(provider: provider).fetchScoreboards(leagueSlugs: ["eng.1"])
            XCTFail("A rate-limited request should not be reported as a successful batch")
        } catch {
            // Expected: 429 is handled by Retry-After at the transport boundary,
            // then surfaced to the scheduler rather than immediately retried by Service.
        }
        let calls = await provider.callCount
        XCTAssertEqual(calls, 1)
    }

    @MainActor
    func testSameQueryForcedRefreshesCoalesceToOneFollowUp() async throws {
        let provider = CountingLeagueScoreboardProvider()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FootballLiveStore(
            service: ESPNFootballService(provider: provider),
            cache: FootballLiveCache(directory: directory)
        )

        async let first: Void = store.load(leagueSlugs: ["eng.1"], forceRefresh: true)
        try await Task.sleep(nanoseconds: 10_000_000)
        async let second: Void = store.load(leagueSlugs: ["eng.1"], forceRefresh: true)
        _ = await (first, second)

        let callCount = await provider.callCount
        XCTAssertEqual(callCount, 2, "Concurrent forced refreshes should produce the active request plus one follow-up")
    }

}


private actor LeagueCompletionRecorder {
    private(set) var values: [String] = []
    func record(_ slug: String) { values.append(slug) }
}

private struct DelayedLeagueCompletionProvider: FootballLiveScoreboardProviding, FootballLiveDetailedScoreboardProviding {
    func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] { [] }

    func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
        if leagueSlug == "eng.1" {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        return .success([])
    }
}


private actor SequencedLeagueScoreboardProvider: FootballLiveScoreboardProviding, FootballLiveDetailedScoreboardProviding {
    private var results: [String: [FootballLeagueScoreboardResult]]
    private var indices: [String: Int] = [:]

    init(results: [String: [FootballLeagueScoreboardResult]]) {
        self.results = results
    }

    func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
        try await fetchScoreboardResult(leagueSlug: leagueSlug, date: date).matches
    }

    func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
        let values = results[leagueSlug] ?? []
        guard !values.isEmpty else { return .incomplete([], reason: "missing test result") }
        let index = indices[leagueSlug, default: 0]
        indices[leagueSlug] = index + 1
        return values[min(index, values.count - 1)]
    }
}


private actor RateLimitedLeagueScoreboardProvider: FootballLiveScoreboardProviding {
    private(set) var callCount = 0

    func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
        callCount += 1
        throw ESPNFootballProviderError.httpStatus(429)
    }
}


private actor CountingLeagueScoreboardProvider: FootballLiveScoreboardProviding, FootballLiveDetailedScoreboardProviding {
    private(set) var callCount = 0

    func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
        try await fetchScoreboardResult(leagueSlug: leagueSlug, date: date).matches
    }

    func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
        callCount += 1
        try await Task.sleep(nanoseconds: 150_000_000)
        return .success([])
    }
}


private struct StaticLeagueScoreboardProvider: FootballLiveScoreboardProviding, FootballLiveDetailedScoreboardProviding {
    let results: [String: FootballLeagueScoreboardResult]

    func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
        results[leagueSlug]?.matches ?? []
    }

    func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
        results[leagueSlug] ?? .incomplete([], reason: "missing fixture for test")
    }
}


final class FootballLivePluginSeriesBridgeTests: XCTestCase {
    private func makeMatch(
        providerID: String = "espn",
        eventID: String = "401234567",
        leagueSlug: String? = "eng.1",
        state: FootballLiveMatchState = .live,
        kickoff: String = "2026-11-29T17:30:00Z"
    ) -> FootballLiveMatch {
        let date = ISO8601DateFormatter().date(from: kickoff)
        return FootballLiveMatch(
            id: "espn:\(eventID)", providerID: providerID, providerEventID: eventID,
            leagueSlug: leagueSlug,
            competition: FootballLiveCompetition(id: "eng.1", name: "Premier League", abbreviation: "EPL", logoURL: nil, seasonYear: 2026),
            kickoffAt: date,
            homeTeam: FootballLiveTeam(id: "home", name: "Home FC", shortName: "Home", abbreviation: "HOM", logoURL: nil),
            awayTeam: FootballLiveTeam(id: "away", name: "Away FC", shortName: "Away", abbreviation: "AWA", logoURL: nil),
            homeScore: 2, awayScore: 1, state: state, periodNumber: 2, period: .secondHalf,
            elapsedSeconds: 1_380, displayClock: "23′", events: [], homeStatistics: [], awayStatistics: [],
            venueName: nil, venueCity: nil, rawStatus: nil, sourceUpdatedAt: nil, receivedAt: Date()
        )
    }

    func testBuildsPluginSeriesWithProviderQualifiedESPNIdentity() throws {
        let series = try XCTUnwrap(FootballLivePluginBridge.makeSeries(for: makeMatch()))
        XCTAssertEqual(series.source.pluginID, "com.eric.idj.footballlive")
        XCTAssertEqual(series.seriesId, "api:eng.1:401234567")
        XCTAssertEqual(series.liveMatch?.status, "live")
        XCTAssertEqual(series.liveMatch?.homeScore, 2)
        XCTAssertEqual(series.liveMatch?.awayScore, 1)
        XCTAssertEqual(series.liveMatch?.matchDate, "2026-11-30")
        XCTAssertEqual(series.liveMatch?.kickoff, "01:30")
    }

    func testMapsFinishedAndScheduledStatesWithoutOverwritingESPNData() throws {
        let finished = try XCTUnwrap(FootballLivePluginBridge.makeSeries(for: makeMatch(state: .finished)))
        XCTAssertEqual(finished.liveMatch?.status, "finished")
        let scheduled = try XCTUnwrap(FootballLivePluginBridge.makeSeries(for: makeMatch(state: .scheduled)))
        XCTAssertEqual(scheduled.liveMatch?.status, "scheduled")
        XCTAssertNil(scheduled.liveMatch?.homeScore)
        XCTAssertNil(scheduled.liveMatch?.awayScore)
    }

    func testRejectsNonESPNOrMalformedMatchIdentity() {
        XCTAssertNil(FootballLivePluginBridge.makeSeries(for: makeMatch(providerID: "other")))
        XCTAssertNil(FootballLivePluginBridge.makeSeries(for: makeMatch(eventID: "bad/id")))
        XCTAssertNil(FootballLivePluginBridge.makeSeries(for: makeMatch(leagueSlug: nil)))
    }

    func testPartialScoreboardBatchKeepsOnlyCompleteLeagueResults() async throws {
        struct Stub: FootballLiveScoreboardProviding, FootballLiveDetailedScoreboardProviding {
            let completeMatch: FootballLiveMatch
            let partialMatch: FootballLiveMatch

            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
                let result = try await fetchScoreboardResult(leagueSlug: leagueSlug, date: date)
                guard result.isComplete else {
                    throw NSError(domain: "FootballLive.Test", code: 1)
                }
                return result.matches
            }

            func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
                if leagueSlug == "eng.1" {
                    return .success([completeMatch])
                }
                return .incomplete([partialMatch], reason: "httpStatus(400): incomplete test response")
            }
        }

        let complete = makeMatch("complete-event", leagueSlug: "eng.1")
        let partial = makeMatch("partial-event", leagueSlug: "esp.1")
        let service = ESPNFootballService(provider: Stub(completeMatch: complete, partialMatch: partial))
        let batch = try await service.fetchScoreboards(leagueSlugs: ["eng.1", "esp.1"])

        XCTAssertEqual(batch.successfulLeagueSlugs, ["eng.1"])
        XCTAssertEqual(batch.failedLeagueSlugs, ["esp.1"])
        XCTAssertEqual(batch.matches.map(\.id), ["complete-event"])
        XCTAssertEqual(batch.failureMessages["esp.1"], "httpStatus(400): incomplete test response")
        XCTAssertFalse(batch.isComplete)
    }

    @MainActor
    func testSuccessfulLeagueReplacementRetainsOnlyFailedLeagueSnapshot() {
        let oldEnglish = makeMatch("old-english", leagueSlug: "eng.1")
        let oldSpanish = makeMatch("old-spanish", leagueSlug: "esp.1")
        let freshEnglish = makeMatch("fresh-english", leagueSlug: "eng.1")

        let merged = FootballLiveStore.mergingFailedLeaguePartitions(
            accepted: [freshEnglish],
            current: [oldEnglish, oldSpanish],
            failedLeagueSlugs: ["esp.1"]
        )

        XCTAssertEqual(Set(merged.map(\.id)), Set(["fresh-english", "old-spanish"]))
    }


    @MainActor
    func testPartialUTCDateRefreshReplacesOnlySuccessfulDatePartition() {
        let formatter = ISO8601DateFormatter()
        let successfulDate = formatter.date(from: "2026-12-04T23:00:00Z")!
        let failedDate = formatter.date(from: "2026-12-05T01:00:00Z")!

        var oldSuccessful = makeMatch("old-successful-date", leagueSlug: "eng.1")
        oldSuccessful.kickoffAt = successfulDate
        var oldFailed = makeMatch("old-failed-date", leagueSlug: "eng.1")
        oldFailed.kickoffAt = failedDate
        let oldUndated = makeMatch("old-undated", leagueSlug: "eng.1")
        let otherLeague = makeMatch("other-league", leagueSlug: "esp.1")
        var newSuccessful = makeMatch("new-successful-date", leagueSlug: "eng.1")
        newSuccessful.kickoffAt = successfulDate

        XCTAssertEqual(FootballLiveStore.utcDatePartitionKey(for: successfulDate), "20261204")

        let merged = FootballLiveStore.mergingLeagueDatePartitions(
            accepted: [newSuccessful],
            current: [oldSuccessful, oldFailed, oldUndated, otherLeague],
            leagueSlug: "eng.1",
            successfulDateKeys: ["20261204"],
            replaceWholeLeague: false
        )

        XCTAssertEqual(
            Set(merged.map(\.id)),
            Set(["new-successful-date", "old-failed-date", "old-undated", "other-league"])
        )

        let emptySuccessfulDate = FootballLiveStore.mergingLeagueDatePartitions(
            accepted: [],
            current: [oldSuccessful, oldFailed, oldUndated, otherLeague],
            leagueSlug: "eng.1",
            successfulDateKeys: ["20261204"],
            replaceWholeLeague: false
        )
        XCTAssertEqual(
            Set(emptySuccessfulDate.map(\.id)),
            Set(["old-failed-date", "old-undated", "other-league"])
        )
    }

    func testPartialUTCDateResultStillPublishesItsSuccessfulDateMatches() async throws {
        struct Stub: FootballLiveScoreboardProviding, FootballLiveDetailedScoreboardProviding {
            let partialMatch: FootballLiveMatch

            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
                let result = try await fetchScoreboardResult(leagueSlug: leagueSlug, date: date)
                return result.matches
            }

            func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
                .incomplete(
                    [partialMatch],
                    reason: "httpStatus(400): second UTC date unavailable",
                    successfulDateKeys: ["20261204"],
                    failedDateKeys: ["20261205"]
                )
            }
        }

        let partialMatch = makeMatch("successful-utc-date", leagueSlug: "eng.1")
        let service = ESPNFootballService(provider: Stub(partialMatch: partialMatch))
        let batch = try await service.fetchScoreboards(leagueSlugs: ["eng.1"])

        XCTAssertEqual(batch.failedLeagueSlugs, ["eng.1"])
        XCTAssertEqual(batch.matches.map(\.id), ["successful-utc-date"])
        XCTAssertFalse(batch.isComplete)
    }


    func testServicePublishesOnlyMergedRetryResultToStoreCallback() async throws {
        actor AttemptCounter {
            private var count = 0
            func next() -> Int { count += 1; return count }
            func value() -> Int { count }
        }
        actor CallbackRecorder {
            private var values: [(Bool, Set<String>, Set<String>)] = []
            func record(_ result: FootballLeagueScoreboardResult?) {
                values.append((result?.isComplete ?? false, result?.successfulDateKeys ?? [], result?.failedDateKeys ?? []))
            }
            func snapshot() -> [(Bool, Set<String>, Set<String>)] { values }
        }
        struct Stub: FootballLiveScoreboardProviding, FootballLiveDetailedScoreboardProviding {
            let counter: AttemptCounter
            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] { [] }
            func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
                if await counter.next() == 1 {
                    return .incomplete(
                        [], reason: "first attempt partial",
                        successfulDateKeys: ["20261204"],
                        failedDateKeys: ["20261205"]
                    )
                }
                return .incomplete(
                    [], reason: "retry complementary partial",
                    successfulDateKeys: ["20261205"],
                    failedDateKeys: ["20261204"]
                )
            }
        }

        let callbacks = CallbackRecorder()
        let service = ESPNFootballService(provider: Stub(counter: AttemptCounter()))
        let batch = try await service.fetchScoreboards(
            leagueSlugs: ["eng.1"],
            onLeagueResult: { _, result, _ in await callbacks.record(result) }
        )
        let recorded = await callbacks.snapshot()

        XCTAssertTrue(batch.isComplete)
        XCTAssertEqual(recorded.count, 1)
        XCTAssertTrue(recorded[0].0)
        XCTAssertEqual(recorded[0].1, ["20261204", "20261205"])
        XCTAssertTrue(recorded[0].2.isEmpty)
    }

    func testServicePublishesFastLeagueBeforeSlowerLeagueFinishes() async throws {
        actor CallbackRecorder {
            private var slugs: [String] = []
            func record(_ slug: String) { slugs.append(slug) }
            func snapshot() -> [String] { slugs }
        }
        struct DelayedStub: FootballLiveScoreboardProviding, FootballLiveDetailedScoreboardProviding {
            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] { [] }
            func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
                if leagueSlug == "esp.1" {
                    try await Task.sleep(nanoseconds: 1_200_000_000)
                }
                return .success([])
            }
        }

        let recorder = CallbackRecorder()
        let service = ESPNFootballService(provider: DelayedStub())
        let task = Task {
            try await service.fetchScoreboards(
                leagueSlugs: ["eng.1", "esp.1"],
                onLeagueResult: { slug, _, _ in await recorder.record(slug) }
            )
        }

        try await Task.sleep(nanoseconds: 150_000_000)
        let earlyCallbacks = await recorder.snapshot()
        XCTAssertEqual(earlyCallbacks, ["eng.1"])
        _ = try await task.value
        let finalCallbacks = await recorder.snapshot()
        XCTAssertEqual(finalCallbacks, ["eng.1", "esp.1"])
    }

    func testRetryCombinesComplementarySuccessfulUTCDatePartitions() async throws {
        actor AttemptCounter {
            private var count = 0
            func next() -> Int {
                count += 1
                return count
            }
        }
        struct Stub: FootballLiveScoreboardProviding, FootballLiveDetailedScoreboardProviding {
            let counter: AttemptCounter
            let firstDateMatch: FootballLiveMatch
            let secondDateMatch: FootballLiveMatch

            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
                let result = try await fetchScoreboardResult(leagueSlug: leagueSlug, date: date)
                return result.matches
            }

            func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
                if await counter.next() == 1 {
                    return .incomplete(
                        [firstDateMatch],
                        reason: "temporary network failure",
                        successfulDateKeys: ["20261204"],
                        failedDateKeys: ["20261205"]
                    )
                }
                return .incomplete(
                    [secondDateMatch],
                    reason: "temporary network failure",
                    successfulDateKeys: ["20261205"],
                    failedDateKeys: ["20261204"]
                )
            }
        }

        let first = makeMatch("first-date-event", leagueSlug: "eng.1")
        let second = makeMatch("second-date-event", leagueSlug: "eng.1")
        let service = ESPNFootballService(provider: Stub(
            counter: AttemptCounter(),
            firstDateMatch: first,
            secondDateMatch: second
        ))

        let batch = try await service.fetchScoreboards(leagueSlugs: ["eng.1"])

        XCTAssertTrue(batch.isComplete)
        XCTAssertEqual(batch.successfulLeagueSlugs, ["eng.1"])
        XCTAssertTrue(batch.failedLeagueSlugs.isEmpty)
        XCTAssertEqual(Set(batch.matches.map(\.id)), Set(["first-date-event", "second-date-event"]))
    }


    func testRetryIsNotSuppressedByPermanentFailureOnAnotherUTCDate() async throws {
        actor AttemptCounter {
            private var count = 0
            func next() -> Int {
                count += 1
                return count
            }
        }
        struct Stub: FootballLiveScoreboardProviding, FootballLiveDetailedScoreboardProviding {
            let counter: AttemptCounter
            let recoveredMatch: FootballLiveMatch

            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
                let result = try await fetchScoreboardResult(leagueSlug: leagueSlug, date: date)
                return result.matches
            }

            func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
                if await counter.next() == 1 {
                    return .incomplete(
                        [],
                        reason: "httpStatus(400): first UTC date; temporary network failure: second UTC date",
                        failedDateKeys: ["20261204", "20261205"]
                    )
                }
                return .success(
                    [recoveredMatch],
                    successfulDateKeys: ["20261204", "20261205"]
                )
            }
        }

        let recovered = makeMatch("recovered-event", leagueSlug: "eng.1")
        let service = ESPNFootballService(provider: Stub(counter: AttemptCounter(), recoveredMatch: recovered))
        let batch = try await service.fetchScoreboards(leagueSlugs: ["eng.1"])

        XCTAssertTrue(batch.isComplete)
        XCTAssertEqual(batch.successfulLeagueSlugs, ["eng.1"])
        XCTAssertEqual(batch.matches.map(\.id), ["recovered-event"])
    }


    func testRetryAttemptMergeRetainsDifferentFailedUTCDatePartitions() {
        let first = FootballLeagueScoreboardResult.incomplete(
            [], reason: "first attempt failed Dec 04",
            failedDateKeys: ["20261204"]
        )
        let second = FootballLeagueScoreboardResult.incomplete(
            [], reason: "retry failed Dec 05",
            failedDateKeys: ["20261205"]
        )

        let merged = ESPNFootballService.mergingIncompleteAttempts(first, second)

        XCTAssertFalse(merged.isComplete)
        XCTAssertEqual(merged.failedDateKeys, ["20261204", "20261205"])
    }

    func testRetryAttemptMergeClearsOnlyDatesConfirmedByEitherAttempt() {
        let first = FootballLeagueScoreboardResult.incomplete(
            [], reason: "Dec 04 failed; Dec 05 unavailable",
            successfulDateKeys: ["20261205"],
            failedDateKeys: ["20261204"]
        )
        let second = FootballLeagueScoreboardResult.incomplete(
            [], reason: "Dec 04 recovered; Dec 05 failed",
            successfulDateKeys: ["20261204"],
            failedDateKeys: ["20261205"]
        )

        let merged = ESPNFootballService.mergingIncompleteAttempts(first, second)

        XCTAssertTrue(merged.isComplete)
        XCTAssertEqual(merged.successfulDateKeys, ["20261204", "20261205"])
        XCTAssertTrue(merged.failedDateKeys.isEmpty)
    }

    @MainActor
    func testUnpartitionedIncompleteResultExpandsOnlyUnconfirmedUTCDateKeys() throws {
        let localDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-05T00:00:00Z"))
        let allKeys = Set(
            ESPNFootballProvider.utcDaysCovering(localDate: localDate)
                .map { FootballLiveStore.utcDatePartitionKey(for: $0) }
        )
        let confirmedKey = try XCTUnwrap(allKeys.sorted().first)

        let expanded = FootballLiveStore.expandedFailedDateKeys(
            failedDateKeys: ["all"],
            successfulDateKeys: [confirmedKey],
            isComplete: false,
            localDate: localDate
        )
        XCTAssertEqual(expanded, allKeys.subtracting([confirmedKey]))

        let emptyFailureKeys = FootballLiveStore.expandedFailedDateKeys(
            failedDateKeys: [],
            successfulDateKeys: [],
            isComplete: false,
            localDate: localDate
        )
        XCTAssertEqual(emptyFailureKeys, allKeys)

        let complete = FootballLiveStore.expandedFailedDateKeys(
            failedDateKeys: ["all"],
            successfulDateKeys: ["all"],
            isComplete: true,
            localDate: localDate
        )
        XCTAssertTrue(complete.isEmpty)
    }

    @MainActor
    func testInitialProviderFailureIsAttributedToEveryUTCPartitionForSelectedLocalDate() async throws {
        struct FailingProvider: FootballLiveScoreboardProviding {
            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] {
                throw URLError(.timedOut)
            }
        }

        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-05T00:00:00Z"))
        let expectedKeys = Set(
            ESPNFootballProvider.utcDaysCovering(localDate: date)
                .map { FootballLiveStore.utcDatePartitionKey(for: $0) }
        )
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FootballInitialFailureTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FootballLiveStore(
            service: ESPNFootballService(provider: FailingProvider()),
            cache: FootballLiveCache(directory: directory)
        )

        await store.load(leagueSlugs: ["eng.1"], date: date, forceRefresh: true)

        let failedKeys = store.failedDatePartitionsForScheduling(leagueSlugs: ["eng.1"])
        XCTAssertEqual(
            failedKeys,
            Set(expectedKeys.map { "eng.1|\($0)" })
        )
        for key in expectedKeys {
            XCTAssertEqual(
                store.datePartitionFailureStreak(leagueSlug: "eng.1", utcDateKey: key),
                1,
                "A fully failed league refresh must be counted once after its retry is exhausted"
            )
        }
    }

    @MainActor
    func testPartialDateFailureIncrementsOnlyFailedPartitionOnce() async throws {
        struct PartialProvider: FootballLiveScoreboardProviding, FootballLiveDetailedScoreboardProviding {
            let successfulKey: String?
            let failedKey: String

            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] { [] }
            func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
                .incomplete(
                    [], reason: "httpStatus(400): selected UTC date unavailable",
                    successfulDateKeys: successfulKey.map { Set([$0]) } ?? [],
                    failedDateKeys: [failedKey]
                )
            }
        }

        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-05T00:00:00Z"))
        let keys = ESPNFootballProvider.utcDaysCovering(localDate: date)
            .map { FootballLiveStore.utcDatePartitionKey(for: $0) }
        let failedKey = try XCTUnwrap(keys.last)
        let successfulKey = keys.count > 1 ? keys.first : nil
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FootballPartialFailureTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FootballLiveStore(
            service: ESPNFootballService(provider: PartialProvider(successfulKey: successfulKey, failedKey: failedKey)),
            cache: FootballLiveCache(directory: directory)
        )

        await store.load(leagueSlugs: ["eng.1"], date: date, forceRefresh: true)

        XCTAssertEqual(store.datePartitionFailureStreak(leagueSlug: "eng.1", utcDateKey: failedKey), 1)
        if let successfulKey {
            XCTAssertEqual(store.datePartitionFailureStreak(leagueSlug: "eng.1", utcDateKey: successfulKey), 0)
        }
    }

    @MainActor
    func testIntermediateFailureFollowedByCompleteRetryDoesNotIncrementStoreFailureStreak() async throws {
        actor AttemptCounter {
            private var count = 0
            func next() -> Int { count += 1; return count }
            func value() -> Int { count }
        }
        struct RetryProvider: FootballLiveScoreboardProviding, FootballLiveDetailedScoreboardProviding {
            let counter: AttemptCounter
            let dateKeys: Set<String>

            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] { [] }
            func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
                if await counter.next() == 1 {
                    return .incomplete(
                        [], reason: "temporary network failure",
                        failedDateKeys: dateKeys
                    )
                }
                return .success([], successfulDateKeys: dateKeys)
            }
        }

        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-05T00:00:00Z"))
        let dateKeys = Set(
            ESPNFootballProvider.utcDaysCovering(localDate: date)
                .map { FootballLiveStore.utcDatePartitionKey(for: $0) }
        )
        let counter = AttemptCounter()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FootballRetryRecoveryTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FootballLiveStore(
            service: ESPNFootballService(provider: RetryProvider(counter: counter, dateKeys: dateKeys)),
            cache: FootballLiveCache(directory: directory)
        )

        await store.load(leagueSlugs: ["eng.1"], date: date, forceRefresh: true)

        let attemptCount = await counter.value()
        XCTAssertEqual(attemptCount, 2)
        XCTAssertTrue(store.failedDatePartitionsForScheduling(leagueSlugs: ["eng.1"]).isEmpty)
        for key in dateKeys {
            XCTAssertEqual(store.datePartitionFailureStreak(leagueSlug: "eng.1", utcDateKey: key), 0)
        }
    }

    func testFootballLiveCacheReadsVersionOneSnapshotWithoutRetryMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FootballLiveLegacyCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cacheKey = "eng.1|20261205|tz=UTC"
        let now = Date()
        let snapshot = FootballLiveCacheSnapshot(
            schemaVersion: 1,
            providerID: "espn",
            cacheKey: cacheKey,
            savedAt: now,
            expiresAt: now.addingTimeInterval(600),
            matches: [],
            datePartitionFailures: nil
        )
        let raw = Data(("espn|scoreboard|" + cacheKey).utf8).base64EncodedString()
        let safe = raw.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        let url = directory.appendingPathComponent(safe + ".json")
        var legacyJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any]
        )
        legacyJSON.removeValue(forKey: "datePartitionFailures")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyJSON)
        try legacyData.write(to: url, options: .atomic)

        let cache = FootballLiveCache(directory: directory)
        let restored = await cache.read(providerID: "espn", cacheKey: cacheKey, now: now)
        XCTAssertNotNil(restored)
        XCTAssertTrue(restored?.datePartitionFailures.isEmpty ?? false)
        await cache.removeAll()
    }

    func testFootballLiveCachePersistsDatePartitionRetryState() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FootballLiveCacheTests-\(UUID().uuidString)", isDirectory: true)
        let cache = FootballLiveCache(directory: directory)
        let now = Date()
        let key = "eng.1|20261205"
        let failure = FootballLiveDatePartitionFailureSnapshot(
            failureStreak: 2,
            message: "temporary network failure",
            retryNotBefore: now.addingTimeInterval(60)
        )

        await cache.write(
            matches: [], providerID: "espn", cacheKey: "eng.1|20261205|tz=UTC",
            ttl: 0, datePartitionFailures: [key: failure], now: now
        )
        // A new cache actor over the same directory simulates a fresh app process.
        let restoredCache = FootballLiveCache(directory: directory)
        let restored = await restoredCache.read(
            providerID: "espn", cacheKey: "eng.1|20261205|tz=UTC",
            now: now.addingTimeInterval(1)
        )

        XCTAssertEqual(restored?.datePartitionFailures[key]?.failureStreak, 2)
        XCTAssertEqual(restored?.datePartitionFailures[key]?.message, "temporary network failure")
        XCTAssertEqual(restored?.datePartitionFailures[key]?.retryNotBefore, failure.retryNotBefore)
        await restoredCache.removeAll()
    }

    func testFootballLiveCacheRejectsOutOfOrderOlderSnapshotWrites() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("FootballLiveCacheOrderingTests-\(UUID().uuidString)", isDirectory: true)
        let cache = FootballLiveCache(directory: directory)
        let older = Date(timeIntervalSince1970: 1_800_000_000)
        let newer = older.addingTimeInterval(30)
        let key = "eng.1|20261205"
        let newerFailure = FootballLiveDatePartitionFailureSnapshot(
            failureStreak: 3,
            message: "newer failure state",
            retryNotBefore: newer.addingTimeInterval(300)
        )
        let olderFailure = FootballLiveDatePartitionFailureSnapshot(
            failureStreak: 1,
            message: "older failure state",
            retryNotBefore: older.addingTimeInterval(120)
        )

        await cache.write(
            matches: [], providerID: "espn", cacheKey: "eng.1|20261205|tz=UTC",
            ttl: 600, datePartitionFailures: [key: newerFailure], now: newer
        )
        await cache.write(
            matches: [], providerID: "espn", cacheKey: "eng.1|20261205|tz=UTC",
            ttl: 600, datePartitionFailures: [key: olderFailure], now: older
        )

        let restored = await cache.read(
            providerID: "espn", cacheKey: "eng.1|20261205|tz=UTC", now: newer.addingTimeInterval(1)
        )
        XCTAssertEqual(restored?.savedAt, newer)
        XCTAssertEqual(restored?.datePartitionFailures[key]?.failureStreak, 3)
        XCTAssertEqual(restored?.datePartitionFailures[key]?.message, "newer failure state")
        await cache.removeAll()
    }

    func testServiceFetchesExactlyOneUTCDatePartitionAndPropagatesRefreshID() async throws {
        actor RequestRecorder {
            private var calls: [String] = []
            func record(_ value: String) { calls.append(value) }
            func values() -> [String] { calls }
        }
        struct Stub: FootballLiveScoreboardProviding, FootballLiveTraceableScoreboardProviding {
            let recorder: RequestRecorder
            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] { [] }
            func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult {
                .success([])
            }
            func fetchScoreboardResult(leagueSlug: String, date: Date?, refreshID: String) async throws -> FootballLeagueScoreboardResult {
                await recorder.record("local|\(refreshID)")
                return .success([])
            }
            func fetchScoreboardResult(leagueSlug: String, utcDateKey: String) async throws -> FootballLeagueScoreboardResult {
                await recorder.record("utc|\(utcDateKey)|legacy")
                return .success([], successfulDateKeys: [utcDateKey])
            }
            func fetchScoreboardResult(leagueSlug: String, utcDateKey: String, refreshID: String) async throws -> FootballLeagueScoreboardResult {
                await recorder.record("utc|\(utcDateKey)|\(refreshID)")
                return .success([], successfulDateKeys: [utcDateKey])
            }
        }

        let recorder = RequestRecorder()
        let service = ESPNFootballService(provider: Stub(recorder: recorder))
        let result = try await service.fetchScoreboardPartition(
            leagueSlug: "eng.1", utcDateKey: "20261204", refreshID: "refresh-test-001"
        )

        XCTAssertTrue(result.isComplete)
        XCTAssertEqual(result.successfulDateKeys, ["20261204"])
        let calls = await recorder.values()
        XCTAssertEqual(calls, ["utc|20261204|refresh-test-001"])

        _ = try await service.fetchScoreboards(
            leagueSlugs: ["eng.1"], refreshID: "refresh-initial-002"
        )
        let allCalls = await recorder.values()
        XCTAssertEqual(allCalls, [
            "utc|20261204|refresh-test-001",
            "local|refresh-initial-002"
        ])
    }

    func testServicePropagatesRefreshIDToDetailAndSingleMatchSnapshotProviders() async {
        enum ExpectedError: Error { case stopAfterRecording }
        actor RequestRecorder {
            private var calls: [String] = []
            func record(_ value: String) { calls.append(value) }
            func values() -> [String] { calls }
        }
        struct Stub: FootballLiveScoreboardProviding, FootballLiveTraceableMatchDetailProviding, FootballLiveTraceableMatchSnapshotProviding {
            let recorder: RequestRecorder
            func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch] { [] }
            func fetchMatchDetail(leagueSlug: String, eventID: String) async throws -> FootballLiveMatchDetailPayload {
                throw ExpectedError.stopAfterRecording
            }
            func fetchMatchDetail(leagueSlug: String, eventID: String, refreshID: String) async throws -> FootballLiveMatchDetailPayload {
                await recorder.record("detail|\(refreshID)")
                throw ExpectedError.stopAfterRecording
            }
            func fetchMatchSnapshot(leagueSlug: String, eventID: String) async throws -> FootballLiveMatchSnapshot {
                throw ExpectedError.stopAfterRecording
            }
            func fetchMatchSnapshot(leagueSlug: String, eventID: String, refreshID: String) async throws -> FootballLiveMatchSnapshot {
                await recorder.record("snapshot|\(refreshID)")
                throw ExpectedError.stopAfterRecording
            }
        }

        let recorder = RequestRecorder()
        let service = ESPNFootballService(provider: Stub(recorder: recorder))
        do {
            _ = try await service.fetchMatchDetail(leagueSlug: "eng.1", eventID: "123", refreshID: "detail-refresh")
        } catch {}
        do {
            _ = try await service.fetchMatchSnapshot(leagueSlug: "eng.1", eventID: "123", refreshID: "snapshot-refresh")
        } catch {}

        let calls = await recorder.values()
        XCTAssertEqual(calls, ["detail|detail-refresh", "snapshot|snapshot-refresh"])
    }

    func testESPNRequestLimiterRemovesCancelledQueuedWaiterWithoutLeakingPermit() async throws {
        let suffix = UUID().uuidString
        let retryKey = "football.test.retry.\(suffix)"
        let rateKey = "football.test.rate.\(suffix)"
        let limitedAtKey = "football.test.limitedAt.\(suffix)"
        defer {
            UserDefaults.standard.removeObject(forKey: retryKey)
            UserDefaults.standard.removeObject(forKey: rateKey)
            UserDefaults.standard.removeObject(forKey: limitedAtKey)
        }

        let limiter = ESPNRequestLimiter(
            limit: 1,
            retryDeadlineKey: retryKey,
            requestRateKey: rateKey,
            lastRateLimitKey: limitedAtKey
        )
        try await limiter.acquire()

        let queued = Task {
            try await limiter.acquire()
            await limiter.release()
        }
        for _ in 0..<100 {
            if await limiter.queuedRequestCount() == 1 { break }
            await Task.yield()
        }
        let queuedBeforeCancellation = await limiter.queuedRequestCount()
        XCTAssertEqual(queuedBeforeCancellation, 1)

        queued.cancel()
        do {
            try await queued.value
            XCTFail("A cancelled permit waiter must return without waiting for a release")
        } catch is CancellationError {
            // Expected: cancellation removes the waiter before it owns a permit.
        } catch {
            XCTFail("Unexpected permit waiter error: \(error)")
        }

        let queuedAfterCancellation = await limiter.queuedRequestCount()
        XCTAssertEqual(queuedAfterCancellation, 0)
        await limiter.release()

        // The permit released by the original owner remains available.
        try await limiter.acquire()
        await limiter.release()
    }

    func testESPNRequestBudgetRefundRestoresPreflightCancellationToken() async throws {
        let suffix = UUID().uuidString
        let retryKey = "football.test.budget.retry.\(suffix)"
        let rateKey = "football.test.budget.rate.\(suffix)"
        let limitedAtKey = "football.test.budget.limitedAt.\(suffix)"
        defer {
            UserDefaults.standard.removeObject(forKey: retryKey)
            UserDefaults.standard.removeObject(forKey: rateKey)
            UserDefaults.standard.removeObject(forKey: limitedAtKey)
        }

        let limiter = ESPNRequestLimiter(
            limit: 3,
            retryDeadlineKey: retryKey,
            requestRateKey: rateKey,
            lastRateLimitKey: limitedAtKey
        )
        let initial = await limiter.availableRequestBudgetTokens()
        try await limiter.waitForRequestBudget(priority: .matchDetail)
        let reserved = await limiter.availableRequestBudgetTokens()
        await limiter.refundRequestBudget()
        let refunded = await limiter.availableRequestBudgetTokens()

        XCTAssertEqual(reserved, initial - 1, accuracy: 0.01)
        XCTAssertEqual(refunded, initial, accuracy: 0.01)
    }

    func testESPNLimiterReservesOnePermitForScoreboardOverDetailTraffic() async throws {
        let suffix = UUID().uuidString
        let retryKey = "football.test.priority.retry.\(suffix)"
        let rateKey = "football.test.priority.rate.\(suffix)"
        let limitedAtKey = "football.test.priority.limitedAt.\(suffix)"
        defer {
            UserDefaults.standard.removeObject(forKey: retryKey)
            UserDefaults.standard.removeObject(forKey: rateKey)
            UserDefaults.standard.removeObject(forKey: limitedAtKey)
        }

        let limiter = ESPNRequestLimiter(
            limit: 3,
            retryDeadlineKey: retryKey,
            requestRateKey: rateKey,
            lastRateLimitKey: limitedAtKey
        )
        try await limiter.acquire(priority: .matchDetail)
        try await limiter.acquire(priority: .matchDetail)

        let thirdDetail = Task {
            try await limiter.acquire(priority: .matchDetail)
            await limiter.release(priority: .matchDetail)
        }
        for _ in 0..<100 {
            if await limiter.queuedRequestCount() == 1 { break }
            await Task.yield()
        }
        let queuedDetailCount = await limiter.queuedRequestCount()
        XCTAssertEqual(queuedDetailCount, 1,
                       "详情请求不能占用为完整赛程保留的第三个并发许可")

        // A scoreboard request must still enter immediately while two detail requests run.
        try await limiter.acquire(priority: .scoreboard)
        await limiter.release(priority: .scoreboard)

        // Releasing one detail request hands the permit to the queued detail waiter.
        await limiter.release(priority: .matchDetail)
        try await thirdDetail.value
        await limiter.release(priority: .matchDetail)
        let queuedAfterHandoff = await limiter.queuedRequestCount()
        XCTAssertEqual(queuedAfterHandoff, 0)
    }

    func testScoreboardCoalescerKeepsSharedRequestWhenOneWaiterCancels() async throws {
        actor CancellationProbe {
            private var cancelled = false
            func markCancelled() { cancelled = true }
            func wasCancelled() -> Bool { cancelled }
        }
        actor RequestGate {
            private var releaseContinuation: CheckedContinuation<Void, Never>?
            private var startedContinuation: CheckedContinuation<Void, Never>?
            func wait() async {
                await withCheckedContinuation { continuation in
                    releaseContinuation = continuation
                    startedContinuation?.resume()
                    startedContinuation = nil
                }
            }
            func waitUntilStarted() async {
                if releaseContinuation != nil { return }
                await withCheckedContinuation { startedContinuation = $0 }
            }
            func release() {
                releaseContinuation?.resume()
                releaseContinuation = nil
            }
        }

        let coalescer = ESPNScoreboardRequestCoalescer()
        let probe = CancellationProbe()
        let gate = RequestGate()
        let operation: @Sendable () async -> ESPNScoreboardRequestCoalescer.Outcome = {
            await withTaskCancellationHandler {
                await gate.wait()
                return (nil, nil)
            } onCancel: {
                Task { await probe.markCancelled() }
            }
        }
        let first = Task { await coalescer.fetch(key: "shared-request", operation: operation) }
        await gate.waitUntilStarted()
        let second = Task { await coalescer.fetch(key: "shared-request", operation: operation) }
        for _ in 0..<100 {
            if await coalescer.waiterCount(for: "shared-request") == 2 { break }
            await Task.yield()
        }
        let sharedWaiterCount = await coalescer.waiterCount(for: "shared-request")
        XCTAssertEqual(sharedWaiterCount, 2)

        first.cancel()
        // A cancelled waiter must return before the shared operation is released.
        let firstOutcome = await first.value
        XCTAssertEqual(firstOutcome.1, "cancelled")

        let remainingWaiterCount = await coalescer.waiterCount(for: "shared-request")
        let cancelledAfterFirstWaiter = await probe.wasCancelled()
        XCTAssertEqual(remainingWaiterCount, 1)
        XCTAssertFalse(cancelledAfterFirstWaiter)

        await gate.release()
        _ = await second.value
        let cancelledAfterSharedCompletion = await probe.wasCancelled()
        XCTAssertFalse(cancelledAfterSharedCompletion)
    }

    func testScoreboardCoalescerCancelsUnderlyingRequestAfterLastWaiterLeaves() async throws {
        actor CancellationProbe {
            private var cancelled = false
            func markCancelled() { cancelled = true }
            func wasCancelled() -> Bool { cancelled }
        }

        let coalescer = ESPNScoreboardRequestCoalescer()
        let probe = CancellationProbe()
        let operation: @Sendable () async -> ESPNScoreboardRequestCoalescer.Outcome = {
            await withTaskCancellationHandler {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                return (nil, nil)
            } onCancel: {
                Task { await probe.markCancelled() }
            }
        }
        let first = Task { await coalescer.fetch(key: "last-waiter", operation: operation) }
        for _ in 0..<100 {
            if await coalescer.waiterCount(for: "last-waiter") == 1 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let second = Task { await coalescer.fetch(key: "last-waiter", operation: operation) }
        for _ in 0..<100 {
            if await coalescer.waiterCount(for: "last-waiter") == 2 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let twoWaiters = await coalescer.waiterCount(for: "last-waiter")
        XCTAssertEqual(twoWaiters, 2)

        first.cancel()
        let firstOutcome = await first.value
        XCTAssertEqual(firstOutcome.1, "cancelled")
        let cancelledWithOneWaiterRemaining = await probe.wasCancelled()
        XCTAssertFalse(cancelledWithOneWaiterRemaining, "The shared request must survive while one waiter remains")

        second.cancel()
        // The final waiter returns immediately and causes the shared operation to cancel.
        let waiterOutcome = await second.value
        XCTAssertEqual(waiterOutcome.1, "cancelled")
        for _ in 0..<100 {
            let wasCancelled = await probe.wasCancelled()
            if wasCancelled { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let underlyingWasCancelled = await probe.wasCancelled()
        XCTAssertTrue(underlyingWasCancelled)
    }

    @MainActor
    func testResponseMetadataMapsToExactUTCDatePartition() {
        XCTAssertEqual(
            FootballLiveStore.responseDatePartitionKey(
                leagueSlug: "eng.1",
                requestLabel: "scoreboard:eng.1:20261205"
            ),
            "eng.1|20261205"
        )
        XCTAssertNil(
            FootballLiveStore.responseDatePartitionKey(
                leagueSlug: "eng.1",
                requestLabel: "scoreboard:esp.1:20261205"
            )
        )
        XCTAssertNil(
            FootballLiveStore.responseDatePartitionKey(
                leagueSlug: "eng.1",
                requestLabel: "detail:eng.1:event-123"
            )
        )
    }

    @MainActor
    func testCompleteLocalDayResponseDoesNotReplaceWholeLeague() throws {
        XCTAssertFalse(
            FootballLiveStore.shouldReplaceWholeLeague(
                successfulDateKeys: ["20261204", "20261205"]
            )
        )
        XCTAssertTrue(
            FootballLiveStore.shouldReplaceWholeLeague(successfulDateKeys: ["all"])
        )

        let formatter = ISO8601DateFormatter()
        var oldSelectedDate = makeMatch("old-selected-date")
        oldSelectedDate.kickoffAt = try XCTUnwrap(formatter.date(from: "2026-12-04T12:00:00Z"))
        var oldOtherDate = makeMatch("old-other-date")
        oldOtherDate.kickoffAt = try XCTUnwrap(formatter.date(from: "2026-12-06T12:00:00Z"))
        var incoming = makeMatch("new-selected-date")
        incoming.kickoffAt = try XCTUnwrap(formatter.date(from: "2026-12-04T13:00:00Z"))

        let merged = FootballLiveStore.mergingLeagueDatePartitions(
            accepted: [incoming],
            current: [oldSelectedDate, oldOtherDate],
            leagueSlug: "eng.1",
            successfulDateKeys: ["20261204", "20261205"],
            replaceWholeLeague: FootballLiveStore.shouldReplaceWholeLeague(
                successfulDateKeys: ["20261204", "20261205"]
            )
        )
        XCTAssertEqual(Set(merged.map(\\.id)), Set(["new-selected-date", "old-other-date"]))
    }

    @MainActor
    func testUnpartitionedFailuresExpandToLocalUTCDateKeysWithoutOverridingSuccesses() throws {
        let localDate = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-05T00:00:00Z"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))

        let expanded = FootballLiveStore.expandedFailedDateKeys(
            failedDateKeys: ["all"],
            successfulDateKeys: ["20261204"],
            isComplete: false,
            localDate: localDate,
            timeZone: tokyo
        )
        XCTAssertEqual(expanded, ["20261205"])

        let specific = FootballLiveStore.expandedFailedDateKeys(
            failedDateKeys: ["20261205"],
            successfulDateKeys: ["20261204"],
            isComplete: false,
            localDate: localDate,
            timeZone: tokyo
        )
        XCTAssertEqual(specific, ["20261205"])

        let complete = FootballLiveStore.expandedFailedDateKeys(
            failedDateKeys: ["all"],
            successfulDateKeys: ["all"],
            isComplete: true,
            localDate: localDate,
            timeZone: tokyo
        )
        XCTAssertTrue(complete.isEmpty)
    }

    @MainActor
    func testDatePartitionBackoffGrowsAndCaps() {
        XCTAssertEqual(FootballLiveStore.datePartitionBackoff(for: 1), 30)
        XCTAssertEqual(FootballLiveStore.datePartitionBackoff(for: 2), 60)
        XCTAssertEqual(FootballLiveStore.datePartitionBackoff(for: 3), 120)
        XCTAssertEqual(FootballLiveStore.datePartitionBackoff(for: 4), 240)
        XCTAssertEqual(FootballLiveStore.datePartitionBackoff(for: 9), 300)
    }

    @MainActor
    func testSchedulerUsesPersistedRetryDeadlineWithoutAddingSecondBackoff() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let futureDeadline = now.addingTimeInterval(90)
        let expiredDeadline = now.addingTimeInterval(-90)

        XCTAssertEqual(
            FootballLiveScheduler.datePartitionRetryDueAt(
                retryNotBefore: futureDeadline, failureStreak: 2, now: now
            ),
            futureDeadline
        )
        XCTAssertEqual(
            FootballLiveScheduler.datePartitionRetryDueAt(
                retryNotBefore: expiredDeadline, failureStreak: 2, now: now
            ),
            now
        )
        XCTAssertEqual(
            FootballLiveScheduler.datePartitionRetryDueAt(
                retryNotBefore: nil, failureStreak: 2, now: now
            ),
            now.addingTimeInterval(60)
        )
    }

    @MainActor
    func testSchedulerExpandsDeviceLocalDaysIntoUTCPartitionsIncludingDST() throws {
        func instant(_ value: String) throws -> Date {
            try XCTUnwrap(ISO8601DateFormatter().date(from: value))
        }
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let newYork = try XCTUnwrap(TimeZone(identifier: "America/New_York"))

        XCTAssertEqual(
            FootballLiveScheduler.utcDateKeysCoveringLocalDate(try instant("2026-12-05T00:00:00Z"), timeZone: tokyo),
            ["20261204", "20261205"]
        )
        XCTAssertEqual(
            FootballLiveScheduler.utcDateKeysCoveringLocalDate(try instant("2026-12-05T00:00:00Z"), timeZone: losAngeles),
            ["20261205", "20261206"]
        )
        XCTAssertEqual(
            FootballLiveScheduler.utcDateKeysCoveringLocalDate(try instant("2026-03-08T00:00:00Z"), timeZone: newYork),
            ["20260308", "20260309"]
        )
        XCTAssertEqual(
            FootballLiveScheduler.utcDateKeysCoveringLocalDate(try instant("2026-11-01T00:00:00Z"), timeZone: newYork),
            ["20261101", "20261102"]
        )
    }

    @MainActor
    func testScheduleCacheKeyIsScopedToDeviceTimezone() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-05T00:00:00Z"))
        let tokyo = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let losAngeles = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))

        let tokyoKey = FootballLiveStore.makeCacheKey(slugs: ["eng.1"], date: date, timeZone: tokyo)
        let losAngelesKey = FootballLiveStore.makeCacheKey(slugs: ["eng.1"], date: date, timeZone: losAngeles)
        let allTokyoKey = FootballLiveStore.makeCacheKey(slugs: ["eng.1"], date: nil, timeZone: tokyo)

        XCTAssertNotEqual(tokyoKey, losAngelesKey)
        XCTAssertTrue(tokyoKey.hasSuffix("|tz=Asia/Tokyo"))
        XCTAssertTrue(losAngelesKey.hasSuffix("|tz=America/Los_Angeles"))
        XCTAssertTrue(allTokyoKey.hasSuffix("|all|tz=Asia/Tokyo"))
    }


}
