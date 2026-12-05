import Foundation

enum ESPNRequestPriority: Int, Sendable {
    /// Complete date partitions establish the authoritative match list and take precedence.
    case scoreboard = 0
    /// Live fixture snapshots correct stale scoreboard states after the partition pass.
    case liveCorrection = 1
    /// Match detail payloads are supplementary and must not delay scoreboards.
    case matchDetail = 2
    /// Directory and diagnostic requests are lowest priority.
    case background = 3

    /// Select the first request in the best priority tier, preserving FIFO order for ties.
    static func nextWaiterIndex(priorities: [ESPNRequestPriority]) -> Int? {
        priorities.indices.min { lhs, rhs in
            priorities[lhs].rawValue == priorities[rhs].rawValue
                ? lhs < rhs
                : priorities[lhs].rawValue < priorities[rhs].rawValue
        }
    }

    static func maximumConcurrentNonScoreboardRequests(limit: Int) -> Int {
        max(1, limit - 1)
    }
}

actor ESPNRequestLimiter {
    private let limit: Int
    private let retryDeadlineKey: String
    private let requestRateKey: String
    private let lastRateLimitKey: String
    private let maximumRequestsPerMinute = 24.0
    private let minimumRequestsPerMinute = 6.0
    /// A bounded cold-start burst above the sustained 24/min rate. This is not a
    /// concurrency increase: the limiter still allows at most three in-flight requests,
    /// and the burst empties into the normal refill bucket afterwards.
    private let burstCapacity = 8.0
    private var requestsPerMinute = 24.0
    private var budgetTokens = 8.0
    private var lastBudgetRefillAt = Date()
    private var lastRateLimitAt: Date?
    private var blockedUntil: Date?
    private struct PermitWaiter {
        let priority: ESPNRequestPriority
        let continuation: CheckedContinuation<Bool, Never>
    }

    private var activeRequests = 0
    /// Keep one permit available for scoreboard work; corrections/details share the other two.
    private var activeNonScoreboardRequests = 0
    private var waiters: [UUID: PermitWaiter] = [:]
    private var waiterOrder: [UUID] = []
    private var budgetWaiters: [UUID: ESPNRequestPriority] = [:]
    private var budgetWaiterOrder: [UUID] = []

    init(
        limit: Int,
        retryDeadlineKey: String = "football.live.espn.retryNotBefore",
        requestRateKey: String = "football.live.espn.requestsPerMinute",
        lastRateLimitKey: String = "football.live.espn.lastRateLimitAt"
    ) {
        self.limit = max(1, limit)
        self.retryDeadlineKey = retryDeadlineKey
        self.requestRateKey = requestRateKey
        self.lastRateLimitKey = lastRateLimitKey
        self.blockedUntil = UserDefaults.standard.object(forKey: retryDeadlineKey) as? Date
        let storedRate = UserDefaults.standard.double(forKey: requestRateKey)
        if storedRate > 0 {
            self.requestsPerMinute = min(maximumRequestsPerMinute, max(minimumRequestsPerMinute, storedRate))
        }
        self.lastRateLimitAt = UserDefaults.standard.object(forKey: lastRateLimitKey) as? Date
    }

    /// Persist the upstream rate-limit window so an app restart cannot immediately
    /// reissue ESPN traffic before the server's Retry-After deadline.
    func deferRequests(until date: Date) {
        let effectiveDeadline = max(blockedUntil ?? .distantPast, date)
        let rateLimitedAt = Date()
        blockedUntil = effectiveDeadline
        lastRateLimitAt = rateLimitedAt
        requestsPerMinute = max(minimumRequestsPerMinute, requestsPerMinute * 0.5)
        budgetTokens = min(budgetTokens, 1)
        UserDefaults.standard.set(effectiveDeadline, forKey: retryDeadlineKey)
        UserDefaults.standard.set(requestsPerMinute, forKey: requestRateKey)
        UserDefaults.standard.set(rateLimitedAt, forKey: lastRateLimitKey)
    }

    /// A process-wide token bucket bounds all ESPN endpoints, not only scoreboard tasks.
    /// The bounded burst accommodates a cold-start league batch; sustained traffic is
    /// capped at 24 requests/minute and automatically reduced after HTTP 429.
    func waitForRequestBudget(priority: ESPNRequestPriority = .background) async throws {
        let waiterID = UUID()
        budgetWaiters[waiterID] = priority
        budgetWaiterOrder.append(waiterID)
        defer {
            budgetWaiters[waiterID] = nil
            budgetWaiterOrder.removeAll { $0 == waiterID }
        }

        while true {
            try Task.checkCancellation()
            let now = Date()
            if let deadline = blockedUntil, deadline > now {
                let delay = min(max(0, deadline.timeIntervalSince(now)), Double(UInt64.max / 1_000_000_000))
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                continue
            }
            if blockedUntil != nil, (blockedUntil ?? .distantPast) <= now {
                blockedUntil = nil
                UserDefaults.standard.removeObject(forKey: retryDeadlineKey)
            }

            let elapsed = max(0, now.timeIntervalSince(lastBudgetRefillAt))
            if let lastRateLimitAt, now.timeIntervalSince(lastRateLimitAt) >= 60 {
                requestsPerMinute = min(maximumRequestsPerMinute, requestsPerMinute + elapsed / 60 * 2)
                UserDefaults.standard.set(requestsPerMinute, forKey: requestRateKey)
                if requestsPerMinute >= maximumRequestsPerMinute {
                    self.lastRateLimitAt = nil
                    UserDefaults.standard.removeObject(forKey: lastRateLimitKey)
                }
            }
            budgetTokens = min(
                burstCapacity,
                budgetTokens + elapsed * requestsPerMinute / 60
            )
            lastBudgetRefillAt = now

            if budgetTokens >= 1 {
                let priorities = budgetWaiterOrder.map { budgetWaiters[$0] ?? .background }
                if ESPNRequestPriority.nextWaiterIndex(priorities: priorities).map({ budgetWaiterOrder[$0] }) == waiterID {
                    budgetTokens -= 1
                    return
                }
            }

            // Keep budget waiting independent from concurrency permits. Short bounded
            // sleeps let newly-arrived scoreboard work jump ahead without burning tokens.
            let secondsUntilToken = max(0, (1 - budgetTokens) / max(0.01, requestsPerMinute / 60))
            let safeDelay = min(max(0.05, secondsUntilToken), 0.25)
            try await Task.sleep(nanoseconds: UInt64(safeDelay * 1_000_000_000))
        }
    }

    /// Return a token when cancellation happens after budget admission but before
    /// an HTTP attempt starts (for example while waiting for a concurrency permit).
    func refundRequestBudget() {
        budgetTokens = min(burstCapacity, budgetTokens + 1)
    }

    func waitForRateLimit() async throws {
        while let deadline = blockedUntil, deadline > Date() {
            try Task.checkCancellation()
            let delay = deadline.timeIntervalSinceNow
            let maximumSleepSeconds = Double(UInt64.max / 1_000_000_000)
            let safeDelay = min(max(0, delay), maximumSleepSeconds)
            try await Task.sleep(nanoseconds: UInt64(safeDelay * 1_000_000_000))
        }
        if blockedUntil != nil, (blockedUntil ?? .distantPast) <= Date() {
            blockedUntil = nil
            UserDefaults.standard.removeObject(forKey: retryDeadlineKey)
        }
    }

    func acquire(priority: ESPNRequestPriority = .matchDetail) async throws {
        let waiterID = UUID()
        let receivedPermit = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                } else if activeRequests < limit
                    && !waiterOrder.contains(where: { queuedID in
                        (waiters[queuedID]?.priority ?? .background).rawValue <= priority.rawValue
                    })
                    && (priority == .scoreboard || activeNonScoreboardRequests < ESPNRequestPriority.maximumConcurrentNonScoreboardRequests(limit: limit)) {
                    // A newly-arrived higher-priority request may use a free/reserved
                    // permit ahead of already-queued lower-priority work. Equal-tier
                    // waiters remain FIFO and cannot be overtaken.
                    activeRequests += 1
                    if priority != .scoreboard { activeNonScoreboardRequests += 1 }
                    continuation.resume(returning: true)
                } else {
                    waiters[waiterID] = PermitWaiter(priority: priority, continuation: continuation)
                    waiterOrder.append(waiterID)
                }
            }
        } onCancel: {
            Task {
                await self.cancelAcquire(waiterID: waiterID)
            }
        }
        guard receivedPermit else { throw CancellationError() }

        var ownsPermit = true
        do {
            try Task.checkCancellation()
            // Return the permit before waiting for Retry-After, then re-enter the
            // priority queue after the shared rate-limit deadline expires.
            while let deadline = blockedUntil, deadline > Date() {
                release(priority: priority)
                ownsPermit = false
                try await waitForRateLimit()
                try await acquire(priority: priority)
                ownsPermit = true
                try Task.checkCancellation()
            }
            if blockedUntil != nil, (blockedUntil ?? .distantPast) <= Date() {
                blockedUntil = nil
                UserDefaults.standard.removeObject(forKey: retryDeadlineKey)
            }
        } catch {
            if ownsPermit {
                release(priority: priority)
            }
            throw error
        }
    }

    private func cancelAcquire(waiterID: UUID) {
        guard let waiter = waiters.removeValue(forKey: waiterID) else { return }
        waiterOrder.removeAll { $0 == waiterID }
        waiter.continuation.resume(returning: false)
    }

    func queuedRequestCount() -> Int { waiters.count }
    func availableRequestBudgetTokens() -> Double { budgetTokens }

    func release(priority: ESPNRequestPriority = .matchDetail) {
        if priority != .scoreboard {
            activeNonScoreboardRequests = max(0, activeNonScoreboardRequests - 1)
        }

        // Scoreboard work may use the reserved slot. Lower-priority work shares at most
        // limit-1 permits, so detail/correction traffic cannot occupy all three slots.
        let eligibleIndices = waiterOrder.indices.filter { index in
            let queuedPriority = waiters[waiterOrder[index]]?.priority ?? .background
            return queuedPriority == .scoreboard ||
                activeNonScoreboardRequests < ESPNRequestPriority.maximumConcurrentNonScoreboardRequests(limit: limit)
        }
        let eligiblePriorities = eligibleIndices.map {
            waiters[waiterOrder[$0]]?.priority ?? .background
        }
        guard let selectedOffset = ESPNRequestPriority.nextWaiterIndex(priorities: eligiblePriorities) else {
            activeRequests = max(0, activeRequests - 1)
            return
        }
        let nextIndex = eligibleIndices[selectedOffset]
        let nextID = waiterOrder.remove(at: nextIndex)
        guard let waiter = waiters.removeValue(forKey: nextID) else {
            activeRequests = max(0, activeRequests - 1)
            return
        }
        if waiter.priority != .scoreboard { activeNonScoreboardRequests += 1 }
        waiter.continuation.resume(returning: true)
    }
}

