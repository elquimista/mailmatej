import Foundation
import Network
import Testing
@testable import IMAPKit

@Suite struct IMAPKitTests {
    private func text(_ s: String) -> IMAPResponseParser.Segment { .text(Array(s.utf8)) }

    @Test func modifiedUTF7RoundTrip() {
        let samples = ["INBOX", "Work/Clients", "My été", "R&D & Sales", "日本語フォルダ", "Café & Résumé"]
        for sample in samples {
            let encoded = IMAPCodec.encodeModifiedUTF7(sample)
            let isASCII = encoded.allSatisfy { $0.isASCII }
            #expect(isASCII)
            #expect(IMAPCodec.decodeModifiedUTF7(encoded) == sample)
        }
        #expect(IMAPCodec.encodeModifiedUTF7("My été") == "My &AOk-t&AOk-")
        #expect(IMAPCodec.encodeModifiedUTF7("A & B") == "A &- B")
    }

    @Test func parsesYahooListAndSpecialUse() {
        let lines = [
            #"* LIST (\HasNoChildren) "/" "INBOX""#,
            #"* LIST (\HasNoChildren \Sent) "/" "Sent""#,
            #"* LIST (\HasNoChildren \Drafts) "/" "Draft""#,
            #"* LIST (\HasNoChildren \Trash) "/" "Trash""#,
            #"* LIST (\HasNoChildren \Junk) "/" "Bulk Mail""#,
            #"* LIST (\HasNoChildren \Archive) "/" "Archive""#,
            #"* LIST (\HasChildren) "/" "Work""#,
            #"* LIST (\HasNoChildren) "/" "Work/Caf&AOk-""#,
            #"* LIST (\Noselect) "/" "[SkipMe]""#,
        ].map { Array(IMAPResponseParser.parse([text($0)]).dropFirst()) }

        let mailboxes = IMAPClient.parseMailboxes(lines)
        #expect(mailboxes.count == 9)
        let byRaw = Dictionary(uniqueKeysWithValues: mailboxes.map { ($0.rawName, $0) })
        #expect(byRaw["INBOX"]?.role == "inbox")
        #expect(byRaw["Sent"]?.role == "sent")
        #expect(byRaw["Draft"]?.role == "drafts")
        #expect(byRaw["Trash"]?.role == "trash")
        #expect(byRaw["Bulk Mail"]?.role == "junk")
        #expect(byRaw["Archive"]?.role == "archive")
        #expect(byRaw["Work/Caf&AOk-"]?.name == "Work/Café")
        #expect(byRaw["[SkipMe]"]?.isSelectable == false)
    }

