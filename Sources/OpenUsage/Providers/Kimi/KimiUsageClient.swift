import Foundation

/// The subset of the OAuth token response OpenUsage consumes on a refresh.
struct KimiRefreshResponse: Sendable, Equatable {
    var accessToken: String
    var refreshToken: String?
    /// Lifetime in seconds from the moment of the refresh; used to recompute `expires_at`.
    var expiresIn: Double?
}

struct KimiUsageClient: Sendable {
    /// Fixed OAuth client id the Kimi Code CLI uses for its refresh grant.
    static let clientID = "17e5f671-d194-4dfb-9706-5516cb48c098"
    static let refreshURL = URL(string: "https://auth.kimi.com/api/oauth/token")!
    static let usageURL = URL(string: "https://api.kimi.com/coding/v1/usages")!

    var http: any HTTPClient

    init(http: any HTTPClient = URLSessionHTTPClient()) {
        self.http = http
    }

    /// The authenticated usage snapshot (session + weekly quotas). Bearer-authenticated.
    func fetchUsage(accessToken: String) async throws -> HTTPResponse {
        try await http.send(HTTPRequest(
            method: "GET",
            url: Self.usageURL,
            headers: [
                "Authorization": "Bearer \(accessToken.trimmingCharacters(in: .whitespacesAndNewlines))",
                "Accept": "application/json",
                "User-Agent": "OpenUsage"
            ],
            timeout: 10
        ))
    }

    /// Exchange the refresh token for a fresh access token. The endpoint is form-encoded (not JSON).
    /// A recognized `invalid_grant` — or a 400/401/403 with no usable body — means the refresh token
    /// is dead and the user must run `kimi login` again; any other non-2xx is a request failure.
    func refreshToken(_ refreshToken: String) async throws -> KimiRefreshResponse {
        let body =
            "client_id=\(Self.clientID.urlFormEncoded)" +
            "&grant_type=refresh_token" +
            "&refresh_token=\(refreshToken.urlFormEncoded)"

        let response = try await http.send(HTTPRequest(
            method: "POST",
            url: Self.refreshURL,
            headers: [
                "Content-Type": "application/x-www-form-urlencoded",
                "Accept": "application/json"
            ],
            body: Data(body.utf8),
            timeout: 15
        ))

        if response.statusCode == 400 || response.statusCode == 401 || response.statusCode == 403 {
            let errorBody = ProviderParse.jsonObject(response.body)
            let code = (errorBody?["error"] as? String) ?? (errorBody?["error_description"] as? String)
            if code == "invalid_grant" {
                throw KimiAuthError.sessionExpired
            }
            // No recognized OAuth error code (often a proxy/WAF page) — report the HTTP status rather
            // than asserting a re-login the user's refresh token might not actually need.
            throw KimiUsageError.requestFailed(response.statusCode)
        }

        guard (200..<300).contains(response.statusCode) else {
            throw KimiUsageError.requestFailed(response.statusCode)
        }
        guard let body = ProviderParse.jsonObject(response.body),
              let accessToken = body["access_token"] as? String,
              !accessToken.isEmpty
        else {
            throw KimiAuthError.tokenExpired
        }

        return KimiRefreshResponse(
            accessToken: accessToken,
            refreshToken: body["refresh_token"] as? String,
            expiresIn: ProviderParse.number(body["expires_in"])
        )
    }
}

enum KimiUsageError: Error, LocalizedError, Equatable {
    case connectionFailed
    case invalidResponse
    case requestFailed(Int)

    var errorDescription: String? {
        switch self {
        case .connectionFailed:
            return ProviderUsageErrorText.connectionFailed
        case .invalidResponse:
            return ProviderUsageErrorText.invalidResponse
        case .requestFailed(let status):
            return ProviderUsageErrorText.requestFailed(statusCode: status)
        }
    }
}
