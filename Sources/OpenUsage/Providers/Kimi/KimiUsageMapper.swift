import Foundation

/// Builds metric lines from the Kimi Code `/coding/v1/usages` payload. Ports the legacy Tauri
/// plugin's mapping:
/// - each `limits[]` entry is a windowed quota; the shortest window is the **Session** meter,
/// - the top-level `usage` quota (or, absent that, the longest remaining window) is the **Weekly**
///   meter,
/// - both render as percentage meters (used / limit), carrying the payload's reset time and window.
///
/// The API is reverse-engineered and undocumented; the mapper is pure (no I/O) so it tests cleanly
/// against sample payloads.
enum KimiUsageMapper {
    /// `(plan, lines)` from a usage response. Throws on an auth failure (401/403), a non-2xx status,
    /// or an unparseable body, so the provider surfaces a typed error rather than blank meters.
    static func map(response: HTTPResponse, now: Date = Date()) throws -> (plan: String?, lines: [MetricLine]) {
        try ProviderAuthRetry.requireSuccess(
            response,
            authExpired: KimiAuthError.tokenExpired,
            requestFailed: { KimiUsageError.requestFailed($0) }
        )
        guard let root = ProviderParse.jsonObject(response.body) else {
            throw KimiUsageError.invalidResponse
        }
        return (plan: planLabel(root), lines: mapLines(root))
    }

    /// Session + weekly meters from a parsed usage body. Emits the "No usage data" placeholder when
    /// the payload carries no usable quota, matching the legacy plugin.
    static func mapLines(_ root: [String: Any]) -> [MetricLine] {
        var lines: [MetricLine] = []

        let candidates = limitCandidates(root)
        let sessionIndex = sessionCandidateIndex(candidates)
        let session = sessionIndex.map { candidates[$0] }

        // Weekly prefers the top-level `usage` quota (no window of its own); otherwise it's the
        // longest-window limit that isn't the session meter.
        let weekly: Candidate?
        if let usageQuota = quota(from: root["usage"]) {
            weekly = Candidate(quota: usageQuota, periodMs: nil)
        } else {
            let others = candidates.enumerated()
                .filter { $0.offset != sessionIndex }
                .map(\.element)
            weekly = largestByPeriod(others)
        }

        if let session, let line = percentLine(session, label: "Session") {
            lines.append(line)
        }
        // Skip a weekly line that would just repeat the session's identical quota.
        if let weekly, !sameQuota(weekly, session), let line = percentLine(weekly, label: "Weekly") {
            lines.append(line)
        }

        MetricLine.appendNoDataIfNeeded(&lines)
        return lines
    }

    /// Kimi Code's plans use musical-tempo names (Andante < Moderato < Allegretto < Allegro on
    /// kimi.com/code), but the usage API only returns internal `LEVEL_*` enums. Only
    /// `LEVEL_INTERMEDIATE` → "Allegretto" is confirmed (live API + user); the other tiers' enum
    /// values aren't published, so unknown levels fall back to the de-prefixed, title-cased name.
    private static let planNames: [String: String] = [
        "LEVEL_INTERMEDIATE": "Allegretto"
    ]

    /// The account's membership level as a display plan (e.g. `LEVEL_INTERMEDIATE` → "Allegretto").
    static func planLabel(_ root: [String: Any]) -> String? {
        guard let user = root["user"] as? [String: Any],
              let membership = user["membership"] as? [String: Any],
              let level = (membership["level"] as? String)?.nilIfEmpty
        else {
            return nil
        }
        if let mapped = planNames[level] {
            return mapped
        }
        let cleaned = level.hasPrefix("LEVEL_") ? String(level.dropFirst("LEVEL_".count)) : level
        return cleaned
            .titleCased(separator: { $0 == "_" || $0 == " " }, lowercasingTail: true)
            .nilIfEmpty
    }

    // MARK: - Private

    /// A single windowed quota: its used/limit percentages and its window length (nil when unknown).
    private struct Candidate {
        var quota: Quota
        var periodMs: Int?
    }

    private struct Quota: Equatable {
        var used: Double
        var limit: Double
        var resetsAt: Date?
    }