    @Test func parsesStatusOpenedCopyUIDAndAppendUID() {
        let statusResp = [
            Array(IMAPResponseParser.parse([text(#"* STATUS "INBOX" (MESSAGES 42 UNSEEN 5 UIDVALIDITY 1001 UIDNEXT 99 HIGHESTMODSEQ 555)"#)]).dropFirst()),
        ]
        let status = IMAPClient.parseStatus(statusResp)
        #expect(status.messages == 42)
        #expect(status.unseen == 5)
        #expect(status.uidValidity == 1001)
        #expect(status.uidNext == 99)
        #expect(status.highestModSeq == 555)

        let copyResp = [
            Array(IMAPResponseParser.parse([text("i5 OK [COPYUID 2002 10:12,15 30:32,40] MOVE completed")]).dropFirst()),
        ]
        let copied = IMAPCodec.copyUID(in: copyResp)
        #expect(copied?.uidValidity == 2002)
        #expect(copied?.map == [10: 30, 11: 31, 12: 32, 15: 40])

        let appendResp = [
            Array(IMAPResponseParser.parse([text("i6 OK [APPENDUID 3003 77] APPEND completed")]).dropFirst()),
        ]
        let appended = IMAPCodec.appendUID(in: appendResp)
        #expect(appended?.uidValidity == 3003)
        #expect(appended?.uid == 77)
    }

    @Test func parsesObjectIDAndHeaderFetch() throws {
        let headers = Data("From: Alice <alice@yahoo.com>\r\nSubject: Hello\r\n\r\n".utf8)
        let response = IMAPResponseParser.parse([
            text(#"* 1 FETCH (UID 55 FLAGS (\Seen $Forwarded) INTERNALDATE "15-Dec-2026 10:00:00 +0000" RFC822.SIZE 1234 EMAILID (M98765) THREADID (T12345) BODY[HEADER.FIELDS (FROM SUBJECT)] {"# + "\(headers.count)}"),
            .literal(headers),
            text(")"),
        ])
        let parsed = IMAPClient.parseFetched([Array(response.dropFirst())])
        let msg = try #require(parsed.first)
        #expect(msg.uid == 55)
        #expect(msg.flags == ["\\Seen", "$Forwarded"])
        #expect(msg.size == 1234)
        #expect(msg.emailId == "M98765")
        #expect(msg.threadId == "T12345")
        #expect(msg.headerData == headers)
    }

    @Test func imapClientEndToEndOverLocalTCP() async throws {
        let server = try await ScriptedTCPServer { line, send in
            if line.contains("LOGIN ") {
                let tag = line.split(separator: " ").first!
                send("\(tag) OK [CAPABILITY IMAP4rev1 CONDSTORE MOVE UIDPLUS OBJECTID IDLE ID] LOGIN ok\r\n")
            } else if line.contains("ID (") {
                let tag = line.split(separator: " ").first!
                send("* ID (\"name\" \"YahooIMAP\")\r\n\(tag) OK ID completed\r\n")
            } else if line.contains("LIST ") {
                let tag = line.split(separator: " ").first!
                send("* LIST (\\HasNoChildren) \"/\" \"INBOX\"\r\n")
                send("* LIST (\\HasNoChildren \\Junk) \"/\" \"Bulk Mail\"\r\n")
                send("\(tag) OK LIST completed\r\n")
            } else if line.contains("SELECT ") {
                let tag = line.split(separator: " ").first!
                send("* 1 EXISTS\r\n* OK [UIDVALIDITY 77] ok\r\n* OK [UIDNEXT 2] ok\r\n* OK [HIGHESTMODSEQ 5] ok\r\n\(tag) OK SELECT completed\r\n")
            } else if line.contains("UID MOVE ") {
                let tag = line.split(separator: " ").first!
                send("* OK [COPYUID 88 1 42] Moved\r\n\(tag) OK UID MOVE completed\r\n")
            } else if line.contains("LOGOUT") {
                let tag = line.split(separator: " ").first!
                send("* BYE\r\n\(tag) OK LOGOUT\r\n")
            }
        } greeting: {
            "* OK [CAPABILITY IMAP4rev1] Yahoo IMAP ready\r\n"
        }

        let client = IMAPClient(host: "127.0.0.1", port: server.port, useTLS: false, auth: .password(username: "u@yahoo.com", password: "app-password"))
        try await client.connect()
        #expect(await client.supportsCondstore)
        #expect(await client.supportsMove)
        #expect(await client.supportsUIDPlus)
        #expect(await client.supportsObjectID)

        let boxes = try await client.listMailboxes()
        #expect(boxes.map(\.rawName) == ["INBOX", "Bulk Mail"])
        #expect(boxes[1].role == "junk")

        let opened = try await client.open("INBOX", readOnly: false)
        #expect(opened.exists == 1 && opened.uidValidity == 77 && opened.highestModSeq == 5)

        let moved = try await client.move([1], to: "Bulk Mail")
        #expect(moved?.destUidValidity == 88 && moved?.uidMap == [1: 42])

        await client.close()
    }

    @Test func smtpClientAuthLoginFallbackAndSend() async throws {
        let state = LockedBox(false)
        let server = try await ScriptedTCPServer { line, send in
            if line.hasPrefix("EHLO ") {
                send("250-smtp.mail.yahoo.com\r\n250-AUTH LOGIN\r\n250 8BITMIME\r\n")
            } else if line == "AUTH LOGIN" {
                send("334 VXNlcm5hbWU6\r\n")
            } else if line == Data("u@yahoo.com".utf8).base64EncodedString() {
                send("334 UGFzc3dvcmQ6\r\n")
            } else if line == Data("secret-app-pw".utf8).base64EncodedString() {
                send("235 2.7.0 Authentication successful\r\n")
            } else if line.hasPrefix("MAIL FROM:") {
                send("250 2.1.0 OK\r\n")
            } else if line.hasPrefix("RCPT TO:") {
                send("250 2.1.5 OK\r\n")
            } else if line == "DATA" {
                state.withLock { $0 = true }
                send("354 Start mail input\r\n")
            } else if line == ".", state.withLock({ $0 }) {
                state.withLock { $0 = false }
                send("250 2.0.0 OK queued\r\n")
            } else if line == "QUIT" {
                send("221 Bye\r\n")
            }
        } greeting: {
            "220 smtp.mail.yahoo.com ESMTP ready\r\n"
        }

        let smtp = SMTPClient(
            host: "127.0.0.1", port: server.port, useTLS: false,
            auth: .password(username: "u@yahoo.com", password: "secret-app-pw"))
        try await smtp.send(Data("From: u@yahoo.com\r\nTo: r@example.com\r\nSubject: Hi\r\n\r\nHello\r\n".utf8), from: "u@yahoo.com", to: ["r@example.com"])
    }

    @Test func yahooOAuthClientParsingAuthURLJWTAndCallback() throws {
        let publicJSON = Data(#"{"client_id": "yahoo-pub-123"}"#.utf8)
        let pub = try #require(YahooClient(json: publicJSON))
        #expect(pub.id == "yahoo-pub-123")
        #expect(pub.secret == nil)
        #expect(pub.redirectURI == "mailmatej://oauth/yahoo")

        let customJSON = Data(#"{"client_id": "id2", "client_secret": "sec2", "redirect_uri": "mailmatej://oauth/yahoo"}"#.utf8)
        let custom = try #require(YahooClient(json: customJSON))
        #expect(custom.id == "id2" && custom.secret == "sec2" && custom.redirectURI == "mailmatej://oauth/yahoo")

        let url = YahooOAuth.buildAuthorizationURL(client: pub, state: "st42", codeChallenge: "ch99", loginHint: "alice@yahoo.com")
        let items = Dictionary(
            (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [])
                .compactMap { item in item.value.map { (item.name, $0) } },
            uniquingKeysWith: { a, _ in a })
        #expect(items["client_id"] == "yahoo-pub-123")
        #expect(items["redirect_uri"] == "mailmatej://oauth/yahoo")
        #expect(items["response_type"] == "code")
        #expect(items["scope"] == YahooOAuth.mailScope)
        #expect(items["code_challenge"] == "ch99")
        #expect(items["code_challenge_method"] == "S256")
        #expect(items["state"] == "st42")
        #expect(items["login_hint"] == "alice@yahoo.com")

        // Callback parsing: valid, cancelled, and state mismatch.
        let okCallback = URL(string: "mailmatej://oauth/yahoo?code=abc123&state=st42")!
        #expect(try YahooOAuth.parseCallback(okCallback, expectedState: "st42") == "abc123")
        let cancelledCallback = URL(string: "mailmatej://oauth/yahoo?error=access_denied&state=st42")!
        #expect(throws: YahooOAuthError.cancelled) { _ = try YahooOAuth.parseCallback(cancelledCallback, expectedState: "st42") }
        let wrongState = URL(string: "mailmatej://oauth/yahoo?code=abc123&state=other")!
        #expect(throws: YahooOAuthError.self) { _ = try YahooOAuth.parseCallback(wrongState, expectedState: "st42") }

        // OpenID ID token email extraction.
        let payload = Data(#"{"sub":"123","email":"Alice@Yahoo.com"}"#.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        #expect(YahooOAuth.decodeEmail(fromIDToken: "hdr.\(payload).sig") == "alice@yahoo.com")
    }

    @Test func startTLSStateMachinesHandleSMTPAndIMAP() {
        // SMTP STARTTLS happy path (including multi-line 220 greeting and multi-line 250 EHLO).
        var smtp = SMTPStartTLSStateMachine()
        #expect(smtp.handleLine("220-smtp.mail.me.com ESMTP") == .wait)
        #expect(smtp.handleLine("220 Ready") == .send("EHLO mailmatej.local\r\n"))
        #expect(smtp.handleLine("250-smtp.mail.me.com") == .wait)
        #expect(smtp.handleLine("250-PIPELINING") == .wait)
        #expect(smtp.handleLine("250-STARTTLS") == .wait)
        #expect(smtp.handleLine("250 8BITMIME") == .send("STARTTLS\r\n"))
        #expect(smtp.handleLine("220 2.0.0 Ready to start TLS") == .upgrade)

        // SMTP server without STARTTLS fails cleanly.
        var noTLS = SMTPStartTLSStateMachine()
        #expect(noTLS.handleLine("220 hi") == .send("EHLO mailmatej.local\r\n"))
        #expect(noTLS.handleLine("250-SIZE 1000") == .wait)
        #expect(noTLS.handleLine("250 8BITMIME") == .fail)

        // IMAP STARTTLS happy path (including untagged line before tagged OK).
        var imap = IMAPStartTLSStateMachine()
        #expect(imap.handleLine("* OK [CAPABILITY IMAP4rev1 STARTTLS] ready") == .send("s0 STARTTLS\r\n"))
        #expect(imap.handleLine("* CAPABILITY IMAP4rev1 STARTTLS") == .wait)
        #expect(imap.handleLine("s0 OK Begin TLS negotiation now") == .upgrade)

        // IMAP server rejecting STARTTLS fails cleanly.
        var imapFail = IMAPStartTLSStateMachine()
        #expect(imapFail.handleLine("* OK ready") == .send("s0 STARTTLS\r\n"))
        #expect(imapFail.handleLine("s0 NO STARTTLS unavailable") == .fail)
    }

    @Test func vanishedUIDsParsingAndQResyncOverTCP() async throws {
        // Unit check for RFC 7162 VANISHED parsing.
        let r1 = IMAPResponseParser.parse([.text(Array("VANISHED (EARLIER) 1:3,7,10:12".utf8))])
        let r2 = IMAPResponseParser.parse([.text(Array("VANISHED 42".utf8))])
        #expect(IMAPCodec.vanishedUIDs(in: [r1, r2]) == [1, 2, 3, 7, 10, 11, 12, 42])

        let commands = LockedBox<[String]>([])
        let server = try await ScriptedTCPServer { line, send in
            commands.withLock { $0.append(line) }
            let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
            guard parts.count >= 2 else { return }
            let tag = parts[0]
            let verb = parts[1].uppercased()
            switch verb {
            case "LOGIN":
                send("\(tag) OK [CAPABILITY IMAP4rev1 ENABLE CONDSTORE QRESYNC UIDPLUS] logged in\r\n")
            case "ENABLE":
                send("* ENABLED QRESYNC\r\n\(tag) OK enabled\r\n")
            case "EXAMINE":
                send("* 2 EXISTS\r\n")
                send("* OK [UIDVALIDITY 100] ok\r\n")
                send("* OK [UIDNEXT 15] ok\r\n")
                send("* OK [HIGHESTMODSEQ 80] ok\r\n")
                send("* VANISHED (EARLIER) 4:5,9\r\n")
                send("* 1 FETCH (UID 11 FLAGS (\\Seen \\Flagged) MODSEQ (79))\r\n")
                send("\(tag) OK [READ-ONLY] examine completed\r\n")
            case "LOGOUT":
                send("* BYE\r\n\(tag) OK bye\r\n")
            default:
                send("\(tag) OK\r\n")
            }
        } greeting: {
            "* OK [CAPABILITY IMAP4rev1] ready\r\n"
        }

        let client = IMAPClient(host: "127.0.0.1", port: server.port, useTLS: false, auth: .password(username: "u", password: "p"))
        try await client.connect()
        #expect(await client.supportsQResync)
        let opened = try await client.open("INBOX", readOnly: true, qresync: (uidValidity: 100, highestModSeq: 50))
        #expect(opened.exists == 2)
        #expect(opened.uidValidity == 100)
        #expect(opened.uidNext == 15)
        #expect(opened.highestModSeq == 80)
        #expect(opened.vanished == [4, 5, 9])
        #expect(opened.changedMessages.count == 1)
        #expect(opened.changedMessages[0].uid == 11)
        #expect(opened.changedMessages[0].flags == ["\\Seen", "\\Flagged"])
        await client.close()

        let sent = commands.withLock { $0 }
        #expect(sent.contains { $0.hasSuffix("ENABLE QRESYNC") })
        #expect(sent.contains { $0.contains(#"EXAMINE "INBOX" (QRESYNC (100 50))"#) })
    }

    @Test func outlookOAuthURLCallbackAndIDTokenParsing() throws {
        let json = Data(#"{"client_id":"ms-client-id","tenant":"consumers","redirect_uri":"mailmatej://oauth/outlook"}"#.utf8)
        let client = try #require(OutlookClient(json: json))
        #expect(client.id == "ms-client-id")
        #expect(client.tenant == "consumers")
        #expect(client.redirectURI == "mailmatej://oauth/outlook")

        let defaultJSON = Data(#"{"client_id":"ms-public"}"#.utf8)
        let defaultClient = try #require(OutlookClient(json: defaultJSON))
        #expect(defaultClient.tenant == "common")
        #expect(defaultClient.redirectURI == OutlookClient.defaultRedirectURI)

        let url = OutlookOAuth.buildAuthorizationURL(
            client: defaultClient, state: "st99", codeChallenge: "ch99", loginHint: "alice@outlook.com")
        let comps = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(comps.host == "login.microsoftonline.com")
        // Personal Outlook domains route through /consumers so Entra-owning MSAs don't land in an empty org tenant.
        #expect(comps.path == "/consumers/oauth2/v2.0/authorize")
        let orgURL = OutlookOAuth.buildAuthorizationURL(
            client: defaultClient, state: "st99", codeChallenge: "ch99", loginHint: "alice@contoso.com")
        #expect(URLComponents(url: orgURL, resolvingAgainstBaseURL: false)?.path == "/common/oauth2/v2.0/authorize")
        let query = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["client_id"] == "ms-public")
        #expect(query["redirect_uri"] == "mailmatej://oauth/outlook")
        #expect(query["code_challenge"] == "ch99")
        #expect(query["code_challenge_method"] == "S256")
        #expect(query["login_hint"] == "alice@outlook.com")
        #expect(query["scope"]?.contains("Mail.ReadWrite") == true)
        #expect(query["scope"]?.contains("Mail.Send") == true)
        #expect(query["scope"]?.contains("offline_access") == true)

        let okCallback = URL(string: "mailmatej://oauth/outlook?code=ms_code&state=st99")!
        #expect(try OutlookOAuth.parseCallback(okCallback, expectedState: "st99") == "ms_code")

        let denied = URL(string: "mailmatej://oauth/outlook?error=access_denied&state=st99")!
        #expect(throws: OutlookOAuthError.cancelled) { _ = try OutlookOAuth.parseCallback(denied, expectedState: "st99") }

        let badState = URL(string: "mailmatej://oauth/outlook?code=ms_code&state=wrong")!
        #expect(throws: OutlookOAuthError.self) { _ = try OutlookOAuth.parseCallback(badState, expectedState: "st99") }

        func encodeJWT(_ body: String) -> String {
            let p = Data(body.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "hdr.\(p).sig"
        }
        #expect(OutlookOAuth.decodeEmail(fromIDToken: encodeJWT(#"{"preferred_username":"Alice@Outlook.com"}"#)) == "alice@outlook.com")
        #expect(OutlookOAuth.decodeEmail(fromIDToken: encodeJWT(#"{"email":"Bob@Contoso.com"}"#)) == "bob@contoso.com")
        #expect(OutlookOAuth.decodeEmail(fromIDToken: encodeJWT(#"{"upn":"Carol@Contoso.com"}"#)) == "carol@contoso.com")
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}

/// Minimal line-oriented local TCP test server for IMAP/SMTP protocol tests.
private final class ScriptedTCPServer: @unchecked Sendable {
    private let listener: NWListener
    let port: Int

    init(
        onLine: @escaping @Sendable (String, @escaping @Sendable (String) -> Void) -> Void,
        greeting: @escaping @Sendable () -> String
    ) async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let queue = DispatchQueue(label: "ScriptedTCPServer")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            let handler = ConnectionHandler(connection: connection, onLine: onLine)
            handler.send(greeting())
            handler.receiveLoop()
        }
        port = try await withCheckedThrowingContinuation { continuation in
            let resumed = LockedBox(false)
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let first = resumed.withLock { done -> Bool in
                        defer { done = true }
                        return !done
                    }
                    if first { continuation.resume(returning: Int(listener.port!.rawValue)) }
                case .failed(let error):
                    let first = resumed.withLock { done -> Bool in
                        defer { done = true }
                        return !done
                    }
                    if first { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    deinit { listener.cancel() }

    private final class ConnectionHandler: @unchecked Sendable {
        let connection: NWConnection
        let onLine: @Sendable (String, @escaping @Sendable (String) -> Void) -> Void
        var buffer = Data()

        init(connection: NWConnection, onLine: @escaping @Sendable (String, @escaping @Sendable (String) -> Void) -> Void) {
            self.connection = connection
            self.onLine = onLine
        }

        func send(_ text: String) {
            connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
        }

        func receiveLoop() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, isComplete, _ in
                if let data, !data.isEmpty {
                    buffer.append(data)
                    while let nl = buffer.firstIndex(of: 0x0A) {
                        var lineData = buffer[..<nl]
                        if lineData.last == 0x0D { lineData = lineData.dropLast() }
                        buffer.removeSubrange(...nl)
                        onLine(String(decoding: lineData, as: UTF8.self)) { [self] reply in send(reply) }
                    }
                }
                if !isComplete { receiveLoop() }
            }
        }
    }
}