struct ESPNResponseMetadata: Sendable, Equatable {
    let host: String?
    let receivedAt: Date
    let serverDate: Date?
    let lastModified: Date?
    let ageSeconds: Int?
    let entityTag: String?
    let cacheControl: String?
    let cacheStatus: String?
    let refreshID: String?
    let durationMilliseconds: Int?
    let statusCode: Int?
    let responseBytes: Int?
    let cacheDisposition: String?
    let requestLabel: String?

    var isLikelyCached: Bool {
        cacheDisposition == "revalidated-304" || (ageSeconds ?? 0) > 0 || (cacheStatus?.localizedCaseInsensitiveContains("hit") ?? false)
    }
}

private struct ESPNFetchedResponse {
    let data: Data
    let metadata: ESPNResponseMetadata
}

private actor ESPNConditionalResponseCache {
    struct Entry: Sendable {
        let data: Data
        let metadata: ESPNResponseMetadata
    }

    private let maximumEntries = 128
    private var entries: [String: Entry] = [:]

    func entry(for key: String) -> Entry? { entries[key] }
    func invalidate(for key: String) { entries[key] = nil }

    func store(_ entry: Entry, for key: String) {
        entries[key] = entry
        guard entries.count > maximumEntries else { return }
        let overflow = entries.count - maximumEntries
        let oldest = entries
            .sorted { $0.value.metadata.receivedAt < $1.value.metadata.receivedAt }
            .prefix(overflow)
            .map(\.key)
        for key in oldest { entries[key] = nil }
    }
}

enum ESPNFootballProviderError: Error {
    case invalidLeagueSlug
    case invalidEventID
    case invalidResponse
    case invalidHost
    case httpStatus(Int)
    case rateLimited(retryNotBefore: Date)

    var retryNotBefore: Date? {
        if case .rateLimited(let date) = self { return date }
        return nil
    }
}

final class ESPNFootballProvider: FootballLiveScoreboardProviding, FootballLiveTraceableScoreboardProviding, FootballLiveTraceableMatchDetailProviding, FootballLiveTraceableMatchSnapshotProviding, @unchecked Sendable {
    static let providerID = "espn"
    private static let requestLimiter = ESPNRequestLimiter(limit: 3)
    private static let conditionalResponseCache = ESPNConditionalResponseCache()
    private let session: URLSession
    private let hosts: [URL]

    /// All ESPN endpoints share one process-wide request budget, including scoreboard,
    /// single-event snapshots, summaries and league-directory lookups.
    private func performRequest(
        _ request: URLRequest,
        priority: ESPNRequestPriority = .background
    ) async throws -> (Data, URLResponse) {
        // Wait for the global rate budget before occupying one of the three scarce
        // in-flight permits. Otherwise a request can hold a permit while sleeping for
        // its next token and block a ready scoreboard/detail request behind it.
        try await Self.requestLimiter.waitForRateLimit()
        try await Self.requestLimiter.waitForRequestBudget(priority: priority)
        var acquiredPermit = false
        do {
            try Task.checkCancellation()
            try await Self.requestLimiter.acquire(priority: priority)
            acquiredPermit = true
            try Task.checkCancellation()
        } catch {
            // Cancellation after permit hand-off must return that permit exactly once.
            if acquiredPermit {
                await Self.requestLimiter.release(priority: priority)
            }
            // A token is charged for an attempted HTTP request, not for a cancelled
            // waiter that never reached URLSession.
            await Self.requestLimiter.refundRequestBudget()
            throw error
        }
        do {
            let response = try await session.data(for: request)
            // Close the permit hand-off race: persist a 429 deadline before releasing
            // the occupied slot to the next queued ESPN request.
            if let http = response.1 as? HTTPURLResponse, http.statusCode == 429 {
                let retryAt = http.value(forHTTPHeaderField: "Retry-After")
                    .flatMap { Self.retryDate($0) }
                    ?? Date().addingTimeInterval(30)
                await Self.requestLimiter.deferRequests(until: retryAt)
            }
            await Self.requestLimiter.release(priority: priority)
            return response
        } catch {
            await Self.requestLimiter.release(priority: priority)
            throw error
        }
    }

