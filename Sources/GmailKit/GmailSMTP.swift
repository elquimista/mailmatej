import Foundation
import IMAPKit

/// Gmail's SMTP server (smtp.gmail.com, TLS on 465), signed in with the same Google token as the API
/// (XOAUTH2), for what the API can't do: deliver a message as it is to addresses that aren't in it (a
/// rule's Redirect). The API only ever sends to a message's own To, Cc and Bcc.
public actor GmailSMTP {
    public enum SMTPError: LocalizedError, Sendable {
        case signInRefused(String)
        case refused(code: Int, String)
        case closed

        public var errorDescription: String? {
            switch self {
            case .signInRefused(let why): "Gmail’s SMTP refused the sign-in (\(why))."
            case .refused(let code, let why): "Gmail’s SMTP refused the message (\(code) \(why))."
            case .closed: "Gmail’s SMTP connection closed."
            }
        }
    }

    private let email: String
    private let tokens: GoogleTokenSource
    private let host: String
    private let port: Int

    public init(email: String, tokens: GoogleTokenSource, host: String = "smtp.gmail.com", port: Int = 465) {
        self.email = email
        self.tokens = tokens
        self.host = host
        self.port = port
    }

    /// Delivers `message` (a whole raw message) to `recipients`, the envelope sender `mailFrom` (the
    /// account's address, or one it sends as). A token Gmail no longer accepts is renewed once.
    public func send(_ message: Data, from mailFrom: String, to recipients: [String]) async throws {
        do {
            try await attempt(message, from: mailFrom, to: recipients)
        } catch SMTPError.signInRefused {
            await tokens.invalidate()
            try await attempt(message, from: mailFrom, to: recipients)
        }
    }

    private func attempt(_ message: Data, from mailFrom: String, to recipients: [String]) async throws {
        let client = SMTPClient(host: host, port: port) { [email, tokens] in
            .xoauth2(email: email, token: try await tokens.accessToken())
        }
        do {
            try await client.send(message, from: mailFrom, to: recipients)
        } catch let error as IMAPKit.SMTPError {
            switch error {
            case .signInRefused(let why): throw SMTPError.signInRefused(why)
            case .refused(let code, let why): throw SMTPError.refused(code: code, why)
            case .closed: throw SMTPError.closed
            }
        }
    }

    static func dataLines(_ message: Data) -> Data { SMTPClient.dataLines(message) }
}
