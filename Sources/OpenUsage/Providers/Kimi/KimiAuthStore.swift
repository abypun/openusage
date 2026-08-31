import Foundation

/// The Kimi Code credential file — a flat, snake-cased OAuth token blob the `kimi` CLI writes on
/// login. Only the fields OpenUsage needs are modeled; re-encoding on a token rotation keeps exactly
/// these, which is the whole file in practice.
struct KimiCredentials: Codable, Hashable, Sendable {
    var accessToken: String?
    var refreshToken: String?
    /// Absolute expiry as a Unix timestamp in **seconds** (e.g. `1783328159`) — not milliseconds.
    var expiresAt: Double?
    var scope: String?
    var tokenType: String?
    var expiresIn: Double?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresAt = "expires_at"
        case scope
        case tokenType = "token_type"
        case expiresIn = "expires_in"
    }
}

struct KimiCredentialState: Hashable, Sendable {
    var credentials: KimiCredentials
    /// The exact path the credentials were read from — a rotated token is written straight back here,
    /// so a new-CLI credential is never copied onto the legacy path (or vice versa).
    var path: String

    /// A non-empty access token — the same bar `refresh()` requires before hitting the usage API, so
    /// `hasLocalCredentials()`'s first-run probe and the refresh path can't drift.
    var hasUsableAccessToken: Bool {
        credentials.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }
}

enum KimiAuthError: Error, LocalizedError, Equatable {
    case notLoggedIn
    case sessionExpired
    case tokenExpired
    case invalidCredentials

    var errorDescription: String? {
        switch self {
        case .notLoggedIn:
            return "Not logged in. Run `kimi login` to authenticate."
        case .sessionExpired:
            return "Session expired. Run `kimi login` to log in again."
        case .tokenExpired:
            return "Token expired. Run `kimi login` to log in again."
        case .invalidCredentials:
            return "Kimi credentials are invalid."
        }
    }

    /// Whether a soft auth failure should let `refresh()` fall through to the next credential source
    /// rather than surface immediately.
    var allowsAuthFallback: Bool {
        switch self {
        case .sessionExpired, .tokenExpired:
            return true
        case .notLoggedIn, .invalidCredentials:
            return false
        }
    }
}

struct KimiAuthStore: Sendable {
    /// Refresh once the access token is within this window of `expires_at` — matches the 5-minute
    /// slack the legacy plugin used, so OpenUsage rotates on the same schedule as the CLI.
    static let refreshWindow: TimeInterval = 5 * 60

    /// Candidate credential files, newest CLI layout first. `~/.kimi-code` is the current Kimi Code
    /// CLI; `~/.kimi` is the older layout. The first readable, token-bearing file wins.
    static let credentialPaths = [
        "~/.kimi-code/credentials/kimi-code.json",
        "~/.kimi/credentials/kimi-code.json"
    ]

    var files: TextFileAccessing
    var now: @Sendable () -> Date

    init(
        files: TextFileAccessing = LocalTextFileAccessor(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.files = files
        self.now = now
    }

    /// The first credential file that exists and carries a usable access token, probing the new-CLI
    /// path before the legacy one. `nil` when neither is present or usable (not logged in).
    func load() -> KimiCredentialState? {
        for path in Self.credentialPaths {
            if let state = loadCredentials(at: path) {
                return state
            }
        }
        return nil
    }

    /// Reads the credential from a single on-disk path — the targeted counterpart to `load()`, used
    /// when reloading the exact file we already loaded from. `nil` when it's missing, unreadable, or
    /// carries no access token.
    func loadCredentials(at path: String) -> KimiCredentialState? {
        guard files.exists(path),
              let text = try? files.readText(path),
              let credentials = Self.parse(text),
              credentials.accessToken?.isEmpty == false
        else {
            return nil
        }
        return KimiCredentialState(credentials: credentials, path: path)
    }

    static func parse(_ text: String) -> KimiCredentials? {
        ProviderParse.decodeJSONWithHexFallback(text, as: KimiCredentials.self)
    }

    /// Whether the access token should be proactively refreshed: no token, no known expiry, or within
    /// `refreshWindow` of `expires_at`. `expires_at` is Unix **seconds**, so it compares directly to
    /// `now()` with no millisecond scaling.
    func needsRefresh(_ credentials: KimiCredentials) -> Bool {
        guard credentials.accessToken?.isEmpty == false else { return true }
        guard let expiresAt = credentials.expiresAt else { return true }
        return expiresAt - now().timeIntervalSince1970 <= Self.refreshWindow
    }

    /// Persist rotated credentials back to the file they were read from, pretty-printed so the CLI's
    /// file stays human-readable. Never logs token values.
    func save(_ state: KimiCredentialState) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(state.credentials)
        guard let text = String(data: data, encoding: .utf8) else {
            throw KimiAuthError.invalidCredentials
        }
        try files.writeText(state.path, text)
    }
}
