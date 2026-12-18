import Foundation

/// Safe messages for quota failures. Raw CLI output can contain account details.
enum AntigravityError: Error, LocalizedError, Equatable {
    /// No usable credentials anywhere (no LS running, no keychain token, nothing cached).
    case notSignedIn
    /// The Keychain credential may exist, but macOS would not let OpenUsage read it.
    case credentialStoreUnreadable
    /// The Keychain item was present but did not contain usable Antigravity credential data.
    case invalidCredentialData
    /// A token was found but rejected (401/403) and a refresh couldn't recover it.
    case authExpired
    /// Credentials exist and look valid, but every endpoint was unreachable (network / server outage).
    /// Distinct from `notSignedIn` so a signed-in user isn't told to start Antigravity during an outage.
    case unavailable
    case invalidCLIResponse
    case cliSignInRequired
    case cliTooOld

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "Start Antigravity or run `agy` and try again."
        case .credentialStoreUnreadable:
            return "Couldn't read Antigravity credentials from Keychain. Unlock Keychain or sign in to Antigravity again."
        case .invalidCredentialData:
            return "Antigravity credentials are invalid. Open Antigravity or run `agy` to sign in again."
        case .authExpired:
            return "Antigravity sign-in expired. Open Antigravity or run `agy` to refresh."
        case .invalidCLIResponse:
            return "Couldn’t read Antigravity quotas. Check `agy usage --json` and try again."
        case .cliSignInRequired:
            return "Run `agy login` to sign in to Antigravity, then refresh."
        case .cliTooOld:
            return "Update Antigravity CLI to 1.5.22 or later, then refresh."
        case .unavailable:
            return "Antigravity usage is temporarily unavailable. Try again shortly."
        }
    }
}
