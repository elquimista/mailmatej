import CryptoKit
import Foundation
import os

private let yahooOAuthLog = Logger(subsystem: "app.mailmatej", category: "oauth")

/// The app's Yahoo Developer Network OAuth 2.0 client (Public Client with PKCE, or optional Confidential Client).
public struct YahooClient: Sendable, Equatable {
    public static let defaultRedirectURI = "mailmatej://oauth/yahoo"

    public var id: String
    public var secret: String?
    public var redirectURI: String

    public init(id: String, secret: String? = nil, redirectURI: String = defaultRedirectURI) {
        self.id = id
        self.secret = secret
        self.redirectURI = redirectURI
    }

    /// Reads `{"client_id": "...", "client_secret": "...", "redirect_uri": "..."}` (or nested under `"installed"` / `"web"`).
    public init?(json data: Data) {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let object = (root["installed"] as? [String: Any]) ?? (root["web"] as? [String: Any]) ?? root
        guard let id = object["client_id"] as? String, !id.isEmpty else { return nil }
        let rawSecret = object["client_secret"] as? String
        let secret = rawSecret?.isEmpty == false ? rawSecret : nil
        let redirect = (object["redirect_uri"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultRedirectURI
        self.init(id: id, secret: secret, redirectURI: redirect)
    }
}

public enum YahooOAuthError: LocalizedError, Equatable, Sendable {
    case cancelled
    case denied(String)
    case timedOut
    case badResponse(String)
    /// The refresh token no longer works (revoked, expired, or password changed): sign in again.
    case signInExpired

    public var errorDescription: String? {
        switch self {
        case .cancelled: "Signing in with Yahoo was cancelled."
        case .denied(let reason): "Yahoo didn’t allow access (\(reason))."
        case .timedOut: "Signing in with Yahoo took too long. Try again."
        case .badResponse(let detail): "Yahoo’s answer couldn’t be read (\(detail))."
        case .signInExpired: "Yahoo needs you to sign in to this account again."
        }
    }
}

/// Yahoo OAuth 2.0 Authorization Code flow with PKCE (`S256`) for native macOS apps using a custom URL
/// scheme (`mailmatej://oauth/yahoo`). Access tokens expire after ~1 hour and are refreshed via
/// `YahooTokenSource`.
public enum YahooOAuth {
    public static let authorizationEndpoint = URL(string: "https://api.login.yahoo.com/oauth2/request_auth")!
    public static let tokenEndpoint = URL(string: "https://api.login.yahoo.com/oauth2/get_token")!
    public static let userInfoEndpoint = URL(string: "https://api.login.yahoo.com/openid/v1/userinfo")!
    /// OpenID email (to identify the signed-in Yahoo address) + full IMAP/SMTP read/write access.
    public static let mailScope = "openid email mail-w"

    public struct Tokens: Sendable, Equatable {
        public var refreshToken: String
        public var accessToken: String
        public var expiry: Date
        /// The signed-in Yahoo address, from the OpenID ID token or UserInfo endpoint.
        public var email: String?

        public init(refreshToken: String, accessToken: String, expiry: Date, email: String? = nil) {
            self.refreshToken = refreshToken
            self.accessToken = accessToken
            self.expiry = expiry
            self.email = email
        }
    }

    private static let callbackBroker = CallbackBroker()

    /// Delivers a `mailmatej://oauth/yahoo?...` callback URL received by `AppDelegate.application(_:open:)`.
    /// Returns true if the URL matched the Yahoo OAuth callback path.
    @discardableResult
    public static func handleCallback(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "mailmatej",
            url.host?.lowercased() == "oauth",
            url.path.lowercased() == "/yahoo" || url.path.lowercased() == "/yahoo/"
        else { return false }
        callbackBroker.deliver(url)
        return true
    }

    /// Builds Yahoo's authorization URL with PKCE S256 challenge.
    public static func buildAuthorizationURL(
        client: YahooClient, state: String, codeChallenge: String, loginHint: String? = nil
    ) -> URL {
        var components = URLComponents(url: authorizationEndpoint, resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = [
            .init(name: "client_id", value: client.id),
            .init(name: "redirect_uri", value: client.redirectURI),
            .init(name: "response_type", value: "code"),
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

    /// Opens Yahoo's sign-in page in the browser, waits for the `mailmatej://oauth/yahoo` callback,
    /// and exchanges the authorization code for tokens.
    public static func authorize(
        client: YahooClient, loginHint: String? = nil, timeoutSeconds: Double = 300,
        open: @escaping @Sendable (URL) -> Void
    ) async throws -> Tokens {
        let verifier = randomURLSafe(bytes: 32)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = randomURLSafe(bytes: 16)
        let authURL = buildAuthorizationURL(client: client, state: state, codeChallenge: challenge, loginHint: loginHint)

        let callbackURL: URL = try await withThrowingTaskGroup(of: URL.self) { group in
            group.addTask {
                try await callbackBroker.waitForCallback(expectedState: state) {
                    open(authURL)
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(max(0, timeoutSeconds) * 1_000_000_000.0))
                throw YahooOAuthError.timedOut
            }
            defer {
                group.cancelAll()
                callbackBroker.cancel(state: state)
            }
            return try await group.next()!
        }

        let code = try parseCallback(callbackURL, expectedState: state)
        return try await exchange(client: client, code: code, codeVerifier: verifier)
    }

    /// Parses `code` or `error` from a Yahoo OAuth callback URL and validates `state`.
    public static func parseCallback(_ url: URL, expectedState: String) throws -> String {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let query = Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { a, _ in a })
        if let error = query["error"] {
            throw error == "access_denied" ? YahooOAuthError.cancelled : YahooOAuthError.denied(query["error_description"] ?? error)
        }
        guard query["state"] == expectedState, let code = query["code"], !code.isEmpty else {
            throw YahooOAuthError.badResponse("missing authorization code or mismatched state")
        }
        return code
    }

    /// Exchanges an authorization code + PKCE verifier for access and refresh tokens.
    public static func exchange(
        client: YahooClient, code: String, codeVerifier: String, session: URLSession = .shared
    ) async throws -> Tokens {
        var form: [String: String] = [
            "client_id": client.id,
            "redirect_uri": client.redirectURI,
            "code": code,
            "code_verifier": codeVerifier,
            "grant_type": "authorization_code",
        ]
        if let secret = client.secret { form["client_secret"] = secret }
        let answer = try await post(form, client: client, session: session)
        guard let refresh = answer["refresh_token"] as? String, !refresh.isEmpty else {
            throw YahooOAuthError.badResponse("no refresh token")
        }
        guard let access = answer["access_token"] as? String, !access.isEmpty else {
            throw YahooOAuthError.badResponse("no access token")
        }
        var email = (answer["id_token"] as? String).flatMap(decodeEmail(fromIDToken:))
        if email == nil {
            email = try? await fetchUserEmail(accessToken: access, session: session)
        }
        return Tokens(refreshToken: refresh, accessToken: access, expiry: expiry(answer), email: email?.lowercased())
    }

    /// Requests a fresh access token using a stored refresh token.
    public static func refresh(
        client: YahooClient, refreshToken: String, session: URLSession = .shared
    ) async throws -> (token: String, expiry: Date, rotatedRefreshToken: String?) {
        var form: [String: String] = [
            "client_id": client.id,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token",
            "redirect_uri": client.redirectURI,
        ]
        if let secret = client.secret { form["client_secret"] = secret }
        let answer: [String: Any]
        do {
            answer = try await post(form, client: client, session: session)
        } catch YahooOAuthError.denied(let reason)
            where reason.lowercased().contains("invalid_grant") || reason.lowercased().contains("invalid_refresh_token")
        {
            yahooOAuthLog.error("Yahoo token refresh expired: \(reason, privacy: .public)")
            throw YahooOAuthError.signInExpired
        }
        guard let access = answer["access_token"] as? String, !access.isEmpty else {
            throw YahooOAuthError.badResponse("no access token")
        }
        let rotated = (answer["refresh_token"] as? String).flatMap { !$0.isEmpty && $0 != refreshToken ? $0 : nil }
        return (access, expiry(answer), rotated)
    }

    /// Extracts the `email` claim from an OpenID Connect JWT `id_token` without verifying signature
    /// (the token came directly over TLS from Yahoo's token endpoint).
    public static func decodeEmail(fromIDToken jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64),
            let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let email = claims["email"] as? String, !email.isEmpty
        else { return nil }
        return email.lowercased()
    }

    private static func fetchUserEmail(accessToken: String, session: URLSession) async throws -> String? {
        var request = URLRequest(url: userInfoEndpoint)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let email = object["email"] as? String, !email.isEmpty
        else { return nil }
        return email.lowercased()
    }

    private static func expiry(_ answer: [String: Any]) -> Date {
        let seconds = (answer["expires_in"] as? Int) ?? (answer["expires_in"] as? String).flatMap(Int.init) ?? 3600
        return Date().addingTimeInterval(TimeInterval(max(60, seconds) - 60))
    }

    private static func post(_ form: [String: String], client: YahooClient, session: URLSession) async throws -> [String: Any] {
        var request = URLRequest(url: tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        if let secret = client.secret {
            let basic = Data("\(client.id):\(secret)".utf8).base64EncodedString()
            request.setValue("Basic \(basic)", forHTTPHeaderField: "Authorization")
        }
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
            throw YahooOAuthError.denied(detail.isEmpty ? "HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)" : detail)
        }
        return object
    }

    static func randomURLSafe(bytes: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<bytes).map { _ in UInt8.random(in: .min ... .max, using: &generator) }).base64URL
    }
}

/// Access tokens for one Yahoo account, refreshed automatically when expired.
/// Coalesces concurrent refreshes so parallel callers (e.g. IDLE watch + sync) never race with a
/// rotating refresh token.
public actor YahooTokenSource {
    private let client: YahooClient
    private var refreshToken: String
    private var current: (token: String, expiry: Date)?
    private var inFlightRefresh: Task<(token: String, expiry: Date, rotatedRefreshToken: String?), Error>?
    private var refreshGeneration: UInt64 = 0
    private let onRefreshTokenRotated: (@Sendable (String) -> Void)?

    public init(
        client: YahooClient, refreshToken: String, accessToken: String? = nil, expiry: Date? = nil,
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
            try await YahooOAuth.refresh(client: client, refreshToken: token)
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

    /// Forgets the cached access token (the server refused it), so the next call refreshes it.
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

/// Bridges `NSApplicationDelegate.application(_:open:)` custom-scheme callbacks to an awaiting OAuth task.
private final class CallbackBroker: @unchecked Sendable {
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