    /// Every `limits[]` entry parsed to a candidate, dropping any without a usable quota.
    private static func limitCandidates(_ root: [String: Any]) -> [Candidate] {
        guard let limits = root["limits"] as? [[String: Any]] else { return [] }
        return limits.compactMap { item in
            // The quota fields may sit under `detail` or directly on the entry.
            let detail = item["detail"] as? [String: Any] ?? item
            guard let quota = quota(from: detail) else { return nil }
            return Candidate(quota: quota, periodMs: windowPeriodMs(item["window"]))
        }
    }

    /// A `{ limit, remaining|used, resetTime }` object → a quota, or `nil` when it lacks a positive
    /// limit and a derivable used value. `used` is taken directly, else inferred as `limit - remaining`.
    private static func quota(from value: Any?) -> Quota? {
        guard let row = value as? [String: Any],
              let limit = ProviderParse.number(row["limit"]), limit > 0
        else {
            return nil
        }
        var used = ProviderParse.number(row["used"])
        if used == nil, let remaining = ProviderParse.number(row["remaining"]) {
            used = limit - remaining
        }
        guard let usedValue = used else { return nil }
        let reset = resetDate(row["resetTime"] ?? row["reset_at"] ?? row["resetAt"] ?? row["reset_time"])
        return Quota(used: usedValue, limit: limit, resetsAt: reset)
    }

    /// A `{ duration, timeUnit }` window → milliseconds. Honors `TIME_UNIT_SECOND/MINUTE/HOUR/DAY`
    /// (matched as substrings, so an enum-prefixed value like `TIME_UNIT_MINUTE` resolves).
    private static func windowPeriodMs(_ value: Any?) -> Int? {
        guard let window = value as? [String: Any],
              let duration = ProviderParse.number(window["duration"]), duration > 0
        else {
            return nil
        }
        let unit = ((window["timeUnit"] as? String) ?? (window["time_unit"] as? String) ?? "").uppercased()
        let unitMs: Double
        if unit.contains("MINUTE") { unitMs = 60 * 1000 }
        else if unit.contains("HOUR") { unitMs = 60 * 60 * 1000 }
        else if unit.contains("DAY") { unitMs = 24 * 60 * 60 * 1000 }
        else if unit.contains("SECOND") { unitMs = 1000 }
        else { return nil }
        return Int(duration * unitMs)
    }

    /// Index of the session meter: the shortest known window, with unknown-window candidates ranked
    /// last. `nil` when there are no candidates.
    private static func sessionCandidateIndex(_ candidates: [Candidate]) -> Int? {
        guard !candidates.isEmpty else { return nil }
        return candidates.indices.min { lhs, rhs in
            switch (candidates[lhs].periodMs, candidates[rhs].periodMs) {
            case let (l?, r?): return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return lhs < rhs
            }
        }
    }

    /// The candidate with the longest known window (unknown windows rank lowest).
    private static func largestByPeriod(_ candidates: [Candidate]) -> Candidate? {
        candidates.max { ($0.periodMs ?? -1) < ($1.periodMs ?? -1) }
    }

    /// A percentage meter (used / limit, clamped to 0–100 and rounded to one decimal), carrying the
    /// quota's reset time and window cadence.
    private static func percentLine(_ candidate: Candidate, label: String) -> MetricLine? {
        let quota = candidate.quota
        guard quota.limit > 0 else { return nil }
        let raw = ProviderParse.clampPercent(quota.used / quota.limit * 100)
        let percent = (raw * 10).rounded() / 10
        return .progress(
            label: label,
            used: percent,
            limit: 100,
            format: .percent,
            resetsAt: quota.resetsAt,
            periodDurationMs: candidate.periodMs
        )
    }

    private static func sameQuota(_ lhs: Candidate, _ rhs: Candidate?) -> Bool {
        guard let rhs else { return false }
        return lhs.quota == rhs.quota
    }

    /// A reset time from an ISO-8601 string or an epoch number (seconds or milliseconds, auto-detected).
    private static func resetDate(_ value: Any?) -> Date? {
        if let string = value as? String {
            return OpenUsageISO8601.date(from: string)
        }
        if let number = ProviderParse.number(value) {
            // Seconds are ~1.7e9 today; milliseconds ~1.7e12. Split well above any plausible seconds value.
            let seconds = number < 1_000_000_000_000 ? number : number / 1000
            return Date(timeIntervalSince1970: seconds)
        }
        return nil
    }
}
