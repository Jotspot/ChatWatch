import AuthenticationServices
import CryptoKit
import Foundation
import Observation
import Security

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension Error {
    /// A request dropped because its task was cancelled (a row scrolled away, a reload replaced it, the wrist went
    /// down). Nothing went wrong, so it's never shown; URLSession's "cancelled" used to appear on every launch.
    var isCancellation: Bool {
        self is CancellationError || (self as? URLError)?.code == .cancelled
    }
}

/// Google OAuth for an installed app: authorization code + PKCE in the system sign-in sheet, then refresh tokens.
@MainActor
@Observable
final class GoogleAuth {
    struct Tokens: Codable {
        var access: String
        var refresh: String
        var expires: Date
        /// "users/1234…", taken from the ID token, to tell your own messages apart.
        var user: String?
        /// The scopes asked for at sign-in, to notice when an update needs more.
        var scopes: [String]?
        /// The OAuth client that issued these tokens; refreshes must use the same one, even if the setting changes.
        var client: String?
    }

    private(set) var isWorking = false
    private(set) var error: String?
    private var tokens: Tokens?

    var isSignedIn: Bool { tokens != nil }
    var userName: String? { tokens?.user }
    /// Signed in before `Config.scopes` grew; signing in again grants the rest.
    var needsMoreAccess: Bool {
        guard let tokens else { return false }
        return !Set(Config.scopes).isSubset(of: tokens.scopes ?? [])
    }

    @ObservationIgnored private var session: ASWebAuthenticationSession?  // kept alive while the sheet is up
    @ObservationIgnored private var refreshTask: Task<String, Error>?

    init() {
        tokens = Demo.isOn
            ? Tokens(access: "demo", refresh: "demo", expires: .distantFuture, user: Demo.me, scopes: Config.scopes)
            : Keychain.load()
    }

    // MARK: Sign in and out

    func signIn() async {
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            let clientID = Config.clientID
            guard Config.isValidClientID(clientID) else { throw AppError("Enter your Google OAuth client ID first.") }
            let verifier = Self.randomString()
            let code = try await authorize(clientID: clientID, verifier: verifier)
            let response = try await tokenRequest([
                "grant_type": "authorization_code",
                "code": code,
                "client_id": clientID,
                "redirect_uri": Config.redirectURI(for: clientID),
                "code_verifier": verifier,
            ])
            guard let refresh = response.refresh_token else { throw AppError("Google didn't send a refresh token.") }
            store(Tokens(access: response.access_token, refresh: refresh,
                         expires: .now.addingTimeInterval(response.expires_in),
                         user: response.id_token.flatMap(Self.userName(fromIDToken:)),
                         scopes: Config.scopes, client: clientID))
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            // Closed the sheet; nothing to report.
        } catch {
            self.error = error.localizedDescription
        }
    }

    func signOut() {
        store(nil)
    }

    private func store(_ tokens: Tokens?) {
        self.tokens = tokens
        if !Demo.isOn { Keychain.save(tokens) }
    }

    /// Shows Google's sign-in page and returns the authorization code from the redirect.
    private func authorize(clientID: String, verifier: String) async throws -> String {
        let state = Self.randomString()
        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: Config.redirectURI(for: clientID)),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: Config.scopes.joined(separator: " ")),
            URLQueryItem(name: "code_challenge", value: Self.challenge(for: verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state),
        ]
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: components.url!, callbackURLScheme: Config.redirectScheme(for: clientID)) { url, error in
                if let url {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(throwing: error ?? AppError("Sign-in failed."))
                }
            }
            self.session = session
            if !session.start() {
                continuation.resume(throwing: AppError("Couldn't open the sign-in page."))
            }
        }
        session = nil

        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") { throw AppError("Google said: \(error)") }
        guard value("state") == state else { throw AppError("Sign-in reply didn't match the request.") }
        guard let code = value("code") else { throw AppError("Google didn't send a sign-in code.") }
        return code
    }

    // MARK: Access tokens

    /// A valid access token, refreshed first if it expires within a minute.
    func accessToken() async throws -> String {
        guard let tokens else { throw AppError("Not signed in.") }
        if tokens.expires > .now.addingTimeInterval(60) { return tokens.access }
        if let refreshTask { return try await refreshTask.value }
        let task = Task { try await refresh(tokens) }
        refreshTask = task
        defer { refreshTask = nil }
        return try await task.value
    }

    private func refresh(_ old: Tokens) async throws -> String {
        let response: TokenResponse
        do {
            response = try await tokenRequest([
                "grant_type": "refresh_token",
                "refresh_token": old.refresh,
                "client_id": old.client ?? Config.clientID,
            ])
        } catch let error as TokenError where ["invalid_grant", "invalid_client", "unauthorized_client"].contains(error.code) {
            // Revoked, or expired (a Testing-mode project expires refresh tokens after 7 days).
            store(nil)
            throw AppError("Signed out by Google. Sign in again.")
        }
        var new = old
        new.access = response.access_token
        new.expires = .now.addingTimeInterval(response.expires_in)
        store(new)
        return new.access
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let expires_in: Double
        let refresh_token: String?
        let id_token: String?
    }

    private struct TokenError: LocalizedError, Decodable {
        let code: String
        let detail: String?
        enum CodingKeys: String, CodingKey { case code = "error", detail = "error_description" }
        var errorDescription: String? { detail ?? code }
    }

    private func tokenRequest(_ fields: [String: String]) async throws -> TokenResponse {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var body = URLComponents()
        body.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = body.percentEncodedQuery?.data(using: .utf8)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw (try? JSONDecoder().decode(TokenError.self, from: data)) ?? AppError("Google sign-in server error.")
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    // MARK: Helpers

    private static func randomString() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URL(Data(bytes))
    }

    private static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The ID token's `sub` is the Google account ID, which Chat uses as "users/{sub}".
    private static func userName(fromIDToken token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count > 1 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sub = json["sub"] as? String else { return nil }
        return "users/\(sub)"
    }
}

/// The tokens, as one JSON item in the watch's keychain.
private enum Keychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "GoogleTokens",
    ]

    static func load() -> GoogleAuth.Tokens? {
        var query = query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(GoogleAuth.Tokens.self, from: data)
    }

    static func save(_ tokens: GoogleAuth.Tokens?) {
        SecItemDelete(query as CFDictionary)
        guard let tokens, let data = try? JSONEncoder().encode(tokens) else { return }
        var query = query
        query[kSecValueData as String] = data
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(query as CFDictionary, nil)
    }
}
