import XCTest
@testable import OpenUsage

final class AntigravityCLITests: XCTestCase {
    private func response(_ buckets: String, status: String = "SUCCESS", name: String = "usage") -> Data {
        Data("""
        {"status":"\(status)","command":{"name":"\(name)","data":{"groups":[{"buckets":[\(buckets)]}]}}}
        """.utf8)
    }

    func testFindsExecutableMiseInstallInsteadOfShim() throws {
        let fm = FileManager.default
        let systemRoot = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let home = systemRoot.appending(path: "Users/test")
        let mise = home.appending(path: ".local/share/mise")
        let installs = mise.appending(path: "installs/antigravity-cli")
        let version = installs.appending(path: "1.5.25")
        try fm.createDirectory(at: version, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: systemRoot) }
        try fm.createDirectory(at: mise.appending(path: "shims"), withIntermediateDirectories: true)
        let shim = mise.appending(path: "shims/agy")
        try Data().write(to: shim)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shim.path)

        let binary = version.appending(path: "antigravity")
        try Data().write(to: binary)
        try fm.createSymbolicLink(atPath: version.appending(path: "agy").path, withDestinationPath: "antigravity")
        let latest = installs.appending(path: "latest")
        try fm.createSymbolicLink(atPath: latest.path, withDestinationPath: "./1.5.25")
        XCTAssertNil(AntigravityCLI.findExecutable(home: home, systemRoot: systemRoot))

        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        XCTAssertEqual(AntigravityCLI.findExecutable(home: home, systemRoot: systemRoot), latest.appending(path: "agy"))
        let global = installs.appending(path: "global")
        try fm.createSymbolicLink(atPath: global.path, withDestinationPath: "./1.5.25")
        XCTAssertEqual(AntigravityCLI.findExecutable(home: home, systemRoot: systemRoot), global.appending(path: "agy"))

        for executable in [
            systemRoot.appending(path: "usr/local/bin/agy"),
            systemRoot.appending(path: "opt/homebrew/bin/agy"),
            home.appending(path: ".local/bin/agy")
        ] {
            try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: binary, to: executable)
            XCTAssertEqual(AntigravityCLI.findExecutable(home: home, systemRoot: systemRoot), executable)
        }
    }

    func testMapsEnabledBucketsInClassicOrder() throws {
        let input = response("""
            {"id":"3p-weekly","window":"weekly","remaining_fraction":0.25},
            {"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":null},
            {"id":"future","window":{}},
            {"id":"3p-5h","disabled":true,"remaining_fraction":"unavailable"},
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0,"reset_time":"2026-12-07T01:02:03.123Z"},
            {"id":"gemini-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}
            """)
        let lines = try AntigravityCLI.parseUsage(input)
        let reset = try XCTUnwrap(OpenUsageISO8601.date(from: "2026-12-07T01:02:03.123Z"))
        XCTAssertEqual(lines, [
            .progress(label: "Session", used: 0, limit: 100, format: .percent, periodDurationMs: MetricPeriod.sessionMs),
            .progress(label: "Weekly", used: 100, limit: 100, format: .percent, resetsAt: reset, periodDurationMs: MetricPeriod.weekMs),
            .progress(label: "Claude", used: 0, limit: 100, format: .percent, periodDurationMs: MetricPeriod.sessionMs),
            .progress(label: "Claude Weekly", used: 75, limit: 100, format: .percent, periodDurationMs: MetricPeriod.weekMs)
        ])
    }

    private struct Runner: ProcessRunning {
        let output: ProcessResult
        func run(executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval) throws -> ProcessResult {
            XCTAssertEqual(executable, "/test/bin/agy")
            XCTAssertEqual(arguments, ["usage", "--json"])
            XCTAssertEqual(environment, ["AGY_CLI_DISABLE_AUTO_UPDATE": "true"])
            XCTAssertEqual(timeout, 30)
            return output
        }
    }

    @MainActor
    private func provider(
        _ result: ProcessResult, scanner: AntigravityDbUsageScanner = .init(conversationsDirectories: { [] })
    ) -> AntigravityProvider {
        let http = RoutingHTTPClient { _ in
            XCTFail("CLI-only login must not call the legacy API")
            return HTTPResponse(statusCode: 500, headers: [:], body: Data())
        }
        return AntigravityProvider(
            cli: .init(executable: { URL(filePath: "/test/bin/agy") }, runner: Runner(output: result)),
            authStore: .init(keychain: FakeKeychain(), files: FakeFiles()),
            usageClient: .init(lsHTTP: http, http: http),
            discovery: .init(processRunner: EmptyProcessRunner()),
            dbUsageScanner: scanner, now: { antigravityNow }, pricing: { antigravityPricing }
        )
    }

    @MainActor
    func testUsageWorksWithoutRunningServerOrKeychain() async {
        let data = response(#"{"id":"gemini-5h","window":"5h","remaining_fraction":0.8}"#)
        let client = provider(.init(exitCode: 0, stdout: String(decoding: data, as: UTF8.self), stderr: ""))
        let detected = await client.hasLocalCredentials()
        XCTAssertFalse(detected, "an executable alone is not proof of a login")
        let snapshot = await client.refresh()
        XCTAssertNil(snapshot.errorCategory)
        XCTAssertNil(snapshot.warning)
        XCTAssertEqual(snapshot.lines.map(\.label), ["Session"])
    }

    @MainActor
    func testCLIFailureWithoutHistoryShowsSafeError() async {
        for (message, category) in [
            ("Please sign in to view account usage", ErrorCategory.notLoggedIn),
            (#"unexpected argument "usage""#, .notAvailable),
            ("network offline", .network)
        ] {
            let client = provider(.init(exitCode: 1, stdout: "", stderr: "\(message) sensitive"))
            let snapshot = await client.refresh()
            XCTAssertEqual(snapshot.errorCategory, category)
            XCTAssertFalse(String(describing: snapshot.lines).contains("sensitive"))
        }
    }

    @MainActor
    func testLocalHistorySurvivesInvalidQuotaAndReportsWarning() async throws {
        let store = try makeAntigravityDatabaseDirectory(for: self)
        let blob = antigravityGenerationBlob(
            model: "gemini-3.6-flash", input: 100, output: 20,
            timestamp: UInt64(antigravityNow.timeIntervalSince1970) - 60
        )
        let sqlite = AntigravityFakeSQLite(rowsByPath: [store.paths[0]: [.init(index: 1, blob: blob)]])
        let scanner = AntigravityDbUsageScanner(sqlite: sqlite, conversationsDirectories: { [store.url.path] })
        let client = provider(.init(exitCode: 0, stdout: "invalid", stderr: ""), scanner: scanner)
        let detected = await client.hasLocalCredentials()
        XCTAssertTrue(detected)
        XCTAssertEqual(sqlite.queriedCursors, [])
        let snapshot = await client.refresh()
        XCTAssertNil(snapshot.errorCategory)
        XCTAssertEqual(snapshot.warning, AntigravityError.invalidCLIResponse.localizedDescription)
        XCTAssertEqual(snapshot.usageHistory?.series.daily.first?.totalTokens, 120)
        XCTAssertNil(snapshot.line(label: "Session"))
        XCTAssertNotNil(snapshot.line(label: "Usage Trend"))
    }

    @MainActor
    func testLiveCLIAndLocalConversations() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["OPENUSAGE_LIVE_ANTIGRAVITY"] == "1")
        let snapshot = await AntigravityProvider().refresh()
        XCTAssertNil(snapshot.errorCategory)
        XCTAssertNil(snapshot.warning)
        XCTAssertNotNil(snapshot.line(label: "Session"))
        XCTAssertNotNil(snapshot.line(label: "Weekly"))
        XCTAssertNotNil(snapshot.usageHistory)
        print("Antigravity reading labels:", snapshot.lines.map(\.label))
    }

    func testRejectsFailuresMalformedQuotasAndUnknownOnlyOutput() {
        let valid = #"{"id":"gemini-5h","window":"5h","remaining_fraction":0.5}"#
        let invalid = [
            Data("not JSON".utf8), response(valid, status: "ERROR"), response(valid, name: "other"),
            response(""), response(#"{"id":"future","window":"weekly","remaining_fraction":1}"#),
            response("\(valid),\(valid)"),
            response(#"{"id":"3p-5h","window":"weekly","remaining_fraction":1}"#),
            response(#"{"id":"3p-5h","window":"5h","remaining_fraction":true}"#),
            response(#"{"id":"3p-5h","window":"5h","remaining_fraction":1.01}"#),
            response(#"{"id":"3p-5h","window":"5h","remaining_fraction":-0.1}"#),
            response(#"{"id":"3p-5h","window":"5h","remaining_fraction":0,"reset_time":"bad"}"#)
        ]
        for data in invalid {
            XCTAssertThrowsError(try AntigravityCLI.parseUsage(data)) { error in
                XCTAssertEqual(error as? AntigravityError, .invalidCLIResponse)
            }
        }
    }
}
