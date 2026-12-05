import Foundation

protocol FootballLiveScoreboardProviding: Sendable {
    func fetchScoreboard(leagueSlug: String, date: Date?) async throws -> [FootballLiveMatch]
}

/// Rich provider result: a decoded but incomplete response must not be treated as a
/// successful empty scoreboard.
struct FootballLeagueScoreboardResult: Sendable {
    let matches: [FootballLiveMatch]
    let isComplete: Bool
    let failureMessage: String?
    let retryNotBefore: Date?
    let responseMetadata: [ESPNResponseMetadata]
    /// UTC YYYYMMDD partitions whose scoreboard responses were fully decoded and mapped.
    /// "all" represents an unpartitioned request (date == nil).
    let successfulDateKeys: Set<String>
    let failedDateKeys: Set<String>
    /// Per-UTC-date error detail, kept separate so permanent failures do not inherit
    /// a neighboring date's transient retry policy.
    let failureMessagesByDateKey: [String: String]
    let retryNotBeforeByDateKey: [String: Date]

    static func success(
        _ matches: [FootballLiveMatch],
        responseMetadata: [ESPNResponseMetadata] = [],
        successfulDateKeys: Set<String> = ["all"],
        failureMessagesByDateKey: [String: String] = [:],
        retryNotBeforeByDateKey: [String: Date] = [:]
    ) -> Self {
        Self(
            matches: matches, isComplete: true, failureMessage: nil, retryNotBefore: nil,
            responseMetadata: responseMetadata, successfulDateKeys: successfulDateKeys, failedDateKeys: [],
            failureMessagesByDateKey: failureMessagesByDateKey,
            retryNotBeforeByDateKey: retryNotBeforeByDateKey
        )
    }

    static func incomplete(
        _ matches: [FootballLiveMatch],
        reason: String,
        retryNotBefore: Date? = nil,
        responseMetadata: [ESPNResponseMetadata] = [],
        successfulDateKeys: Set<String> = [],
        failedDateKeys: Set<String> = ["all"],
        failureMessagesByDateKey: [String: String] = [:],
        retryNotBeforeByDateKey: [String: Date] = [:]
    ) -> Self {
        Self(
            matches: matches, isComplete: false, failureMessage: reason, retryNotBefore: retryNotBefore,
            responseMetadata: responseMetadata, successfulDateKeys: successfulDateKeys, failedDateKeys: failedDateKeys,
            failureMessagesByDateKey: failureMessagesByDateKey,
            retryNotBeforeByDateKey: retryNotBeforeByDateKey
        )
    }
}

protocol FootballLiveDatePartitionProviding: Sendable {
    func fetchScoreboardResult(leagueSlug: String, utcDateKey: String) async throws -> FootballLeagueScoreboardResult
}

protocol FootballLiveDetailedScoreboardProviding: Sendable {
    func fetchScoreboardResult(leagueSlug: String, date: Date?) async throws -> FootballLeagueScoreboardResult
}

protocol FootballLiveTraceableScoreboardProviding: FootballLiveDetailedScoreboardProviding, FootballLiveDatePartitionProviding {
    func fetchScoreboardResult(leagueSlug: String, date: Date?, refreshID: String) async throws -> FootballLeagueScoreboardResult
    func fetchScoreboardResult(leagueSlug: String, utcDateKey: String, refreshID: String) async throws -> FootballLeagueScoreboardResult
}

protocol FootballLiveTraceableMatchDetailProviding: FootballLiveMatchDetailProviding {
    func fetchMatchDetail(leagueSlug: String, eventID: String, refreshID: String) async throws -> FootballLiveMatchDetailPayload
}

protocol FootballLiveTraceableMatchSnapshotProviding: FootballLiveMatchSnapshotProviding {
    func fetchMatchSnapshot(leagueSlug: String, eventID: String, refreshID: String) async throws -> FootballLiveMatchSnapshot
}

