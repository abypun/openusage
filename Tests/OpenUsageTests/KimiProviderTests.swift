import XCTest
@testable import OpenUsage

final class KimiAuthStoreTests: XCTestCase {
    private let newPath = "~/.kimi-code/credentials/kimi-code.json"
    private let legacyPath = "~/.kimi/credentials/kimi-code.json"

    private func credentialJSON(accessToken: String = "access", refreshToken: String = "refresh", expiresAt: Double = 1_900_000_000) -> String {
        #"{"access_token":"\#(accessToken)","refresh_token":"\#(refreshToken)","expires_at":\#(Int(expiresAt)),"scope":"kimi-code","token_type":"Bearer","expires_in":900}"#
    }

    func testPrefersNewCLIPathOverLegacy() {
        let store = KimiAuthStore(files: FakeFiles([
            newPath: credentialJSON(accessToken: "new"),
            legacyPath: credentialJSON(accessToken: "legacy")
        ]))

        let state = store.load()

        XCTAssertEqual(state?.path, newPath)
        XCTAssertEqual(state?.credentials.accessToken, "new")
    }

    func testFallsBackToLegacyPathWhenNewCLIMissing() {
        let store = KimiAuthStore(files: FakeFiles([
            legacyPath: credentialJSON(accessToken: "legacy")
        ]))

        let state = store.load()

        XCTAssertEqual(state?.path, legacyPath)
        XCTAssertEqual(state?.credentials.accessToken, "legacy")
    }

    func testLoadReturnsNilWhenNoCredentialFile() {
        XCTAssertNil(KimiAuthStore(files: FakeFiles()).load())
    }

    func testParsesHexEncodedCredentials() {
        let hex = credentialJSON().utf8.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(KimiAuthStore.parse(hex)?.refreshToken, "refresh")
    }

    // MARK: needsRefresh — expires_at is Unix SECONDS

    func testFutureExpiryDoesNotNeedRefresh() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = KimiAuthStore(now: { now })
        let creds = KimiCredentials(accessToken: "t", refreshToken: "r", expiresAt: now.timeIntervalSince1970 + 3600)

        XCTAssertFalse(store.needsRefresh(creds))
    }

    func testNearExpiryNeedsRefresh() {
        // Within the 5-minute window of expires_at ⇒ refresh now.
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = KimiAuthStore(now: { now })
        let creds = KimiCredentials(accessToken: "t", refreshToken: "r", expiresAt: now.timeIntervalSince1970 + 60)

        XCTAssertTrue(store.needsRefresh(creds))
    }

    func testMissingExpiresAtNeedsRefresh() {
        let store = KimiAuthStore(now: { Date(timeIntervalSince1970: 1_800_000_000) })
        let creds = KimiCredentials(accessToken: "t", refreshToken: "r", expiresAt: nil)

        XCTAssertTrue(store.needsRefresh(creds))
    }

    func testEmptyAccessTokenNeedsRefresh() {
        let store = KimiAuthStore(now: { Date(timeIntervalSince1970: 1_800_000_000) })
        let creds = KimiCredentials(accessToken: "", refreshToken: "r", expiresAt: 1_900_000_000)

        XCTAssertTrue(store.needsRefresh(creds))
    }

    func testSaveWritesBackToLoadedPath() throws {
        let files = FakeFiles([newPath: credentialJSON(accessToken: "old")])
        let store = KimiAuthStore(files: files)
        var state = try XCTUnwrap(store.load())

        state.credentials.accessToken = "rotated"
        try store.save(state)

        // Reloading the same path now yields the rotated token, and the legacy path is untouched.
        XCTAssertEqual(store.loadCredentials(at: newPath)?.credentials.accessToken, "rotated")
        XCTAssertFalse(files.exists(legacyPath))
    }
}

final class KimiUsageMapperTests: XCTestCase {
    /// The documented sample response: one 5-hour windowed limit (session) plus a top-level `usage`
    /// quota (weekly) and a membership level.
    private let sampleBody = """
    {
      "usage": { "limit": "100", "remaining": "74", "resetTime": "2026-02-11T17:32:50.757941Z" },
      "limits": [
        {
          "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
          "detail": { "limit": "100", "remaining": "85", "resetTime": "2026-02-07T12:32:50.757941Z" }
        }
      ],
      "user": { "membership": { "level": "LEVEL_INTERMEDIATE" } }
    }
    """

