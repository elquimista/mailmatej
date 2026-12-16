import Foundation
import os

private let graphLog = Logger(subsystem: "app.mailmatej", category: "outlook")

public enum OutlookGraphError: LocalizedError, Equatable, Sendable {
    case http(Int, String)
    case invalidResponse(String)
    /// The stored delta link is no longer valid (HTTP 410 Gone): re-sync the folder from scratch.
    case deltaExpired
    case rateLimited(retryAfter: Double?)
    case notFound

    public var errorDescription: String? {
        switch self {
        case .http(let status, let detail):
            detail.isEmpty ? "Microsoft Graph returned HTTP \(status)." : "Microsoft Graph returned HTTP \(status): \(detail)"
        case .invalidResponse(let what): "Microsoft’s reply couldn’t be read (\(what))."
        case .deltaExpired: "Microsoft’s sync token expired; starting a fresh folder sync."
        case .rateLimited: "Microsoft temporarily rate-limited requests. Try again shortly."
        case .notFound: "That item no longer exists on Outlook."
        }
    }
}

/// Minimal Microsoft Graph Mail interface so `OutlookAccountSync` can be tested with a mock server.
public protocol OutlookGraphAPI: Sendable {
    func profile() async throws -> OutlookGraphClient.Profile
    func listFolders() async throws -> [OutlookGraphClient.MailFolder]
    func deltaMessages(folderId: String, deltaLink: String?) async throws -> OutlookGraphClient.DeltaPage
    func message(id: String) async throws -> OutlookGraphClient.Message
    func rawMessage(id: String) async throws -> Data
    func updateMessage(id: String, isRead: Bool?, isFlagged: Bool?) async throws
    @discardableResult func moveMessage(id: String, toFolder destinationId: String) async throws -> String
    @discardableResult func copyMessage(id: String, toFolder destinationId: String) async throws -> String
    func deleteMessage(id: String) async throws
    func sendMIME(_ raw: Data) async throws
    func createMIMEMessage(_ raw: Data, inFolder folderId: String?) async throws -> String
    func createFolder(name: String, parentId: String?) async throws -> OutlookGraphClient.MailFolder
    func renameFolder(id: String, to name: String) async throws
    func deleteFolder(id: String) async throws
    func batchRawMessages(ids: [String]) async throws -> [String: Result<Data, OutlookGraphError>]
    func batchUpdateMessages(ids: [String], isRead: Bool?, isFlagged: Bool?) async throws
    func batchMoveMessages(ids: [String], toFolder destinationId: String) async throws
    func batchCopyMessages(ids: [String], toFolder destinationId: String) async throws
    func batchDeleteMessages(ids: [String]) async throws
}

public extension OutlookGraphAPI {
    func batchRawMessages(ids: [String]) async throws -> [String: Result<Data, OutlookGraphError>] {
        var results: [String: Result<Data, OutlookGraphError>] = [:]
        results.reserveCapacity(ids.count)
        for id in ids {
            do {
                results[id] = .success(try await rawMessage(id: id))
            } catch let error as OutlookGraphError {
                if case .notFound = error { results[id] = .failure(.notFound) } else { throw error }
            }
        }
        return results
    }

    func batchUpdateMessages(ids: [String], isRead: Bool?, isFlagged: Bool?) async throws {
        for id in ids { try await updateMessage(id: id, isRead: isRead, isFlagged: isFlagged) }
    }

    func batchMoveMessages(ids: [String], toFolder destinationId: String) async throws {
        for id in ids { _ = try await moveMessage(id: id, toFolder: destinationId) }
    }

    func batchCopyMessages(ids: [String], toFolder destinationId: String) async throws {
        for id in ids { _ = try await copyMessage(id: id, toFolder: destinationId) }
    }

    func batchDeleteMessages(ids: [String]) async throws {
        for id in ids {
            do {
                try await deleteMessage(id: id)
            } catch OutlookGraphError.notFound {
                continue
            }
        }
    }
}

/// Microsoft Graph Mail API client (`https://graph.microsoft.com/v1.0/me`) using OAuth 2.0 Bearer tokens
/// and `Prefer: IdType="ImmutableId"` so message IDs stay stable across folder moves.
public final class OutlookGraphClient: OutlookGraphAPI, Sendable {
    public struct Profile: Sendable, Equatable {
        public var email: String
        public var displayName: String?
        public init(email: String, displayName: String? = nil) {
            self.email = email
            self.displayName = displayName
        }
    }