/// The batch preserves per-league outcomes so the Store can update successful
/// partitions while retaining the last confirmed snapshot for failed leagues.
struct FootballLiveScoreboardBatch: Sendable {
    let matches: [FootballLiveMatch]
    let successfulLeagueSlugs: Set<String>
    let failedLeagueSlugs: Set<String>
    let failureMessages: [String: String]
    let retryNotBefore: Date?

    var isComplete: Bool { failedLeagueSlugs.isEmpty }
}

actor ESPNScoreboardRequestCoalescer {
    typealias Outcome = (FootballLeagueScoreboardResult?, String?)

    private struct Waiter {
        let continuation: CheckedContinuation<Outcome, Never>
    }

    private var tasks: [String: Task<Void, Never>] = [:]
    private var tokens: [String: UUID] = [:]
    private var waiters: [String: [UUID: Waiter]] = [:]

    func fetch(
        key: String,
        operation: @escaping @Sendable () async -> Outcome
    ) async -> Outcome {
        let waiterID = UUID()
        let token = tokens[key] ?? UUID()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if tokens[key] == nil {
                    tokens[key] = token
                    tasks[key] = Task {
                        let outcome = await operation()
                        await self.complete(key: key, token: token, outcome: outcome)
                    }
                }
                waiters[key, default: [:]][waiterID] = Waiter(continuation: continuation)

                // Cancellation can precede continuation registration. The handler's
                // actor hop is queued behind this synchronous registration, but this
                // check also handles an already-cancelled caller without waiting.
                if Task.isCancelled {
                    cancelWaiter(key: key, token: token, waiterID: waiterID)
                }
            }
        } onCancel: {
            Task {
                await self.cancelWaiter(key: key, token: token, waiterID: waiterID)
            }
        }
    }

    func waiterCount(for key: String) -> Int { waiters[key]?.count ?? 0 }

    private func complete(key: String, token: UUID, outcome: Outcome) {
        guard tokens[key] == token else { return }
        let currentWaiters = waiters.removeValue(forKey: key) ?? [:]
        tasks[key] = nil
        tokens[key] = nil
        for waiter in currentWaiters.values {
            waiter.continuation.resume(returning: outcome)
        }
    }

    private func cancelWaiter(key: String, token: UUID, waiterID: UUID) {
        guard tokens[key] == token,
              let waiter = waiters[key]?.removeValue(forKey: waiterID) else { return }
        waiter.continuation.resume(returning: (nil, "cancelled"))

        guard waiters[key]?.isEmpty == true else { return }
        waiters[key] = nil
        let task = tasks.removeValue(forKey: key)
        tokens[key] = nil
        task?.cancel()
    }
}

final class ESPNFootballService: Sendable {
    private let provider: FootballLiveScoreboardProviding
    private let maximumConcurrentLeagues = 3
    private let inFlightScoreboards = ESPNScoreboardRequestCoalescer()
    private let requestScopeID = UUID().uuidString

    init(provider: FootballLiveScoreboardProviding = ESPNFootballProvider()) {
        self.provider = provider
    }

