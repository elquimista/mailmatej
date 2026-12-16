import CryptoKit
import Foundation
import os

private let outlookOAuthLog = Logger(subsystem: "app.mailmatej", category: "oauth")

/// The app's Microsoft Entra ID (Azure AD) OAuth 2.0 Public Client for Outlook.com & Microsoft 365.
public struct OutlookClient: Sendable, Equatable {
    public static let defaultRedirectURI = "mailmatej://oauth/outlook"
    public static let defaultTenant = "common"

    public var id: String
    public var tenant: String
    public var redirectURI: String

    public init(id: String, tenant: String = defaultTenant, redirectURI: String = defaultRedirectURI) {
        self.id = id
        self.tenant = tenant.isEmpty ? Self.defaultTenant : tenant
        self.redirectURI = redirectURI
    }

    /// Reads `{"client_id": "...", "tenant": "common", "redirect_uri": "mailmatej://oauth/outlook"}`.
    public init?(json data: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let object = (root["installed"] as? [String: Any]) ?? (root["web"] as? [String: Any]) ?? root
        guard let id = object["client_id"] as? String, !id.isEmpty else { return nil }
        let tenant = (object["tenant"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultTenant
        let redirect = (object["redirect_uri"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultRedirectURI
        self.init(id: id, tenant: tenant, redirectURI: redirect)
    }

    /// Routes personal Microsoft domains (`outlook.*`, `hotmail.*`, `live.*`, `msn.com`) through the
    /// `consumers` tenant when `tenant == "common"`. Otherwise an Outlook.com user who also owns an
    /// Entra ID directory (`*.onmicrosoft.com`) can silently get an Entra token with no Exchange mailbox,
    /// which Exchange rejects with `BAD User is authenticated but not connected.`.
    public func resolved(forEmail email: String?) -> OutlookClient {
        guard tenant.lowercased() == Self.defaultTenant,
            let email, let at = email.lastIndex(of: "@")
        else { return self }
        let domain = email[email.index(after: at)...].lowercased()
        let isConsumer = domain == "msn.com"
            || domain.hasPrefix("outlook.") || domain.hasPrefix("hotmail.") || domain.hasPrefix("live.")
        return isConsumer ? OutlookClient(id: id, tenant: "consumers", redirectURI: redirectURI) : self
    }
}

public enum OutlookOAuthError: LocalizedError, Equatable, Sendable {
    case cancelled
    case denied(String)
    case timedOut
    case badResponse(String)
    /// The refresh token no longer works (revoked, expired, or password changed): sign in again.
    case signInExpired

    public var errorDescription: String? {
        switch self {
        case .cancelled: "Signing in with Microsoft was cancelled."
        case .denied(let reason): "Microsoft didn’t allow access (\(reason))."
        case .timedOut: "Signing in with Microsoft took too long. Try again."
        case .badResponse(let detail): "Microsoft’s answer couldn’t be read (\(detail))."
        case .signInExpired: "Microsoft needs you to sign in to this account again."
        }
    }
}

/// Microsoft identity platform OAuth 2.0 Authorization Code flow with PKCE (`S256`) for native macOS apps
/// (`mailmatej://oauth/outlook`), authenticating Outlook.com and Microsoft 365 IMAP/SMTP via SASL `XOAUTH2`.
public enum OutlookOAuth {
    /// Required Microsoft scopes for IMAP + SMTP XOAUTH2 + refresh token + OpenID identity.
    public static let mailScope =
        "offline_access openid email https://outlook.office.com/IMAP.AccessAsUser.All https://outlook.office.com/SMTP.Send"

    public struct Tokens: Sendable, Equatable {
        public var refreshToken: String
        public var accessToken: String
        public var expiry: Date
        /// The signed-in Outlook / Microsoft 365 email address from `id_token`.
        public var email: String?

        public init(refreshToken: String, accessToken: String, expiry: Date, email: String? = nil) {
            self.refreshToken = refreshToken
            self.accessToken = accessToken
            self.expiry = expiry
            self.email = email
        }
    }

    private static let callbackBroker = OutlookCallbackBroker()

    public static func authorizationEndpoint(tenant: String = OutlookClient.defaultTenant) -> URL {
        URL(string: "https://login.microsoftonline.com/\(tenant)/oauth2/v2.0/authorize")!
    }

    public static func tokenEndpoint(tenant: String = OutlookClient.defaultTenant) -> URL {
        URL(string: "https://login.microsoftonline.com/\(tenant)/oauth2/v2.0/token")!
    }

    /// Delivers a `mailmatej://oauth/outlook?...` callback URL received by `AppDelegate.application(_:open:)`.
    @discardableResult
    public static func handleCallback(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "mailmatej",
            url.host?.lowercased() == "oauth",
            url.path.lowercased() == "/outlook" || url.path.lowercased() == "/outlook/"
        else { return false }
        callbackBroker.deliver(url)
        return true
    }

    public static func buildAuthorizationURL(
        client: OutlookClient, state: String, codeChallenge: String, loginHint: String? = nil
    ) -> URL {
        let effective = client.resolved(forEmail: loginHint)
        var components = URLComponents(url: authorizationEndpoint(tenant: effective.tenant), resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = [
            .init(name: "client_id", value: effective.id),
            .init(name: "redirect_uri", value: effective.redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "response_mode", value: "query"),
            .init(name: "scope", value: mailScope),
            .init(name: "code_challenge", value: codeChallenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
        ]
        if let loginHint, !loginHint.isEmpty {
            items.append(.init(name: "login_hint", value: loginHint))
        }
        components.queryItems = items
        return components.url!
    }

    public static func authorize(
        client: OutlookClient, loginHint: String? = nil, timeoutSeconds: Double = 300,
        open: @escaping @Sendable (URL) -> Void
    ) async throws -> Tokens {
        let effective = client.resolved(forEmail: loginHint)
        let verifier = randomURLSafe(bytes: 32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = randomURLSafe(bytes: 16)
        let authURL = buildAuthorizationURL(client: effective, state: state, codeChallenge: challenge, loginHint: loginHint)

        let callbackURL: URL = try await withThrowingTaskGroup(of: URL.self) { group in
            group.addTask {
                try await callbackBroker.waitForCallback(expectedState: state) {
                    open(authURL)
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, timeoutSeconds) * 1_000_000_000.0))
                throw OutlookOAuthError.timedOut
            }
            defer {
                group.cancelAll()
                callbackBroker.cancel(state: state)
            }
            return try await group.next()!
        }

        let code = try parseCallback(callbackURL, expectedState: state)
        return try await exchange(client: effective, code: code, codeVerifier: verifier)
    }

    public static func parseCallback(_ url: URL, expectedState: String) throws -> String {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { a, _ in a })
        if let error = query["error"] {
            throw error == "access_denied"
                ? OutlookOAuthError.cancelled
                : OutlookOAuthError.denied(query["error_description"] ?? error)
        }
        guard query["state"] == expectedState, let code = query["code"], !code.isEmpty else {
            throw OutlookOAuthError.badResponse("missing authorization code or mismatched state")
        }
        return code
    }

    public static func exchange(
        client: OutlookClient, code: String, codeVerifier: String, session: URLSession = .shared
    ) async throws -> Tokens {
        let form: [String: String] = [
            "client_id": client.id,
            "redirect_uri": client.redirectURI,
            "code": code,
            "code_verifier": codeVerifier,
            "scope": mailScope,
            "grant_type": "authorization_code",
        ]
        let answer = try await post(form, client: client, session: session)
        logTokenMetadata(phase: "exchange", tenant: client.tenant, answer: answer)
        guard let refresh = answer["refresh_token"] as? String, !refresh.isEmpty else {
            throw OutlookOAuthError.badResponse("no refresh token")
        }
        guard let access = answer["access_token"] as? String, !access.isEmpty else {
            throw OutlookOAuthError.badResponse("no access token")
        }
        let email = (answer["id_token"] as? String).flatMap(decodeEmail(fromIDToken:))
        return Tokens(refreshToken: refresh, accessToken: access, expiry: expiry(answer), email: email)
    }

    public static func refresh(
        client: OutlookClient, refreshToken: String, session: URLSession = .shared
    ) async throws -> (token: String, expiry: Date, rotatedRefreshToken: String?) {
        let form: [String: String] = [
            "client_id": client.id,
            "refresh_token": refreshToken,
            "scope": mailScope,
            "grant_type": "refresh_token",
        ]
        let answer: [String: Any]
        do {
            answer = try await post(form, client: client, session: session)
        } catch OutlookOAuthError.denied(let reason)
            where reason.lowercased().contains("invalid_grant") || reason.lowercased().contains("interaction_required")
        {
            outlookOAuthLog.error("Outlook token refresh expired: \(reason, privacy: .public)")
            throw OutlookOAuthError.signInExpired
        }
        logTokenMetadata(phase: "refresh", tenant: client.tenant, answer: answer)
        guard let access = answer["access_token"] as? String, !access.isEmpty else {
            throw OutlookOAuthError.badResponse("no access token")
        }
        let rotated = (answer["refresh_token"] as? String).flatMap { !$0.isEmpty && $0 != refreshToken ? $0 : nil }
        return (access, expiry(answer), rotated)
    }

    private static func decodeJWTClaims(_ jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func logTokenMetadata(phase: String, tenant: String, answer: [String: Any]) {
        let scope = (answer["scope"] as? String) ?? "-"
        let idClaims = (answer["id_token"] as? String).flatMap(decodeJWTClaims)
        let accessClaims = (answer["access_token"] as? String).flatMap(decodeJWTClaims)
        let tid = (accessClaims?["tid"] as? String) ?? (idClaims?["tid"] as? String) ?? "-"
        let aud = (accessClaims?["aud"] as? String) ?? "-"
        let scp = (accessClaims?["scp"] as? String) ?? "-"
        outlookOAuthLog.notice(
            "Outlook \(phase, privacy: .public) tenant=\(tenant, privacy: .public) tid=\(tid, privacy: .public) aud=\(aud, privacy: .public) scp=\(scp, privacy: .public) scope=\(scope, privacy: .public)"
        )
    }

    /// Extracts the user's email from a Microsoft OpenID `id_token` (`email`, `preferred_username`, or `upn`).
    public static func decodeEmail(fromIDToken jwt: String) -> String? {
        guard let claims = decodeJWTClaims(jwt) else { return nil }
        for key in ["email", "preferred_username", "upn"] {
            if let email = claims[key] as? String, email.contains("@") { return email.lowercased() }
        }
        return nil
    }

    private static func expiry(_ answer: [String: Any]) -> Date {
        let seconds = (answer["expires_in"] as? Int) ?? (answer["expires_in"] as? String).flatMap(Int.init) ?? 3600
        return Date().addingTimeInterval(TimeInterval(max(60, seconds) - 60))
    }

    private static func post(_ form: [String: String], client: OutlookClient, session: URLSession) async throws -> [String: Any] {
        var request = URLRequest(url: tokenEndpoint(tenant: client.tenant))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = form.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&").data(using: .utf8)
        let (data, response) = try await session.data(for: request)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            let code = object["error"] as? String
            let desc = object["error_description"] as? String
            let detail = [code, desc].compactMap { $0 }.joined(separator: ": ")
            throw OutlookOAuthError.denied(detail.isEmpty ? "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)" : detail)
        }
        return object
    }

    static func randomURLSafe(bytes: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<bytes).map { _ in UInt8.random(in: .min ... .max, using: &generator) }).base64URL
    }
}

/// Access tokens for one Outlook / Microsoft 365 account, refreshed automatically when expired.
/// Coalesces concurrent refreshes so parallel callers (e.g. IDLE watch + sync) never race with a
/// rotating refresh token.
public actor OutlookTokenSource {
    private let client: OutlookClient
    private var refreshToken: String
    private var current: (token: String, expiry: Date)?
    private var inFlightRefresh: Task<(token: String, expiry: Date, rotatedRefreshToken: String?), Error>?
    private var refreshGeneration: UInt64 = 0
    private let onRefreshTokenRotated: (@Sendable (String) -> Void)?

    public init(
        client: OutlookClient, refreshToken: String, accessToken: String? = nil, expiry: Date? = nil,
        onRefreshTokenRotated: (@Sendable (String) -> Void)? = nil
    ) {
        self.client = client
        self.refreshToken = refreshToken
        self.onRefreshTokenRotated = onRefreshTokenRotated
        if let accessToken, let expiry { current = (accessToken, expiry) }
    }

    public func accessToken() async throws -> String {
        if let current, current.expiry > Date() { return current.token }
        if let existing = inFlightRefresh {
            return try await existing.value.token
        }
        refreshGeneration &+= 1
        let gen = refreshGeneration
        let client = self.client
        let token = self.refreshToken
        let task = Task {
            try await OutlookOAuth.refresh(client: client, refreshToken: token)
        }
        inFlightRefresh = task
        do {
            let fresh = try await task.value
            if refreshGeneration == gen {
                inFlightRefresh = nil
                current = (fresh.token, fresh.expiry)
                if let rotated = fresh.rotatedRefreshToken {
                    refreshToken = rotated
                    onRefreshTokenRotated?(rotated)
                }
            }
            return fresh.token
        } catch {
            if refreshGeneration == gen { inFlightRefresh = nil }
            throw error
        }
    }

    public func invalidate() { current = nil }
}

private extension Data {
    var base64URL: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

private final class OutlookCallbackBroker: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [String: CheckedContinuation<URL, Error>] = [:]
    private var lastState: String?

    func waitForCallback(expectedState: String, afterRegistering: () -> Void) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    waiters[expectedState] = continuation
                    lastState = expectedState
                }
                afterRegistering()
            }
        } onCancel: {
            cancel(state: expectedState)
        }
    }

    func deliver(_ url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let state = items.first { $0.name == "state" }?.value
        let continuation: CheckedContinuation<URL, Error>? = lock.withLock {
            if let state, let c = waiters.removeValue(forKey: state) { return c }
            if let fallback = lastState, let c = waiters.removeValue(forKey: fallback) { return c }
            return nil
        }
        continuation?.resume(returning: url)
    }

    func cancel(state: String) {
        let continuation: CheckedContinuation<URL, Error>? = lock.withLock {
            waiters.removeValue(forKey: state)
        }
        continuation?.resume(throwing: CancellationError())
    }
}