    public struct MailFolder: Sendable, Equatable {
        public var id: String
        public var displayName: String
        public var parentFolderId: String?
        public var childFolderCount: Int
        public var totalItemCount: Int
        public var unreadItemCount: Int
        /// Resolved MailMateJ role (`inbox`, `drafts`, `sent`, `archive`, `junk`, `trash`) when well-known.
        public var role: String?

        public init(
            id: String, displayName: String, parentFolderId: String? = nil,
            childFolderCount: Int = 0, totalItemCount: Int = 0, unreadItemCount: Int = 0, role: String? = nil
        ) {
            self.id = id
            self.displayName = displayName
            self.parentFolderId = parentFolderId
            self.childFolderCount = childFolderCount
            self.totalItemCount = totalItemCount
            self.unreadItemCount = unreadItemCount
            self.role = role
        }
    }

    public struct Recipient: Sendable, Equatable {
        public var name: String?
        public var address: String
        public init(name: String? = nil, address: String) {
            self.name = name
            self.address = address
        }
    }

    public struct Message: Sendable, Equatable {
        public var id: String
        public var parentFolderId: String?
        public var conversationId: String?
        public var subject: String
        public var bodyPreview: String
        public var receivedDateTime: Date?
        public var sentDateTime: Date?
        public var isRead: Bool?
        public var isDraft: Bool?
        public var isFlagged: Bool?
        public var hasAttachments: Bool?
        public var internetMessageId: String?
        public var from: Recipient?
        public var sender: Recipient?
        public var toRecipients: [Recipient]
        public var ccRecipients: [Recipient]
        public var bccRecipients: [Recipient]
        public var replyTo: [Recipient]

        public init(
            id: String, parentFolderId: String? = nil, conversationId: String? = nil,
            subject: String = "", bodyPreview: String = "", receivedDateTime: Date? = nil, sentDateTime: Date? = nil,
            isRead: Bool? = nil, isDraft: Bool? = nil, isFlagged: Bool? = nil, hasAttachments: Bool? = nil,
            internetMessageId: String? = nil, from: Recipient? = nil, sender: Recipient? = nil,
            toRecipients: [Recipient] = [], ccRecipients: [Recipient] = [],
            bccRecipients: [Recipient] = [], replyTo: [Recipient] = []
        ) {
            self.id = id
            self.parentFolderId = parentFolderId
            self.conversationId = conversationId
            self.subject = subject
            self.bodyPreview = bodyPreview
            self.receivedDateTime = receivedDateTime
            self.sentDateTime = sentDateTime
            self.isRead = isRead
            self.isDraft = isDraft
            self.isFlagged = isFlagged
            self.hasAttachments = hasAttachments
            self.internetMessageId = internetMessageId
            self.from = from
            self.sender = sender
            self.toRecipients = toRecipients
            self.ccRecipients = ccRecipients
            self.bccRecipients = bccRecipients
            self.replyTo = replyTo
        }
    }

    public struct DeltaPage: Sendable, Equatable {
        public var messages: [Message]
        public var removedIds: [String]
        public var nextLink: String?
        public var deltaLink: String?

        public init(messages: [Message], removedIds: [String], nextLink: String? = nil, deltaLink: String? = nil) {
            self.messages = messages
            self.removedIds = removedIds
            self.nextLink = nextLink
            self.deltaLink = deltaLink
        }
    }

    private let tokens: OutlookTokenSource
    private let session: URLSession
    private let baseURL: String
    /// Graph JSON batch endpoint (`https://graph.microsoft.com/v1.0/$batch`).
    public var batchURL: String {
        baseURL.hasSuffix("/me") ? String(baseURL.dropLast(3)) + "/$batch" : "\(baseURL)/$batch"
    }
    /// Microsoft Graph allows up to 20 sub-requests per `$batch` call.
    public static let maxBatchSize = 20
    /// Smaller batch size for `/$value` MIME downloads to stay comfortably below Graph's batch payload ceiling.
    public static let rawBatchSize = 10