    func fetchScoreboards(
        leagueSlugs: [String],
        date: Date? = nil,
        refreshID: String = UUID().uuidString,
        onLeagueResult: (@Sendable (String, FootballLeagueScoreboardResult?, String?) async -> Void)? = nil
    ) async throws -> FootballLiveScoreboardBatch {
        var seenSlugs = Set<String>()
        let slugs = leagueSlugs.filter { ESPNFootballProvider.isValidLeagueSlug($0) && seenSlugs.insert($0).inserted }
        guard !slugs.isEmpty else {
            return FootballLiveScoreboardBatch(matches: [], successfulLeagueSlugs: [], failedLeagueSlugs: [], failureMessages: [:], retryNotBefore: nil)
        }

        let results = await fetchLeagues(
            indices: Array(slugs.indices),
            slugs: slugs,
            date: date,
            refreshID: refreshID,
            onLeagueResult: onLeagueResult
        )

        try Task.checkCancellation()
        var matchesByID: [String: FootballLiveMatch] = [:]
        var successful = Set<String>()
        var failed: Set<String> = []
        var failureMessages: [String: String] = [:]

        for (index, result, failure) in results {
            let slug = slugs[index]
            guard let result else {
                // A cancelled coalesced waiter is not an ESPN failure. It must not
                // poison the batch's retry state or surface as a failed league.
                if failure == "cancelled" { continue }
                failed.insert(slug)
                failureMessages[slug] = failure ?? "Scoreboard response incomplete"
                continue
            }
            if result.isComplete {
                successful.insert(slug)
            } else {
                failed.insert(slug)
                failureMessages[slug] = result.failureMessage ?? "Scoreboard response incomplete"
            }

            // A partially successful league still contributes its complete UTC-date
            // partitions. The Store will replace only those dates and retain failed dates.
            guard result.isComplete || !result.successfulDateKeys.isEmpty else { continue }
            for match in result.matches {
                if let current = matchesByID[match.id] {
                    matchesByID[match.id] = Self.preferredSnapshot(current, match)
                } else {
                    matchesByID[match.id] = match
                }
            }
        }

        let hasUsablePartialResults = results.contains {
            guard let result = $0.1 else { return false }
            return !result.isComplete && !result.successfulDateKeys.isEmpty
        }
        if successful.isEmpty && !hasUsablePartialResults {
            if case nil = onLeagueResult {
                let detail = failureMessages.sorted { $0.key < $1.key }
                    .map { "\($0.key): \($0.value)" }.joined(separator: "; ")
                throw NSError(domain: "FootballLive.ESPN", code: -1,
                              userInfo: [NSLocalizedDescriptionKey: detail.isEmpty ? "All league scoreboards failed" : detail])
            }
        }

        return FootballLiveScoreboardBatch(
            matches: Array(matchesByID.values),
            successfulLeagueSlugs: successful,
            failedLeagueSlugs: failed,
            failureMessages: failureMessages,
            retryNotBefore: results.compactMap { $0.1?.retryNotBefore }.max()
        )
    }

    private func fetchLeagues(
        indices: [Int],
        slugs: [String],
        date: Date?,
        refreshID: String,
        onLeagueResult: (@Sendable (String, FootballLeagueScoreboardResult?, String?) async -> Void)?
    ) async -> [(Int, FootballLeagueScoreboardResult?, String?)] {
        let concurrency = maximumConcurrentLeagues
        return await withTaskGroup(
            of: (Int, FootballLeagueScoreboardResult?, String?).self,
            returning: [(Int, FootballLeagueScoreboardResult?, String?)].self
        ) { group in
            var nextIndex = 0
            for _ in 0..<min(concurrency, indices.count) {
                let slugIndex = indices[nextIndex]
                nextIndex += 1
                group.addTask {
                    let item = await self.fetchLeagueWithRetry(
                        index: slugIndex, slug: slugs[slugIndex], date: date, refreshID: refreshID
                    )
                    if !Task.isCancelled {
                        await onLeagueResult?(slugs[slugIndex], item.1, item.2)
                    }
                    return item
                }
            }

            var collected: [(Int, FootballLeagueScoreboardResult?, String?)] = []
            while let item = await group.next() {
                collected.append(item)
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                if nextIndex < indices.count {
                    let slugIndex = indices[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let value = await self.fetchLeagueWithRetry(
                            index: slugIndex, slug: slugs[slugIndex], date: date, refreshID: refreshID
                        )
                        if !Task.isCancelled {
                            await onLeagueResult?(slugs[slugIndex], value.1, value.2)
                        }
                        return value
                    }
                }
            }
            return collected.sorted { $0.0 < $1.0 }
        }
    }