    func testMapsSessionWeeklyAndPlan() throws {
        let response = HTTPResponse(statusCode: 200, headers: [:], body: Data(sampleBody.utf8))

        let mapped = try KimiUsageMapper.map(response: response)

        // LEVEL_INTERMEDIATE is the Allegretto tier on kimi.com/code (confirmed mapping).
        XCTAssertEqual(mapped.plan, "Allegretto")
        // Session: limit 100, remaining 85 ⇒ 15% used, 5-hour window.
        XCTAssertEqual(progress(mapped.lines, "Session")?.used, 15)
        XCTAssertEqual(progress(mapped.lines, "Session")?.periodDurationMs, 5 * 60 * 60 * 1000)
        XCTAssertEqual(progress(mapped.lines, "Session")?.resetsAt,
                       OpenUsageISO8601.date(from: "2026-02-07T12:32:50.757Z"))
        // Weekly: from `usage`, limit 100, remaining 74 ⇒ 26% used, no fixed window.
        XCTAssertEqual(progress(mapped.lines, "Weekly")?.used, 26)
        XCTAssertNil(progress(mapped.lines, "Weekly")?.periodDurationMs)
    }

    func testUsesExplicitUsedFieldWhenPresent() throws {
        let body = """
        { "limits": [ { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
          "detail": { "limit": "200", "used": "50" } } ] }
        """
        let response = HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))

        let mapped = try KimiUsageMapper.map(response: response)

        // 50 / 200 ⇒ 25%.
        XCTAssertEqual(progress(mapped.lines, "Session")?.used, 25)
    }

    func testFallsBackToLargestWindowForWeeklyWhenNoUsageQuota() throws {
        // No top-level `usage`: the shortest window is Session, the longest is Weekly.
        let body = """
        { "limits": [
          { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
            "detail": { "limit": "100", "remaining": "90" } },
          { "window": { "duration": 7, "timeUnit": "TIME_UNIT_DAY" },
            "detail": { "limit": "100", "remaining": "40" } }
        ] }
        """
        let response = HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))

        let mapped = try KimiUsageMapper.map(response: response)

        XCTAssertEqual(progress(mapped.lines, "Session")?.used, 10)
        XCTAssertEqual(progress(mapped.lines, "Session")?.periodDurationMs, 5 * 60 * 60 * 1000)
        XCTAssertEqual(progress(mapped.lines, "Weekly")?.used, 60)
        XCTAssertEqual(progress(mapped.lines, "Weekly")?.periodDurationMs, 7 * 24 * 60 * 60 * 1000)
    }

    func testEmptyPayloadYieldsNoUsageDataBadge() throws {
        let response = HTTPResponse(statusCode: 200, headers: [:], body: Data("{}".utf8))

        let mapped = try KimiUsageMapper.map(response: response)

        XCTAssertNil(mapped.plan)
        XCTAssertEqual(mapped.lines.count, 1)
        XCTAssertEqual(mapped.lines.first, .noUsageData)
    }

    func testAuthFailureThrowsTokenExpired() {
        let response = HTTPResponse(statusCode: 401, headers: [:], body: Data())
        XCTAssertThrowsError(try KimiUsageMapper.map(response: response)) { error in
            XCTAssertEqual(error as? KimiAuthError, .tokenExpired)
        }
    }

    func testNon2xxThrowsRequestFailed() {
        let response = HTTPResponse(statusCode: 500, headers: [:], body: Data())
        XCTAssertThrowsError(try KimiUsageMapper.map(response: response)) { error in
            XCTAssertEqual(error as? KimiUsageError, .requestFailed(500))
        }
    }

    private func progress(_ lines: [MetricLine], _ label: String) -> (used: Double, limit: Double, resetsAt: Date?, periodDurationMs: Int?)? {
        guard case .progress(_, let used, let limit, _, let resetsAt, let periodDurationMs, _) = lines.first(where: { $0.label == label }) else {
            return nil
        }
        return (used, limit, resetsAt, periodDurationMs)
    }
}

// File-scope (non-actor-isolated) so the `@Sendable` routing closures can read them freely.
private let kimiTestPath = "~/.kimi-code/credentials/kimi-code.json"
private let kimiTestNow = Date(timeIntervalSince1970: 1_800_000_000)

private let kimiUsageBody = """
{
  "limits": [ { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
    "detail": { "limit": "100", "remaining": "80" } } ],
  "user": { "membership": { "level": "LEVEL_PRO" } }
}
"""

private func kimiCredentialJSON(expiresAt: Double) -> String {
    #"{"access_token":"stale-token","refresh_token":"refresh","expires_at":\#(Int(expiresAt)),"scope":"kimi-code","token_type":"Bearer","expires_in":900}"#
}

@MainActor
final class KimiProviderTests: XCTestCase {
    private func makeProvider(files: FakeFiles, routing: RoutingHTTPClient) -> KimiProvider {
        KimiProvider(
            authStore: KimiAuthStore(files: files, now: { kimiTestNow }),
            usageClient: KimiUsageClient(http: routing),
            now: { kimiTestNow }
        )
    }

    func testRefreshMapsUsageWithoutRefreshWhenTokenValid() async throws {
        // Token valid well into the future ⇒ no proactive refresh; the GET succeeds directly.
        let files = FakeFiles([kimiTestPath: kimiCredentialJSON(expiresAt: kimiTestNow.timeIntervalSince1970 + 3600)])
        let routing = RoutingHTTPClient { request in
            if request.url.path.contains("usages") {
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(kimiUsageBody.utf8))
            }
            return HTTPResponse(statusCode: 404, headers: [:], body: Data())
        }