    /// Graph well-known folder names mapped to MailMateJ mailbox roles (works across all user locales).
    public static let wellKnownRoles: [(wellKnown: String, role: String)] = [
        ("inbox", "inbox"),
        ("drafts", "drafts"),
        ("sentitems", "sent"),
        ("archive", "archive"),
        ("junkemail", "junk"),
        ("deleteditems", "trash"),
    ]

    /// Graph well-known folder names hidden unconditionally (transient/legacy Exchange system folders).
    public static let hiddenWellKnownFolders: [String] = [
        "outbox",
        "conversationhistory",
    ]

    /// Top-level folder display names (lowercased) hidden unconditionally when Graph has no well-known alias.
    public static let hiddenTopLevelFolderNames: Set<String> = [
        "outbox",
        "conversation history",
    ]

    /// Returns true if a top-level folder should be hidden from MailMateJ (e.g. Outbox, Conversation History).
    public static func isHiddenTopLevelFolder(_ folder: MailFolder, hiddenIds: Set<String> = []) -> Bool {
        if hiddenIds.contains(folder.id) { return true }
        return hiddenTopLevelFolderNames.contains(folder.displayName.trimmingCharacters(in: .whitespaces).lowercased())
    }

    static let messageSelectFields = [
        "id", "parentFolderId", "conversationId", "subject", "bodyPreview",
        "receivedDateTime", "sentDateTime", "isRead", "isDraft", "hasAttachments",
        "internetMessageId", "flag", "from", "sender",
        "toRecipients", "ccRecipients", "bccRecipients", "replyTo",
    ].joined(separator: ",")

    public init(
        tokens: OutlookTokenSource, session: URLSession = .shared,
        baseURL: String = "https://graph.microsoft.com/v1.0/me"
    ) {
        self.tokens = tokens
        self.session = session
        self.baseURL = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
    }

    // MARK: Profile