    private func fetchLeagueWithRetry(
        index: Int,
        slug: String,
        date: Date?,
        refreshID: String
    ) async -> (Int, FootballLeagueScoreboardResult?, String?) {
        let key = "\(requestScopeID)|\(slug)|\(date.map { String(Int($0.timeIntervalSince1970)) } ?? "all")"
        let first = await inFlightScoreboards.fetch(key: key) {
            let item = await Self.fetchLeague(
                provider: self.provider, index: index, slug: slug, date: date, refreshID: refreshID
            )
            return (item.1, item.2)
        }
        guard !Task.isCancelled else { return (index, nil, "cancelled") }

        let failure = first.0?.failureMessage ?? first.1
        let retryable = first.0.map { result in
            result.failureMessagesByDateKey.isEmpty
                ? (failure.map(Self.isRetryableFailure) ?? true)
                : result.failureMessagesByDateKey.values.contains(where: Self.isRetryableFailure)
        } ?? (failure.map(Self.isRetryableFailure) ?? true)
        guard first.0?.isComplete != true, retryable else {
            return (index, first.0, first.1)
        }

        do {
            try await Task.sleep(nanoseconds: 700_000_000)
            try Task.checkCancellation()
        } catch {
            return (index, nil, "cancelled")
        }
        let second = await inFlightScoreboards.fetch(key: key) {
            let item = await Self.fetchLeague(
                provider: self.provider, index: index, slug: slug, date: date, refreshID: refreshID
            )
            return (item.1, item.2)
        }
        guard !Task.isCancelled else { return (index, nil, "cancelled") }

        if first.0 != nil && second.0 == nil { return (index, first.0, first.1) }
        if let old = first.0, let new = second.0, !old.isComplete, !new.isComplete {
            return (index, Self.mergingIncompleteAttempts(old, new), nil)
        }
        if let old = first.0, old.isComplete, second.0?.isComplete != true {
            return (index, old, first.1)
        }
        return (index, second.0, second.1)
    }

    private static func fetchLeague(
        provider: FootballLiveScoreboardProviding,
        index: Int,
        slug: String,
        date: Date?,
        refreshID: String
    ) async -> (Int, FootballLeagueScoreboardResult?, String?) {
        do {
            if let traceable = provider as? FootballLiveTraceableScoreboardProviding {
                return (index, try await traceable.fetchScoreboardResult(leagueSlug: slug, date: date, refreshID: refreshID), nil)
            }
            if let detailed = provider as? FootballLiveDetailedScoreboardProviding {
                return (index, try await detailed.fetchScoreboardResult(leagueSlug: slug, date: date), nil)
            }
            return (index, .success(try await provider.fetchScoreboard(leagueSlug: slug, date: date)), nil)
        } catch is CancellationError {
            return (index, nil, "cancelled")
        } catch {
            return (index, nil, String(describing: error))
        }
    }

    static func isRetryableFailure(_ message: String) -> Bool {
        if message.contains("rateLimited") || message.contains("httpStatus(429)") { return false }

        let pattern = #"httpStatus\((\d{3})\)"#
        let expression = try? NSRegularExpression(pattern: pattern)
        let fullRange = NSRange(message.startIndex..<message.endIndex, in: message)
        let statuses = (expression?.matches(in: message, range: fullRange) ?? []).compactMap { match -> Int? in
            guard let range = Range(match.range(at: 1), in: message) else { return nil }
            return Int(message[range])
        }
        if statuses.contains(408) || statuses.contains(where: { $0 >= 500 }) {
            return true
        }
        guard !statuses.isEmpty else { return true }

        // A permanent HTTP error in one UTC date must not suppress retry for a
        // separate date that failed due to a transient transport problem.
        return [
            "network", "connection", "offline", "timeout", "timed out",
            "NSURLErrorDomain", "temporarily"
        ].contains { message.localizedCaseInsensitiveContains($0) }
    }