        let snapshot = await makeProvider(files: files, routing: routing).refresh()

        XCTAssertNil(snapshot.errorCategory)
        XCTAssertEqual(snapshot.plan, "Pro")
        XCTAssertEqual(snapshot.lines.first(where: { $0.label == "Session" }).flatMap(used), 20)
        // No refresh call happened, so the stored token is unchanged.
        XCTAssertTrue(files.files[kimiTestPath]?.contains("stale-token") == true)
    }

    func testProactiveRefreshWhenTokenExpiredThenPersists() async throws {
        // expires_at in the past ⇒ refresh before the usage call. The GET only accepts the fresh token.
        let files = FakeFiles([kimiTestPath: kimiCredentialJSON(expiresAt: kimiTestNow.timeIntervalSince1970 - 60)])
        let routing = RoutingHTTPClient { request in
            if request.url.path.contains("oauth/token") {
                let body = #"{"access_token":"fresh-token","refresh_token":"refresh2","expires_in":900}"#
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            }
            let authorized = request.headers["Authorization"] == "Bearer fresh-token"
            return HTTPResponse(statusCode: authorized ? 200 : 401,
                                headers: [:],
                                body: authorized ? Data(kimiUsageBody.utf8) : Data())
        }

        let snapshot = await makeProvider(files: files, routing: routing).refresh()

        XCTAssertNil(snapshot.errorCategory)
        XCTAssertEqual(snapshot.lines.first(where: { $0.label == "Session" }).flatMap(used), 20)
        // The rotated token and refresh token were persisted back to the same file.
        XCTAssertEqual(files.files[kimiTestPath]?.contains("fresh-token"), true)
        XCTAssertEqual(files.files[kimiTestPath]?.contains("refresh2"), true)
    }

    func testUnauthorizedTriggersRefreshAndRetry() async throws {
        // Token looks valid (future expiry) so no proactive refresh, but the API rejects it with 401.
        // ProviderAuthRetry refreshes once and retries; the retry carries the fresh token and succeeds.
        let files = FakeFiles([kimiTestPath: kimiCredentialJSON(expiresAt: kimiTestNow.timeIntervalSince1970 + 3600)])
        let routing = RoutingHTTPClient { request in
            if request.url.path.contains("oauth/token") {
                let body = #"{"access_token":"fresh-token","expires_in":900}"#
                return HTTPResponse(statusCode: 200, headers: [:], body: Data(body.utf8))
            }
            let authorized = request.headers["Authorization"] == "Bearer fresh-token"
            return HTTPResponse(statusCode: authorized ? 200 : 401,
                                headers: [:],
                                body: authorized ? Data(kimiUsageBody.utf8) : Data())
        }

        let snapshot = await makeProvider(files: files, routing: routing).refresh()

        XCTAssertNil(snapshot.errorCategory)
        XCTAssertEqual(snapshot.lines.first(where: { $0.label == "Session" }).flatMap(used), 20)
    }

    func testInvalidGrantRefreshSurfacesError() async {
        // A refresh rejected with `invalid_grant` is a dead session — the snapshot errors (no blank
        // meters) and carries an error badge rather than usage lines.
        let files = FakeFiles([kimiTestPath: kimiCredentialJSON(expiresAt: kimiTestNow.timeIntervalSince1970 - 60)])
        let routing = RoutingHTTPClient { request in
            if request.url.path.contains("oauth/token") {
                return HTTPResponse(statusCode: 400, headers: [:], body: Data(#"{"error":"invalid_grant"}"#.utf8))
            }
            return HTTPResponse(statusCode: 401, headers: [:], body: Data())
        }

        let snapshot = await makeProvider(files: files, routing: routing).refresh()

        XCTAssertNotNil(snapshot.errorCategory)
        XCTAssertNil(snapshot.lines.first { $0.label == "Session" })
    }

    func testMissingCredentialsErrors() async {
        let snapshot = await makeProvider(files: FakeFiles(), routing: RoutingHTTPClient { _ in
            HTTPResponse(statusCode: 200, headers: [:], body: Data())
        }).refresh()

        XCTAssertNotNil(snapshot.errorCategory)
    }

    func testProviderIdentityAndLinks() {
        let provider = KimiProvider().provider
        XCTAssertEqual(provider.id, "kimi")
        XCTAssertEqual(provider.displayName, "Kimi")
        XCTAssertEqual(KimiProvider().widgetDescriptors.map(\.id), ["kimi.session", "kimi.weekly"])
        // The declared link is renderable (https, non-empty label).
        XCTAssertEqual(provider.visibleLinks.map(\.label), ["Dashboard"])
    }

    private func used(_ line: MetricLine) -> Double? {
        guard case .progress(_, let used, _, _, _, _, _) = line else { return nil }
        return used
    }
}