    public func profile() async throws -> Profile {
        let data = try await send(method: "GET", urlString: "\(baseURL)?$select=mail,userPrincipalName,displayName")
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OutlookGraphError.invalidResponse("profile JSON")
        }
        let mail = (obj["mail"] as? String).flatMap { $0.contains("@") ? $0 : nil }
        let upn = (obj["userPrincipalName"] as? String).flatMap { $0.contains("@") ? $0 : nil }
        guard let email = (mail ?? upn)?.lowercased() else {
            throw OutlookGraphError.invalidResponse("no email in profile")
        }
        return Profile(email: email, displayName: obj["displayName"] as? String)
    }

    // MARK: Folders

    public func listFolders() async throws -> [MailFolder] {
        // 1. Resolve well-known system folder IDs (mapped roles + hidden system folders) in parallel.
        enum WellKnownResolution: Sendable {
            case role(id: String, role: String)
            case hidden(id: String)
        }
        var roleById: [String: String] = [:]
        var hiddenIds: Set<String> = []
        await withTaskGroup(of: WellKnownResolution?.self) { group in
            for (wellKnown, role) in Self.wellKnownRoles {
                group.addTask {
                    let data = try? await self.send(
                        method: "GET", urlString: "\(self.baseURL)/mailFolders/\(wellKnown)?$select=id")
                    guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                        let id = obj["id"] as? String, !id.isEmpty
                    else { return nil }
                    return .role(id: id, role: role)
                }
            }
            for wellKnown in Self.hiddenWellKnownFolders {
                group.addTask {
                    let data = try? await self.send(
                        method: "GET", urlString: "\(self.baseURL)/mailFolders/\(wellKnown)?$select=id")
                    guard let data, let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                        let id = obj["id"] as? String, !id.isEmpty
                    else { return nil }
                    return .hidden(id: id)
                }
            }
            for await resolution in group {
                switch resolution {
                case .role(let id, let role): roleById[id] = role
                case .hidden(let id): hiddenIds.insert(id)
                case nil: break
                }
            }
        }

        // 2. Fetch all top-level folders (paginated), drop hidden Exchange system folders
        //    (Outbox, Conversation History) before recursing, and fetch child folders.
        let rootURL = "\(baseURL)/mailFolders?$top=100&$select=id,displayName,parentFolderId,childFolderCount,totalItemCount,unreadItemCount"
        let topLevel = try await fetchFolderPages(startingAt: rootURL, parentId: nil)
        var all = topLevel.filter { roleById[$0.id] != nil || !Self.isHiddenTopLevelFolder($0, hiddenIds: hiddenIds) }
        var queue = all.filter { $0.childFolderCount > 0 }.map(\.id)
        var seen = Set(all.map(\.id))
        while !queue.isEmpty {
            let parent = queue.removeFirst()
            let encodedParent = Self.encodePathSegment(parent)
            let childURL = "\(baseURL)/mailFolders/\(encodedParent)/childFolders?$top=100&$select=id,displayName,parentFolderId,childFolderCount,totalItemCount,unreadItemCount"
            let children = try await fetchFolderPages(startingAt: childURL, parentId: parent)
            for child in children where seen.insert(child.id).inserted {
                all.append(child)
                if child.childFolderCount > 0 { queue.append(child.id) }
            }
        }

        // 3. Assign resolved roles and clear parentFolderId when it points to the invisible root folder.
        let validIds = Set(all.map(\.id))
        return all.map { folder in
            var copy = folder
            copy.role = roleById[folder.id]
            if let parent = copy.parentFolderId, !validIds.contains(parent) {
                copy.parentFolderId = nil
            }
            return copy
        }
    }

    private func fetchFolderPages(startingAt initialURL: String, parentId: String?) async throws -> [MailFolder] {
        var result: [MailFolder] = []
        var next: String? = initialURL
        while let url = next {
            let data = try await send(method: "GET", urlString: url)
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let items = obj["value"] as? [[String: Any]]
            else { throw OutlookGraphError.invalidResponse("mailFolders response") }
            for item in items {
                if let folder = Self.parseFolder(item, overrideParent: parentId) {
                    result.append(folder)
                }
            }
            next = obj["@odata.nextLink"] as? String
        }
        return result
    }

    public func createFolder(name: String, parentId: String?) async throws -> MailFolder {
        let url: String
        if let parentId {
            url = "\(baseURL)/mailFolders/\(Self.encodePathSegment(parentId))/childFolders"
        } else {
            url = "\(baseURL)/mailFolders"
        }
        let body = try JSONSerialization.data(withJSONObject: ["displayName": name])
        let data = try await send(method: "POST", urlString: url, contentType: "application/json", body: body)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let folder = Self.parseFolder(obj, overrideParent: parentId)
        else { throw OutlookGraphError.invalidResponse("createFolder response") }
        return folder
    }

    public func renameFolder(id: String, to name: String) async throws {
        let url = "\(baseURL)/mailFolders/\(Self.encodePathSegment(id))"
        let body = try JSONSerialization.data(withJSONObject: ["displayName": name])
        _ = try await send(method: "PATCH", urlString: url, contentType: "application/json", body: body)
    }

    public func deleteFolder(id: String) async throws {
        let url = "\(baseURL)/mailFolders/\(Self.encodePathSegment(id))"
        _ = try await send(method: "DELETE", urlString: url)
    }

    // MARK: Messages & Delta

    public func deltaMessages(folderId: String, deltaLink: String?) async throws -> DeltaPage {
        let url: String
        if let deltaLink, !deltaLink.isEmpty {
            url = deltaLink
        } else {
            let encoded = Self.encodePathSegment(folderId)
            url = "\(baseURL)/mailFolders/\(encoded)/messages/delta?$select=\(Self.messageSelectFields)&$top=100"
        }
        let data = try await send(
            method: "GET", urlString: url,
            extraHeaders: ["Prefer": #"IdType="ImmutableId", odata.maxpagesize=100"#])
        return try Self.parseDeltaPage(data, folderId: folderId)
    }

    public func message(id: String) async throws -> Message {
        let url = "\(baseURL)/messages/\(Self.encodePathSegment(id))?$select=\(Self.messageSelectFields)"
        let data = try await send(method: "GET", urlString: url)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let parsed = Self.parseMessage(obj)
        else { throw OutlookGraphError.invalidResponse("message JSON") }
        return parsed
    }

    public func rawMessage(id: String) async throws -> Data {
        let url = "\(baseURL)/messages/\(Self.encodePathSegment(id))/$value"
        return try await send(method: "GET", urlString: url)
    }

    public func updateMessage(id: String, isRead: Bool?, isFlagged: Bool?) async throws {
        var patch: [String: Any] = [:]
        if let isRead { patch["isRead"] = isRead }
        if let isFlagged { patch["flag"] = ["flagStatus": isFlagged ? "flagged" : "notFlagged"] }
        guard !patch.isEmpty else { return }
        let url = "\(baseURL)/messages/\(Self.encodePathSegment(id))"
        let body = try JSONSerialization.data(withJSONObject: patch)
        _ = try await send(method: "PATCH", urlString: url, contentType: "application/json", body: body)
    }

    @discardableResult
    public func moveMessage(id: String, toFolder destinationId: String) async throws -> String {
        let url = "\(baseURL)/messages/\(Self.encodePathSegment(id))/move"
        let body = try JSONSerialization.data(withJSONObject: ["destinationId": destinationId])
        let data = try await send(method: "POST", urlString: url, contentType: "application/json", body: body)
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let movedId = obj["id"] as? String, !movedId.isEmpty
        {
            return movedId
        }
        return id
    }

    @discardableResult
    public func copyMessage(id: String, toFolder destinationId: String) async throws -> String {
        let url = "\(baseURL)/messages/\(Self.encodePathSegment(id))/copy"
        let body = try JSONSerialization.data(withJSONObject: ["destinationId": destinationId])
        let data = try await send(method: "POST", urlString: url, contentType: "application/json", body: body)
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let copiedId = obj["id"] as? String, !copiedId.isEmpty
        {
            return copiedId
        }
        return id
    }

    public func deleteMessage(id: String) async throws {
        let url = "\(baseURL)/messages/\(Self.encodePathSegment(id))"
        _ = try await send(method: "DELETE", urlString: url)
    }

    // MARK: JSON Batching (`/$batch`)

    public struct BatchResponseItem: Sendable {
        public var id: String
        public var status: Int
        public var rawBody: Data?
        public var errorDetail: String
    }

    /// Fetches up to `ids.count` raw RFC 5322 messages in Microsoft Graph JSON `$batch` calls
    /// (chunked at `rawBatchSize`), falling back to individual `/$value` GETs for oversized/throttled items.
    public func batchRawMessages(ids: [String]) async throws -> [String: Result<Data, OutlookGraphError>] {
        guard !ids.isEmpty else { return [:] }
        if ids.count == 1, let only = ids.first {
            do {
                return [only: .success(try await rawMessage(id: only))]
            } catch OutlookGraphError.notFound {
                return [only: .failure(.notFound)]
            }
        }
        var results: [String: Result<Data, OutlookGraphError>] = [:]
        results.reserveCapacity(ids.count)
        for start in stride(from: 0, to: ids.count, by: Self.rawBatchSize) {
            let slice = Array(ids[start..<min(start + Self.rawBatchSize, ids.count)])
            let subRequests: [[String: Any]] = slice.enumerated().map { idx, id in
                [
                    "id": String(idx),
                    "method": "GET",
                    "url": "/me/messages/\(Self.encodePathSegment(id))/$value",
                    "headers": ["Prefer": #"IdType="ImmutableId""#],
                ]
            }
            var fallbackIds: [String] = []
            do {
                let responses = try await sendBatch(subRequests)
                let bySlot = Dictionary(responses.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                for (idx, id) in slice.enumerated() {
                    guard let resp = bySlot[String(idx)] else {
                        fallbackIds.append(id)
                        continue
                    }
                    if (200..<300).contains(resp.status), let data = resp.rawBody {
                        results[id] = .success(data)
                    } else if resp.status == 404 {
                        results[id] = .failure(.notFound)
                    } else {
                        // Oversized (413), throttled (429/503), or transient sub-request failure -> fetch directly.
                        fallbackIds.append(id)
                    }
                }
            } catch OutlookGraphError.rateLimited(let retryAfter) {
                throw OutlookGraphError.rateLimited(retryAfter: retryAfter)
            } catch {
                // If the whole $batch fails (e.g. 413 payload too large), fall back to direct /$value per item.
                fallbackIds = slice
            }
            for id in fallbackIds {
                do {
                    results[id] = .success(try await rawMessage(id: id))
                } catch OutlookGraphError.notFound {
                    results[id] = .failure(.notFound)
                }
            }
        }
        return results
    }

    public func batchUpdateMessages(ids: [String], isRead: Bool?, isFlagged: Bool?) async throws {
        var patch: [String: Any] = [:]
        if let isRead { patch["isRead"] = isRead }
        if let isFlagged { patch["flag"] = ["flagStatus": isFlagged ? "flagged" : "notFlagged"] }
        guard !ids.isEmpty, !patch.isEmpty else { return }
        try await executeBatchMutation(
            ids: ids,
            makeSubRequest: { idx, id in
                [
                    "id": String(idx),
                    "method": "PATCH",
                    "url": "/me/messages/\(Self.encodePathSegment(id))",
                    "headers": ["Content-Type": "application/json", "Prefer": #"IdType="ImmutableId""#],
                    "body": patch,
                ]
            },
            ignoreNotFound: false,
            fallbackSingle: { try await self.updateMessage(id: $0, isRead: isRead, isFlagged: isFlagged) })
    }

    public func batchMoveMessages(ids: [String], toFolder destinationId: String) async throws {
        guard !ids.isEmpty else { return }
        try await executeBatchMutation(
            ids: ids,
            makeSubRequest: { idx, id in
                [
                    "id": String(idx),
                    "method": "POST",
                    "url": "/me/messages/\(Self.encodePathSegment(id))/move",
                    "headers": ["Content-Type": "application/json", "Prefer": #"IdType="ImmutableId""#],
                    "body": ["destinationId": destinationId],
                ]
            },
            ignoreNotFound: false,
            fallbackSingle: { _ = try await self.moveMessage(id: $0, toFolder: destinationId) })
    }

    public func batchCopyMessages(ids: [String], toFolder destinationId: String) async throws {
        guard !ids.isEmpty else { return }
        try await executeBatchMutation(
            ids: ids,
            makeSubRequest: { idx, id in
                [
                    "id": String(idx),
                    "method": "POST",
                    "url": "/me/messages/\(Self.encodePathSegment(id))/copy",
                    "headers": ["Content-Type": "application/json", "Prefer": #"IdType="ImmutableId""#],
                    "body": ["destinationId": destinationId],
                ]
            },
            ignoreNotFound: false,
            fallbackSingle: { _ = try await self.copyMessage(id: $0, toFolder: destinationId) })
    }

    public func batchDeleteMessages(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        try await executeBatchMutation(
            ids: ids,
            makeSubRequest: { idx, id in
                [
                    "id": String(idx),
                    "method": "DELETE",
                    "url": "/me/messages/\(Self.encodePathSegment(id))",
                    "headers": ["Prefer": #"IdType="ImmutableId""#],
                ]
            },
            ignoreNotFound: true,
            fallbackSingle: {
                do {
                    try await self.deleteMessage(id: $0)
                } catch OutlookGraphError.notFound {
                    return
                }
            })
    }

    private func executeBatchMutation(
        ids: [String],
        makeSubRequest: (Int, String) -> [String: Any],
        ignoreNotFound: Bool,
        fallbackSingle: (String) async throws -> Void
    ) async throws {
        for start in stride(from: 0, to: ids.count, by: Self.maxBatchSize) {
            let slice = Array(ids[start..<min(start + Self.maxBatchSize, ids.count)])
            if slice.count == 1, let only = slice.first {
                try await fallbackSingle(only)
                continue
            }
            let subRequests = slice.enumerated().map { makeSubRequest($0.offset, $0.element) }
            let responses = try await sendBatch(subRequests)
            let bySlot = Dictionary(responses.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            var retryIds: [String] = []
            for (idx, id) in slice.enumerated() {
                guard let resp = bySlot[String(idx)] else {
                    retryIds.append(id)
                    continue
                }
                if (200..<300).contains(resp.status) { continue }
                if resp.status == 404 && ignoreNotFound { continue }
                if resp.status == 429 || resp.status == 503 || resp.status == 504 {
                    retryIds.append(id)
                } else if resp.status == 404 {
                    throw OutlookGraphError.notFound
                } else {
                    throw OutlookGraphError.http(resp.status, resp.errorDetail)
                }
            }
            for id in retryIds { try await fallbackSingle(id) }
        }
    }

    private func sendBatch(_ subRequests: [[String: Any]]) async throws -> [BatchResponseItem] {
        let payload = try JSONSerialization.data(withJSONObject: ["requests": subRequests])
        let data = try await send(method: "POST", urlString: batchURL, contentType: "application/json", body: payload)
        return try Self.parseBatchResponses(data)
    }

    /// Parses a Microsoft Graph `$batch` JSON response, decoding Base64-encoded `/$value` MIME bodies.
    public static func parseBatchResponses(_ data: Data) throws -> [BatchResponseItem] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let list = obj["responses"] as? [[String: Any]]
        else { throw OutlookGraphError.invalidResponse("batch JSON") }
        return list.compactMap { item in
            guard let id = item["id"] as? String, let status = item["status"] as? Int else { return nil }
            let body = item["body"]
            let rawBody = (200..<300).contains(status) ? decodeBatchRawBody(body) : nil
            let detail: String
            if let bodyDict = body as? [String: Any], let err = bodyDict["error"] as? [String: Any] {
                detail = [err["code"] as? String, err["message"] as? String].compactMap { $0 }.joined(separator: ": ")
            } else {
                detail = ""
            }
            return BatchResponseItem(id: id, status: status, rawBody: rawBody, errorDetail: detail)
        }
    }

    /// Microsoft Graph base64-encodes non-JSON responses (such as `/$value` raw MIME) inside `$batch` JSON.
    public static func decodeBatchRawBody(_ body: Any?) -> Data? {
        guard let str = body as? String, !str.isEmpty else { return nil }
        // RFC 5322 headers always contain `:` whereas standard Base64 never contains `:`.
        if !str.contains(":"), let decoded = Data(base64Encoded: str, options: .ignoreUnknownCharacters) {
            return decoded
        }
        return Data(str.utf8)
    }

    /// Sends a complete RFC 5322 MIME message (Graph automatically saves a copy in Sent Items).
    public func sendMIME(_ raw: Data) async throws {
        let encoded = Data(raw.base64EncodedString().utf8)
        _ = try await send(method: "POST", urlString: "\(baseURL)/sendMail", contentType: "text/plain", body: encoded)
    }

    /// Creates a message (draft or imported mail) from raw RFC 5322 MIME in the given folder (default: Drafts).
    public func createMIMEMessage(_ raw: Data, inFolder folderId: String?) async throws -> String {
        let url: String
        if let folderId {
            url = "\(baseURL)/mailFolders/\(Self.encodePathSegment(folderId))/messages"
        } else {
            url = "\(baseURL)/messages"
        }
        let encoded = Data(raw.base64EncodedString().utf8)
        let data = try await send(method: "POST", urlString: url, contentType: "text/plain", body: encoded)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let id = obj["id"] as? String, !id.isEmpty
        else { throw OutlookGraphError.invalidResponse("createMIMEMessage response") }
        return id
    }

    // MARK: HTTP transport

    private func send(
        method: String, urlString: String, contentType: String? = nil, body: Data? = nil,
        extraHeaders: [String: String] = [:]
    ) async throws -> Data {
        guard let url = URL(string: urlString) else {
            throw OutlookGraphError.invalidResponse("bad URL")
        }
        var didRefreshAfter401 = false
        var rateRetries = 0

        while true {
            let token = try await tokens.accessToken()
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(#"IdType="ImmutableId""#, forHTTPHeaderField: "Prefer")
            for (k, v) in extraHeaders { request.setValue(v, forHTTPHeaderField: k) }
            if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
            request.httpBody = body

            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw OutlookGraphError.invalidResponse("non-HTTP response")
            }
            if (200..<300).contains(http.statusCode) {
                return data
            }
            if http.statusCode == 401 && !didRefreshAfter401 {
                didRefreshAfter401 = true
                await tokens.invalidate()
                continue
            }
            if http.statusCode == 410 {
                throw OutlookGraphError.deltaExpired
            }
            if http.statusCode == 404 {
                throw OutlookGraphError.notFound
            }
            if (http.statusCode == 429 || http.statusCode == 503) && rateRetries < 3 {
                rateRetries += 1
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                let delay = min(max(retryAfter ?? Double(1 << rateRetries), 1), 30)
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000.0))
                continue
            }
            let detail = Self.extractErrorDetail(from: data)
            if http.statusCode == 429 {
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                throw OutlookGraphError.rateLimited(retryAfter: retryAfter)
            }
            if detail.localizedCaseInsensitiveContains("SyncStateNotFound")
                || detail.localizedCaseInsensitiveContains("SyncStateInvalid")
            {
                throw OutlookGraphError.deltaExpired
            }
            graphLog.error("Graph \(method, privacy: .public) HTTP \(http.statusCode): \(detail, privacy: .public)")
            throw OutlookGraphError.http(http.statusCode, detail)
        }
    }

    // MARK: Parsing

    public static func parseFolder(_ obj: [String: Any], overrideParent: String? = nil) -> MailFolder? {
        guard let id = obj["id"] as? String, !id.isEmpty,
            let displayName = obj["displayName"] as? String
        else { return nil }
        return MailFolder(
            id: id, displayName: displayName,
            parentFolderId: overrideParent ?? (obj["parentFolderId"] as? String),
            childFolderCount: (obj["childFolderCount"] as? Int) ?? 0,
            totalItemCount: (obj["totalItemCount"] as? Int) ?? 0,
            unreadItemCount: (obj["unreadItemCount"] as? Int) ?? 0)
    }

    public static func parseDeltaPage(_ data: Data, folderId: String) throws -> DeltaPage {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let items = obj["value"] as? [[String: Any]]
        else { throw OutlookGraphError.invalidResponse("delta JSON") }

        var messages: [Message] = []
        var removedIds: [String] = []
        for item in items {
            guard let id = item["id"] as? String, !id.isEmpty else { continue }
            if item["@removed"] != nil {
                removedIds.append(id)
            } else if var msg = parseMessage(item) {
                if msg.parentFolderId == nil { msg.parentFolderId = folderId }
                messages.append(msg)
            }
        }
        return DeltaPage(
            messages: messages, removedIds: removedIds,
            nextLink: obj["@odata.nextLink"] as? String,
            deltaLink: obj["@odata.deltaLink"] as? String)
    }

    public static func parseMessage(_ obj: [String: Any]) -> Message? {
        guard let id = obj["id"] as? String, !id.isEmpty else { return nil }
        let isFlagged: Bool?
        if let flag = obj["flag"] as? [String: Any], let status = flag["flagStatus"] as? String {
            isFlagged = status.lowercased() == "flagged"
        } else {
            isFlagged = nil
        }
        return Message(
            id: id,
            parentFolderId: obj["parentFolderId"] as? String,
            conversationId: obj["conversationId"] as? String,
            subject: (obj["subject"] as? String) ?? "",
            bodyPreview: (obj["bodyPreview"] as? String) ?? "",
            receivedDateTime: (obj["receivedDateTime"] as? String).flatMap(parseISO8601),
            sentDateTime: (obj["sentDateTime"] as? String).flatMap(parseISO8601),
            isRead: obj["isRead"] as? Bool,
            isDraft: obj["isDraft"] as? Bool,
            isFlagged: isFlagged,
            hasAttachments: obj["hasAttachments"] as? Bool,
            internetMessageId: obj["internetMessageId"] as? String,
            from: (obj["from"] as? [String: Any]).flatMap(parseRecipient),
            sender: (obj["sender"] as? [String: Any]).flatMap(parseRecipient),
            toRecipients: parseRecipients(obj["toRecipients"]),
            ccRecipients: parseRecipients(obj["ccRecipients"]),
            bccRecipients: parseRecipients(obj["bccRecipients"]),
            replyTo: parseRecipients(obj["replyTo"]))
    }

    private static func parseRecipient(_ obj: [String: Any]) -> Recipient? {
        let inner = (obj["emailAddress"] as? [String: Any]) ?? obj
        guard let address = (inner["address"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
            !address.isEmpty
        else { return nil }
        let name = (inner["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return Recipient(name: name?.isEmpty == false && name?.caseInsensitiveCompare(address) != .orderedSame ? name : nil, address: address)
    }

    private static func parseRecipients(_ value: Any?) -> [Recipient] {
        guard let array = value as? [[String: Any]] else { return [] }
        return array.compactMap(parseRecipient)
    }

    static func parseISO8601(_ text: String) -> Date? {
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: text) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: text)
    }

    private static func extractErrorDetail(from data: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let err = obj["error"] as? [String: Any]
        else { return "" }
        let code = err["code"] as? String
        let message = err["message"] as? String
        return [code, message].compactMap { $0 }.joined(separator: ": ")
    }

    private static func encodePathSegment(_ segment: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?&=#+")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }
}