    init(session: URLSession? = nil, hosts: [URL] = [
        URL(string: "https://site.api.espn.com")!,
        URL(string: "https://site.web.api.espn.com")!
    ]) {
        if let session { self.session = session }
        else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForResource = 20
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpMaximumConnectionsPerHost = 3
            self.session = URLSession(configuration: configuration)
        }
        self.hosts = hosts
    }


    /// Loads ESPN's complete soccer league directory. Directory references are expanded
    /// into league metadata with bounded concurrency and cached for seven days.
    func fetchLeagueCatalog(forceRefresh: Bool = false) async throws -> [FootballLeagueOption] {
        let cacheKey = "football.live.espnLeagueCatalog.v3"
        if !forceRefresh,
           let cachedData = UserDefaults.standard.data(forKey: cacheKey),
           let cachedAt = UserDefaults.standard.object(forKey: cacheKey + ".date") as? Date,
           Date().timeIntervalSince(cachedAt) < 7 * 24 * 60 * 60,
           let cached = try? JSONDecoder().decode([FootballLeagueOption].self, from: cachedData),
           !cached.isEmpty {
            return cached
        }

        guard let directoryURL = URL(string: "https://sports.core.api.espn.com/v2/sports/soccer/leagues") else {
            throw ESPNFootballProviderError.invalidResponse
        }
        var references: [String] = []
        var page = 1
        var pageCount = 1
        repeat {
            try Task.checkCancellation()
            var components = URLComponents(url: directoryURL, resolvingAgainstBaseURL: false)
            components?.queryItems = [
                URLQueryItem(name: "limit", value: "100"),
                URLQueryItem(name: "page", value: String(page))
            ]
            guard let url = components?.url else { throw ESPNFootballProviderError.invalidResponse }
            var request = URLRequest(url: url)
            request.timeoutInterval = 20
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("iDuanJu/FootballLive", forHTTPHeaderField: "User-Agent")
            let (data, response) = try await performRequest(request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw ESPNFootballProviderError.invalidResponse
            }
            guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let items = root["items"] as? [[String: Any]] else {
                throw ESPNFootballProviderError.invalidResponse
            }
            references.append(contentsOf: items.compactMap { $0["$ref"] as? String })
            pageCount = max(1, root["pageCount"] as? Int ?? page)
            page += 1
        } while page <= pageCount && page <= 100

        var slugs: [String] = []
        var seen = Set<String>()
        for reference in references {
            guard let components = URLComponents(string: reference),
                  let slug = components.path.split(separator: "/").last.map(String.init),
                  Self.isValidLeagueSlug(slug), seen.insert(slug).inserted else { continue }
            slugs.append(slug)
        }
        guard !slugs.isEmpty else { throw ESPNFootballProviderError.invalidResponse }

        var options: [FootballLeagueOption] = []
        for start in stride(from: 0, to: slugs.count, by: 8) {
            try Task.checkCancellation()
            let batch = Array(slugs[start..<min(start + 8, slugs.count)])
            let resolved = await withTaskGroup(of: FootballLeagueOption.self, returning: [FootballLeagueOption].self) { group in
                for slug in batch {
                    group.addTask { await self.fetchLeagueOption(slug: slug) }
                }
                var values: [FootballLeagueOption] = []
                for await value in group { values.append(value) }
                return values
            }
            options.append(contentsOf: resolved)
        }

        let sorted = options.sorted {
            if $0.region != $1.region { return $0.region.localizedCompare($1.region) == .orderedAscending }
            return $0.name.localizedCompare($1.name) == .orderedAscending
        }
        if let encoded = try? JSONEncoder().encode(sorted) {
            UserDefaults.standard.set(encoded, forKey: cacheKey)
            UserDefaults.standard.set(Date(), forKey: cacheKey + ".date")
        }
        return sorted
    }

    private func fetchLeagueOption(slug: String) async -> FootballLeagueOption {
        guard let url = URL(string: "https://sports.core.api.espn.com/v2/sports/soccer/leagues/\(slug)") else {
            return FootballLeagueOption(slug: slug, name: slug, region: Self.region(for: slug), abbreviation: nil)
        }
        do {
            var request = URLRequest(url: url)
            request.timeoutInterval = 12
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let (data, response) = try await performRequest(request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return FootballLeagueOption(slug: slug, name: slug, region: Self.region(for: slug), abbreviation: nil)
            }
            let name = (json["name"] as? String)
                ?? (json["displayName"] as? String)
                ?? (json["shortName"] as? String)
                ?? (json["abbreviation"] as? String)
                ?? slug
            return FootballLeagueOption(
                slug: slug,
                name: name,
                region: Self.region(for: slug),
                abbreviation: json["abbreviation"] as? String
            )
        } catch {
            return FootballLeagueOption(slug: slug, name: slug, region: Self.region(for: slug), abbreviation: nil)
        }
    }

    private static func region(for slug: String) -> String {
        let prefix = slug.split(separator: ".").first.map(String.init) ?? slug
        if ["uefa", "fifa", "afc", "caf", "concacaf", "conmebol", "ofc", "intl"].contains(prefix) {
            return "洲际赛事 / 国家队"
        }

        // ESPN league slugs generally use a country/association prefix. Keep this
        // mapping explicit and deterministic; ESPN's league endpoint does not expose
        // a dependable country/continent field for every competition.
        let europe: Set<String> = [
            "eng", "esp", "ger", "ita", "fra", "ned", "por", "sco", "tur", "bel",
            "gre", "aut", "sui", "ukr", "rus", "irl", "nir", "wal", "den", "swe",
            "nor", "fin", "isl", "pol", "cze", "svk", "hun", "rou", "bul", "cro",
            "srb", "svn", "bih", "mkd", "alb", "mne", "lux", "mlt", "cyp", "est",
            "lat", "ltu", "geo", "arm", "aze", "isr", "kaz", "and", "far"
        ]
        let asia: Set<String> = [
            "chn", "jpn", "kor", "ind", "tha", "ksa", "qat", "uae", "irn",
            "irq", "uzb", "kgz", "tjk", "tkm", "hkg", "mac", "tpe", "idn", "mys",
            "sgp", "vnm", "phl", "ban", "pak", "nep", "sri", "mng", "bhr", "oma",
            "jor", "lib", "syr", "yem", "afg", "brn", "camb", "lao"
        ]
        let africa: Set<String> = [
            "rsa", "egy", "mar", "nga", "gha", "tun", "sen", "alg", "ang", "cmr",
            "civ", "cod", "cgo", "eth", "gab", "gam", "gui", "ken", "mali", "moz",
            "nam", "niger", "rwa", "slo", "som", "ssd", "sudan", "tza", "uga",
            "zam", "zim", "bfa", "ben", "bot", "bur", "cpv", "cha", "com", "les",
            "mad", "maw", "mau", "sey", "swz", "tog"
        ]
        let northAmerica: Set<String> = [
            "usa", "mex", "can", "crc", "hon", "jam", "pan", "gua", "slv", "cub",
            "hai", "tri", "ber", "nca", "dom", "pur", "atg", "aru", "bah", "bar",
            "blz", "dma", "grn", "skn", "lca", "vin"
        ]
        let southAmerica: Set<String> = [
            "bra", "arg", "col", "chi", "uru", "ecu", "per", "par", "bol", "ven", "guy", "sur"
        ]
        let oceania: Set<String> = ["aus", "nzl", "fij", "png", "sol", "van", "samoa", "tah", "cal"]
        if europe.contains(prefix) { return "欧洲" }
        if asia.contains(prefix) { return "亚洲" }
        if africa.contains(prefix) { return "非洲" }
        if northAmerica.contains(prefix) { return "北美洲" }
        if southAmerica.contains(prefix) { return "南美洲" }
        if oceania.contains(prefix) { return "大洋洲" }
        return "其他地区"
    }

    func fetchScoreboard(leagueSlug: String, date: Date? = nil) async throws -> [FootballLiveMatch] {
        let result = try await fetchScoreboardResult(leagueSlug: leagueSlug, date: date)
        guard result.isComplete else {
            throw NSError(domain: "FootballLive.ESPN", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: result.failureMessage ?? "Incomplete scoreboard"])
        }
        return result.matches
    }

    /// Retains date-level failures and parse incompleteness instead of flattening them
    /// into a seemingly complete league array.
    func fetchScoreboardResult(leagueSlug: String, date: Date? = nil) async throws -> FootballLeagueScoreboardResult {
        try await fetchScoreboardResult(leagueSlug: leagueSlug, date: date, refreshID: UUID().uuidString)
    }

    func fetchScoreboardResult(leagueSlug: String, date: Date?, refreshID: String) async throws -> FootballLeagueScoreboardResult {
        guard Self.isValidLeagueSlug(leagueSlug), !hosts.isEmpty else {
            throw ESPNFootballProviderError.invalidLeagueSlug
        }

        let queryDates: [Date?] = date.map { Self.utcDaysCovering(localDate: $0).map { Optional($0) } } ?? [nil]
        let batches = await fetchBatches(
            indices: Array(queryDates.indices),
            queryDates: queryDates,
            leagueSlug: leagueSlug,
            refreshID: refreshID
        )
        try Task.checkCancellation()

        var matchesByID: [String: FootballLiveMatch] = [:]
        var failures: [String] = []
        var retryDates: [Date] = []
        var responseMetadata: [ESPNResponseMetadata] = []
        var successfulDateKeys = Set<String>()
        var failedDateKeys = Set<String>()
        var failureMessagesByDateKey: [String: String] = [:]
        var retryNotBeforeByDateKey: [String: Date] = [:]
        for (index, data, failure, retryAt, metadata) in batches {
            let dateKey = Self.scoreboardDateKey(queryDates[index])
            if let retryAt {
                retryDates.append(retryAt)
                retryNotBeforeByDateKey[dateKey] = retryAt
            }
            if let metadata { responseMetadata.append(metadata) }
            if let failure {
                failedDateKeys.insert(dateKey)
                failureMessagesByDateKey[dateKey] = failure
                failures.append("UTC date \(queryDates[index].map { ISO8601DateFormatter().string(from: $0) } ?? "unspecified"): \(failure)")
                continue
            }
            guard let data else {
                failedDateKeys.insert(dateKey)
                failureMessagesByDateKey[dateKey] = "UTC date response missing"
                failures.append("UTC date response missing")
                continue
            }
            do {
                let payload = try JSONDecoder().decode(ESPNFootballScoreboardDTO.self, from: data)
                let diagnostics = ESPNFootballMapper.diagnose(payload, leagueSlug: leagueSlug)
                let observedAt = metadata?.receivedAt ?? Date()
                let sourceUpdatedAt = metadata?.lastModified
                let mapped = diagnostics.matches.map { candidate -> FootballLiveMatch in
                    var candidate = candidate
                    candidate.receivedAt = observedAt
                    candidate.sourceUpdatedAt = sourceUpdatedAt
                    return candidate
                }
                if !diagnostics.incompleteEventIDs.isEmpty {
                    failedDateKeys.insert(dateKey)
                    failureMessagesByDateKey[dateKey] = "Mapped \(mapped.count) matches; \(diagnostics.incompleteEventIDs.count) fixture-shaped events incomplete"
                    await invalidateConditionalResponse(host: metadata?.host) { host in
                        try Self.makeRequest(host: host, leagueSlug: leagueSlug, date: queryDates[index])
                    }
                    failures.append(
                        "Mapped \(mapped.count) matches; \(diagnostics.incompleteEventIDs.count) fixture-shaped events incomplete"
                    )
                    continue
                }
                successfulDateKeys.insert(dateKey)
                for match in mapped {
                    if let current = matchesByID[match.id] {
                        matchesByID[match.id] = Self.preferredSnapshot(current, match)
                    } else {
                        matchesByID[match.id] = match
                    }
                }
            } catch {
                failedDateKeys.insert(dateKey)
                failureMessagesByDateKey[dateKey] = "JSON decode failed: \(error)"
                await invalidateConditionalResponse(host: metadata?.host) { host in
                    try Self.makeRequest(host: host, leagueSlug: leagueSlug, date: queryDates[index])
                }
                failures.append("JSON decode failed: \(error)")
            }
        }

        let matches = Array(matchesByID.values)
        guard failures.isEmpty else {
            return .incomplete(
                matches,
                reason: failures.joined(separator: "; "),
                retryNotBefore: retryDates.max(),
                responseMetadata: responseMetadata,
                successfulDateKeys: successfulDateKeys,
                failedDateKeys: failedDateKeys,
                failureMessagesByDateKey: failureMessagesByDateKey,
                retryNotBeforeByDateKey: retryNotBeforeByDateKey
            )
        }
        return .success(matches, responseMetadata: responseMetadata, successfulDateKeys: successfulDateKeys)
    }

    /// Fetch exactly one ESPN UTC YYYYMMDD partition. This deliberately bypasses
    /// local-day expansion so the scheduler can retry a failed partition without
    /// re-requesting the neighboring UTC date.
    func fetchScoreboardResult(leagueSlug: String, utcDateKey: String) async throws -> FootballLeagueScoreboardResult {
        try await fetchScoreboardResult(leagueSlug: leagueSlug, utcDateKey: utcDateKey, refreshID: UUID().uuidString)
    }

    func fetchScoreboardResult(leagueSlug: String, utcDateKey: String, refreshID: String) async throws -> FootballLeagueScoreboardResult {
        guard Self.isValidLeagueSlug(leagueSlug),
              let utcDate = Self.utcDate(from: utcDateKey),
              !hosts.isEmpty else {
            throw ESPNFootballProviderError.invalidResponse
        }

        let batches = await fetchBatches(indices: [0], queryDates: [utcDate], leagueSlug: leagueSlug, refreshID: refreshID)
        try Task.checkCancellation()
        guard let batch = batches.first else {
            return .incomplete(
                [], reason: "UTC date response missing", failedDateKeys: [utcDateKey],
                failureMessagesByDateKey: [utcDateKey: "UTC date response missing"]
            )
        }
        let (_, data, failure, retryAt, metadata) = batch
        if let failure {
            return .incomplete(
                [], reason: "UTC date \(utcDateKey): \(failure)",
                retryNotBefore: retryAt, responseMetadata: metadata.map { [$0] } ?? [],
                failedDateKeys: [utcDateKey],
                failureMessagesByDateKey: [utcDateKey: failure],
                retryNotBeforeByDateKey: retryAt.map { [utcDateKey: $0] } ?? [:]
            )
        }
        guard let data else {
            return .incomplete(
                [], reason: "UTC date \(utcDateKey): response missing",
                responseMetadata: metadata.map { [$0] } ?? [],
                failedDateKeys: [utcDateKey],
                failureMessagesByDateKey: [utcDateKey: "UTC date response missing"]
            )
        }

        do {
            let payload = try JSONDecoder().decode(ESPNFootballScoreboardDTO.self, from: data)
            let diagnostics = ESPNFootballMapper.diagnose(payload, leagueSlug: leagueSlug)
            let receivedAt = metadata?.receivedAt ?? Date()
            let mapped = diagnostics.matches.map { source -> FootballLiveMatch in
                var match = source
                match.receivedAt = receivedAt
                match.sourceUpdatedAt = metadata?.lastModified
                return match
            }
            if !diagnostics.incompleteEventIDs.isEmpty {
                await invalidateConditionalResponse(host: metadata?.host) { host in
                    try Self.makeRequest(host: host, leagueSlug: leagueSlug, date: utcDate)
                }
                return .incomplete(
                    mapped,
                    reason: "UTC date \(utcDateKey): \(diagnostics.incompleteEventIDs.count) fixture-shaped events incomplete",
                    responseMetadata: metadata.map { [$0] } ?? [],
                    failedDateKeys: [utcDateKey],
                    failureMessagesByDateKey: [utcDateKey: "\(diagnostics.incompleteEventIDs.count) fixture-shaped events incomplete"]
                )
            }
            return .success(
                mapped,
                responseMetadata: metadata.map { [$0] } ?? [],
                successfulDateKeys: [utcDateKey]
            )
        } catch {
            await invalidateConditionalResponse(host: metadata?.host) { host in
                try Self.makeRequest(host: host, leagueSlug: leagueSlug, date: utcDate)
            }
            return .incomplete(
                [], reason: "UTC date \(utcDateKey): JSON decode failed: \(error)",
                responseMetadata: metadata.map { [$0] } ?? [],
                failedDateKeys: [utcDateKey],
                failureMessagesByDateKey: [utcDateKey: "JSON decode failed: \(error)"]
            )
        }
    }

    private static func utcDate(from key: String) -> Date? {
        guard key.count == 8, key.allSatisfy({ $0.isNumber }) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd"
        guard let date = formatter.date(from: key), formatter.string(from: date) == key else { return nil }
        return date
    }

    private static func scoreboardDateKey(_ date: Date?) -> String {
        guard let date else { return "all" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = parts.year, let month = parts.month, let day = parts.day else { return "all" }
        return String(format: "%04d%02d%02d", year, month, day)
    }

    private func invalidateConditionalResponse(
        host: String?,
        makeRequest: (URL) throws -> URLRequest
    ) async {
        guard let host, let hostURL = URL(string: "https://\(host)"),
              let request = try? makeRequest(hostURL),
              let key = request.url?.absoluteString else { return }
        await Self.conditionalResponseCache.invalidate(for: key)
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

    /// Date requests are sequential within one league. The Service already runs at
    /// most three leagues concurrently, so UTC date expansion cannot multiply that
    /// limit into six simultaneous scoreboard HTTP requests.
    private func fetchBatches(
        indices: [Int],
        queryDates: [Date?],
        leagueSlug: String,
        refreshID: String
    ) async -> [(Int, Data?, String?, Date?, ESPNResponseMetadata?)] {
        var values: [(Int, Data?, String?, Date?, ESPNResponseMetadata?)] = []
        for index in indices {
            if Task.isCancelled { break }
            let dateKey = Self.scoreboardDateKey(queryDates[index])
            do {
                let fetched = try await fetchData(
                    refreshID: refreshID,
                    diagnosticLabel: "scoreboard:\(leagueSlug):\(dateKey)",
                    priority: .scoreboard
                ) { host in
                    try Self.makeRequest(host: host, leagueSlug: leagueSlug, date: queryDates[index])
                }
                values.append((index, fetched.data, nil, nil, fetched.metadata))
            } catch is CancellationError {
                values.append((index, nil, "cancelled", nil, nil))
                break
            } catch {
                let retryAt = (error as? ESPNFootballProviderError)?.retryNotBefore
                values.append((index, nil, String(describing: error), retryAt, nil))
            }
        }
        return values
    }

    /// The input is a local calendar date encoded as UTC midnight by the home view.
    /// Rebuild that calendar date at local midnight, then enumerate every UTC date
    /// touched by the exact local-day interval. Calendar arithmetic (not +86,400s)
    /// preserves 23/25-hour days when the device timezone enters or leaves DST.
    /// ESPN accepts UTC YYYYMMDD date partitions, but the requested day is the
    /// device's local calendar day. Expand its exact local-midnight interval into
    /// every UTC date touched by that interval (including 23/25-hour DST days).
    static func utcDaysCovering(
        localDate date: Date,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> [Date] {
        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!

        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = timeZone
        let components = utcCalendar.dateComponents([.year, .month, .day], from: date)
        guard let localStart = localCalendar.date(from: components),
              let localNextStart = localCalendar.date(byAdding: .day, value: 1, to: localStart) else {
            return [utcCalendar.startOfDay(for: date)]
        }

        let first = utcCalendar.startOfDay(for: localStart)
        let last = utcCalendar.startOfDay(for: localNextStart.addingTimeInterval(-1))
        var days = [first]
        var day = first
        while day < last, days.count < 3 {
            guard let next = utcCalendar.date(byAdding: .day, value: 1, to: day) else { break }
            days.append(next)
            day = next
        }
        return days
    }

    func fetchMatchDetail(leagueSlug: String, eventID: String) async throws -> FootballLiveMatchDetailPayload {
        try await fetchMatchDetail(leagueSlug: leagueSlug, eventID: eventID, refreshID: UUID().uuidString)
    }

    func fetchMatchDetail(leagueSlug: String, eventID: String, refreshID: String) async throws -> FootballLiveMatchDetailPayload {
        guard Self.isValidLeagueSlug(leagueSlug) else { throw ESPNFootballProviderError.invalidLeagueSlug }
        guard Self.isValidEventID(eventID), !hosts.isEmpty else { throw ESPNFootballProviderError.invalidEventID }
        let fetched = try await fetchData(
            refreshID: refreshID, diagnosticLabel: "detail:\(leagueSlug):\(eventID)",
            priority: .matchDetail
        ) { host in
            try Self.makeDetailRequest(host: host, leagueSlug: leagueSlug, eventID: eventID)
        }
        // 观测时间取响应到达时刻：写入合并用它判断新旧，请求发起时刻会被先发后到的响应误导。
        let receivedAt = fetched.metadata.receivedAt
        let payload: ESPNFootballDetailDTO
        do {
            payload = try JSONDecoder().decode(ESPNFootballDetailDTO.self, from: fetched.data)
        } catch {
            await invalidateConditionalResponse(host: fetched.metadata.host) { host in
                try Self.makeDetailRequest(host: host, leagueSlug: leagueSlug, eventID: eventID)
            }
            throw error
        }
        return FootballLiveMatchDetailPayload(
            detail: ESPNFootballDetailMapper.map(payload, eventID: eventID, receivedAt: receivedAt),
            snapshot: ESPNFootballDetailMapper.snapshot(from: payload, receivedAt: receivedAt)
        )
    }

    /// 真正的单场刷新：`/scoreboard/{eventID}` 只返回这一场（实测约 7KB），
    /// 用它替代“拉整个联赛 scoreboard 再筛一场”，也避免 dates= 查询命中 CDN 旧响应。
    func fetchMatchSnapshot(leagueSlug: String, eventID: String) async throws -> FootballLiveMatchSnapshot {
        try await fetchMatchSnapshot(leagueSlug: leagueSlug, eventID: eventID, refreshID: UUID().uuidString)
    }

    func fetchMatchSnapshot(leagueSlug: String, eventID: String, refreshID: String) async throws -> FootballLiveMatchSnapshot {
        guard Self.isValidLeagueSlug(leagueSlug) else { throw ESPNFootballProviderError.invalidLeagueSlug }
        guard Self.isValidEventID(eventID), !hosts.isEmpty else { throw ESPNFootballProviderError.invalidEventID }
        let fetched = try await fetchData(
            refreshID: refreshID, diagnosticLabel: "snapshot:\(leagueSlug):\(eventID)",
            priority: .liveCorrection
        ) { host in
            try Self.makeSnapshotRequest(host: host, leagueSlug: leagueSlug, eventID: eventID)
        }
        // 观测时间取响应到达时刻，保证乱序返回时以“谁先观测到”判定新旧。
        let receivedAt = fetched.metadata.receivedAt
        let event: ESPNFootballScoreboardDTO.Event
        do {
            event = try JSONDecoder().decode(ESPNFootballScoreboardDTO.Event.self, from: fetched.data)
        } catch {
            await invalidateConditionalResponse(host: fetched.metadata.host) { host in
                try Self.makeSnapshotRequest(host: host, leagueSlug: leagueSlug, eventID: eventID)
            }
            throw error
        }
        guard var snapshot = ESPNFootballMapper.snapshot(from: event, receivedAt: receivedAt) else {
            await invalidateConditionalResponse(host: fetched.metadata.host) { host in
                try Self.makeSnapshotRequest(host: host, leagueSlug: leagueSlug, eventID: eventID)
            }
            throw ESPNFootballProviderError.invalidResponse
        }
        snapshot.sourceUpdatedAt = fetched.metadata.lastModified
        return snapshot
    }

    /// One-shot, user-triggered probe. It does not alter normal scoreboard requests or cached data.
    func diagnoseChineseLanguage(leagueSlug: String = "eng.1") async -> String {
        guard Self.isValidLeagueSlug(leagueSlug) else {
            return "诊断失败：联赛标识无效。"
        }
        guard !hosts.isEmpty else {
            return "诊断失败：ESPN 服务地址不可用。"
        }

        let variants: [(String, String?, String?)] = [
            ("默认", nil, nil),
            ("lang=zh", "zh", nil),
            ("lang=zh-CN", "zh-CN", nil),
            ("lang=zh-Hans", "zh-Hans", nil),
            ("lang=zh&region=cn", "zh", "cn")
        ]
        var lines = ["ESPN 中文参数实测（\(leagueSlug)）"]

        for (label, language, region) in variants {
            var variantResult: String?
            var lastFailure = "所有备用域名均请求失败"

            for (hostIndex, host) in hosts.enumerated() {
                do {
                    var request = try Self.makeRequest(host: host, leagueSlug: leagueSlug, date: nil)
                    guard let originalURL = request.url,
                          var components = URLComponents(url: originalURL, resolvingAgainstBaseURL: false) else {
                        throw ESPNFootballProviderError.invalidResponse
                    }

                    var items = components.queryItems ?? []
                    if let language {
                        items.removeAll { $0.name == "lang" }
                        items.append(URLQueryItem(name: "lang", value: language))
                    }
                    if let region {
                        items.removeAll { $0.name == "region" }
                        items.append(URLQueryItem(name: "region", value: region))
                    }
                    components.queryItems = items
                    guard let url = components.url else {
                        throw ESPNFootballProviderError.invalidResponse
                    }
                    request.url = url
                    request.timeoutInterval = 15

                    let (data, response) = try await performRequest(request)
                    guard let http = response as? HTTPURLResponse else {
                        throw ESPNFootballProviderError.invalidResponse
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        lastFailure = "HTTP \(http.statusCode)（\(host.host ?? "未知域名")）"
                        continue
                    }
                    guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let events = root["events"] as? [[String: Any]],
                          let event = events.first else {
                        variantResult = "\(label)：HTTP 200，但未找到赛事数据（\(host.host ?? "未知域名")）"
                        break
                    }

                    let competition = (event["competitions"] as? [[String: Any]])?.first
                    let competitors = competition?["competitors"] as? [[String: Any]] ?? []
                    let teams = competitors.compactMap { competitor -> String? in
                        guard let team = competitor["team"] as? [String: Any] else { return nil }
                        let names = ["displayName", "shortDisplayName", "name", "abbreviation"]
                            .compactMap { team[$0] as? String }
                            .filter { !$0.isEmpty }
                        return names.isEmpty ? nil : names.joined(separator: " / ")
                    }
                    let status = competition?["status"] as? [String: Any]
                    let statusType = status?["type"] as? [String: Any]
                    let league = event["season"] as? [String: Any]
                    let values = [
                        event["name"] as? String,
                        event["shortName"] as? String,
                        (event["week"] as? [String: Any])?["text"] as? String,
                        competition?["name"] as? String,
                        competition?["shortName"] as? String,
                        league?["name"] as? String,
                        teams.joined(separator: " | "),
                        statusType?["description"] as? String,
                        statusType?["detail"] as? String,
                        statusType?["shortDetail"] as? String
                    ].compactMap { $0 }.filter { !$0.isEmpty }

                    let chinese = values.contains { value in
                        value.unicodeScalars.contains {
                            let scalar = Int($0.value)
                            return (0x3400...0x4DBF).contains(scalar) ||
                                   (0x4E00...0x9FFF).contains(scalar) ||
                                   (0xF900...0xFAFF).contains(scalar)
                        }
                    }
                    let hostLabel = host.host ?? "未知域名"
                    let hostNote = hostIndex > 0 ? "（备用域名）" : ""
                    variantResult = "\(label)：HTTP 200，\(chinese ? "检测到中文" : "未检测到中文")；\(hostLabel)\(hostNote)" +
                        "\n  " + (values.isEmpty ? "关键字段为空" : values.joined(separator: " | "))
                    break
                } catch {
                    lastFailure = "\(error.localizedDescription)（\(host.host ?? "未知域名")）"
                }
            }

            lines.append(variantResult ?? "\(label)：请求失败，\(lastFailure)")
        }

        lines.append("说明：本测试逐个尝试 ESPN 域名，成功后停止切换。中文检测仅代表返回字段中出现汉字，无法单凭响应证明服务端接受或应用了 lang/region 参数；本次也只检测比分列表字段。")
        return lines.joined(separator: "\n")
    }

    private func fetchData(
        refreshID: String? = nil,
        diagnosticLabel: String? = nil,
        priority: ESPNRequestPriority = .background,
        makeRequest: (URL) throws -> URLRequest
    ) async throws -> ESPNFetchedResponse {
        let overallStartedAt = ProcessInfo.processInfo.systemUptime
        var lastError: Error?
        for (index, host) in hosts.enumerated() {
            try Task.checkCancellation()
            do {
                let fetched = try await fetchData(
                    from: host, makeRequest: makeRequest, refreshID: refreshID,
                    diagnosticLabel: diagnosticLabel, priority: priority
                )
                let totalDuration = Int(max(0, (ProcessInfo.processInfo.systemUptime - overallStartedAt) * 1_000))
                let metadata = Self.replacingDuration(
                    fetched.metadata,
                    durationMilliseconds: totalDuration,
                    requestLabel: diagnosticLabel
                )
                if let refreshID {
                    print("[FootballLive][ESPN] refreshID=\(refreshID) request=\(diagnosticLabel ?? "unknown") host=\(metadata.host ?? "unknown") durationMs=\(metadata.durationMilliseconds ?? -1) http=\(metadata.statusCode ?? -1) bytes=\(metadata.responseBytes ?? 0) cache=\(metadata.cacheDisposition ?? "unknown") age=\(metadata.ageSeconds ?? -1)")
                }
                return ESPNFetchedResponse(data: fetched.data, metadata: metadata)
            } catch {
                if let refreshID, !Task.isCancelled {
                    let duration = Int(max(0, (ProcessInfo.processInfo.systemUptime - overallStartedAt) * 1_000))
                    print("[FootballLive][ESPN] refreshID=\(refreshID) request=\(diagnosticLabel ?? "unknown") durationMs=\(duration) failed=\(String(describing: error))")
                }
                if Task.isCancelled { throw CancellationError() }
                // A malformed request (400) is identical on both hosts, and a 429
                // must never be bypassed by switching hosts. Keep host failover for
                // 404/408 and other host-specific responses, as ESPN's two site hosts
                // do not always expose identical route behavior.
                if let providerError = error as? ESPNFootballProviderError,
                   case .rateLimited = providerError {
                    throw error
                }
                if case ESPNFootballProviderError.httpStatus(let status) = error,
                   status == 400 || status == 429 {
                    throw error
                }
                lastError = error
                if index == hosts.count - 1 { throw error }
            }
        }
        throw lastError ?? ESPNFootballProviderError.invalidResponse
    }

    /// 429 只在当前 Host 按 Retry-After 重试一次；不会切换 Host 绕过限流。
    private func fetchData(
        from host: URL,
        makeRequest: (URL) throws -> URLRequest,
        isRetry: Bool = false,
        refreshID: String? = nil,
        diagnosticLabel: String? = nil,
        priority: ESPNRequestPriority = .background
    ) async throws -> ESPNFetchedResponse {
        let requestStartedAt = ProcessInfo.processInfo.systemUptime
        var request = try makeRequest(host)
        if let refreshID { request.setValue(refreshID, forHTTPHeaderField: "X-iDuanJu-Refresh-ID") }
        let cacheKey = request.url?.absoluteString
        let cachedEntry: ESPNConditionalResponseCache.Entry?
        if let cacheKey {
            cachedEntry = await Self.conditionalResponseCache.entry(for: cacheKey)
        } else {
            cachedEntry = nil
        }
        if let entityTag = cachedEntry?.metadata.entityTag {
            request.setValue(entityTag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = cachedEntry?.metadata.lastModified {
            request.setValue(Self.httpDateString(lastModified), forHTTPHeaderField: "If-Modified-Since")
        }
        let (data, response) = try await performRequest(request, priority: priority)
        guard let http = response as? HTTPURLResponse else {
            throw ESPNFootballProviderError.invalidResponse
        }
        if http.statusCode == 304 {
            guard let cacheKey, let cachedEntry else {
                throw ESPNFootballProviderError.invalidResponse
            }
            let metadata = Self.mergingResponseMetadata(
                Self.responseMetadata(from: http),
                fallback: cachedEntry.metadata,
                refreshID: refreshID,
                durationMilliseconds: Int(max(0, (ProcessInfo.processInfo.systemUptime - requestStartedAt) * 1_000)),
                statusCode: http.statusCode,
                responseBytes: cachedEntry.data.count,
                cacheDisposition: "revalidated-304"
            )
            await Self.conditionalResponseCache.store(
                ESPNConditionalResponseCache.Entry(data: cachedEntry.data, metadata: metadata),
                for: cacheKey
            )
            return ESPNFetchedResponse(data: cachedEntry.data, metadata: metadata)
        }
        guard (200..<300).contains(http.statusCode) else {
            let failureDuration = Int(max(0, (ProcessInfo.processInfo.systemUptime - requestStartedAt) * 1_000))
            if let refreshID {
                print("[FootballLive][ESPN] refreshID=\(refreshID) request=\(diagnosticLabel ?? "unknown") host=\(http.url?.host ?? "unknown") durationMs=\(failureDuration) http=\(http.statusCode) bytes=\(data.count) cache=network-error")
            }
            if http.statusCode == 429 {
                let retryAt = http.value(forHTTPHeaderField: "Retry-After")
                    .flatMap { Self.retryDate($0) }
                    ?? Date().addingTimeInterval(30)
                // performRequest() already publishes the shared 429 deadline and lowers the global budget.
                let delay = retryAt.timeIntervalSinceNow
                if !isRetry, delay <= 120 {
                    if delay > 0 {
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    }
                    try Task.checkCancellation()
                    return try await fetchData(from: host, makeRequest: makeRequest, isRetry: true, refreshID: refreshID, diagnosticLabel: diagnosticLabel, priority: priority)
                }
                throw ESPNFootballProviderError.rateLimited(retryNotBefore: retryAt)
            }
            throw ESPNFootballProviderError.httpStatus(http.statusCode)
        }
        let metadata = Self.responseMetadata(
            from: http, refreshID: refreshID,
            durationMilliseconds: Int(max(0, (ProcessInfo.processInfo.systemUptime - requestStartedAt) * 1_000)),
            responseBytes: data.count, cacheDisposition: "network-200"
        )
        if let cacheKey {
            await Self.conditionalResponseCache.store(
                ESPNConditionalResponseCache.Entry(data: data, metadata: metadata),
                for: cacheKey
            )
        }
        return ESPNFetchedResponse(data: data, metadata: metadata)
    }

    private static func httpDateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }

    private static func replacingDuration(
        _ metadata: ESPNResponseMetadata,
        durationMilliseconds: Int,
        requestLabel: String?
    ) -> ESPNResponseMetadata {
        ESPNResponseMetadata(
            host: metadata.host,
            receivedAt: metadata.receivedAt,
            serverDate: metadata.serverDate,
            lastModified: metadata.lastModified,
            ageSeconds: metadata.ageSeconds,
            entityTag: metadata.entityTag,
            cacheControl: metadata.cacheControl,
            cacheStatus: metadata.cacheStatus,
            refreshID: metadata.refreshID,
            durationMilliseconds: durationMilliseconds,
            statusCode: metadata.statusCode,
            responseBytes: metadata.responseBytes,
            cacheDisposition: metadata.cacheDisposition,
            requestLabel: requestLabel ?? metadata.requestLabel
        )
    }

    private static func mergingResponseMetadata(
        _ current: ESPNResponseMetadata,
        fallback: ESPNResponseMetadata,
        refreshID: String?,
        durationMilliseconds: Int,
        statusCode: Int,
        responseBytes: Int,
        cacheDisposition: String
    ) -> ESPNResponseMetadata {
        ESPNResponseMetadata(
            host: current.host ?? fallback.host,
            receivedAt: current.receivedAt,
            serverDate: current.serverDate ?? fallback.serverDate,
            lastModified: current.lastModified ?? fallback.lastModified,
            ageSeconds: current.ageSeconds ?? fallback.ageSeconds,
            entityTag: current.entityTag ?? fallback.entityTag,
            cacheControl: current.cacheControl ?? fallback.cacheControl,
            cacheStatus: current.cacheStatus ?? fallback.cacheStatus,
            refreshID: refreshID,
            durationMilliseconds: durationMilliseconds,
            statusCode: statusCode,
            responseBytes: responseBytes,
            cacheDisposition: cacheDisposition,
            requestLabel: current.requestLabel ?? fallback.requestLabel
        )
    }

    private static func responseMetadata(
        from response: HTTPURLResponse,
        refreshID: String? = nil,
        durationMilliseconds: Int? = nil,
        responseBytes: Int? = nil,
        cacheDisposition: String? = nil
    ) -> ESPNResponseMetadata {
        func parseHTTPDate(_ value: String?) -> Date? {
            guard let value else { return nil }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
            return formatter.date(from: value)
        }
        return ESPNResponseMetadata(
            host: response.url?.host,
            receivedAt: Date(),
            serverDate: parseHTTPDate(response.value(forHTTPHeaderField: "Date")),
            lastModified: parseHTTPDate(response.value(forHTTPHeaderField: "Last-Modified")),
            ageSeconds: response.value(forHTTPHeaderField: "Age").flatMap(Int.init),
            entityTag: response.value(forHTTPHeaderField: "ETag"),
            cacheControl: response.value(forHTTPHeaderField: "Cache-Control"),
            cacheStatus: response.value(forHTTPHeaderField: "X-Cache")
                ?? response.value(forHTTPHeaderField: "CF-Cache-Status")
                ?? response.value(forHTTPHeaderField: "X-Cache-Status"),
            refreshID: refreshID,
            durationMilliseconds: durationMilliseconds,
            statusCode: response.statusCode,
            responseBytes: responseBytes,
            cacheDisposition: cacheDisposition,
            requestLabel: nil
        )
    }

    static func makeRequest(host: URL, leagueSlug: String, date: Date?) throws -> URLRequest {
        guard host.scheme?.lowercased() == "https", host.host != nil else {
            throw ESPNFootballProviderError.invalidHost
        }
        guard isValidLeagueSlug(leagueSlug),
              var components = URLComponents(url: host, resolvingAgainstBaseURL: false) else {
            throw ESPNFootballProviderError.invalidLeagueSlug
        }
        components.path = "/apis/site/v2/sports/soccer/\(leagueSlug)/scoreboard"
        if let date {
            let formatter = DateFormatter()
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyyMMdd"
            // ESPN soccer scoreboard reliably accepts a single YYYYMMDD date.
            // Multi-day date ranges have been returning HTTP 400 on the site API.
            components.queryItems = [URLQueryItem(name: "dates", value: formatter.string(from: date))]
        }
        return try makeGETRequest(components: components)
    }

    static func makeDetailRequest(host: URL, leagueSlug: String, eventID: String) throws -> URLRequest {
        guard host.scheme?.lowercased() == "https", host.host != nil else {
            throw ESPNFootballProviderError.invalidHost
        }
        guard isValidLeagueSlug(leagueSlug), isValidEventID(eventID),
              var components = URLComponents(url: host, resolvingAgainstBaseURL: false) else {
            throw ESPNFootballProviderError.invalidEventID
        }
        components.path = "/apis/site/v2/sports/soccer/\(leagueSlug)/summary"
        components.queryItems = [URLQueryItem(name: "event", value: eventID)]
        return try makeGETRequest(components: components)
    }

    static func makeSnapshotRequest(host: URL, leagueSlug: String, eventID: String) throws -> URLRequest {
        guard host.scheme?.lowercased() == "https", host.host != nil else {
            throw ESPNFootballProviderError.invalidHost
        }
        guard isValidLeagueSlug(leagueSlug), isValidEventID(eventID),
              var components = URLComponents(url: host, resolvingAgainstBaseURL: false) else {
            throw ESPNFootballProviderError.invalidEventID
        }
        components.path = "/apis/site/v2/sports/soccer/\(leagueSlug)/scoreboard/\(eventID)"
        return try makeGETRequest(components: components)
    }

    private static func makeGETRequest(components: URLComponents) throws -> URLRequest {
        guard let url = components.url else { throw ESPNFootballProviderError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 12
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("iDuanJu/FootballLive", forHTTPHeaderField: "User-Agent")
        // URLCache is disabled, but ESPN sits behind a CDN. Ask intermediaries
        // to revalidate rather than serving a still-fresh cached scoreboard object.
        request.setValue("no-cache, max-age=0", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        return request
    }

    static func retryDate(_ value: String, now: Date = Date()) -> Date? {
        if let seconds = TimeInterval(value) {
            return now.addingTimeInterval(max(0, seconds))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
        return formatter.date(from: value)
    }

    static func isValidLeagueSlug(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 32 else { return false }
        return value.unicodeScalars.allSatisfy {
            ($0.value >= 48 && $0.value <= 57) ||
            ($0.value >= 65 && $0.value <= 90) ||
            ($0.value >= 97 && $0.value <= 122) ||
            $0 == "." || $0 == "-" || $0 == "_"
        }
    }

    static func isValidEventID(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 24 && value.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }
}
