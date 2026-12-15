import Foundation
import GRDB

enum Schema {
    static var migrator: DatabaseMigrator {
        var m = DatabaseMigrator()

        m.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE account (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    kind TEXT NOT NULL,              -- 'jmap' (later 'imap')
                    sessionURL TEXT NOT NULL,
                    username TEXT NOT NULL,
                    authKind TEXT NOT NULL,          -- 'basic' | 'bearer'
                    remoteAccountId TEXT,
                    sortOrder INTEGER NOT NULL DEFAULT 0,
                    isEnabled INTEGER NOT NULL DEFAULT 1
                );

                -- Opaque per-type sync cursors (JMAP state strings; IMAP will store UIDVALIDITY/MODSEQ here).
                CREATE TABLE syncState (
                    accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
                    objectType TEXT NOT NULL,
                    state TEXT NOT NULL,
                    PRIMARY KEY (accountId, objectType)
                );

                CREATE TABLE identity (
                    accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
                    remoteId TEXT NOT NULL,
                    name TEXT NOT NULL,
                    email TEXT NOT NULL,             -- lowercased
                    PRIMARY KEY (accountId, remoteId)
                );

                CREATE TABLE mailbox (
                    id INTEGER PRIMARY KEY,
                    accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
                    remoteId TEXT NOT NULL,
                    parentRemoteId TEXT,
                    name TEXT NOT NULL,
                    role TEXT,
                    sortOrder INTEGER NOT NULL DEFAULT 0,
                    totalEmails INTEGER NOT NULL DEFAULT 0,
                    unreadEmails INTEGER NOT NULL DEFAULT 0,
                    UNIQUE (accountId, remoteId)
                );
                CREATE INDEX mailbox_role ON mailbox(role);

                CREATE TABLE message (
                    id INTEGER PRIMARY KEY,
                    accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
                    remoteId TEXT NOT NULL,
                    threadId TEXT NOT NULL,
                    blobId TEXT NOT NULL,
                    messageIdHeader TEXT,
                    inReplyTo TEXT,
                    subject TEXT NOT NULL,
                    sortSubject TEXT NOT NULL,       -- lowercased, without Re:/Fwd: prefixes
                    fromDisplay TEXT NOT NULL,       -- name, or address when there is no name
                    fromEmail TEXT NOT NULL,         -- lowercased
                    preview TEXT NOT NULL,
                    size INTEGER NOT NULL,
                    receivedAt REAL NOT NULL,
                    sentAt REAL,
                    hasAttachment INTEGER NOT NULL,
                    isSeen INTEGER NOT NULL,
                    isFlagged INTEGER NOT NULL,
                    isAnswered INTEGER NOT NULL,
                    isDraft INTEGER NOT NULL,
                    UNIQUE (accountId, remoteId)
                );
                CREATE INDEX message_received ON message(receivedAt);
                CREATE INDEX message_thread ON message(accountId, threadId);
                CREATE INDEX message_flagged ON message(receivedAt) WHERE isFlagged;
                CREATE INDEX message_unread ON message(receivedAt) WHERE NOT isSeen;

                -- Many-to-many: JMAP allows a message in several mailboxes. IMAP is the 1:1 case.
                CREATE TABLE message_mailbox (
                    messageId INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
                    mailboxId INTEGER NOT NULL REFERENCES mailbox(id) ON DELETE CASCADE,
                    PRIMARY KEY (messageId, mailboxId)
                ) WITHOUT ROWID;
                CREATE INDEX message_mailbox_mailbox ON message_mailbox(mailboxId, messageId);

                CREATE TABLE message_keyword (
                    messageId INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
                    keyword TEXT NOT NULL,
                    PRIMARY KEY (messageId, keyword)
                ) WITHOUT ROWID;
                CREATE INDEX message_keyword_keyword ON message_keyword(keyword, messageId);

                -- One row per address per header. Drives correspondence, smart mailboxes and search.
                CREATE TABLE address (
                    messageId INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
                    role INTEGER NOT NULL,           -- AddressRole
                    position INTEGER NOT NULL,
                    name TEXT,
                    email TEXT NOT NULL,             -- lowercased
                    PRIMARY KEY (messageId, role, position)
                ) WITHOUT ROWID;
                CREATE INDEX address_email ON address(email, messageId);

                CREATE TABLE message_body (
                    messageId INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
                    html TEXT,
                    text TEXT,
                    fetchedAt REAL NOT NULL
                );

                CREATE VIRTUAL TABLE message_fts USING fts5(
                    subject, addresses, body,
                    tokenize = 'unicode61 remove_diacritics 2'
                );
                CREATE TRIGGER message_fts_delete AFTER DELETE ON message BEGIN
                    DELETE FROM message_fts WHERE rowid = old.id;
                END;

                -- Smart mailboxes: a condition tree (JSON) with incrementally maintained membership.
                CREATE TABLE smart_mailbox (
                    id INTEGER PRIMARY KEY,
                    parentId INTEGER REFERENCES smart_mailbox(id) ON DELETE CASCADE,
                    name TEXT NOT NULL,
                    definition TEXT NOT NULL,
                    sortOrder INTEGER NOT NULL DEFAULT 0,
                    version INTEGER NOT NULL DEFAULT 1
                );
                CREATE TABLE smart_membership (
                    smartId INTEGER NOT NULL REFERENCES smart_mailbox(id) ON DELETE CASCADE,
                    messageId INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
                    PRIMARY KEY (smartId, messageId)
                ) WITHOUT ROWID;
                CREATE INDEX smart_membership_message ON smart_membership(messageId);

                -- Outbox for local-first mutations (flag, move, delete, rule actions), replayed to the server.
                CREATE TABLE pending_change (
                    id INTEGER PRIMARY KEY,
                    accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
                    kind TEXT NOT NULL,
                    payload TEXT NOT NULL,
                    createdAt REAL NOT NULL,
                    attempts INTEGER NOT NULL DEFAULT 0,
                    lastError TEXT
                );
                """)
        }

        m.registerMigration("v2-parts-and-remote-content") { db in
            try db.execute(sql: """
                -- Body parts of fetched messages, so embedded (cid:) images can be served.
                CREATE TABLE message_part (
                    messageId INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
                    blobId TEXT NOT NULL,
                    cid TEXT,                        -- lowercased, without <>
                    type TEXT NOT NULL,
                    name TEXT,
                    size INTEGER,
                    PRIMARY KEY (messageId, blobId)
                ) WITHOUT ROWID;
                CREATE INDEX message_part_cid ON message_part(messageId, cid);

                -- Senders ("a@b.com") and domains ("@b.com") whose remote content loads automatically.
                CREATE TABLE remote_content_allow (
                    value TEXT PRIMARY KEY,
                    addedAt REAL NOT NULL
                );

                -- Cached bodies predate part tracking; refetch them on demand.
                DELETE FROM message_body;
                """)
        }

        m.registerMigration("v3-full-download") { db in
            try db.execute(sql: """
                -- Whether the full message (raw .eml plus body text and parts) is stored locally:
                -- 0 = not yet, 1 = downloaded, 2 = failed this run (retried on the next launch).
                ALTER TABLE message ADD COLUMN downloadState INTEGER NOT NULL DEFAULT 0;
                CREATE INDEX message_download_pending ON message(accountId, receivedAt) WHERE downloadState = 0;
                """)
        }

        m.registerMigration("v4-part-position") { db in
            // The part's place in the message, so attachments list in the sender's order.
            try db.execute(sql: "ALTER TABLE message_part ADD COLUMN position INTEGER NOT NULL DEFAULT 0")
        }

        m.registerMigration("v5-unnamed-attachments") { db in
            // Unnamed attachments (e.g. calendar invites) weren't kept before. Refetch the bodies and part
            // lists of messages with attachments; the downloader skips .eml files already on disk.
            try db.execute(sql: """
                DELETE FROM message_body WHERE messageId IN (SELECT id FROM message WHERE hasAttachment);
                DELETE FROM message_part WHERE messageId IN (SELECT id FROM message WHERE hasAttachment);
                UPDATE message SET downloadState = 0 WHERE hasAttachment;
                """)
        }

        m.registerMigration("v6-body-parts-not-attachments") { db in
            // HTML or text bodies that carried a Content-ID were kept as parts and listed as attachments.
            try db.execute(sql: """
                DELETE FROM message_part
                WHERE cid IS NOT NULL AND name IS NULL AND type IN ('text/html', 'text/plain')
                """)
        }

        m.registerMigration("v7-account-identity") { db in
            // Full Name and Email Address(es) from the account settings window.
            try db.execute(sql: """
                ALTER TABLE account ADD COLUMN fullName TEXT NOT NULL DEFAULT '';
                ALTER TABLE account ADD COLUMN emailAddresses TEXT NOT NULL DEFAULT '';
                """)
        }

        m.registerMigration("v8-infer-archive") { db in
            // A top-level "Archive" stands in for an account without an archive-role mailbox
            // (MailStore.inferArchive does the same on every mailbox sync).
            for accountId in try String.fetchAll(db, sql: "SELECT id FROM account") {
                try MailStore.inferArchive(db, accountId: accountId, serverArchive: nil)
            }
        }

        m.registerMigration("v9-references") { db in
            // The References header (Message-IDs, space-separated), for threading by reply headers.
            // NULL until fetched: messages stored before this are filled in by the next sync.
            try db.execute(sql: "ALTER TABLE message ADD COLUMN referencesHeader TEXT")
        }
        m.registerMigration("v10-recipient-groups") { db in
            // Empty groups in To/Cc ("undisclosed-recipients:;") are now kept as names. Messages stored
            // before, with no To or Cc address, get them from the next sync; new messages come with them.
            try db.execute(sql: "ALTER TABLE message ADD COLUMN recipientGroupsFetched INTEGER NOT NULL DEFAULT 1")
            try db.execute(sql: """
                UPDATE message SET recipientGroupsFetched = 0
                WHERE id NOT IN (SELECT messageId FROM address WHERE role IN (2, 3))
                """)
        }
        m.registerMigration("v11-rules") { db in
            // A mailbox's rules (MailMate's Rules tab): the mailbox as a MessageScope key, the rule as JSON.
            try db.execute(sql: """
                CREATE TABLE rule (
                    id INTEGER PRIMARY KEY,
                    mailboxKey TEXT NOT NULL,
                    sortOrder INTEGER NOT NULL DEFAULT 0,
                    definition TEXT NOT NULL
                );
                CREATE INDEX rule_mailbox ON rule(mailboxKey, sortOrder);
                """)
        }
        m.registerMigration("v12-subrules") { db in
            // MailMate's subrules: a rule inside another, run on the messages its parent matched.
            try db.execute(sql: "ALTER TABLE rule ADD COLUMN parentId INTEGER REFERENCES rule(id) ON DELETE CASCADE")
        }
        m.registerMigration("v13-change-queue") { db in
            // Changes made while an account's server couldn't be reached, in order, until it can be.
            try db.execute(sql: """
                CREATE TABLE change_queue (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    accountId TEXT NOT NULL,
                    change BLOB NOT NULL,            -- JSON, see MailSync's QueuedChange
                    createdAt REAL NOT NULL
                );
                CREATE INDEX change_queue_account ON change_queue(accountId, id);
                """)
        }
        m.registerMigration("v14-special-conditions") { db in
            // Conditions narrowing a special mailbox (Inbox, All Messages, ...), by its MessageScope key.
            try db.execute(sql: "CREATE TABLE mailbox_condition (key TEXT PRIMARY KEY, condition TEXT NOT NULL)")
        }
        m.registerMigration("v15-empty-sources-mean-none") { db in
            // No mailboxes used to mean All Messages; now it means none. Smart mailboxes that relied on it
            // (Flagged among them) get All Messages, so they show what they did.
            for row in try Row.fetchAll(db, sql: "SELECT id, definition FROM smart_mailbox") {
                let json: String = row["definition"]
                guard var definition = try? JSONDecoder().decode(SmartDefinition.self, from: Data(json.utf8)),
                    MailStore.isEmpty(definition.sources.root)
                else { continue }
                definition.sources.root = .compound(.any, [.rule(.mailbox, .is, MessageScope.allMessages.key)])
                let updated = String(decoding: try JSONEncoder().encode(definition), as: UTF8.self)
                try db.execute(sql: "UPDATE smart_mailbox SET definition = ? WHERE id = ?", arguments: [updated, row["id"] as Int64])
            }
        }
        m.registerMigration("v16-smart-in-special") { db in
            // A top-level smart mailbox can live inside a special mailbox (MailMate's New Smart Mailbox on
            // All Messages): that mailbox's MessageScope key.
            try db.execute(sql: "ALTER TABLE smart_mailbox ADD COLUMN parentKey TEXT")
        }
        m.registerMigration("v17-special-in-smart") { db in
            // The other way round: a special mailbox (Inbox, Sent Messages, ...) placed inside a smart
            // mailbox, by its MessageScope key; back at the top once that smart mailbox is deleted.
            try db.execute(sql: """
                CREATE TABLE special_placement (
                    key TEXT PRIMARY KEY,
                    parentId INTEGER NOT NULL REFERENCES smart_mailbox(id) ON DELETE CASCADE,
                    sortOrder INTEGER NOT NULL DEFAULT 0
                )
                """)
        }
        m.registerMigration("v18-quoted-text") { db in
            // The search index gets each message's text split as MailMate's Unquoted Text and Quoted Text
            // see it (an FTS5 table can't add columns: it's made anew, then the stored bodies are indexed).
            try db.execute(sql: """
                CREATE VIRTUAL TABLE message_fts_new USING fts5(
                    subject, addresses, body, unquoted, quoted,
                    tokenize = 'unicode61 remove_diacritics 2'
                );
                INSERT INTO message_fts_new (rowid, subject, addresses, body, unquoted, quoted)
                    SELECT rowid, subject, addresses, body, body, '' FROM message_fts;
                DROP TRIGGER message_fts_delete;
                DROP TABLE message_fts;
                ALTER TABLE message_fts_new RENAME TO message_fts;
                CREATE TRIGGER message_fts_delete AFTER DELETE ON message BEGIN
                    DELETE FROM message_fts WHERE rowid = old.id;
                END;
                """)
            for row in try Row.fetchAll(db, sql: "SELECT messageId, html, text FROM message_body") {
                try MailStore.indexText(
                    db, messageId: row["messageId"], text: MailStore.unpacked(row["text"]), html: MailStore.unpacked(row["html"]))
            }
        }

        m.registerMigration("v19-sent-zone") { db in
            // The sender's time zone (MailMate's Date parts are in it); filled in for existing mail by sync.
            try db.execute(sql: "ALTER TABLE message ADD COLUMN sentZone INTEGER")
        }

        m.registerMigration("v20-flagged-by-account") { db in
            // The sidebar's flagged counts by account, on every refresh: without it, the whole table.
            try db.execute(sql: "CREATE INDEX message_flagged_account ON message(accountId) WHERE isFlagged")
        }

        m.registerMigration("v21-backfills") { db in
            // What each JMAP sync round looks for (messages stored before a column was), nearly always
            // nothing: without these, every message of the account, every round.
            try db.execute(sql: """
                CREATE INDEX message_missing_references ON message(accountId) WHERE referencesHeader IS NULL;
                CREATE INDEX message_missing_groups ON message(accountId) WHERE recipientGroupsFetched = 0;
                CREATE INDEX message_missing_zone ON message(accountId) WHERE sentAt IS NOT NULL AND sentZone IS NULL;
                """)
        }

        m.registerMigration("v23-inferred-archive") { db in
            // Whether a mailbox is the archive only by its name (see `MailStore.inferArchive`), not by its
            // server's role. Which ones are isn't known yet: each JMAP account's mailboxes are fetched whole
            // with its next sync (its "Mailbox" state forgotten), which marks them.
            try db.execute(sql: """
                ALTER TABLE mailbox ADD COLUMN roleInferred INTEGER NOT NULL DEFAULT 0;
                DELETE FROM syncState WHERE objectType = 'Mailbox';
                """)
        }

        m.registerMigration("v22-slim-search-index") { db in
            // The search index without the duplicate whole-body column (unquoted + quoted cover it).
            // SQLite >= 3.43 (macOS 14.4+) supports contentless_delete=1 so FTS doesn't duplicate text;
            // older system SQLite (e.g. macOS 12 Monterey's 3.37.0) falls back to standard FTS5.
            let version = (try? String.fetchOne(db, sql: "SELECT sqlite_version()")) ?? ""
            let parts = version.split(separator: ".").compactMap { Int($0) }
            let supportsContentlessDelete = parts.count >= 2 && (parts[0] > 3 || (parts[0] == 3 && parts[1] >= 43))
            let ftsOptions = supportsContentlessDelete
                ? "content = '', contentless_delete = 1, tokenize = 'unicode61 remove_diacritics 2'"
                : "tokenize = 'unicode61 remove_diacritics 2'"
            try db.execute(sql: """
                CREATE VIRTUAL TABLE message_fts_new USING fts5(
                    subject, addresses, unquoted, quoted,
                    \(ftsOptions)
                );
                INSERT INTO message_fts_new (rowid, subject, addresses, unquoted, quoted)
                    SELECT rowid, subject, addresses, unquoted, quoted FROM message_fts;
                DROP TRIGGER message_fts_delete;
                DROP TABLE message_fts;
                ALTER TABLE message_fts_new RENAME TO message_fts;
                CREATE TRIGGER message_fts_delete AFTER DELETE ON message BEGIN
                    DELETE FROM message_fts WHERE rowid = old.id;
                END;
                """)
        }

        m.registerMigration("v24-signatures") { db in
            // Signatures kept on this Mac (Settings › Signatures), and each sending identity's own, kept on
            // its server (filled in by the accounts' next identity sync).
            try db.execute(sql: """
                ALTER TABLE identity ADD COLUMN textSignature TEXT NOT NULL DEFAULT '';
                ALTER TABLE identity ADD COLUMN htmlSignature TEXT NOT NULL DEFAULT '';
                CREATE TABLE signature (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL,
                    text TEXT NOT NULL,
                    html TEXT,                       -- its HTML variant, if any
                    addresses TEXT NOT NULL DEFAULT '',  -- the From addresses it's for; '' every one
                    sortOrder INTEGER NOT NULL
                );
                -- Which signature each sent message used, for choosing one by history (as MailMate does).
                CREATE TABLE signature_usage (
                    recipient TEXT NOT NULL,         -- the main recipient, lowercased
                    fromEmail TEXT NOT NULL,         -- lowercased
                    signatureId TEXT NOT NULL,       -- '' for No Signature
                    isReply INTEGER NOT NULL,
                    isTop INTEGER NOT NULL,          -- placed above the quoted text
                    usedAt REAL NOT NULL
                );
                CREATE INDEX signature_usage_recipient ON signature_usage(recipient, usedAt);
                CREATE INDEX signature_usage_from ON signature_usage(fromEmail);
                """)
        }

        m.registerMigration("v25-perf-indexes") { db in
            // Avoids full account/part scans in deleteMessages blob-sharing checks and Message-ID lookups.
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS message_account_blob ON message(accountId, blobId);
                CREATE INDEX IF NOT EXISTS message_part_blob ON message_part(blobId);
                CREATE INDEX IF NOT EXISTS message_account_msgid ON message(accountId, messageIdHeader);
                CREATE INDEX IF NOT EXISTS message_account_inreplyto ON message(accountId, inReplyTo);
                """)
        }

        m.registerMigration("v26-thread-ref-index") { db in
            // Partial index for the rare messages with References but no In-Reply-To, so threadMembers BFS never scans the account.
            try db.execute(sql: """
                CREATE INDEX IF NOT EXISTS message_account_ref_only
                ON message(accountId, inReplyTo, referencesHeader)
                WHERE inReplyTo IS NULL AND referencesHeader IS NOT NULL AND referencesHeader <> '';
                """)
        }

        m.registerMigration("v27-imap-location") { db in
            // Maps each IMAP message's stable remoteId to its current folder UIDVALIDITY and UID,
            // so moving a message between folders preserves remoteId, blobId, and queued mutations.
            try db.execute(sql: """
                CREATE TABLE imap_location (
                    accountId TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
                    remoteId TEXT NOT NULL,
                    mailboxRemoteId TEXT NOT NULL,
                    uidValidity INTEGER NOT NULL,
                    uid INTEGER NOT NULL,
                    PRIMARY KEY (accountId, mailboxRemoteId, uid)
                ) WITHOUT ROWID;
                CREATE INDEX imap_location_remote ON imap_location(accountId, remoteId);
                """)
        }

        return m
    }
}
