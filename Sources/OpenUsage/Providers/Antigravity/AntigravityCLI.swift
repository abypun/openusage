import Foundation

/// Uses the existing CLI login. Only the explicit "usage" subcommand runs, off the main actor.
/// Executable discovery and the quota format follow upstream #1767 and #1805. Unlike the
/// account-based app, this provider does not create or manage separate sign-in profiles.
struct AntigravityCLI: Sendable {
    var executable: @Sendable () -> URL? = { findExecutable() }
    var runner: ProcessRunning = SystemProcessRunner()

    static func findExecutable(
        home: URL = FileManager.default.homeDirectoryForCurrentUser, systemRoot: URL = URL(filePath: "/")
    ) -> URL? {
        let mise = home.appending(path: ".local/share/mise/installs/antigravity-cli")
        return [
            home.appending(path: ".local/bin/agy"),
            systemRoot.appending(path: "opt/homebrew/bin/agy"),
            systemRoot.appending(path: "usr/local/bin/agy"),
            mise.appending(path: "global/agy"),
            mise.appending(path: "latest/agy")
        ].first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func usage() throws -> [MetricLine]? {
        guard let url = executable() else { return nil }
        let result: ProcessResult
        do {
            result = try runner.run(
                executable: url.path, arguments: ["usage", "--json"],
                environment: ["AGY_CLI_DISABLE_AUTO_UPDATE": "true"], timeout: 30
            )
        } catch {
            throw AntigravityError.unavailable
        }
        guard result.succeeded else {
            if result.stderr.contains("Please sign in to view account usage") {
                throw AntigravityError.cliSignInRequired
            }
            if result.stderr.contains(#"unexpected argument "usage""#) {
                throw AntigravityError.cliTooOld
            }
            throw AntigravityError.unavailable
        }
        return try Self.parseUsage(Data(result.stdout.utf8))
    }

    static func parseUsage(_ data: Data) throws -> [MetricLine] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let response = try? decoder.decode(Response.self, from: data),
              response.status == "SUCCESS", response.command.name == "usage" else {
            throw AntigravityError.invalidCLIResponse
        }
        let reported = response.command.data.groups.flatMap(\.buckets).compactMap(\.line)
        let lines = AntigravityUsageMapper.summaryBuckets.compactMap { metric in
            reported.first { $0.label == metric.label }
        }
        guard !lines.isEmpty, lines.count == reported.count else { throw AntigravityError.invalidCLIResponse }
        return lines
    }

    private struct Response: Decodable {
        let status: String
        let command: Command

        struct Command: Decodable {
            let name: String
            let data: Usage
        }

        struct Usage: Decodable { let groups: [Group] }
        struct Group: Decodable { let buckets: [Bucket] }
    }

    private struct Bucket: Decodable {
        let line: MetricLine?

        private enum Key: CodingKey { case id, disabled, window, remainingFraction, resetTime }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            let id = try fields.decode(String.self, forKey: .id)
            guard let metric = AntigravityUsageMapper.summaryBuckets.first(where: { $0.bucketID == id }),
                  try fields.decodeIfPresent(Bool.self, forKey: .disabled) != true else {
                line = nil
                return
            }
            let expectedWindow = metric.periodMs == MetricPeriod.sessionMs ? "5h" : "weekly"
            let remaining = try fields.decode(Double.self, forKey: .remainingFraction)
            guard (0...1).contains(remaining), try fields.decode(String.self, forKey: .window) == expectedWindow else {
                throw AntigravityError.invalidCLIResponse
            }
            let reset = try fields.decodeIfPresent(String.self, forKey: .resetTime).flatMap(Self.resetDate)
            line = AntigravityUsageMapper.line(
                pool: metric.label, fraction: remaining, resetTime: reset, periodMs: metric.periodMs
            )
        }

        private static func resetDate(_ text: String) throws -> Date? {
            let timestamp = #/
                ([0-9]{4})-([0-9]{2})-([0-9]{2})T
                (?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?
                (?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])
                /#
            guard let match = text.wholeMatch(of: timestamp),
                  DateComponents(year: Int(match.1), month: Int(match.2), day: Int(match.3))
                    .isValidDate(in: Calendar(identifier: .gregorian)),
                  let date = OpenUsageISO8601.date(from: text) else { throw AntigravityError.invalidCLIResponse }
            // agy reports the Unix epoch for an unused window.
            return date.timeIntervalSince1970 > 0 ? date : nil
        }
    }
}