    /// A retry may succeed for a different UTC date than the first attempt.
    /// Combine date partitions across attempts instead of discarding one usable half.
    static func mergingIncompleteAttempts(
        _ first: FootballLeagueScoreboardResult,
        _ second: FootballLeagueScoreboardResult
    ) -> FootballLeagueScoreboardResult {
        let successfulDateKeys = first.successfulDateKeys.union(second.successfulDateKeys)
        let failedDateKeys: Set<String>
        if successfulDateKeys.contains("all") {
            failedDateKeys = []
        } else if first.failedDateKeys.contains("all") || second.failedDateKeys.contains("all") {
            // An unpartitioned failure cannot be narrowed safely by a date-aware retry.
            failedDateKeys = ["all"]
        } else {
            // A date remains failed unless at least one attempt confirmed that date.
            // Intersection would incorrectly erase failures that moved between attempts.
            failedDateKeys = first.failedDateKeys.union(second.failedDateKeys).subtracting(successfulDateKeys)
        }
        var matchesByID: [String: FootballLiveMatch] = [:]
        for match in first.matches + second.matches {
            if let current = matchesByID[match.id] {
                matchesByID[match.id] = preferredSnapshot(current, match)
            } else {
                matchesByID[match.id] = match
            }
        }
        let matches = Array(matchesByID.values)
        let metadata = first.responseMetadata + second.responseMetadata
        if failedDateKeys.isEmpty {
            return .success(
                matches,
                responseMetadata: metadata,
                successfulDateKeys: successfulDateKeys
            )
        }
        let reasons = [first.failureMessage, second.failureMessage].compactMap { $0 }
        var failureMessagesByDateKey = first.failureMessagesByDateKey
        for (dateKey, message) in second.failureMessagesByDateKey {
            failureMessagesByDateKey[dateKey] = message
        }
        var retryNotBeforeByDateKey = first.retryNotBeforeByDateKey
        for (dateKey, deadline) in second.retryNotBeforeByDateKey {
            retryNotBeforeByDateKey[dateKey] = max(retryNotBeforeByDateKey[dateKey] ?? .distantPast, deadline)
        }
        // Legacy/custom providers may expose only one aggregate Retry-After. Associate
        // it with that attempt's failed date keys before merging, so a recovered date
        // cannot impose its cooldown on a different date that remains failed.
        if let deadline = first.retryNotBefore {
            for dateKey in first.failedDateKeys where dateKey != "all" {
                retryNotBeforeByDateKey[dateKey] = max(retryNotBeforeByDateKey[dateKey] ?? .distantPast, deadline)
            }
        }
        if let deadline = second.retryNotBefore {
            for dateKey in second.failedDateKeys where dateKey != "all" {
                retryNotBeforeByDateKey[dateKey] = max(retryNotBeforeByDateKey[dateKey] ?? .distantPast, deadline)
            }
        }
        for dateKey in successfulDateKeys {
            failureMessagesByDateKey[dateKey] = nil
            retryNotBeforeByDateKey[dateKey] = nil
        }
        if !failedDateKeys.contains("all") {
            failureMessagesByDateKey = failureMessagesByDateKey.filter { failedDateKeys.contains($0.key) }
            retryNotBeforeByDateKey = retryNotBeforeByDateKey.filter { failedDateKeys.contains($0.key) }
        }
        let retryAt = failedDateKeys.contains("all")
            ? [first.retryNotBefore, second.retryNotBefore].compactMap { $0 }.max()
            : retryNotBeforeByDateKey.values.max()
        return .incomplete(
            matches,
            reason: reasons.joined(separator: "; "),
            retryNotBefore: retryAt,
            responseMetadata: metadata,
            successfulDateKeys: successfulDateKeys,
            failedDateKeys: failedDateKeys,
            failureMessagesByDateKey: failureMessagesByDateKey,
            retryNotBeforeByDateKey: retryNotBeforeByDateKey
        )
    }

