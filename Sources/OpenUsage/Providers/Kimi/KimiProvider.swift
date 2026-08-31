import Foundation

@MainActor
final class KimiProvider: ProviderRuntime {
    let provider = Provider(
        id: "kimi",
        displayName: "Kimi",
        icon: .providerMark("kimi"),
        links: [
            .init(label: "Dashboard", url: "https://www.kimi.com/")
        ]
    )

    let authStore: KimiAuthStore
    let usageClient: KimiUsageClient
    let now: @Sendable () -> Date

    init(
        authStore: KimiAuthStore = KimiAuthStore(),
        usageClient: KimiUsageClient = KimiUsageClient(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.authStore = authStore
        self.usageClient = usageClient
        self.now = now
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: "kimi.session", provider: provider, title: "Session"),
            .percent(id: "kimi.weekly", provider: provider, title: "Weekly")
        ]
    }

    func hasLocalCredentials() async -> Bool {
        // Same source as `refresh()`: the on-disk credential file (new-CLI path first, legacy fallback).
        await loadOffMainActor { [authStore] in authStore.load() }?.hasUsableAccessToken == true
    }

    func refresh() async -> ProviderSnapshot {
        guard var state = await loadOffMainActor({ [authStore] in authStore.load() }) else {
            return ProviderSnapshot.error(provider: provider, error: KimiAuthError.notLoggedIn)
        }
        do {
            return try await probe(state: &state)
        } catch {
            return ProviderSnapshot.error(provider: provider, error: error)
        }
    }

    private func probe(state: inout KimiCredentialState) async throws -> ProviderSnapshot {
        guard var accessToken = state.credentials.accessToken, !accessToken.isEmpty else {
            throw KimiAuthError.notLoggedIn
        }

        // Proactively rotate a token at/near its `expires_at` so the usage call doesn't spend a round
        // trip discovering it's stale — but only when we have a refresh token to do it with.
        if authStore.needsRefresh(state.credentials),
           let refreshToken = state.credentials.refreshToken, !refreshToken.isEmpty {
            accessToken = try await refreshAccessToken(state: &state, refreshToken: refreshToken)
        }

        let response = try await fetchUsageWithRetry(accessToken: accessToken, state: &state)
        let mapped = try KimiUsageMapper.map(response: response, now: now())
        return ProviderSnapshot.make(
            provider: provider,
            plan: mapped.plan,
            lines: mapped.lines,
            refreshedAt: now()
        )
    }

    private func fetchUsageWithRetry(
        accessToken: String,
        state: inout KimiCredentialState
    ) async throws -> HTTPResponse {
        var working = state
        defer { state = working }
        return try await ProviderAuthRetry.fetch(
            token: accessToken,
            attempt: { try await self.usageClient.fetchUsage(accessToken: $0) },
            refreshAccessToken: {
                guard let refreshToken = working.credentials.refreshToken, !refreshToken.isEmpty else {
                    throw KimiAuthError.tokenExpired
                }
                do {
                    return try await self.refreshAccessToken(state: &working, refreshToken: refreshToken)
                } catch let error as KimiAuthError {
                    throw error
                } catch {
                    throw KimiUsageError.connectionFailed
                }
            },
            connectionFailed: KimiUsageError.connectionFailed,
            authExpired: KimiAuthError.tokenExpired
        )
    }

    private func refreshAccessToken(
        state: inout KimiCredentialState,
        refreshToken: String
    ) async throws -> String {
        let refreshed = try await usageClient.refreshToken(refreshToken)
        state.credentials.accessToken = refreshed.accessToken
        if let rotated = refreshed.refreshToken {
            state.credentials.refreshToken = rotated
        }
        if let expiresIn = refreshed.expiresIn {
            // `expires_at` is stored in seconds, matching the file's own unit.
            state.credentials.expiresAt = now().timeIntervalSince1970 + expiresIn
            state.credentials.expiresIn = expiresIn
        }
        // Fail loudly but don't strand the session: a swallowed save leaves the rotated token only in
        // memory (next launch re-refreshes), so log and keep using the refreshed token for now.
        do {
            try authStore.save(state)
        } catch {
            AppLog.error(LogTag.auth("kimi"), "failed to persist rotated credentials; using the refreshed token for this session only: \(error.localizedDescription)")
        }
        return refreshed.accessToken
    }
}