    private static func preferredSnapshot(_ lhs: FootballLiveMatch, _ rhs: FootballLiveMatch) -> FootballLiveMatch {
        func rank(_ state: FootballLiveMatchState) -> Int {
            switch state {
            case .finished: return 5
            case .penalties: return 4
            case .extraTime: return 3
            case .live, .halftime: return 2
            case .scheduled, .postponed, .suspended, .cancelled: return 1
            case .unknown: return 0
            }
        }
        if rank(rhs.state) != rank(lhs.state) { return rank(rhs.state) > rank(lhs.state) ? rhs : lhs }
        return rhs.receivedAt >= lhs.receivedAt ? lhs.mergingScoreboardUpdate(rhs) : rhs.mergingScoreboardUpdate(lhs)
    }

    /// Refresh one UTC date partition independently from its neighboring dates.
    func fetchScoreboardPartition(leagueSlug: String, utcDateKey: String, refreshID: String = UUID().uuidString) async throws -> FootballLeagueScoreboardResult {
        guard ESPNFootballProvider.isValidLeagueSlug(leagueSlug),
              utcDateKey.count == 8,
              utcDateKey.allSatisfy({ $0.isNumber }) else {
            throw ESPNFootballProviderError.invalidResponse
        }
        guard let partitionProvider = provider as? FootballLiveDatePartitionProviding else {
            throw NSError(
                domain: "FootballLive.ESPN",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "Provider does not support independent UTC date partitions"]
            )
        }
        let key = "\(requestScopeID)|\(leagueSlug)|utc:\(utcDateKey)"
        let outcome = await inFlightScoreboards.fetch(key: key) {
            do {
                if let traceable = partitionProvider as? FootballLiveTraceableScoreboardProviding {
                    return (try await traceable.fetchScoreboardResult(leagueSlug: leagueSlug, utcDateKey: utcDateKey, refreshID: refreshID), nil)
                }
                return (try await partitionProvider.fetchScoreboardResult(leagueSlug: leagueSlug, utcDateKey: utcDateKey), nil)
            } catch is CancellationError {
                return (nil, "cancelled")
            } catch {
                return (nil, String(describing: error))
            }
        }
        try Task.checkCancellation()
        if let result = outcome.0 { return result }
        throw NSError(
            domain: "FootballLive.ESPN",
            code: -4,
            userInfo: [NSLocalizedDescriptionKey: outcome.1 ?? "UTC date partition request failed"]
        )
    }

    func fetchMatchDetail(leagueSlug: String, eventID: String, refreshID: String = UUID().uuidString) async throws -> FootballLiveMatchDetailPayload {
        guard ESPNFootballProvider.isValidLeagueSlug(leagueSlug),
              ESPNFootballProvider.isValidEventID(eventID) else {
            throw ESPNFootballProviderError.invalidEventID
        }
        guard let detailProvider = provider as? FootballLiveMatchDetailProviding else {
            throw ESPNFootballProviderError.invalidResponse
        }
        if let traceable = detailProvider as? FootballLiveTraceableMatchDetailProviding {
            return try await traceable.fetchMatchDetail(leagueSlug: leagueSlug, eventID: eventID, refreshID: refreshID)
        }
        return try await detailProvider.fetchMatchDetail(leagueSlug: leagueSlug, eventID: eventID)
    }

    /// Single-fixture refresh stays separate from the league scoreboard path.
    func fetchMatchSnapshot(leagueSlug: String, eventID: String, refreshID: String = UUID().uuidString) async throws -> FootballLiveMatchSnapshot {
        guard ESPNFootballProvider.isValidLeagueSlug(leagueSlug),
              ESPNFootballProvider.isValidEventID(eventID) else {
            throw ESPNFootballProviderError.invalidEventID
        }
        guard let snapshotProvider = provider as? FootballLiveMatchSnapshotProviding else {
            throw ESPNFootballProviderError.invalidResponse
        }
        if let traceable = snapshotProvider as? FootballLiveTraceableMatchSnapshotProviding {
            return try await traceable.fetchMatchSnapshot(leagueSlug: leagueSlug, eventID: eventID, refreshID: refreshID)
        }
        return try await snapshotProvider.fetchMatchSnapshot(leagueSlug: leagueSlug, eventID: eventID)
    }
}
