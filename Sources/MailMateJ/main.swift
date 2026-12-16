import MailStore
import AppKit
import IMAPKit
import JMAPKit
import MailSync
import OSLog

/// "MailMateJ" for release builds, "MailMateJ Dev" for debug builds (set by scripts/bundle.sh).
let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "MailMateJ"

/// How long after the process started each step of launching was done, in the system log (category
/// "launch"), so a slow launch can be looked into; with MMJ_DEBUG_LAUNCH, on the console too.
let launchStarted = MonotonicClock.now
private let launchLogger = Logger(subsystem: "app.mailmatej", category: "launch")
#if DEBUG
    /// MMJ_DEBUG_LAUNCH_SLEEP="<stage>:<seconds>": that long a pause at a stage of launching ("main",
    /// "will", "did"), to see where the Dock stops bouncing.
    func debugLaunchSleep(_ stage: String) {
        let spec = (ProcessInfo.processInfo.environment["MMJ_DEBUG_LAUNCH_SLEEP"] ?? "").split(separator: ":")
        guard spec.count == 2, spec[0] == stage, let seconds = Double(spec[1]) else { return }
        launchLog("pausing at \(stage)")
        Thread.sleep(forTimeInterval: seconds)
        launchLog("paused at \(stage)")
    }
#endif

func launchLog(_ step: String) {
    let time = launchStarted.duration(to: .now).components
    let ms = Int((Double(time.seconds) * 1000 + Double(time.attoseconds) / 1e15).rounded())
    launchLogger.notice("Launch: \(step, privacy: .public) at \(ms) ms")
    #if DEBUG
        if ProcessInfo.processInfo.environment["MMJ_DEBUG_LAUNCH"] != nil { NSLog("MMJ launch: %@ at %d ms", step, ms) }
    #endif
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// The first viewer window (the harness's window).
    private var windowController: MainWindowController? { MainWindowController.viewers.first }

    /// Everything the window shows is made ready before launching finishes, as in MailMate: AppKit
    /// tells the Dock the app is ready once this returns (before `applicationDidFinishLaunching`), so
    /// the icon bounces until then, the Dock counters showing as before meanwhile, and the window
    /// comes up as the bouncing stops, rather than seconds after.
    func applicationWillFinishLaunching(_ notification: Notification) {
        launchLog("will finish launching")
        #if DEBUG
            debugLaunchSleep("will")
        #endif
        NSApp.mainMenu = MainMenu.build()
        #if DEBUG
            // MMJ_APPEARANCE=light|dark: the app in that appearance, whatever the system's.
            if let name = ProcessInfo.processInfo.environment["MMJ_APPEARANCE"] {
                NSApp.appearance = NSAppearance(named: name == "light" ? .aqua : .darkAqua)
            }
        #endif
        do {
            try AppModel.bootstrap()
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "\(appName) could not open its mail database."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        launchLog("store open")
        MessageViewController.prepareBlockRules()  // messages wait for them
        AppModel.shared.start()
        #if DEBUG
            if ProcessInfo.processInfo.environment["MMJ_DEBUG_WRITE_WAIT"] != nil { startWriteWaitProbe() }
        #endif
        _ = MainWindowController(model: AppModel.shared)
        launchLog("window built")
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where YahooOAuth.handleCallback(url) || OutlookOAuth.handleCallback(url) {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        launchLog("did finish launching")
        #if DEBUG
            debugLaunchSleep("did")
        #endif
        guard let windowController else { return }
        windowController.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        launchLog("window shown")
        SoftwareUpdater.shared.start()
        #if DEBUG
            launchLog("list: \(windowController.debugListScroll)")
        #endif
        DispatchQueue.main.async {
            launchLog("first turn after launching")
            #if DEBUG
                launchLog("list: \(windowController.debugListScroll)")
            #endif
        }
        #if DEBUG
            scheduleDebugSnapshot()
        #endif
    }

    #if DEBUG
        /// MMJ_DEBUG_WRITE_WAIT: how long a click's write waits while syncs write. Every 50 ms the main
        /// thread makes an empty write, as an action's would: each wait over 20 ms is logged, and every 5 s
        /// the longest and the median.
        private func startWriteWaitProbe() {
            final class Waits: @unchecked Sendable {
                var all: [Double] = []
                var reported = MonotonicClock.now
            }
            let (store, waits) = (AppModel.shared.store, Waits())
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
                let start = MonotonicClock.now
                store.dbPool.writeWithoutTransaction { _ in }
                let ms = Double(start.duration(to: .now).components.attoseconds) / 1e15 + Double(start.duration(to: .now).components.seconds) * 1000
                waits.all.append(ms)
                if ms > 20 { NSLog("MMJ write wait: \(String(format: "%.0f", ms)) ms") }
                guard waits.reported.duration(to: .now) > .seconds(5) else { return }
                let sorted = waits.all.sorted()
                NSLog("MMJ write waits: \(sorted.count), longest \(String(format: "%.0f", sorted.last ?? 0)) ms, median \(String(format: "%.1f", sorted[sorted.count / 2])) ms")
                waits.all = []
                waits.reported = .now
            }
        }

        /// `MMJ_SNAPSHOT=/path/shot.png` writes an image of the main window a few seconds after launch,
        /// for checking the UI from scripts without Screen Recording permission.
        private func scheduleDebugSnapshot() {
            guard let path = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT"] else { return }
            Task {
                try? await Task.mmjSleep(for: .seconds(Double(ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_DELAY"] ?? "4") ?? 4))
                // MMJ_DEBUG_COUNT_CHOICE="key=kind,key=inherit": Displayed Count choices, timed (see debugChooseCount).
                for (index, choice) in (ProcessInfo.processInfo.environment["MMJ_DEBUG_COUNT_CHOICE"]?.split(separator: ",") ?? []).enumerated() {
                    let parts = choice.split(separator: "=").map(String.init)
                    guard parts.count == 2 else { continue }
                    await windowController?.debugChooseCount(key: parts[0], kind: parts[1], full: index == 0)
                }
                if let key = ProcessInfo.processInfo.environment["MMJ_DEBUG_DUPLICATE"] {
                    windowController?.debugDuplicateSidebar(key)
                    try? await Task.mmjSleep(for: .milliseconds(500))
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_TINTS"] != nil {
                    NSLog("MMJ selected tints: \(windowController?.debugListSelectedTints ?? "-")")
                }
                // MMJ_DEBUG_ABOUT=<png>: About MailMateJ opened and its panel captured.
                if let path = ProcessInfo.processInfo.environment["MMJ_DEBUG_ABOUT"] {
                    (NSApp.delegate as? AppDelegate)?.showAbout(nil)
                    try? await Task.mmjSleep(for: .seconds(1))
                    let mainWindow = windowController?.window
                    if let panel = NSApp.windows.first(where: { $0.isVisible && $0 !== mainWindow && $0.title.isEmpty && $0.frame.width < 600 }) {
                        let capture = Process()
                        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        capture.arguments = ["-x", "-o", "-l\(panel.windowNumber)", path]
                        try? capture.run()
                        capture.waitUntilExit()
                        NSLog("MMJ about: \(NSStringFromRect(panel.frame))")
                        // Its credits scrolled to the end, captured to <png>-end.png.
                        @MainActor func textView(in view: NSView) -> NSTextView? {
                            if let tv = view as? NSTextView { return tv }
                            for sub in view.subviews {
                                if let found = textView(in: sub) { return found }
                            }
                            return nil
                        }
                        if let credits = panel.contentView.flatMap(textView(in:)) {
                            credits.scrollToEndOfDocument(nil)
                            try? await Task.mmjSleep(for: .milliseconds(400))
                            let end = Process()
                            end.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                            end.arguments = ["-x", "-o", "-l\(panel.windowNumber)", path.replacingOccurrences(of: ".png", with: "-end.png")]
                            try? end.run()
                            end.waitUntilExit()
                        }
                    } else {
                        NSLog("MMJ about: no panel")
                    }
                }
                // MMJ_DEBUG_INACTIVE=<png>: once the app is brought to the front (open it from a shell) and then
                // leaves it, the main window captured active, inactive, and after a sidebar refresh (as a sync
                // tick does), with the sidebar names' colors logged.
                if let path = ProcessInfo.processInfo.environment["MMJ_DEBUG_INACTIVE"], let main = windowController?.window {
                    @MainActor func step(_ name: String) {
                        main.display()
                        NSLog("MMJ inactive \(name): \(windowController?.debugSidebarTitleColors ?? "")")
                        let capture = Process()
                        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        capture.arguments = ["-x", "-o", "-l\(main.windowNumber)", path.replacingOccurrences(of: ".png", with: "-\(name).png")]
                        try? capture.run()
                        capture.waitUntilExit()
                    }
                    windowController?.debugScrollSidebarToTop()
                    // MMJ_DEBUG_INACTIVE_FOCUS=list: the keyboard in the message list rather than the sidebar.
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_INACTIVE_FOCUS"] == "list" { windowController?.debugFocusList() }
                    NSLog("MMJ inactive: waiting for focus")
                    var waited = 0
                    while !NSApp.isActive && waited < 300 { try? await Task.mmjSleep(for: .milliseconds(100)); waited += 1 }
                    main.makeKeyAndOrderFront(nil)
                    try? await Task.mmjSleep(for: .seconds(1))
                    step("active")
                    NSLog("MMJ inactive: waiting to lose focus")
                    waited = 0
                    while NSApp.isActive && waited < 300 { try? await Task.mmjSleep(for: .milliseconds(100)); waited += 1 }
                    try? await Task.mmjSleep(for: .milliseconds(400))
                    step("inactive")
                    windowController?.debugRefreshSidebarStatuses()
                    try? await Task.mmjSleep(for: .milliseconds(500))
                    step("refreshed")
                }
                // MMJ_DEBUG_RENAME="<key>|<name>[|rebuild]": renames as typed while the rows refresh.
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_RENAME"]?.split(separator: "|").map(String.init),
                    spec.count >= 2
                {
                    windowController?.debugRenameSidebar(spec[0], to: spec[1], rebuild: spec.count > 2)
                    try? await Task.mmjSleep(for: .milliseconds(500))
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_PROGRESS"] != nil {
                    windowController?.debugShowProgress()
                    try? await Task.mmjSleep(for: .milliseconds(700))
                }
                if let column = ProcessInfo.processInfo.environment["MMJ_DEBUG_SORT"] {
                    windowController?.debugSort(column: column)  // as a click on its header
                    try? await Task.mmjSleep(for: .seconds(1))
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_EMPTY"] {
                    // "<sidebar keys>[|erase|read]": logs their Mark All Read and Empty items; erase or read
                    // does that one as its menu item does.
                    let parts = spec.split(separator: "|").map(String.init)
                    for key in parts[0].split(separator: ",").map(String.init) {
                        windowController?.debugEmpty(key: key, choose: parts.count > 1 ? parts[1] : nil)
                    }
                    try? await Task.mmjSleep(for: .seconds(4))
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_REDIRECT"] {
                    // "<account id>|<subject>|<address>": redirects that message there, as a rule's Redirect does.
                    let parts = spec.split(separator: "|").map(String.init)
                    let model: AppModel = AppModel.shared
                    if let messageId = ((try? model.store.messageIDs(scope: .account(parts[0]))) ?? []).first(where: { (try? model.store.detail(id: $0))?.subject == parts[1] }),
                        let detail = try? model.store.detail(id: messageId),
                        let identity = (try? model.store.identities())?.first(where: { $0.accountId == parts[0] })
                    {
                        do {
                            try await model.coordinatorForDebug.redirect(
                                accountId: parts[0], remoteId: detail.remoteId, to: [parts[2]], identityId: identity.remoteId,
                                mailFrom: identity.envelopeEmail ?? identity.email)
                            NSLog("MMJ redirect: sent “\(parts[1])” to \(parts[2]) from \(identity.envelopeEmail ?? identity.email)")
                        } catch {
                            NSLog("MMJ redirect: \(error)")
                        }
                    } else {
                        NSLog("MMJ redirect: no message “\(parts[1])”")
                    }
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_FLAGS"] {
                    // "<account id>|<subject>|<step>,…" on the account's message with that subject: answer,
                    // unanswer, forward, unforward (as replying or forwarding marks it), ext+answered,
                    // ext-answered, ext+forwarded, ext-forwarded (the IMAP flag set elsewhere, not here),
                    // check (the flag check), scratch (a first flag check again), read (toggled in Gmail
                    // through its API, twice), report, wait=<seconds>.
                    let parts = spec.split(separator: "|").map(String.init)
                    let id = parts[0], model: AppModel = AppModel.shared
                    guard let messageId = ((try? model.store.messageIDs(scope: .account(id))) ?? []).first(where: { (try? model.store.detail(id: $0))?.subject == parts[1] }),
                        let ref = (try? model.store.refs(ids: [messageId]))?.first
                    else { return NSLog("MMJ flags: no message “\(parts[1])”") }
                    for step in parts[2].split(separator: ",").map(String.init) {
                        let started = MonotonicClock.now
                        defer { NSLog("MMJ flags step \(step) took \(started.duration(to: .now))") }
                        do {
                            switch step {
                            case "answer", "unanswer", "forward", "unforward":
                                let keyword = step.hasSuffix("answer") ? "$answered" : "$forwarded", on = !step.hasPrefix("un")
                                try model.store.setKeyword(keyword, on, messageIds: [messageId])
                                try await model.coordinatorForDebug.update(
                                    accountId: id, remoteIds: [ref.remoteId], patch: ["keywords/\(keyword)": on ? .bool(true) : .null])
                            case let ext where ext.hasPrefix("ext"):
                                let flag = ext.hasSuffix("answered") ? "\\Answered" : "$Forwarded"
                                try await model.coordinatorForDebug.debugGmailStoreFlag(accountId: id, remoteId: ref.remoteId, flag: flag, add: ext.hasPrefix("ext+"))
                            case "check", "scratch":
                                try await model.coordinatorForDebug.debugGmailFlags(accountId: id, fromScratch: step == "scratch")
                            case "read":
                                await model.debugRemoteReadChange(accountId: id, subject: parts[1])
                            case "imapflags":  // all of them, as Gmail's IMAP has them
                                NSLog("MMJ flags \(ref.remoteId) in IMAP: \(try await model.coordinatorForDebug.debugGmailIMAPFlags(accountId: id, remoteId: ref.remoteId).map { $0.sorted() })")
                            case "report":
                                NSLog("MMJ flags \(ref.remoteId): \((try? model.store.keywords(messageId: messageId))?.sorted() ?? [])")
                            case let wait where wait.hasPrefix("wait="):
                                try? await Task.mmjSleep(for: .seconds(Double(wait.dropFirst(5)) ?? 1))
                            default: NSLog("MMJ flags: no step \(step)")
                            }
                        } catch {
                            NSLog("MMJ flags \(step): \(error)")
                        }
                    }
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_COMPOSE"] {
                    // "<account id>|<step>,…", as the compose window does: identities (logs them), draft (saves a
                    // test draft to the account's own address, replacing the last), load (reopens it), discard,
                    // reply (reply headers for the Inbox's newest message), send (sends the test message to the
                    // account's own address), expire / age (the files uploaded so far gone from the server, or
                    // uploaded two hours ago), wait=<seconds>.
                    let parts = spec.split(separator: "|").map(String.init)
                    let id = parts[0]
                    let model: AppModel = AppModel.shared
                    var last: AppModel.DraftRef?
                    func test(_ round: Int) -> (OutgoingMessage, String)? {
                        guard let identity = (try? model.store.identities())?.first(where: { $0.accountId == id }) else { return nil }
                        var message = OutgoingMessage(
                            identityId: identity.remoteId, from: EmailAddress(name: identity.name, email: identity.email),
                            to: [EmailAddress(name: "Tëst Sëlf", email: identity.email)], cc: [], bcc: [],
                            subject: "MailMateJ test \(round) — café ✓", text: "Hello **there**, round \(round).\n\n![](cid:dot1)\n")
                        message.html = "<p>Hello <strong>there</strong>, round \(round).</p><p><img src=\"cid:dot1\"></p>"
                        message.draftFormat = "markdown"
                        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!
                        message.files = [
                            OutgoingFile(name: "dot.png", type: "image/png", data: png, cid: "dot1"),
                            OutgoingFile(name: "Résumé ✓.txt", type: "text/plain", data: Data("attached text\n".utf8)),
                        ]
                        return (message, identity.email)
                    }
                    var round = 0
                    for step in parts[1].split(separator: ",").map(String.init) {
                        do {
                            switch step {
                            case "drafts":  // as Gmail lists them
                                NSLog("MMJ compose drafts in Gmail: \(try await model.coordinatorForDebug.debugGmailDrafts(accountId: id))")
                            case "identities":
                                NSLog("MMJ compose identities: \(((try? model.store.identities()) ?? []).filter { $0.accountId == id }.map { "\($0.name) <\($0.email)> \($0.remoteId)" })")
                            case "draft":
                                round += 1
                                guard let (message, _) = test(round) else { NSLog("MMJ compose: no identity"); continue }
                                let ref = try await model.saveDraft(message, accountId: id, replacing: last.map { [$0] } ?? [])
                                NSLog("MMJ compose draft \(round): saved \(ref.remoteId), replacing \(last?.remoteId ?? "-")")
                                last = ref
                            case "load":
                                guard let last else { continue }
                                let draft = try await model.coordinatorForDebug.loadDraft(accountId: id, remoteId: last.remoteId)
                                NSLog("MMJ compose load: from=\(draft.from ?? "-") to=\(draft.to.map { "\($0.name ?? "") <\($0.email ?? "")>" }) subject=\(draft.subject) markdown=\(draft.isMarkdown) text=\(draft.text.debugDescription) attachments=\(draft.attachments.map { "\($0.name ?? "-") \($0.type) cid=\($0.cid ?? "-")" })")
                            case let discard where discard.hasPrefix("discard="):  // a draft by its message id
                                model.discardDrafts([AppModel.DraftRef(accountId: id, remoteId: String(discard.dropFirst(8)))])
                                NSLog("MMJ compose discard: \(discard.dropFirst(8))")
                            case "discard":
                                if let last { model.discardDrafts([last]) }
                                NSLog("MMJ compose discard: \(last?.remoteId ?? "-")")
                                last = nil
                            case "reply":
                                guard let inbox = try model.store.mailbox(accountId: id, role: "inbox"),
                                    let newest = try model.store.messageIDs(scope: .mailbox(inbox.id)).first,
                                    let ref = try model.store.refs(ids: [newest]).first
                                else { continue }
                                let headers = try await model.coordinatorForDebug.replyHeaders(accountId: id, remoteId: ref.remoteId)
                                NSLog("MMJ compose reply headers: inReplyTo=\(headers.inReplyTo) references=\(headers.references)")
                            case "replydraft":  // a draft replying to the Inbox's newest message (Gmail should thread it there)
                                guard let inbox = try model.store.mailbox(accountId: id, role: "inbox"),
                                    let newest = try model.store.messageIDs(scope: .mailbox(inbox.id)).first,
                                    let ref = try model.store.refs(ids: [newest]).first, let detail = try model.store.detail(id: newest),
                                    var (message, _) = test(0)
                                else { continue }
                                (message.inReplyTo, message.references) = try await model.coordinatorForDebug.replyHeaders(accountId: id, remoteId: ref.remoteId)
                                message.subject = Compose.replySubject(detail.subject)
                                let saved = try await model.saveDraft(message, accountId: id, replacing: [])
                                last = saved
                                NSLog("MMJ compose reply draft: saved \(saved.remoteId) replying to \(ref.remoteId) “\(detail.subject)”")
                            case "send":
                                round += 1
                                guard let (message, _) = test(round) else { continue }
                                let before = await model.coordinatorForDebug.debugUploadCount(accountId: id)
                                do {
                                    try await model.send(message, accountId: id, original: nil)
                                    NSLog("MMJ compose send: sent")
                                } catch {
                                    NSLog("MMJ compose send failed: \(AppModel.describe(error))")
                                }
                                let uploaded = await model.coordinatorForDebug.debugUploadCount(accountId: id) - before
                                NSLog("MMJ compose send: \(uploaded) file(s) uploaded for it")
                            case "expire", "age":
                                await model.coordinatorForDebug.debugExpireUploads(accountId: id, aged: step == "age")
                                NSLog("MMJ compose: uploads \(step == "age" ? "aged two hours" : "gone from the server")")
                            case let wait where wait.hasPrefix("wait="):
                                try? await Task.mmjSleep(for: .seconds(Double(wait.dropFirst(5)) ?? 1))
                            default: NSLog("MMJ compose: no step \(step)")
                            }
                        } catch {
                            NSLog("MMJ compose \(step): \(error)")
                        }
                    }
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_SIGNATURE_COMPOSE"] {
                    // "<new|reply|forward>|<message id, or the account's for new>|<step>,…": a compose window, then
                    // text (logged with the signature in ⟦ ⟧), menu (the Signature menu, logged), choose=<item>,
                    // to=<address>, subject=<text>, selectall, caret=<n> (n characters into the signature),
                    // type=<text> (as typed; ⌫: Delete, ⌘Z: Undo), sheet (the sheet's texts and buttons, logged and captured
                    // as <MMJ_SNAPSHOT>-c<n>-sheet.png), answer=<button>+… (clicked on the sheet), snap (the window,
                    // as <MMJ_SNAPSHOT>-c<n>.png), send, wait=<seconds>.
                    let parts = spec.split(separator: "|").map(String.init)
                    let kind: ComposeKind = parts[0] == "reply" ? .reply : parts[0] == "forward" ? .forward : .new
                    let id = Int64(parts[1]) ?? (try? AppModel.shared.store.messageIDs(scope: .account(parts[1])).first) ?? nil
                    AppModel.shared.compose(kind, messageId: id, window: nil)
                    try? await Task.mmjSleep(for: .seconds(2))
                    let compose = ComposeWindowController.debugNewest
                    var shot = 0
                    for step in parts[2].split(separator: ",").map(String.init) {
                        switch step {
                        case "text": NSLog("MMJ sigcompose text: \(compose?.debugSignatureText ?? "-")")
                        case "menu": NSLog("MMJ sigcompose menu: \(compose?.debugSignatureMenu.joined(separator: " | ") ?? "-")")
                        case "selectall": compose?.debugSelectAll()
                        case let choose where choose.hasPrefix("choose="): compose?.debugChooseSignatureMenu(String(choose.dropFirst(7)))
                        case let to where to.hasPrefix("to="): compose?.debugSetTo(String(to.dropFirst(3)))
                        case let subject where subject.hasPrefix("subject="): compose?.debugSetSubject(String(subject.dropFirst(8)))
                        case let caret where caret.hasPrefix("caret="): compose?.debugCaretInSignature(Int(caret.dropFirst(6)) ?? 0)
                        case let typed where typed.hasPrefix("type="): compose?.debugType(String(typed.dropFirst(5)))
                        case let answer where answer.hasPrefix("answer="):
                            compose?.debugAnswerSheet(answer.dropFirst(7).split(separator: "+").map(String.init))
                        case "sheet":
                            shot += 1
                            NSLog("MMJ sigcompose sheet: \(compose?.debugSheet ?? "-")")
                            if let number = compose?.window?.attachedSheet?.windowNumber {
                                let capture = Process()
                                capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                                capture.arguments = ["-x", "-o", "-l\(number)", path.replacingOccurrences(of: ".png", with: "-c\(shot)-sheet.png")]
                                try? capture.run()
                                capture.waitUntilExit()
                            }
                        case "snap":
                            shot += 1
                            writeSnapshot(of: compose?.window, to: path.replacingOccurrences(of: ".png", with: "-c\(shot).png"))
                        case "send": compose?.sendMessage(nil)
                        case let kind where kind.hasPrefix("paste="): compose?.debugPaste(String(kind.dropFirst(6)))
                        case "markdown", "plain": compose?.debugFormat(markdown: step == "markdown")
                        case let wait where wait.hasPrefix("wait="): try? await Task.mmjSleep(for: .seconds(Double(wait.dropFirst(5)) ?? 1))
                        default: NSLog("MMJ sigcompose: no step \(step)")
                        }
                        try? await Task.mmjSleep(for: .milliseconds(300))
                    }
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_OFFLINE"] {
                    // "<account id>|<step>,…": offline (Take Offline), select (its row), drop (Google drops its
                    // sign-in quietly), takeonline (Take Online), fetch (its first message), expire (Google refuses its sign-in),
                    // online (Take Online, as after Google's page), flag (toggles the flag of its Inbox's
                    // first message), report (how it stands, its menus), snap (the main window, captured
                    // as <MMJ_SNAPSHOT>-<n>.png), wait=<seconds>.
                    let parts = spec.split(separator: "|").map(String.init)
                    let id = parts[0]
                    let model: AppModel = AppModel.shared
                    let inbox = (try? model.store.mailbox(accountId: id, role: "inbox")).flatMap { $0 }.map { "mailbox.\(id).\($0.remoteId)" } ?? ""
                    var shot = 0
                    for step in parts[1].split(separator: ",").map(String.init) {
                        switch step {
                        case "offline": model.takeOffline(accountId: id)
                        case "drop": AppModel.debugExpiredSignIn = id  // Google drops its sign-in, nothing told
                        case "takeonline":  // as Take Online does
                            do {
                                try await model.takeOnline(accountId: id)
                                NSLog("MMJ offline take online: done")
                            } catch {
                                NSLog("MMJ offline take online: \(error)")
                            }
                        case "fetch": await model.debugFetch(accountId: id)
                        case "select":  // the account's row, the sidebar focused (the accent selection)
                            windowController?.debugSelectSidebar(key: "account.\(id)")
                            windowController?.debugFocusSidebar()
                        case "expire": await model.debugRestartSignIn(accountId: id, expired: true)
                        case "online": await model.debugRestartSignIn(accountId: id, expired: false)
                        case "flag":
                            windowController?.debugSelectSidebar(key: inbox)
                            try? await Task.mmjSleep(for: .seconds(2))
                            windowController?.debugSelectNextMessage()
                            try? await Task.mmjSleep(for: .seconds(1))
                            windowController?.debugPerform("flag")
                        case "report":
                            let status = model.statuses[id]
                            NSLog("MMJ offline: offline=\(model.isOffline(accountId: id)) needsSignIn=\(model.needsSignIn(accountId: id)) queued=\(status?.queuedChanges ?? -1) phase=\(status.map { "\($0.phase)" } ?? "-") reason=\(model.offlineReason(accountId: id)?.replacingOccurrences(of: "\n", with: " / ") ?? "-") warning=\(model.syncWarning(accountId: id)?.split(separator: "\n").first ?? "-")")
                            NSLog("MMJ offline menu: \(windowController?.debugSidebarContextMenu(key: "account.\(id)").suffix(3).joined(separator: " | ") ?? "")")
                            NSLog("MMJ offline inbox menu: \(windowController?.debugSidebarContextMenu(key: inbox).suffix(3).joined(separator: " | ") ?? "")")
                        case "snap":
                            shot += 1
                            if let number = windowController?.window?.windowNumber {
                                let capture = Process()
                                capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                                capture.arguments = ["-x", "-o", "-l\(number)", path.replacingOccurrences(of: ".png", with: "-\(shot).png")]
                                try? capture.run()
                                capture.waitUntilExit()
                            }
                        case let wait where wait.hasPrefix("wait="):
                            try? await Task.mmjSleep(for: .seconds(Double(wait.dropFirst(5)) ?? 1))
                        default: NSLog("MMJ offline: no step \(step)")
                        }
                    }
                }
                if let keys = ProcessInfo.processInfo.environment["MMJ_DEBUG_SIDEBAR_MENU"] {
                    for key in keys.split(separator: ",").map(String.init) {  // logs each mailbox's context menu
                        NSLog("MMJ sidebar menu \(key): \(windowController?.debugSidebarContextMenu(key: key).joined(separator: " | ") ?? "")")
                    }
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_BADGES"] != nil {
                    NSLog("MMJ badges: \(windowController?.debugSidebarBadges ?? "")")
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_SIDEBAR_MOVE"] {
                    windowController?.debugMoveSidebar(spec)
                    try? await Task.mmjSleep(for: .milliseconds(500))
                }
                if let key = ProcessInfo.processInfo.environment["MMJ_DEBUG_COLOR_MENU"] {
                    windowController?.debugCaptureColorMenu(key: key, path: path.replacingOccurrences(of: ".png", with: "-colors.png"))
                }
                if let key = ProcessInfo.processInfo.environment["MMJ_DEBUG_SYMBOL_MENU"] {
                    windowController?.debugSymbolMenu(key: key, path: path.replacingOccurrences(of: ".png", with: "-symbols.png"))
                }
                if let key = ProcessInfo.processInfo.environment["MMJ_DEBUG_NEW_SMART_IN"] {
                    windowController?.debugNewSmartMailbox(inside: key)  // as its New Smart Mailbox does
                    try? await Task.mmjSleep(for: .seconds(1))
                }
                if let key = ProcessInfo.processInfo.environment["MMJ_DEBUG_SELECT"] {
                    windowController?.debugSelectSidebar(key: key)  // e.g. account.dev-carol
                    try? await Task.mmjSleep(for: .seconds(1))
                }
                // MMJ_DEBUG_COLUMNS="@unified.sent;To;@unified.inbox;…": selects a mailbox (@key) or runs a
                // header menu item, logging the shown columns and the menu after each step.
                for step in ProcessInfo.processInfo.environment["MMJ_DEBUG_COLUMNS"]?.split(separator: ";") ?? [] {
                    var menu: [String] = []
                    if step.hasPrefix("@") {
                        windowController?.debugSelectSidebar(key: String(step.dropFirst()))
                        try? await Task.mmjSleep(for: .milliseconds(500))
                        menu = windowController?.debugHeaderMenu(run: nil) ?? []
                    } else {
                        menu = windowController?.debugHeaderMenu(run: String(step)) ?? []
                    }
                    NSLog("MMJ columns after \(step): \(windowController?.debugColumns ?? "")")
                    NSLog("MMJ column menu: \(menu.joined(separator: " | "))")
                }
                if let id = Int64(ProcessInfo.processInfo.environment["MMJ_DEBUG_DELETE_SMART"] ?? "") {
                    try? await Task.mmjSleep(for: .seconds(1))
                    AppModel.shared.deleteSmartMailbox(id: id)  // as Delete Mailbox does
                    try? await Task.mmjSleep(for: .seconds(1))
                }
                NSLog("MMJ inbox badge before: \(windowController?.debugInboxBadge ?? -1)")
                if let steps = Int(ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_STEPS"] ?? "") {
                    for _ in 0..<steps {
                        windowController?.debugSelectNextMessage()
                        try? await Task.mmjSleep(for: .milliseconds(400))
                    }
                }
                if let row = Int(ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_SELECT_ROW"] ?? "") {
                    windowController?.debugSelectRow(row)
                    try? await Task.mmjSleep(for: .milliseconds(400))
                }
                // MMJ_SNAPSHOT_ROUNDTRIP=<sidebar key>: switch to that mailbox and back before the snapshot.
                if let row = Int(ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_CORR_ROW"] ?? "") {
                    try? await Task.mmjSleep(for: .milliseconds(600))
                    windowController?.debugSelectCorrespondence(row: row)
                    try? await Task.mmjSleep(for: .milliseconds(600))
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_CORR_DESELECT"] != nil {  // as a click on its blank area
                    windowController?.debugDeselectCorrespondence()
                    try? await Task.mmjSleep(for: .milliseconds(600))
                }
                // MMJ_DEBUG_SELECT_SUBJECT="<subject>|<subject>…": selects each in turn, logging its attachment rows.
                // With MMJ_DEBUG_BADGES, the badges too: 80 ms after (an unread one just marked read) and once settled.
                let badges = ProcessInfo.processInfo.environment["MMJ_DEBUG_BADGES"] != nil
                for subject in ProcessInfo.processInfo.environment["MMJ_DEBUG_SELECT_SUBJECT"]?.split(separator: "|") ?? [] {
                    windowController?.debugSelect(subject: String(subject))
                    if badges {
                        try? await Task.mmjSleep(for: .milliseconds(80))
                        NSLog("MMJ badges after 80 ms: \(windowController?.debugSidebarBadges ?? "")")
                    }
                    try? await Task.mmjSleep(for: .seconds(2))
                    NSLog("MMJ attachment rows: \(windowController?.debugAttachmentRows ?? [])")
                    if badges { NSLog("MMJ badges settled: \(windowController?.debugSidebarBadges ?? "")") }
                }
                if let seconds = Int(ProcessInfo.processInfo.environment["MMJ_DEBUG_CORR_WATCH"] ?? "") {
                    // The Correspondence pane's rows every second, to see it follow new mail.
                    for _ in 0..<seconds {
                        NSLog("MMJ correspondence: \(windowController?.debugCorrespondenceThreads ?? "-")")
                        try? await Task.mmjSleep(for: .seconds(1))
                    }
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_ATTACHMENT_TIMING"] != nil {
                    await windowController?.debugTimeAttachment()  // the message MMJ_DEBUG_SELECT_SUBJECT selected
                }
                // MMJ_DEBUG_ATTACHMENT_KEYS="click:1,down,up,space,return": clicks an attachment's row in the
                // message shown, or presses ↓ ↑ Space Return in the attachments, logging the rows after each.
                for step in ProcessInfo.processInfo.environment["MMJ_DEBUG_ATTACHMENT_KEYS"]?.split(separator: ",") ?? [] {
                    let keys: [Substring: UInt16] = ["down": 125, "up": 126, "space": 49, "return": 36]
                    if step.hasPrefix("click:"), let index = Int(step.dropFirst(6)) {
                        windowController?.debugAttachment(click: index)
                    } else if let key = keys[step] {
                        windowController?.debugAttachment(click: nil, key: key)
                    }
                    try? await Task.mmjSleep(for: .milliseconds(300))
                    NSLog("MMJ attachments after \(step): \(windowController?.debugAttachmentRows ?? [])")
                }
                if let path = ProcessInfo.processInfo.environment["MMJ_DEBUG_SWATCHES"] {
                    // The Color menu's swatches at 1x on the dark menu background, side by side.
                    let images = [
                        MailboxColors.swatch { .controlAccentColor }, MailboxColors.swatch { .labelColor },
                        MailboxColors.multicolorSwatch, MailboxColors.customSwatch, MailboxColors.swatch { .systemRed },
                        MailboxColors.swatch { .systemGreen },
                    ]
                    let rep = NSBitmapImageRep(
                        bitmapDataPlanes: nil, pixelsWide: 20 * images.count, pixelsHigh: 17, bitsPerSample: 8, samplesPerPixel: 4,
                        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
                    NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
                        NSGraphicsContext.saveGraphicsState()
                        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                        NSColor(srgbRed: 0.21, green: 0.23, blue: 0.24, alpha: 1).setFill()
                        NSRect(x: 0, y: 0, width: 20 * images.count, height: 17).fill()
                        for (i, image) in images.enumerated() { image.draw(at: NSPoint(x: i * 20 + 2, y: 2), from: .zero, operation: .sourceOver, fraction: 1) }
                        NSGraphicsContext.restoreGraphicsState()
                    }
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                }
                if let role = ProcessInfo.processInfo.environment["MMJ_DEBUG_COPY_ROW0"] {
                    windowController?.debugCopy(row: 0, role: role)  // the first row's message into that mailbox too
                    try? await Task.mmjSleep(for: .seconds(3))
                    NSLog("MMJ source: \(windowController?.debugSource(row: 0) ?? "-")")
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_MAILBOX_MENUBAR"] != nil,
                    let menu = NSApp.mainMenu?.item(withTitle: "Mailbox")?.submenu
                {
                    menu.delegate?.menuNeedsUpdate?(menu)  // as opening it does
                    // Validated by the main window, as when it's key (a snapshot run's window isn't).
                    for item in menu.items {
                        if let action = item.action, let controller = windowController, controller.responds(to: action) {
                            item.isEnabled = controller.validateMenuItem(item)
                        }
                    }
                    NSLog("MMJ Mailbox menu: \(menu.items.map { $0.isSeparatorItem ? "—" : $0.title + ($0.isEnabled && ($0.action != nil || $0.submenu != nil) ? "" : " (off)") })")
                }
                if let path = ProcessInfo.processInfo.environment["MMJ_DEBUG_MENU_ICONS"] {
                    // The mailbox menu's first items (icon and title) drawn to `path`, with Inbox given a red
                    // star for the run (then put back).
                    MailboxSymbols.set("star", for: "unified.inbox")
                    MailboxColors.set(.system("red"), for: "unified.inbox")
                    let menu = MailboxMenu().build(roots: SidebarViewController.currentTree(model: AppModel.shared), selection: "")
                    menu.delegate?.menuNeedsUpdate?(menu)
                    let items = menu.items.filter { $0.image != nil }.prefix(8)
                    let image = NSImage(size: NSSize(width: 220, height: CGFloat(items.count) * 22), flipped: true) { _ in
                        NSColor.windowBackgroundColor.setFill()
                        NSRect(x: 0, y: 0, width: 220, height: CGFloat(items.count) * 22).fill()
                        for (i, item) in items.enumerated() {
                            item.image?.draw(in: NSRect(x: 6, y: CGFloat(i) * 22 + 3, width: item.image!.size.width, height: item.image!.size.height))
                            (item.title as NSString).draw(at: NSPoint(x: 32, y: CGFloat(i) * 22 + 3),
                                                          withAttributes: [.font: NSFont.menuFont(ofSize: 13), .foregroundColor: NSColor.labelColor])
                        }
                        return true
                    }
                    if let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: path))
                    }
                    MailboxSymbols.set(nil, for: "unified.inbox")
                    var colors = UserDefaults.standard.dictionary(forKey: "MailboxColors") ?? [:]
                    colors["unified.inbox"] = nil
                    UserDefaults.standard.set(colors, forKey: "MailboxColors")
                }
                if let steps = ProcessInfo.processInfo.environment["MMJ_DEBUG_SEARCH"] {
                    // Searches, ";"-separated ("" clears), logging the list after each.
                    for text in steps.split(separator: ";", omittingEmptySubsequences: false) {
                        windowController?.debugSearch(String(text))
                        try? await Task.mmjSleep(for: .seconds(2))
                        NSLog("MMJ search \"\(text)\": \(windowController?.debugListState ?? "-")")
                        if let path = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT"], let window = windowController?.window {
                            let capture = Process()
                            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                            let name = text.filter { $0.isLetter || $0.isNumber }
                            // With a sheet up, the sheet's own window (it's a separate window on screen).
                            let number = window.attachedSheet?.windowNumber ?? window.windowNumber
                            capture.arguments = ["-x", "-o", "-l\(number)", path.replacingOccurrences(of: ".png", with: "-\(name).png")]
                            try? capture.run()
                            capture.waitUntilExit()
                        }
                    }
                }
                // MMJ_DEBUG_GOTO_TIMING=<times>: Go to Mailbox (after any MMJ_DEBUG_SEARCH), timed until the
                // picker is up, with its footer then and once the count has had time; ↓ once each time.
                if let times = Int(ProcessInfo.processInfo.environment["MMJ_DEBUG_GOTO_TIMING"] ?? ""), let controller = windowController {
                    for round in 1...times {
                        let start = Date()
                        controller.goToMailbox(nil)
                        let ms = Int(Date().timeIntervalSince(start) * 1000)
                        NSLog("MMJ goto \(round): picker up in \(ms) ms, footer \(MailboxPicker.debugFooter)")
                        try? await Task.mmjSleep(for: .milliseconds(400))
                        NSLog("MMJ goto \(round): footer after 0.4 s \(MailboxPicker.debugFooter)")
                        MailboxPicker.debugStep(1)
                        try? await Task.mmjSleep(for: .milliseconds(400))
                        NSLog("MMJ goto \(round): ↓ footer \(MailboxPicker.debugFooter)")
                        MailboxPicker.debugClose()
                        try? await Task.mmjSleep(for: .milliseconds(300))
                    }
                }
                if let steps = ProcessInfo.processInfo.environment["MMJ_DEBUG_RESULT"] {
                    // "thread", "people", "cancel", comma-separated: as the toolbar buttons and Cancel do.
                    NSLog("MMJ result before: \(windowController?.debugListState ?? "-")")
                    for step in steps.split(separator: ",") {
                        windowController?.debugResult(String(step))
                        try? await Task.mmjSleep(for: .seconds(2))
                        NSLog("MMJ result \(step): \(windowController?.debugListState ?? "-")")
                        if let path = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT"], let number = windowController?.window?.windowNumber {
                            let capture = Process()
                            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                            capture.arguments = ["-x", "-o", "-l\(number)", path.replacingOccurrences(of: ".png", with: "-\(step).png")]
                            try? capture.run()
                            capture.waitUntilExit()
                        }
                    }
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_CONTEXT_MENU"] {
                    // "row" or "row:Item title": logs the row's context menu, then runs that item.
                    let parts = spec.split(separator: ":", maxSplits: 1).map(String.init)
                    let items = windowController?.debugContextMenu(row: Int(parts[0]) ?? 0, run: parts.count > 1 ? parts[1] : nil)
                    NSLog("MMJ context menu: \(items ?? [])")
                    try? await Task.mmjSleep(for: .seconds(3))
                    NSLog("MMJ source after: \(windowController?.debugSource(row: 0) ?? "-")")
                }
                if let text = ProcessInfo.processInfo.environment["MMJ_DEBUG_HOVER_LINK"] {
                    await windowController?.debugHoverLink(containing: text)
                    try? await Task.mmjSleep(for: .milliseconds(500))
                }
                if let steps = ProcessInfo.processInfo.environment["MMJ_DEBUG_UPDATE_STEPS"] {
                    // Check for Update driven as a user would ("check,wait=<s>,press=<button>,…"), the update
                    // window's text logged after each step and captured as <MMJ_SNAPSHOT>-u<n>.png.
                    for (index, step) in steps.split(separator: ",").map(String.init).enumerated() {
                        if step == "check" {
                            SoftwareUpdater.shared.check(userInitiated: true)
                        } else if step.hasPrefix("wait=") {
                            try? await Task.mmjSleep(for: .seconds(Double(step.dropFirst(5)) ?? 1))
                        } else if step.hasPrefix("press=") {
                            SoftwareUpdater.shared.debugWindow?.debugPress(String(step.dropFirst(6)))
                        }
                        try? await Task.mmjSleep(for: .milliseconds(700))
                        let window = SoftwareUpdater.shared.debugWindow
                        NSLog("MMJ update \(step): \(window?.debugText ?? "no window")")
                        if let number = window?.window?.windowNumber, let path = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT"] {
                            let capture = Process()
                            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                            capture.arguments = ["-x", "-o", "-l\(number)", path.replacingOccurrences(of: ".png", with: "-u\(index).png")]
                            try? capture.run()
                            capture.waitUntilExit()
                        }
                    }
                }
                if let file = ProcessInfo.processInfo.environment["MMJ_RENDER_HTML_FILE"],
                    let html = try? String(contentsOfFile: file, encoding: .utf8)
                {
                    windowController?.debugRender(html: html)
                    try? await Task.mmjSleep(for: .seconds(2))
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_LAYOUT"] != nil {
                    try? await Task.mmjSleep(for: .seconds(1))
                    NSLog("MMJ message layout: \(windowController?.debugMessageLayout ?? "-")")
                }
                if ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_LOAD_REMOTE"] != nil {
                    try? await Task.mmjSleep(for: .seconds(1))
                    windowController?.debugLoadRemote()
                    try? await Task.mmjSleep(for: .seconds(3))
                }
                if let points = Double(ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_SCROLL_MESSAGE"] ?? "") {
                    windowController?.debugScrollMessage(by: points)
                    try? await Task.mmjSleep(for: .seconds(1))
                }
                // MMJ_SNAPSHOT_SCROLL=<points>[,<points>…]: scroll the list by each in turn, as the wheel would
                // (h<points>: the window that much taller, or shorter, at its bottom edge, as dragging it would;
                // s<points>: the sidebar scrolled instead; last: the sidebar's last row clicked; p<fraction>: the
                // progress bar filled that much, p alone emptied).
                for step in (ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_SCROLL"] ?? "").split(separator: ",") {
                    if step.hasPrefix("h"), let points = Double(step.dropFirst()), let window = windowController?.window {
                        var frame = window.frame
                        frame.origin.y -= points
                        frame.size.height += points
                        window.setFrame(frame, display: true)
                    } else if step.hasPrefix("s"), let points = Double(step.dropFirst()) {
                        windowController?.debugScrollSidebar(by: points)
                    } else if step == "last" {
                        windowController?.debugSelectLastInSidebar()
                    } else if step.hasPrefix("p") {
                        windowController?.debugSidebarProgress(Double(step.dropFirst()))
                    } else if let points = Double(step) {
                        windowController?.debugScrollList(by: points)
                    }
                    try? await Task.mmjSleep(for: .milliseconds(400))
                }
                if let key = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_ROUNDTRIP"] {
                    writeSnapshot(of: windowController?.window, to: path.replacingOccurrences(of: ".png", with: "-before.png"))
                    windowController?.debugSelectSidebar(key: key)
                    // MMJ_SNAPSHOT_AWAY=<seconds>: stay there that long (e.g. for mail to arrive meanwhile).
                    try? await Task.mmjSleep(for: .seconds(Double(ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_AWAY"] ?? "1") ?? 1))
                    windowController?.debugSelectSidebar(key: "unified.inbox")
                    try? await Task.mmjSleep(for: .seconds(1))
                }
                // MMJ_SNAPSHOT_SETTLE=<seconds>: wait after the scripted actions (e.g. for mail to arrive).
                if let settle = Double(ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_SETTLE"] ?? "") {
                    try? await Task.mmjSleep(for: .seconds(settle))
                }
                if ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_FOCUS_SIDEBAR"] != nil {
                    windowController?.debugFocusSidebar()
                    try? await Task.mmjSleep(for: .seconds(1))
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_MENU"] != nil, let controller = windowController {
                    await controller.debugType("n")  // Brings the window forward with a message selected.
                    NSLog("MMJ menu: \(controller.debugMessageMenu())")
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_ROWS"] != nil { windowController?.debugRowFrames() }
                if let count = Int(ProcessInfo.processInfo.environment["MMJ_DEBUG_CORR_SELECTION"] ?? "") {
                    await windowController?.debugCheckCorrespondenceSelection(rows: count)
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_UNREAD_THREADS"] != nil {
                    NSLog("MMJ unread threads: \(windowController?.debugUnreadThreads.prefix(5) ?? [])")
                }
                if let mode = ProcessInfo.processInfo.environment["MMJ_DEBUG_HEADER"] {
                    windowController?.debugHeader(toggle: mode == "toggle")
                    try? await Task.mmjSleep(for: .seconds(1))
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_STACK"], let controller = windowController {
                    await debugStack(controller, rows: spec)
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_STACK_FIND"], let controller = windowController {
                    await debugStackFind(controller, rows: spec)
                }
                // MMJ_DEBUG_NESTED_UNREAD="<root id>,<leaf id>": a reply two levels down, unread (see debugNestedUnread).
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_NESTED_UNREAD"], let controller = windowController {
                    let ids = spec.split(separator: ",").compactMap { Int64($0) }
                    if ids.count == 2 {
                        // Drawn into an image (the window may be behind others, not redrawn on screen).
                        await controller.debugNestedUnread(root: ids[0], leaf: ids[1]) { suffix in
                            writeSnapshot(of: controller.window, to: path.replacingOccurrences(of: ".png", with: "-\(suffix).png"))
                        }
                    }
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_VIEWERS"] != nil {
                    await debugViewers()  // holds no viewer itself, to see a closed one let go
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_TAB_EXPANSION"] != nil {
                    await debugTabExpansion()
                }
                if let dir = ProcessInfo.processInfo.environment["MMJ_DEBUG_SIDEBAR_PIXELS"] {
                    await debugSidebarPixels(dir)
                }
                if let dir = ProcessInfo.processInfo.environment["MMJ_DEBUG_LIST_PIXELS"] {
                    await debugListPixels(dir)
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_TAB_SWITCH"] {
                    await debugTabSwitch(spec)
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_WINDOW_NEXT"] != nil, let controller = windowController {
                    await debugWindowNext(controller)
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_OPEN_MESSAGE"] != nil, let controller = windowController {
                    await debugOpenMessage(controller)
                }
                if let keys = ProcessInfo.processInfo.environment["MMJ_DEBUG_KEYS"] {
                    // Keys typed as a user would; "|filter" after a v or gl chooses in the mailbox picker.
                    for part in keys.split(separator: " ") {
                        if part == "|snap", let path = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT"] {
                            writeSnapshot(of: MailboxPicker.debugPanel, to: path.replacingOccurrences(of: ".png", with: "-picker.png"))
                            NSLog("MMJ picker rows: \(MailboxPicker.debugFirstRows) frame \(NSStringFromRect(MailboxPicker.debugPanel?.frame ?? .zero)) content \(NSStringFromRect(MailboxPicker.debugPanel?.contentLayoutRect ?? .zero))")
                            // As a click in the main window would: does the picker stay in front?
                            windowController?.window?.makeKeyAndOrderFront(nil)
                            try? await Task.mmjSleep(for: .milliseconds(300))
                            let panel = MailboxPicker.debugPanel
                            let order = NSApp.orderedWindows.map { $0 === panel ? "picker" : $0 === windowController?.window ? "main" : "other" }
                            NSLog("MMJ picker after main window front: visible=\(panel?.isVisible ?? false) level=\(panel?.level.rawValue ?? -1) order=\(order)")
                        } else if part == "|quit" {
                            NSLog("MMJ quit requested with \(AppModel.shared?.pendingWork ?? -1) changes under way")
                            NSApp.terminate(nil)  // as ⌘Q
                        } else if part.hasPrefix("|wait:"), let seconds = Double(part.dropFirst(6)) {
                            try? await Task.mmjSleep(for: .seconds(seconds))  // e.g. to take the server down meanwhile
                        } else if part.hasPrefix("|") {
                            // "|filter" chooses the first match; "|filter>Name" makes a submailbox Name inside it.
                            let spec = part.dropFirst().split(separator: ">", maxSplits: 1).map(String.init)
                            MailboxPicker.debugChoose(  // "+" stands for a space in the filter
                                filter: spec[0].replacingOccurrences(of: "+", with: " "), create: spec.count > 1 ? spec[1] : nil)
                            try? await Task.mmjSleep(for: .seconds(1))
                        } else {
                            await windowController?.debugType(String(part))
                        }
                        try? await Task.mmjSleep(for: .milliseconds(800))
                    }
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_GMAIL_REMOTE_CHANGE"] {
                    // "accountId|subject": waits for the watch to connect, then changes it in Gmail directly.
                    let parts = spec.split(separator: "|", maxSplits: 1).map(String.init)
                    try? await Task.mmjSleep(for: .seconds(10))
                    await AppModel.shared.debugRemoteReadChange(accountId: parts[0], subject: parts[1])
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_GMAIL_ARRIVAL"] {
                    // "accountId" or "accountId|count": test mail added in Gmail, timed until it shows here.
                    let parts = spec.split(separator: "|").map(String.init)
                    try? await Task.mmjSleep(for: .seconds(10))  // the watch connects first
                    await AppModel.shared.debugRemoteArrival(accountId: parts[0], count: parts.count > 1 ? Int(parts[1]) ?? 1 : 1)
                }
                if let accountId = ProcessInfo.processInfo.environment["MMJ_DEBUG_GMAIL_IMAP"] {
                    await AppModel.shared.debugGmailIMAP(accountId: accountId)
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_MESSAGE_ACTIONS"], spec.contains("|") {
                    // "subject|action,action,…" on the newest message with that subject; after each, a sync,
                    // then its mailboxes and flags as the server reports them. Actions: read, unread, flag,
                    // unflag, archive, inbox, delete, junk, notjunk, copyto=<mailbox name> (any account's),
                    // moveto=<mailbox name> (its own account's).
                    let parts = spec.split(separator: "|", maxSplits: 1).map(String.init)
                    let model = AppModel.shared!
                    func state(_ id: Int64) -> String {
                        let boxes = ((try? model.store.mailboxIDs(messageIds: [id]))?[id] ?? []).compactMap { box in
                            (try? model.store.mailboxes())?.first { $0.id == box }?.name
                        }
                        let row = (try? model.store.rows(ids: [id]))?.first
                        return "mailboxes \(boxes.sorted()) seen \(row?.isSeen ?? false) flagged \(row?.isFlagged ?? false)"
                    }
                    // MMJ_DEBUG_MESSAGE_ACCOUNT=<account id>: that account's message only.
                    let account = ProcessInfo.processInfo.environment["MMJ_DEBUG_MESSAGE_ACCOUNT"]
                    let found = ((try? model.store.messageIDs(scope: account.map { .account($0) } ?? .everything)) ?? [])
                        .first { (try? model.store.detail(id: $0))?.subject == parts[0] }
                    if let id = found, let accountId = (try? model.store.refs(ids: [id]))?.first?.accountId {
                        NSLog("MMJ message actions on \(parts[0]): before \(state(id))")
                        for action in parts[1].split(separator: ",").map(String.init) {
                            let message: AppModel.MessageAction? = switch action {
                            case "read": .markRead
                            case "unread": .markUnread
                            case "flag": .flag
                            case "unflag": .unflag
                            case "archive": .archive
                            case "inbox": .moveToRole("inbox")
                            case "delete": .delete
                            case "junk": .junk
                            case "notjunk": .notJunk
                            default: nil
                            }
                            if action.hasPrefix("copyto="),
                                let target = ((try? model.store.mailboxes()) ?? []).first(where: { $0.name == action.dropFirst(7) })
                            {
                                if target.accountId == accountId {
                                    model.perform(.copy(toMailboxId: target.id), on: [id]) { _ in false }
                                } else {
                                    model.copyAcrossAccounts((try? model.store.refs(ids: [id])) ?? [], toMailboxId: target.id)
                                }
                                try? await Task.mmjSleep(for: .seconds(4))
                                model.sync(accountId: target.accountId)
                                try? await Task.mmjSleep(for: .seconds(6))
                                NSLog("MMJ message actions after \(action): copied")
                                continue
                            }
                            if action.hasPrefix("moveto="),
                                let target = ((try? model.store.mailboxes()) ?? [])
                                    .first(where: { $0.name == action.dropFirst(7) && $0.accountId == accountId })
                            {
                                model.perform(.move(toMailboxId: target.id), on: [id]) { _ in false }
                                try? await Task.mmjSleep(for: .seconds(4))
                                model.sync(accountId: accountId)
                                try? await Task.mmjSleep(for: .seconds(6))
                                NSLog("MMJ message actions after \(action): \(state(id))")
                                continue
                            }
                            guard let message else { continue }
                            model.perform(message, on: [id]) { _ in false }
                            try? await Task.mmjSleep(for: .seconds(4))
                            model.sync(accountId: accountId)
                            try? await Task.mmjSleep(for: .seconds(6))
                            NSLog("MMJ message actions after \(action): \(state(id))")
                        }
                    } else {
                        NSLog("MMJ message actions: no message \(parts[0])")
                    }
                }
                if let actions = ProcessInfo.processInfo.environment["MMJ_DEBUG_ACTIONS"] {
                    // Comma-separated toolbar actions, 3 s apart (MMJ_DEBUG_ACTIONS_GAP=<seconds> otherwise); with
                    // MMJ_DEBUG_BADGES, the badges 80 ms after each.
                    let badges = ProcessInfo.processInfo.environment["MMJ_DEBUG_BADGES"] != nil
                    let gap = Double(ProcessInfo.processInfo.environment["MMJ_DEBUG_ACTIONS_GAP"] ?? "") ?? 3
                    for name in actions.split(separator: ",") {
                        windowController?.debugPerform(String(name))
                        if badges {
                            try? await Task.mmjSleep(for: .milliseconds(80))
                            NSLog("MMJ badges 80 ms after \(name): \(windowController?.debugSidebarBadges ?? "")")
                        }
                        try? await Task.mmjSleep(for: .seconds(gap))
                        NSLog("MMJ after \(name): selection \(windowController?.debugSelection ?? [])")
                        if badges { NSLog("MMJ badges settled after \(name): \(windowController?.debugSidebarBadges ?? "")") }
                    }
                }
                // MMJ_DEBUG_SEND=1 (with MMJ_DEBUG_ACTIONS opening a compose window): fill it from MMJ_DEBUG_*,
                // send it (unless MMJ_DEBUG_NOSEND) and snapshot it to <snapshot>-compose.png.
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_SEND"] != nil {
                    try? await Task.mmjSleep(for: .seconds(2))
                    ComposeWindowController.debugSendFrontmost(ProcessInfo.processInfo.environment)
                    if let count = Int(ProcessInfo.processInfo.environment["MMJ_DEBUG_TAB"] ?? ""),
                        let window = ComposeWindowController.debugSnapshotFrontmost()
                    { debugLogTabOrder(in: window, count: count) }
                    try? await Task.mmjSleep(for: .milliseconds(500))
                    writeSnapshot(of: ComposeWindowController.debugSnapshotFrontmost(), to: path.replacingOccurrences(of: ".png", with: "-compose.png"))
                    // Also a real screen capture of just that window (what the display shows); it takes the
                    // focus, so not with MMJ_DEBUG_NO_ACTIVATE.
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_NO_ACTIVATE"] == nil,
                        let number = ComposeWindowController.debugSnapshotFrontmost()?.windowNumber
                    {
                        NSApp.activate(ignoringOtherApps: true)
                        ComposeWindowController.debugSnapshotFrontmost()?.makeKeyAndOrderFront(nil)
                        try? await Task.mmjSleep(for: .seconds(1))
                        let capture = Process()
                        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        capture.arguments = ["-x", "-o", "-l\(number)", path.replacingOccurrences(of: ".png", with: "-screen.png")]
                        try? capture.run()
                        capture.waitUntilExit()
                    }
                    try? await Task.mmjSleep(for: .seconds(4))
                }
                if let subject = ProcessInfo.processInfo.environment["MMJ_DEBUG_OPEN_DRAFT"] {
                    // Opens the draft with this subject as a double-click on it does, then logs the window.
                    let store = AppModel.shared.store
                    let id = ((try? store.messageIDs(scope: .role("drafts"))) ?? []).first { (try? store.detail(id: $0))?.subject == subject }
                    if let id {
                        AppModel.shared.openDraft(messageId: id, window: windowController?.window)
                        if ProcessInfo.processInfo.environment["MMJ_DEBUG_OPEN_TWICE"] != nil {
                            try? await Task.mmjSleep(for: .seconds(2))
                            AppModel.shared.openDraft(messageId: id, window: windowController?.window)
                        }
                        try? await Task.mmjSleep(for: .seconds(3))
                        ComposeWindowController.debugLogFrontmost()
                        if let action = ProcessInfo.processInfo.environment["MMJ_DEBUG_DRAFT_THEN"] {
                            await ComposeWindowController.debugEditThen(action, text: "\nMore text.")
                        }
                    } else {
                        NSLog("MMJ draft: no draft \"\(subject)\"")
                    }
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_QUIT"] != nil,
                    let window = ComposeWindowController.debugSnapshotFrontmost()
                {
                    // Quits as ⌘Q would, then captures the compose window (its prompt, if any).
                    NSApp.terminate(nil)
                    try? await Task.mmjSleep(for: .seconds(1.5))
                    let capture = Process()
                    capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    capture.arguments = ["-x", "-o", "-l\(window.windowNumber)", path.replacingOccurrences(of: ".png", with: "-quit.png")]
                    try? capture.run()
                    capture.waitUntilExit()
                    NSLog("MMJ quit: still running, prompt shown=\(window.attachedSheet != nil)")
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_ATTACHMENTS"] != nil {
                    await windowController?.debugCheckAttachments()
                    try? await Task.mmjSleep(for: .seconds(2))
                }
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_RAW"] != nil {
                    await windowController?.debugCheckRawMessage()
                }
                if let path = ProcessInfo.processInfo.environment["MMJ_DOCK_RENDER"] {
                    if ProcessInfo.processInfo.environment["MMJ_DOCK_PREVIEW"] != nil {
                        AppModel.shared.dockCounters?.isPreviewing = true
                    }
                    AppModel.shared.dockCounters?.update()
                    // MMJ_DOCK_VALUES="148,1578[,7,99]": these counts, clockwise from the top left, instead.
                    let corners: [Corner] = [.topLeft, .topRight, .bottomRight, .bottomLeft]
                    let values = ProcessInfo.processInfo.environment["MMJ_DOCK_VALUES"].map {
                        Dictionary(uniqueKeysWithValues: zip(corners, $0.split(separator: ",").compactMap { Int($0) }))
                    }
                    AppModel.shared.dockCounters?.debugRender(to: path, values: values)
                    AppModel.shared.dockCounters?.debugRender(
                        to: path.replacingOccurrences(of: ".png", with: "-long.png"),
                        values: [.topLeft: 12_345, .topRight: 123_456, .bottomLeft: 7, .bottomRight: 2_345_678])
                }
                if let keys = ProcessInfo.processInfo.environment["MMJ_DEBUG_EXPAND"] {
                    for key in keys.split(separator: ",") { windowController?.debugExpandSidebar(key: String(key)) }
                    try? await Task.mmjSleep(for: .milliseconds(500))
                }
                NSLog("MMJ correspondence \(windowController?.debugCorrespondenceThreads ?? "")")
                if let mode = ProcessInfo.processInfo.environment["MMJ_DEBUG_COLLAPSE"] {
                    windowController?.debugCollapseFirstThread(expand: mode != "collapse")
                    if mode == "fold" {
                        try? await Task.mmjSleep(for: .seconds(1))
                        windowController?.debugOpenFirstBranch()
                        try? await Task.mmjSleep(for: .seconds(1))
                        if ProcessInfo.processInfo.environment["MMJ_DEBUG_LEFT"] != nil {
                            await windowController?.debugLeftArrows(fromRow: 2, times: 3)
                        }
                    }
                    try? await Task.mmjSleep(for: .seconds(1))
                }
                NSLog("MMJ inbox badge after: \(windowController?.debugInboxBadge ?? -1)")
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_BACK"] != nil {
                    NSLog("MMJ before back: selected \(windowController?.debugSelection ?? [])")
                    windowController?.goBack(nil)
                    try? await Task.mmjSleep(for: .seconds(1))
                    NSLog("MMJ after back: selected \(windowController?.debugSelection ?? [])")
                    windowController?.goForward(nil)
                    try? await Task.mmjSleep(for: .seconds(1))
                    NSLog("MMJ after forward: selected \(windowController?.debugSelection ?? [])")
                }
                var target = windowController?.window
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_NEW_SMART"] != nil {
                    windowController?.newSmartMailbox(nil)
                    try? await Task.mmjSleep(for: .seconds(1.5))
                    target = NSApp.windows.first { $0.windowController is MailboxEditorWindowController } ?? target
                }
                // MMJ_SNAPSHOT_EDITOR="<sidebar key>|<tab>": the mailbox editor on that mailbox and tab.
                if let spec = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_EDITOR"] {
                    let parts = spec.split(separator: "|").map(String.init)
                    MailboxEditorWindowController.show(key: parts[0], model: AppModel.shared, over: target)
                    try? await Task.mmjSleep(for: .seconds(1))
                    if parts.count > 1 { MailboxEditorWindowController.debugShow(tab: parts[1]) }
                    if let width = Double(ProcessInfo.processInfo.environment["MMJ_DEBUG_EDITOR_WIDTH"] ?? ""),
                        let editor = NSApp.windows.first(where: { $0.windowController is MailboxEditorWindowController })
                    {
                        var frame = editor.frame
                        frame.size.width = width
                        editor.setFrame(frame, display: true)  // as dragging its edge would
                        try? await Task.mmjSleep(for: .milliseconds(500))
                    }
                    // MMJ_DEBUG_EDITOR_REOPEN=<width>: closes the editor, opens it again and drags it to that width.
                    if let width = Double(ProcessInfo.processInfo.environment["MMJ_DEBUG_EDITOR_REOPEN"] ?? ""),
                        let editor = NSApp.windows.first(where: { $0.windowController is MailboxEditorWindowController })
                    {
                        editor.performClose(nil)
                        try? await Task.mmjSleep(for: .milliseconds(500))
                        MailboxEditorWindowController.show(key: parts[0], model: AppModel.shared, over: target)
                        try? await Task.mmjSleep(for: .milliseconds(500))
                        let editors = NSApp.windows.filter { $0.windowController is MailboxEditorWindowController }
                        if let again = editors.first(where: \.isVisible) {
                            NSLog("MMJ editor reopened at \(again.frame.size), autosave \"\(again.frameAutosaveName)\", \(editors.count) editor window(s)")
                            var frame = again.frame
                            frame.size.width = width
                            again.setFrame(frame, display: true)
                            try? await Task.mmjSleep(for: .milliseconds(500))
                        }
                    }
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_EDITOR_HOVER"] != nil { MailboxEditorWindowController.debugHoverTabs() }
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_EDITOR_TIPS"] != nil { MailboxEditorWindowController.debugLogToolTips() }
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_MAILBOX_MENU"] != nil {
                        try? await Task.mmjSleep(for: .seconds(1))  // "is" suggestions are read off the main thread
                        MailboxEditorWindowController.debugDumpMailboxMenu()
                    }
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_DUP_UNGROUP"] != nil { MailboxEditorWindowController.debugDuplicateAndUngroup() }
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_REMOVE_ROW"] != nil { MailboxEditorWindowController.debugRemoveFirstRow() }
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_SPLIT_MENU"] != nil { MailboxEditorWindowController.debugDumpSplitMenu() }
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_PRESS_ADD"] != nil { MailboxEditorWindowController.debugPressAddRule() }
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_ADD_RULE"] != nil {
                        MailboxEditorWindowController.debugClickAddRule()
                        try? await Task.mmjSleep(for: .milliseconds(500))
                    }
                    if let row = Int(ProcessInfo.processInfo.environment["MMJ_DEBUG_RULE_ROW"] ?? "") {
                        MailboxEditorWindowController.debugSelectRule(row: row)
                        try? await Task.mmjSleep(for: .milliseconds(500))
                    }
                    // MMJ_DEBUG_RULE_CONDITIONS=<n>: that many more conditions on the rule shown: the editors
                    // scroll between the description and the buttons (captured at the top and the end); reverted.
                    if let count = Int(ProcessInfo.processInfo.environment["MMJ_DEBUG_RULE_CONDITIONS"] ?? ""),
                        let rules = MailboxEditorWindowController.debugRules
                    {
                        NSLog("MMJ rule layout: \(rules.debugAddConditions(count))")
                        try? await Task.mmjSleep(for: .milliseconds(500))
                        capture(MailboxEditorWindowController.debugWindow, "rules")
                        rules.debugScrollToEnd()
                        try? await Task.mmjSleep(for: .milliseconds(500))
                        capture(MailboxEditorWindowController.debugWindow, "rules-end")
                        rules.debugRevert()
                        NSLog("MMJ rule layout after Revert: \(rules.debugAddConditions(0))")
                    }
                    if let count = Int(ProcessInfo.processInfo.environment["MMJ_DEBUG_TAB"] ?? "") {
                        MailboxEditorWindowController.debugTab(count: count)  // Tab through the editor's fields
                    }
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_EDITOR_SCROLLING"] != nil {
                        NSLog("MMJ editor scroll: \(MailboxEditorWindowController.debugEditorScroll)")
                        if let scroll = MailboxEditorWindowController.debugEditor?.enclosingScrollView {
                            scroll.contentView.scroll(to: NSPoint(x: 0, y: 200))  // as the scroll wheel would
                            scroll.reflectScrolledClipView(scroll.contentView)
                        }
                    }
                    if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_EDITOR_MOVE"] {
                        MailboxEditorWindowController.debugMoveSidebar(spec)  // dragging in the editor's sidebar
                        try? await Task.mmjSleep(for: .seconds(1))
                        NSLog("MMJ main sidebar after editor move: \(windowController?.debugSidebarOrder ?? "-")")
                    }
                    if let width = ProcessInfo.processInfo.environment["MMJ_DEBUG_EDITOR_SIDEBAR"] {
                        MailboxEditorWindowController.debugSidebarWidth(set: Double(width).map { CGFloat($0) })
                        try? await Task.mmjSleep(for: .milliseconds(500))
                    }
                    // MMJ_DEBUG_EDITOR_TOGGLE="main:<key>;editor:<key>": opens or closes a row in either sidebar, as its
                    // triangle does, logging the rows open in both after each.
                    if let steps = ProcessInfo.processInfo.environment["MMJ_DEBUG_EDITOR_TOGGLE"] {
                        let main = SidebarViewController.main, editor = MailboxEditorWindowController.debugSidebar
                        NSLog("MMJ sidebar folders: \(main?.debugFolders ?? "-")")
                        NSLog("MMJ open rows at first: main [\(main?.debugOpenRows ?? "-")] editor [\(editor?.debugOpenRows ?? "-")]")
                        for step in steps.split(separator: ";") {
                            let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
                            (parts[0] == "main" ? main : editor)?.debugToggle(key: parts[1])
                            try? await Task.mmjSleep(for: .milliseconds(600))
                            NSLog("MMJ open rows after \(step): main [\(main?.debugOpenRows ?? "-")] editor [\(editor?.debugOpenRows ?? "-")]; selected: main \(main?.selectedNode?.key ?? "-"), editor \(editor?.selectedNode?.key ?? "-")")
                        }
                    }
                    if let steps = ProcessInfo.processInfo.environment["MMJ_DEBUG_DRAG_ROWS"] {
                        MailboxEditorWindowController.debugDrag(steps)  // "from:x:y;..." in the editor
                        try? await Task.mmjSleep(for: .milliseconds(500))
                    }
                    if let text = ProcessInfo.processInfo.environment["MMJ_DEBUG_TYPE_ADD"] {
                        MailboxEditorWindowController.debugTypeThenAdd(text)  // type into a condition, then its ⊕
                        try? await Task.mmjSleep(for: .milliseconds(500))
                    }
                    if let points = Double(ProcessInfo.processInfo.environment["MMJ_DEBUG_EDITOR_SCROLL"] ?? "") {
                        MailboxEditorWindowController.debugScrollSidebar(by: points)
                    }
                    try? await Task.mmjSleep(for: .seconds(1))
                    if parts.count > 2 {
                        MailboxEditorWindowController.debugAddRow(text: parts[2])
                        try? await Task.mmjSleep(for: .seconds(1))
                    }
                    target = NSApp.windows.first { $0.windowController is MailboxEditorWindowController }
                }
                if let pane = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_SETTINGS"] {
                    // "signatures": that pane; "edit=2" / "edit=new": its editor on the third signature, or a
                    // new one (the sheet captured).
                    if pane.hasPrefix("edit=") {
                        let signatures = AppModel.shared.signatures()
                        let index = Int(pane.dropFirst(5))
                        SettingsWindowController.shared.showSignatures(editing: index.flatMap { signatures.indices.contains($0) ? signatures[$0] : nil })
                    } else {
                        SettingsWindowController.shared.show()
                    }
                    try? await Task.mmjSleep(for: .seconds(1))
                    target = SettingsWindowController.shared.window?.attachedSheet ?? SettingsWindowController.shared.window
                    if let steps = ProcessInfo.processInfo.environment["MMJ_DEBUG_SETTINGS_SWITCH"],
                        let number = SettingsWindowController.shared.window.map({ CGWindowID($0.windowNumber) })
                    {
                        // Each pane in turn ("Counters,Signatures"), the window's frame as the window server has it
                        // (so a resize's animation shows), each change with its time; with MMJ_SNAPSHOT, the window
                        // captured 0.2 s in.
                        for label in steps.split(separator: ",").map(String.init) {
                            let shot = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT"].map {
                                $0.replacingOccurrences(of: ".png", with: "-\(label)-mid.png")
                            }
                            let sampler = Task.detached { () -> [String] in
                                var seen: [String] = []
                                var shotTaken = false
                                let start = Date()
                                while Date().timeIntervalSince(start) < 0.9 {
                                    if let shot, !shotTaken, Date().timeIntervalSince(start) > 0.2 {
                                        // The window halfway (as <MMJ_SNAPSHOT>-<pane>-mid.png).
                                        shotTaken = true
                                        let capture = Process()
                                        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                                        capture.arguments = ["-x", "-o", "-l\(number)", shot]
                                        try? capture.run()
                                    }
                                    if let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], number) as? [[String: Any]])?.first,
                                        let b = info[kCGWindowBounds as String] as? [String: CGFloat]
                                    {
                                        let frame = "\(Int(b["Width"] ?? 0))x\(Int(b["Height"] ?? 0)) top \(Int(b["Y"] ?? 0))"
                                        if seen.last?.hasSuffix(frame) != true {
                                            seen.append("\(Int(Date().timeIntervalSince(start) * 1000))ms \(frame)")
                                        }
                                    }
                                    usleep(5000)
                                }
                                return seen
                            }
                            try? await Task.mmjSleep(for: .milliseconds(60))
                            SettingsWindowController.shared.debugSelectPane(label)
                            NSLog("MMJ settings switch to \(label): \(await sampler.value.joined(separator: ", "))")
                        }
                    }
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_SIGNATURES_HELP"] != nil,
                        let path = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT"],
                        let help = SettingsWindowController.shared.debugSignaturesPane.debugShowHelp()
                    {
                        // The help popover, as its button opens it, captured as <MMJ_SNAPSHOT>-help.png.
                        try? await Task.mmjSleep(for: .milliseconds(600))
                        let capture = Process()
                        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        capture.arguments = ["-x", "-o", "-l\(help.windowNumber)", path.replacingOccurrences(of: ".png", with: "-help.png")]
                        try? capture.run()
                        capture.waitUntilExit()
                        NSLog("MMJ signatures help: \(NSStringFromRect(help.frame)) over settings \(NSStringFromRect(SettingsWindowController.shared.window?.frame ?? .zero))")
                    }
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_EDITOR_ESCAPE"] != nil, let sheet = target {
                        // Escape pressed on the editor's sheet, as AppKit hands it over (the key window's key
                        // equivalents first); then whether the sheet is still up.
                        let escape = NSEvent.keyEvent(
                            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                            isARepeat: false, keyCode: 53)
                        sheet.makeFirstResponder(sheet.contentView?.subviews.lazy.compactMap { ($0 as? NSScrollView)?.documentView }.first)
                        NSLog("MMJ editor escape: first responder \(sheet.firstResponder.map { String(describing: type(of: $0)) } ?? "-"), handled \(escape.map { sheet.performKeyEquivalent(with: $0) } ?? false)")
                        try? await Task.mmjSleep(for: .milliseconds(500))
                        NSLog("MMJ editor escape: sheet still up \(SettingsWindowController.shared.window?.attachedSheet != nil)")
                    }
                    if let seconds = ProcessInfo.processInfo.environment["MMJ_DEBUG_WATCH_SIGNATURES"].flatMap(Int.init) {
                        // The pane's rows, logged every 5 s for that long when they change.
                        var last: [String] = []
                        for _ in 0..<(seconds / 5) {
                            let rows = SettingsWindowController.shared.debugSignaturesPane.debugRows
                            if rows != last { NSLog("MMJ signatures pane: \(rows)") }
                            last = rows
                            try? await Task.mmjSleep(for: .seconds(5))
                        }
                    }
                    if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_SIGNATURE_SAVE"] {
                        // The editor's fields filled and OK pressed (see `SignatureEditor.debugFillAndSave`), then
                        // the signatures as stored once the server has answered.
                        SettingsWindowController.shared.debugSignaturesPane.debugFillAndSave(spec)
                        try? await Task.mmjSleep(for: .seconds(4))
                        for s in AppModel.shared.signatures() {
                            NSLog("MMJ signature: \(s.name) | \(s.addresses) | \(s.text.replacingOccurrences(of: "\n", with: "⏎")) | server \(s.server?.email ?? "-")")
                        }
                        target = SettingsWindowController.shared.window
                    }
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_EDIT_ACCOUNT"] {
                    // "accountId|new description|password" (empty password keeps it).
                    let p = spec.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                    windowController?.editAccount(id: p[0])
                    try? await Task.mmjSleep(for: .milliseconds(500))
                    windowController?.accountSettings?.debugEdit(
                        description: p[1], password: p[2], emails: p.count > 3 ? p[3] : nil)
                    try? await Task.mmjSleep(for: .seconds(5))
                    let record = try? AppModel.shared.store.account(id: p[0])
                    NSLog("MMJ edit result: open=\(windowController?.accountSettings != nil) name=\(record?.name ?? "nil") url=\(record?.sessionURL ?? "") emails=\(record?.emailAddresses ?? "")")
                    let sheet = windowController?.accountSettings?.window?.attachedSheet
                    NSLog("MMJ edit alert: \((sheet?.contentView?.subviews.compactMap { ($0 as? NSTextField)?.stringValue } ?? []).joined(separator: " | "))")
                    NSLog("MMJ edit identities: \(((try? AppModel.shared.store.identities()) ?? []).filter { $0.accountId == p[0] }.map { "\($0.name) <\($0.email)>" })")
                }
                if let name = ProcessInfo.processInfo.environment["MMJ_DEBUG_REMOVE_ALERT"] {
                    // The Remove Account alert, laid out and captured as it shows (without waiting for an answer).
                    let alert = SidebarViewController.removeAccountAlert(name: name)
                    alert.layout()
                    alert.window.center()
                    alert.window.orderFront(nil)
                    try? await Task.mmjSleep(for: .seconds(1))
                    let capture = Process()
                    capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    capture.arguments = ["-x", "-l\(alert.window.windowNumber)", path.replacingOccurrences(of: ".png", with: "-remove.png")]
                    try? capture.run()
                    capture.waitUntilExit()
                    alert.window.orderOut(nil)
                }
                if let list = ProcessInfo.processInfo.environment["MMJ_DEBUG_ACCOUNT_TYPE"] {
                    // Comma-separated addresses typed into a new account's window, one after another: logs the
                    // account type each gives (and captures the window as <MMJ_SNAPSHOT_ACCOUNT>-<n>.png).
                    windowController?.addAccount(nil)
                    for (n, address) in list.split(separator: ",").map(String.init).enumerated() {
                        windowController?.accountSettings?.debugTypeEmail(address, user: nil)
                        try? await Task.mmjSleep(for: .seconds(4))
                        NSLog("MMJ account type \(address): \(windowController?.accountSettings?.debugTypeState ?? "-")")
                        if let path = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_ACCOUNT"],
                            let number = windowController?.accountSettings?.window?.windowNumber
                        {
                            let capture = Process()
                            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                            capture.arguments = ["-x", "-o", "-l\(number)", path.replacingOccurrences(of: ".png", with: "-\(n).png")]
                            try? capture.run()
                            capture.waitUntilExit()
                        }
                    }
                    windowController?.accountSettings?.close()
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_TYPE_EMAIL"] {
                    // "email" or "email|user": typed into a new account's window (the user name first, if given).
                    let parts = spec.split(separator: "|").map(String.init)
                    windowController?.addAccount(nil)
                    windowController?.accountSettings?.debugTypeEmail(parts[0], user: parts.count > 1 ? parts[1] : nil)
                    windowController?.accountSettings?.close()
                }
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_ADD_ACCOUNT"] {
                    // Adds an account through the window, checks it, then removes it again.
                    windowController?.addAccount(nil)
                    windowController?.accountSettings?.debugAdd(spec)
                    try? await Task.mmjSleep(for: .seconds(6))
                    if let path = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_ACCOUNT"],
                        let number = windowController?.accountSettings?.window?.windowNumber
                    {
                        let capture = Process()
                        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        capture.arguments = ["-x", "-o", "-l\(number)", path]
                        try? capture.run()
                        capture.waitUntilExit()
                    }
                    let added = (try? AppModel.shared.store.accounts())?.first { $0.name == "Dave (window test)" }
                    NSLog("MMJ account window: open=\(windowController?.accountSettings != nil) added=\(added.map { "\($0.sessionURL) user=\($0.username) fullName=\($0.fullName) emails=\($0.emailAddresses)" } ?? "no")")
                    NSLog("MMJ account window: my addresses include dave=\((try? AppModel.shared.store.myAddresses())?.contains("dave@mmj.test") ?? false)")
                    if let added { AppModel.shared.removeAccount(id: added.id) }
                    try? await Task.mmjSleep(for: .seconds(2))
                }
                if ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_SHEET"] != nil {
                    windowController?.addAccount(nil)
                    try? await Task.mmjSleep(for: .seconds(1.5))
                    target = windowController?.accountSettings?.window
                }
                // MMJ_DEBUG_SYMBOL_PANEL=<sidebar key>: Symbol ▸ Custom… on it (=key|list: with its list open,
                // captured with the list as <snapshot>-list.png; =key|pick: picks the row the list opens on,
                // then Apply, logged).
                if let spec = ProcessInfo.processInfo.environment["MMJ_DEBUG_SYMBOL_PANEL"] {
                    let parts = spec.split(separator: "|").map(String.init)
                    SymbolPanel.show(key: parts[0], defaultSymbol: "folder")
                    try? await Task.mmjSleep(for: .seconds(1))
                    target = NSApp.windows.first { $0 is SymbolPanel } ?? target
                    if parts.count > 1, parts[1] == "pick" {
                        await SymbolPanel.debugPickSelectedRow()
                    } else if parts.count > 1, let frame = target?.frame, let screen = NSScreen.screens.first {
                        NSApp.activate(ignoringOtherApps: true)
                        SymbolPanel.debugOpenList()
                        try? await Task.mmjSleep(for: .seconds(1))
                        let rect = "\(Int(frame.minX)),\(Int(screen.frame.maxY - frame.maxY)),\(Int(frame.width)),\(Int(frame.height) + 220)"
                        let capture = Process()
                        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        capture.arguments = ["-x", "-R\(rect)", path.replacingOccurrences(of: ".png", with: "-list.png")]
                        try? capture.run()
                        capture.waitUntilExit()
                    }
                }
                writeSnapshot(of: target, to: path)
                // MMJ_SNAPSHOT_SCREEN: also a real screen capture of that window (<snapshot>-screen.png).
                if ProcessInfo.processInfo.environment["MMJ_SNAPSHOT_SCREEN"] != nil, let number = target?.windowNumber {
                    NSApp.activate(ignoringOtherApps: true)
                    target?.makeKeyAndOrderFront(nil)
                    try? await Task.mmjSleep(for: .seconds(1))
                    let capture = Process()
                    capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    capture.arguments = ["-x", "-o", "-l\(number)", path.replacingOccurrences(of: ".png", with: "-screen.png")]
                    try? capture.run()
                    capture.waitUntilExit()
                }
                await windowController?.debugSnapshotWeb(to: path.replacingOccurrences(of: ".png", with: "-web.png"))
            }
        }

        /// Captures this window only, to the snapshot path with `suffix` added.
        private func capture(_ window: NSWindow?, _ suffix: String) {
            guard let window, let path = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT"] else { return }
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l\(window.windowNumber)", path.replacingOccurrences(of: ".png", with: "-\(suffix).png")]
            try? capture.run()
            capture.waitUntilExit()
        }

        /// Several messages stacked in the pane (MMJ_DEBUG_STACK="<first>-<end>", list rows), captured; then
        /// Return opens them in one window, captured; 150 selected leave the pane blank; 100 are timed,
        /// counting the web processes. "ids:<id>,<id>…" stacks those messages and logs each card as drawn.
        private func debugStack(_ controller: MainWindowController, rows spec: String) async {
            if spec.hasPrefix("ids:") {
                let ids = spec.dropFirst(4).split(separator: ",").compactMap { Int64($0) }
                NSLog("MMJ stack cards: \(await controller.debugShowStack(ids))")
                capture(controller.window, "cards")
                return
            }
            let bounds = spec.split(separator: "-").compactMap { Int($0) }
            guard bounds.count == 2 else { return }
            func webProcesses() -> Int {
                let ps = Process(), pipe = Pipe()
                ps.executableURL = URL(fileURLWithPath: "/bin/ps")
                ps.arguments = ["-A", "-o", "comm="]
                ps.standardOutput = pipe
                try? ps.run()
                let output = pipe.fileHandleForReading.readDataToEndOfFile()  // before waiting: a full pipe would block it
                ps.waitUntilExit()
                return String(decoding: output, as: UTF8.self).split(separator: "\n").filter { $0.contains("WebContent") }.count
            }
            let count = controller.debugSelectRows(bounds[0]..<bounds[1])
            try? await Task.mmjSleep(for: .seconds(3))
            var stack = controller.debugStack
            NSLog("MMJ stack: rows=\(count) shown=\(stack.ids) height=\(stack.height) \(stack.showing)")
            capture(controller.window, "stack")
            _ = controller.debugReturn(focus: "list", row: -1)
            try? await Task.mmjSleep(for: .seconds(3))
            if let message = MessageWindowController.debugShown.first {
                NSLog("MMJ stack window: “\(message.window?.title ?? "-")” ids=\(message.messageIDs) stacked=\(message.debugStackIDs)")
                capture(message.window, "window")
                message.close()
            }
            controller.debugSelectRows(0..<150)
            try? await Task.mmjSleep(for: .seconds(1))
            stack = controller.debugStack
            NSLog("MMJ stack 150: shown=\(stack.ids.count) \(stack.showing)")
            let before = webProcesses()
            let start = Date()
            controller.debugSelectRows(0..<100)
            var last: CGFloat = -1, steady = Date()
            while Date().timeIntervalSince(start) < 30 {
                try? await Task.mmjSleep(for: .milliseconds(100))
                let height = controller.debugStack.height
                if height != last { last = height; steady = Date() }
                if Date().timeIntervalSince(steady) > 2, height > 0 { break }
            }
            NSLog("MMJ stack 100: shown=\(controller.debugStack.ids.count) height=\(last) settled in \(String(format: "%.1f", steady.timeIntervalSince(start)))s web processes \(before)→\(webProcesses())")
            capture(controller.window, "stack100")
        }

        /// Find and a search's marks on a stack (MMJ_DEBUG_STACK_FIND="<first>-<end>|<find>|<search>"): Find's
        /// matches across the cards, Find Next moving down them (captured), then the search's marks.
        private func debugStackFind(_ controller: MainWindowController, rows spec: String) async {
            let parts = spec.split(separator: "|").map(String.init)
            let bounds = parts[0].split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3, bounds.count == 2 else { return }
            let view = controller.debugMessageView
            controller.debugSelectRows(bounds[0]..<bounds[1])
            try? await Task.mmjSleep(for: .seconds(3))
            view.debugFind(parts[1])
            try? await Task.mmjSleep(for: .seconds(1))
            NSLog("MMJ stack find “\(parts[1])”: \(view.debugFindState)")
            for step in 1...7 {
                view.findNext(forward: true)
                try? await Task.mmjSleep(for: .milliseconds(600))
                NSLog("MMJ stack find next \(step): \(view.debugFindState)")
            }
            capture(controller.window, "find")
            view.findNext(forward: false)
            try? await Task.mmjSleep(for: .milliseconds(600))
            NSLog("MMJ stack find previous: \(view.debugFindState)")
            view.hideFind()
            view.debugHighlight(parts[2])
            try? await Task.mmjSleep(for: .seconds(1))
            capture(controller.window, "search")
            view.debugHighlight("")
        }

        /// Archive in a message window shows the next message (the one after it in the list); Undo puts it back.
        /// Viewer windows and tabs: Sent in a new tab, New Viewer Window, a message marked unread in the tab
        /// (every sidebar's Inbox count follows), keys typed in one window (only it acts), then the first
        /// window closed (another sidebar counts; the closed one is let go). Snapshots each window.
        private func debugViewers() async {
            weak let first = MainWindowController.viewers.first
            func log(_ step: String) {
                NSLog("MMJ viewers \(step): \(MainWindowController.viewers.count) — " + MainWindowController.viewers.map(\.debugViewer).joined(separator: " | "))
            }
            func menu(_ title: String) -> String {
                guard let menu = NSApp.mainMenu?.item(withTitle: title)?.submenu else { return "no \(title)" }
                // As before it opens: its delegate (AppKit's, for the tab items) fills it, then it's validated.
                let delegate = menu.delegate.map { String(describing: Swift.type(of: $0)) } ?? "none"
                menu.delegate?.menuNeedsUpdate?(menu)
                menu.delegate?.menuWillOpen?(menu)
                menu.update()
                NSLog("MMJ viewers menu \(title) delegate: \(delegate)")
                return menu.items.filter { !$0.isSeparatorItem }.map { item in
                    let mods = item.keyEquivalentModifierMask
                    let key = item.keyEquivalent.isEmpty ? "" : " " + (mods.contains(.control) ? "⌃" : "") + (mods.contains(.option) ? "⌥" : "")
                        + (mods.contains(.shift) ? "⇧" : "") + (mods.contains(.command) ? "⌘" : "") + item.keyEquivalent.uppercased()
                    return item.title + key
                }.joined(separator: ", ")
            }
            func type(_ keys: String, in window: NSWindow?) {
                guard let window else { return }
                for key in keys {
                    guard let event = NSEvent.keyEvent(
                        with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: String(key),
                        charactersIgnoringModifiers: String(key), isARepeat: false, keyCode: 0)
                    else { continue }
                    NSApp.postEvent(event, atStart: false)
                }
            }
            log("start")
            first?.debugOpenInViewer(key: "unified.sent", asTab: true)
            try? await Task.mmjSleep(for: .seconds(1.5))
            log("Sent in a new tab")
            first?.newViewerWindow(nil)
            try? await Task.mmjSleep(for: .seconds(1.5))
            log("New Viewer Window")
            NSLog("MMJ viewers menus: File: \(menu("File")) || View: \(menu("View")) || Window: \(menu("Window"))")
            if let path = ProcessInfo.processInfo.environment["MMJ_SNAPSHOT"] {
                for (index, viewer) in MainWindowController.viewers.enumerated() {
                    writeSnapshot(of: viewer.window, to: path.replacingOccurrences(of: ".png", with: "-viewer\(index + 1).png"))
                }
            }
            weak let tab = MainWindowController.viewers[1]
            weak let other = MainWindowController.viewers[2]
            // Keys in the third window only: g i (Go to Inbox) there; the tab stays on Sent.
            other?.debugOpenInViewer(key: "unified.sent", asTab: false)
            try? await Task.mmjSleep(for: .seconds(1.5))
            weak let fourth = MainWindowController.viewers[3]
            type("gi", in: fourth?.window)
            try? await Task.mmjSleep(for: .seconds(1))
            log("g i typed in the fourth")
            // Unread in the tab (its first message, if read), back to read after.
            first?.debugSelectSidebar(key: "unified.inbox")
            try? await Task.mmjSleep(for: .seconds(1))
            if let id = fourth?.debugFirstListID {
                tab?.debugMark(id, unread: true)
                try? await Task.mmjSleep(for: .seconds(1.5))
                log("message \(id) marked unread in the tab")
                tab?.debugMark(id, unread: false)
                try? await Task.mmjSleep(for: .seconds(1.5))
                log("and read again")
            }
            first?.window?.performClose(nil)
            try? await Task.mmjSleep(for: .seconds(1.5))
            log("first window closed (freed: \(first == nil))")
            if let id = fourth?.debugFirstListID {
                tab?.debugMark(id, unread: true)
                try? await Task.mmjSleep(for: .seconds(1.5))
                log("message \(id) marked unread in the tab")
                tab?.debugMark(id, unread: false)
                try? await Task.mmjSleep(for: .seconds(1.5))
                log("and read again")
            }
            for viewer in MainWindowController.viewers.dropFirst() { viewer.window?.performClose(nil) }
            try? await Task.mmjSleep(for: .seconds(1.5))
            log("others closed (freed: \([other, fourth].map { $0 == nil }))")
            MainWindowController.viewers.first?.window?.performClose(nil)
            try? await Task.mmjSleep(for: .seconds(1))
            log("last closed (kept)")
            NSApp.delegate.map { _ = ($0 as? AppDelegate)?.applicationShouldHandleReopen(NSApp, hasVisibleWindows: false) }
            try? await Task.mmjSleep(for: .seconds(1))
            log("Dock click")
        }

        /// "keyA,keyB[,count[,gaps]]": keyA in the first viewer, keyB in a new tab, a read message shown in
        /// each, then the tabs switched `count` times (default 40) with each of `gaps` (seconds, "/" between,
        /// default 0.15) between switches, each switch timed until it has drawn and until the main thread
        /// is free again.
        private func debugTabSwitch(_ spec: String) async {
            let parts = spec.split(separator: ",").map(String.init)
            guard parts.count >= 2, let first = MainWindowController.viewers.first else { return }
            let count = parts.count > 2 ? Int(parts[2]) ?? 40 : 40
            let gaps = parts.count > 3 ? parts[3].split(separator: "/").compactMap { Double($0) } : [0.15]
            first.debugSelectSidebar(key: parts[0])
            try? await Task.mmjSleep(for: .seconds(1.5))
            let firstRow = first.debugSelectReadRow()
            first.debugOpenInViewer(key: parts[1], asTab: true)
            try? await Task.mmjSleep(for: .seconds(1.5))
            guard let second = MainWindowController.viewers.last, second !== first,
                let one = first.window, let two = second.window
            else { return NSLog("MMJ tabs: no second tab") }
            let secondRow = second.debugSelectReadRow()
            try? await Task.mmjSleep(for: .seconds(3))
            NSLog("MMJ tabs: rows \(String(describing: firstRow)) / \(String(describing: secondRow)), tabs \(one.tabbedWindows?.count ?? 0); switching")
            // Views (and constraints) AppKit walks when a window's key state changes, by part of the window.
            func census(_ view: NSView) -> (views: Int, constraints: Int, fields: Int, images: Int) {
                var total = (1, view.constraints.count, view is NSTextField ? 1 : 0, view is NSImageView ? 1 : 0)
                for sub in view.subviews {
                    let c = census(sub)
                    total = (total.0 + c.views, total.1 + c.constraints, total.2 + c.fields, total.3 + c.images)
                }
                return total
            }
            if let frame = one.contentView?.superview {
                let all = census(frame)
                NSLog("MMJ tabs: window views \(all.views), constraints \(all.constraints), text fields \(all.fields), image views \(all.images)")
                func parts(_ view: NSView, depth: Int) {
                    for sub in view.subviews {
                        let c = census(sub)
                        guard c.views >= 40 else { continue }
                        NSLog("MMJ tabs: \(String(repeating: "  ", count: depth))\(Swift.type(of: sub)) \(c.views) views, \(c.constraints) constraints, \(c.fields) fields")
                        if depth < 7 { parts(sub, depth: depth + 1) }
                    }
                }
                parts(frame, depth: 0)
            }
            let loopStart = CACurrentMediaTime()
            for _ in 0..<20 { one.recalculateKeyViewLoop() }
            NSLog("MMJ tabs: key view loop %.1f ms", (CACurrentMediaTime() - loopStart) * 1000 / 20)
            try? await Task.mmjSleep(for: .seconds(1))
            func summary(_ values: [Double]) -> String {
                let sorted = values.sorted()
                return String(format: "median %.1f ms, max %.1f ms, first %.1f ms", sorted[sorted.count / 2], sorted.last ?? 0, values.first ?? 0)
            }
            // MMJ_DEBUG_TAB_ACTIVE: in front, each tab made key as a click on it makes it (needs the user's OK).
            let active = ProcessInfo.processInfo.environment["MMJ_DEBUG_TAB_ACTIVE"] != nil
            if active {
                NSApp.activate(ignoringOtherApps: true)
                one.makeKeyAndOrderFront(nil)
                try? await Task.mmjSleep(for: .seconds(1))
            }
            // MMJ_DEBUG_TAB_PANES=a,b,…: after the timing as it is, the same again with each pane taken out in turn.
            let panes = [""] + (ProcessInfo.processInfo.environment["MMJ_DEBUG_TAB_PANES"]?.split(separator: ",").map(String.init) ?? [])
            for pane in panes {
            if !pane.isEmpty {
                first.debugDetach(pane)
                second.debugDetach(pane)
                one.displayIfNeeded()
                two.displayIfNeeded()
                try? await Task.mmjSleep(for: .seconds(1))
                if let frame = one.contentView?.superview {
                    func count(_ v: NSView) -> Int { 1 + v.subviews.map(count).reduce(0, +) }
                    NSLog("MMJ tabs: without \(pane): window views \(count(frame))")
                }
            }
            for gap in gaps {
                var swapped: [Double] = [], drawn: [Double] = [], free: [Double] = []
                var keyed = 0
                for index in 0..<count {
                    try? await Task.mmjSleep(for: .seconds(gap))
                    // MMJ_DEBUG_TAB_CHURN: store changes meanwhile, as a sync makes them (lists reload, hidden ones too).
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_TAB_CHURN"] != nil {
                        for _ in 0..<2 {
                            NotificationCenter.default.post(name: .mailStoreDidChange, object: nil)
                            try? await Task.mmjSleep(for: .milliseconds(400))
                        }
                    }
                    let target = index.isMultiple(of: 2) ? two : one
                    let start = CACurrentMediaTime()
                    if active { target.makeKeyAndOrderFront(nil) } else { target.tabGroup?.selectedWindow = target }
                    swapped.append((CACurrentMediaTime() - start) * 1000)
                    target.displayIfNeeded()
                    drawn.append((CACurrentMediaTime() - start) * 1000)
                    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
                    free.append((CACurrentMediaTime() - start) * 1000)
                    if target.isKeyWindow && target.tabGroup?.selectedWindow === target { keyed += 1 }
                }
                NSLog("MMJ tabs: \(gap) s apart, switched \(count) times (\(keyed) became the key tab); swapped \(summary(swapped)); drawn \(summary(drawn)); main thread free \(summary(free))")
                NSLog("MMJ tabs: each free \(free.map { String(format: "%.0f", $0) }.joined(separator: " "))")
            }
            }
            // What AppKit does after every event: the toolbar validated.
            let validations = 200
            let started = CACurrentMediaTime()
            for _ in 0..<validations { one.toolbar?.validateVisibleItems() }
            NSLog("MMJ tabs: toolbar validation %.2f ms each", (CACurrentMediaTime() - started) * 1000 / Double(validations))
            NSLog("MMJ tabs: done")
        }

        /// The message list and Correspondence drawn to `dir`, in dark and light, with the list focused
        /// (its selection emphasized) and not: Alice's account (local), a thread opened two levels, a
        /// read message selected (nothing is marked read), one row in a mailbox color. Needs Dev in front.
        private func debugListPixels(_ dir: String) async {
            guard let controller = windowController, let window = controller.window else { return }
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            controller.debugSelectSidebar(key: "account.dev-alice")
            try? await Task.mmjSleep(for: .seconds(2))
            let list = controller.debugListController, correspondence = controller.debugCorrespondenceController
            for depth in 0..<2 where list.debugOpenThread(depth: depth) {
                try? await Task.mmjSleep(for: .seconds(1.5))
            }
            let selected = list.debugSelectRead(withReplies: true)
            try? await Task.mmjSleep(for: .seconds(2.5))
            let colored = (selected ?? 0) == 2 ? 3 : 2
            list.debugInjectRowColor(row: colored, .systemGreen)
            func snap(_ name: String, panes: [(String, NSView?)]) {
                for (pane, view) in panes {
                    guard let view, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(pane)-\(name).png"))
                }
            }
            let both: [(String, NSView?)] = [("list", list.debugScrollView), ("corr", correspondence.debugScrollView)]
            for appearance in ["dark", "light"] {
                NSApp.appearance = NSAppearance(named: appearance == "light" ? .aqua : .darkAqua)
                controller.debugFocus("list")
                list.debugScrollToFirst("top")
                try? await Task.mmjSleep(for: .seconds(1))
                list.debugEmphasize()
                snap("\(appearance)-focused", panes: both)
                controller.debugFocus("sidebar")
                try? await Task.mmjSleep(for: .seconds(1))
                snap("\(appearance)-unfocused", panes: both)
                for kind in ["unread", "attachment", "answered"] {
                    let row = list.debugScrollToFirst(kind)
                    try? await Task.mmjSleep(for: .seconds(0.6))
                    NSLog("MMJ pixels: \(appearance) \(kind) at row \(String(describing: row))")
                    snap("\(appearance)-\(kind)", panes: [("list", list.debugScrollView)])
                    // MMJ_DEBUG_LIST_PIXELS_SCREEN: the window as on screen too, taken by `screencapture -l`
                    // while this waits (the frame given is the list's, in window points from the top-left).
                    if ProcessInfo.processInfo.environment["MMJ_DEBUG_LIST_PIXELS_SCREEN"] != nil, kind == "unread",
                        let scroll = list.debugScrollView, let content = window.contentView
                    {
                        let frame = scroll.convert(scroll.bounds, to: nil)
                        NSLog("MMJ pixels: capture \(window.windowNumber) \(appearance) list \(Int(frame.minX)),\(Int(content.bounds.height - frame.maxY)) \(Int(frame.width))x\(Int(frame.height))")
                        try? await Task.mmjSleep(for: .seconds(3))
                    }
                }
            }
            // The columns changed: Subject narrower, Date before it, Source hidden. The rows follow.
            NSApp.appearance = NSAppearance(named: .darkAqua)
            list.debugScrollToFirst("top")
            let table = list.tableView
            table.tableColumn(withIdentifier: .init("subject"))?.width -= 120
            let (date, subject) = (table.column(withIdentifier: .init("date")), table.column(withIdentifier: .init("subject")))
            if date >= 0, subject >= 0 { table.moveColumn(date, toColumn: subject) }
            _ = list.debugHeaderMenu(run: "Source Mailbox")
            try? await Task.mmjSleep(for: .seconds(1))
            snap("dark-columns", panes: [("list", list.debugScrollView)])
            _ = list.debugHeaderMenu(run: "Source Mailbox")
            let moved = table.column(withIdentifier: .init("date"))
            if moved >= 0, date >= 0 { table.moveColumn(moved, toColumn: date) }
            table.tableColumn(withIdentifier: .init("subject"))?.width += 120
            NSLog("MMJ pixels: columns back: \(list.debugColumns)")
            NSApp.appearance = nil
            list.debugScrollToFirst("top")
            try? await Task.mmjSleep(for: .seconds(0.5))
            // A plain click on a read row's subject selects it.
            if let read = (0..<min(12, list.ids.count)).last(where: { $0 != selected }) {
                list.debugClickCell(row: read, column: "subject")
            }
            try? await Task.mmjSleep(for: .seconds(1))
            // A thread's chevron clicked: opens or folds it; does the selection change?
            list.debugClickChevron(after: selected ?? -1)
            try? await Task.mmjSleep(for: .seconds(1.5))
            NSLog("MMJ pixels: selected row \(String(describing: selected)), colored row \(colored)")
            for line in list.debugGeometry(rows: 0..<14) + correspondence.debugGeometry(rows: 0..<4) { NSLog("MMJ pixels: \(line)") }
            NSLog("MMJ pixels: done")
        }

        /// Sidebar rows opened and closed per viewer: a row closed in one tab stays open in another, a new
        /// tab starts as the one it was opened from, and the mailbox editor follows the viewer it was opened
        /// from (and only that one). Each row is put back as it was.
        private func debugTabExpansion() async {
            guard let a = MainWindowController.viewers.first else { return }
            let row = "unified.inbox", other = "unified.all"
            let sa = a.debugSidebarController
            let (rowWas, otherWas) = (sa.debugExpansion(row), sa.debugExpansion(other))
            sa.debugSetExpanded(row, true)
            sa.debugSetExpanded(other, true)
            a.debugOpenInViewer(key: "account.dev-alice", asTab: true)
            try? await Task.mmjSleep(for: .seconds(1.5))
            guard let b = MainWindowController.viewers.last, b !== a else { return NSLog("MMJ expansion: no tab") }
            let sb = b.debugSidebarController
            func state(_ step: String) {
                let editor = MailboxEditorWindowController.debugSidebar
                NSLog("MMJ expansion \(step): \(row) A \(sa.debugExpansion(row)) B \(sb.debugExpansion(row)) editor \(editor?.debugExpansion(row) ?? "none"); \(other) A \(sa.debugExpansion(other)) B \(sb.debugExpansion(other)) editor \(editor?.debugExpansion(other) ?? "none")")
            }
            state("both open, B opened from A")
            sa.debugSetExpanded(row, false)
            try? await Task.mmjSleep(for: .seconds(0.5))
            state("closed in A")
            a.debugOpenInViewer(key: "account.dev-bob", asTab: true)
            try? await Task.mmjSleep(for: .seconds(1.5))
            let c = MainWindowController.viewers.last
            NSLog("MMJ expansion: C opened from A: \(row) \(c?.debugSidebarController.debugExpansion(row) ?? "-"), \(other) \(c?.debugSidebarController.debugExpansion(other) ?? "-")")
            MailboxEditorWindowController.show(key: "unified.inbox", model: AppModel.shared, over: b.window)
            try? await Task.mmjSleep(for: .seconds(1.5))
            state("editor opened from B")
            MailboxEditorWindowController.debugSidebar?.debugSetExpanded(other, false)
            try? await Task.mmjSleep(for: .seconds(0.5))
            state("closed in the editor")
            sb.debugSetExpanded(other, true)
            try? await Task.mmjSleep(for: .seconds(0.5))
            state("opened again in B")
            MailboxEditorWindowController.show(key: "unified.inbox", model: AppModel.shared, over: a.window)
            try? await Task.mmjSleep(for: .seconds(1.5))
            state("editor opened from A")
            sb.debugSetExpanded(other, false)
            try? await Task.mmjSleep(for: .seconds(0.5))
            state("closed in B")
            sa.debugSetExpanded(other, false)
            try? await Task.mmjSleep(for: .seconds(0.5))
            state("closed in A")
            // As they were.
            sa.debugSetExpanded(row, rowWas == "open")
            sa.debugSetExpanded(other, otherWas == "open")
            MailboxEditorWindowController.debugSidebar?.view.window?.close()
            NSLog("MMJ expansion: done")
        }

        /// The sidebar drawn to `dir`: dark and light; its top and its Sources; the sidebar focused (its
        /// selection emphasized), the list focused, and the app inactive; and a name being renamed. Each
        /// state is also logged for `screencapture -l` (as on screen), which waits for it.
        private func debugSidebarPixels(_ dir: String) async {
            guard let controller = windowController, let window = controller.window else { return }
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            let sidebar = controller.debugSidebarController
            controller.debugSelectSidebar(key: "account.dev-alice")
            try? await Task.mmjSleep(for: .seconds(3))
            func snap(_ name: String) async {
                let view = sidebar.view
                if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/side-\(name).png"))
                }
                let frame = view.convert(view.bounds, to: nil)
                NSLog("MMJ sidebar pixels: capture \(window.windowNumber) \(name) active \(NSApp.isActive) key \(window.isKeyWindow) frame \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))")
                try? await Task.mmjSleep(for: .seconds(1.5))
            }
            for appearance in ["dark", "light"] {
                NSApp.appearance = NSAppearance(named: appearance == "light" ? .aqua : .darkAqua)
                for place in ["top", "sources"] {
                    if place == "top" { sidebar.debugScrollToTop() } else { sidebar.debugScrollToRow(key: "header.sources") }
                    controller.debugFocus("sidebar")
                    try? await Task.mmjSleep(for: .seconds(0.8))
                    sidebar.debugEmphasize()
                    await snap("\(appearance)-\(place)-focused")
                    controller.debugFocus("list")
                    try? await Task.mmjSleep(for: .seconds(0.8))
                    await snap("\(appearance)-\(place)-list")
                }
            }
            NSApp.appearance = NSAppearance(named: .darkAqua)
            // An account offline: its name red, " (offline)" after it, truncated in the middle if need be.
            sidebar.debugScrollToRow(key: "header.sources")
            sidebar.debugShow(key: "account.dev-carol", offline: true)
            try? await Task.mmjSleep(for: .seconds(0.5))
            await snap("dark-offline")
            sidebar.debugShow(key: "account.dev-carol", offline: false)
            // A busy row: its spinner in place of the badge, gone after.
            sidebar.debugShow(key: "account.dev-alice", busy: true)
            NSLog("MMJ sidebar pixels: busy: \(sidebar.debugCellViews(key: "account.dev-alice"))")
            sidebar.debugShow(key: "account.dev-alice", busy: false)
            NSLog("MMJ sidebar pixels: not busy: \(sidebar.debugCellViews(key: "account.dev-alice"))")
            sidebar.debugDragImage(key: "account.dev-alice", to: "\(dir)/drag.png")
            sidebar.debugScrollToTop()
            NSLog("MMJ sidebar pixels: rows \(sidebar.debugRowViews)")
            if sidebar.debugBeginRename(key: "smart.2") {
                try? await Task.mmjSleep(for: .seconds(0.8))
                await snap("dark-rename")
                sidebar.debugFinishRename(nil)
                try? await Task.mmjSleep(for: .seconds(0.8))
                await snap("dark-renamed")
            } else {
                NSLog("MMJ sidebar pixels: couldn't rename")
            }
            NSApp.appearance = nil
            NSLog("MMJ sidebar pixels: done")
        }

        private func debugWindowNext(_ controller: MainWindowController) async {
            _ = controller.debugReturn(focus: "list", row: 0)
            try? await Task.mmjSleep(for: .seconds(2))
            guard let message = MessageWindowController.debugShown.first, let window = message.window else { return NSLog("MMJ next: no window") }
            let before = (message.messageIDs, window.title)
            message.archiveMessages(nil)
            try? await Task.mmjSleep(for: .seconds(2))
            NSLog("MMJ next: archived \(before.0) “\(before.1)” → window shows \(message.messageIDs) “\(window.title)” \(message.debugShowing) open=\(window.isVisible) list selected=\(controller.debugSelectedRows.map(\.id))")
            window.undoManager?.undo()
            try? await Task.mmjSleep(for: .seconds(2))
            NSLog("MMJ next: after Undo list selected=\(controller.debugSelectedRows.map(\.id))")
            message.close()
        }

        /// Return on a message opens its window (not from the sidebar); its toolbar acts on it through the
        /// main window (Flag shows in the list at once, Undo there takes it back); closing forgets it.
        private func debugOpenMessage(_ controller: MainWindowController) async {
            NSLog("MMJ open: Return in sidebar taken=\(controller.debugReturn(focus: "sidebar", row: -1)) windows=\(MessageWindowController.debugShown.count)")
            let taken = controller.debugReturn(focus: "list", row: 0)
            try? await Task.mmjSleep(for: .seconds(2))
            let shown = MessageWindowController.debugShown
            NSLog("MMJ open: Return in list taken=\(taken) windows=\(shown.count) selected=\(controller.debugSelectedRows)")
            guard let message = shown.first, let window = message.window else { return }
            NSLog("MMJ open: window “\(window.title)” ids=\(message.messageIDs) \(message.debugShowing) frame=\(NSStringFromRect(window.frame)) visible=\(window.isVisible)")
            window.toolbar?.validateVisibleItems()
            let items = window.toolbar?.items.map { item -> String in
                let buttons = (item.view as? NSStackView)?.arrangedSubviews.compactMap { $0 as? NSButton } ?? []
                return "\(item.itemIdentifier.rawValue)[\(buttons.map { "\($0.toolTip ?? "?")\($0.isEnabled ? "" : " (off)")" }.joined(separator: ", "))]"
            } ?? []
            NSLog("MMJ open: toolbar \(items.joined(separator: " "))")
            capture(window, "message")
            message.toggleFlag(nil)
            try? await Task.mmjSleep(for: .seconds(1))
            NSLog("MMJ open: after Flag selected=\(controller.debugSelectedRows) undo=\(window.undoManager?.undoActionName ?? "-") same=\(window.undoManager === controller.window?.undoManager)")
            window.undoManager?.undo()
            try? await Task.mmjSleep(for: .seconds(1))
            NSLog("MMJ open: after Undo selected=\(controller.debugSelectedRows)")
            _ = controller.debugReturn(focus: "list", row: 0)
            try? await Task.mmjSleep(for: .milliseconds(500))
            NSLog("MMJ open: Return again windows=\(MessageWindowController.debugShown.count)")
            message.close()
            try? await Task.mmjSleep(for: .milliseconds(500))
            NSLog("MMJ open: closed windows=\(MessageWindowController.debugShown.count)")
        }

        private func writeSnapshot(of window: NSWindow?, to path: String) {
            guard let frameView = window?.contentView?.superview,
                let rep = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds)
            else { return }
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
        }
    #endif

    @objc func showSettings(_ sender: Any?) {
        SettingsWindowController.shared.show()
    }

    @objc func checkForUpdate(_ sender: Any?) {
        SoftwareUpdater.shared.check(userInitiated: true)
    }

    /// About MailMateJ: AppKit's panel as MailMate's, its version naming the build and the commit it's
    /// from, then the credits (see `aboutCredits`) and the copyright (Info.plist's).
    @objc func showAbout(_ sender: Any?) {
        let info = Bundle.main.infoDictionary ?? [:]
        let build = [info["CFBundleVersion"] as? String, info["MMJCommit"] as? String].compactMap { $0 }.joined(separator: " · ")
        NSApp.orderFrontStandardAboutPanel(options: [.version: build, .credits: Self.aboutCredits()])
    }

    /// As MailMate's credits (measured at 1x): centered, SF 11, a heading's line medium, each line 27 pt
    /// under the last, "—" between parts; the libraries with links to them and to their notices.
    private static func aboutCredits() -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.paragraphSpacing = 27 - ceil(NSFont.systemFont(ofSize: 11).ascender - NSFont.systemFont(ofSize: 11).descender)
        let credits = NSMutableAttributedString()
        // A line's parts, " · " between them (`joined`: run together, as one phrase).
        func line(_ parts: [(text: String, link: URL?)], heading: Bool = false, joined: Bool = false) {
            for (index, part) in parts.enumerated() {
                if index > 0, !joined { credits.append(NSAttributedString(string: " · ")) }
                var attributes: [NSAttributedString.Key: Any] = [:]
                if let link = part.link { attributes[.link] = link }
                if heading { attributes[.font] = NSFont.systemFont(ofSize: 11, weight: .medium) }
                credits.append(NSAttributedString(string: part.text, attributes: attributes))
            }
            credits.append(NSAttributedString(string: "\n"))
        }
        func license(_ file: String) -> URL? { Bundle.main.url(forResource: file, withExtension: "txt", subdirectory: "Licenses") }
        line([("A MailMate-style mail client for JMAP and Gmail", nil)])
        line([("—", nil)])
        line([("Programmed by", nil)], heading: true)
        line([("Felix-Andre Lee", nil)])
        line([("with ", nil), ("Claude Code", URL(string: "https://claude.com/claude-code")), (" by Anthropic", nil)], joined: true)
        line([("—", nil)])
        line([("Design after MailMate by", nil)], heading: true)
        line([("Freron Software", URL(string: "https://freron.com"))])
        line([("Not affiliated with Freron Software", nil)])
        line([("—", nil)])
        line([("Open-source software", nil)], heading: true)
        line([("GRDB.swift", URL(string: "https://github.com/groue/GRDB.swift")), ("License", license("GRDB.swift-LICENSE"))])
        line([("swift-markdown", URL(string: "https://github.com/swiftlang/swift-markdown")),
              ("License", license("swift-markdown-LICENSE")), ("Notice", license("swift-markdown-NOTICE"))])
        line([("swift-cmark", URL(string: "https://github.com/swiftlang/swift-cmark")), ("License", license("swift-cmark-COPYING"))])
        credits.deleteCharacters(in: NSRange(location: credits.length - 1, length: 1))  // no last line break
        let all = NSRange(location: 0, length: credits.length)
        credits.addAttribute(.paragraphStyle, value: paragraph, range: all)
        credits.enumerateAttribute(.font, in: all) { font, range, _ in
            if font == nil { credits.addAttribute(.font, value: NSFont.systemFont(ofSize: 11), range: range) }
        }
        credits.addAttribute(.foregroundColor, value: NSColor.labelColor, range: all)
        return credits
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Unsent messages are saved as drafts first. Then, with changes still on their way to the servers,
    /// it waits for them (see QuitProgress) and quits once they're done. The wait isn't held inside the
    /// quit itself: while AppKit waits on a quit, the main actor's tasks don't run, so the work could
    /// never finish. The quit is called off, and made again when the work is done.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quittingAfterWork { return .terminateNow }
        let saving = ComposeWindowController.saveUnsentBeforeQuit { saved in
            if saved { self.quitAfterPendingWork() }  // else the one not saved says why, and the app stays
        }
        if saving { return .terminateCancel }
        guard let model = AppModel.shared, model.pendingWork > 0 else { return .terminateNow }
        quitAfterPendingWork()
        return .terminateCancel
    }

    /// Set once the server work is done, to let the final quit through.
    private var quittingAfterWork = false

    private func quitAfterPendingWork() {
        guard let model = AppModel.shared else { return NSApp.terminate(nil) }
        QuitProgress.wait(for: model) { [weak self] quit in
            guard quit else { return }
            self?.quittingAfterWork = true
            NSApp.terminate(nil)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { windowController?.showWindow(nil) }
        return true
    }

    /// File ▸ New Viewer Window with no viewer window in front (a viewer's own handles it otherwise).
    @objc func newViewerWindow(_ sender: Any?) {
        MainWindowController.openViewer(model: AppModel.shared, key: nil, from: nil, asTab: false)
    }
}

@MainActor
enum MainMenu {
    static func build() -> NSMenu {
        let main = NSMenu()

        let app = submenu(main, appName)
        app.addItem(withTitle: "About \(appName)", action: #selector(AppDelegate.showAbout(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Settings…", action: #selector(AppDelegate.showSettings(_:)), keyEquivalent: ",")
        app.addItem(withTitle: "Check for Update", action: #selector(AppDelegate.checkForUpdate(_:)), keyEquivalent: "")
        app.addItem(.separator())
        let services = NSMenu()
        app.addItem(withTitle: "Services", action: nil, keyEquivalent: "").submenu = services
        NSApp.servicesMenu = services
        app.addItem(.separator())
        app.addItem(withTitle: "Hide \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            .keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        // File, Edit and View grouped as MailMate groups them, with the commands MailMateJ has.
        let file = submenu(main, "File")
        file.addItem(withTitle: "New Message", action: #selector(MainWindowController.newMessage(_:)), keyEquivalent: "n")
        file.addItem(withTitle: "New Viewer Window", action: #selector(AppDelegate.newViewerWindow(_:)), keyEquivalent: "n")
            .keyEquivalentModifierMask = [.command, .option]
        file.addItem(withTitle: "Open Message", action: #selector(MainWindowController.openMessages(_:)), keyEquivalent: "o")
        // With ⇧ (⇧⌘O), each message in a window of its own, as MailMate's.
        let separately = file.addItem(withTitle: "Open Message", action: #selector(MainWindowController.openMessagesSeparately(_:)), keyEquivalent: "O")
        separately.keyEquivalentModifierMask = [.command, .shift]
        separately.isAlternate = true
        file.addItem(.separator())
        file.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        file.addItem(.separator())
        file.addItem(withTitle: "Add Account…", action: #selector(MainWindowController.addAccount(_:)), keyEquivalent: "")

        let edit = submenu(main, "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        // MailMate's Edit ▸ Find: the toolbar's search, and finding in the message shown.
        let find = NSMenu(title: "Find")
        for (title, action, key, modifiers) in [
            ("Search All Messages", #selector(MainWindowController.focusSearch(_:)), "f", NSEvent.ModifierFlags([.command, .option])),
            ("Find…", #selector(MainWindowController.findInMessage(_:)), "f", [.command]),
            ("Find Next", #selector(MainWindowController.findNextInMessage(_:)), "g", [.command]),
            ("Find Previous", #selector(MainWindowController.findPreviousInMessage(_:)), "g", [.command, .shift]),
            ("Use Selection for Find", #selector(MainWindowController.useSelectionForFind(_:)), "e", [.command]),
        ] {
            find.addItem(withTitle: title, action: action, keyEquivalent: key).keyEquivalentModifierMask = modifiers
        }
        edit.addItem(withTitle: "Find", action: nil, keyEquivalent: "").submenu = find

        let view = submenu(main, "View")
        view.addItem(withTitle: "Organize by Thread", action: #selector(MainWindowController.toggleThreads(_:)), keyEquivalent: "T")
        view.addItem(.separator())
        view.addItem(withTitle: "Show Raw Message", action: #selector(MainWindowController.toggleRawMessage(_:)), keyEquivalent: "u")
            .keyEquivalentModifierMask = [.command, .option]
        view.addItem(.separator())
        view.addItem(withTitle: "Back in History", action: #selector(MainWindowController.goBack(_:)), keyEquivalent: "[")
        view.addItem(withTitle: "Forward in History", action: #selector(MainWindowController.goForward(_:)), keyEquivalent: "]")
        view.addItem(.separator())
        view.addItem(withTitle: "Toggle Sidebar", action: #selector(NSSplitViewController.toggleSidebar(_:)), keyEquivalent: "s")
            .keyEquivalentModifierMask = [.command, .control]
        view.addItem(.separator())
        view.addItem(withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.command, .control]

        // MailMate's Mailbox menu: New Smart Mailbox, the selected mailbox's commands (filled in as the
        // menu opens), then syncing.
        let mailbox = submenu(main, "Mailbox")
        mailbox.addItem(withTitle: "New Smart Mailbox", action: #selector(MainWindowController.newSmartMailbox(_:)), keyEquivalent: "n")
            .keyEquivalentModifierMask = [.command, .control]
        mailbox.addItem(MailboxMenu.shared.applyRules)
        mailbox.addItem(withTitle: "Synchronize", action: #selector(MainWindowController.synchronize(_:)), keyEquivalent: "N")
        mailbox.delegate = MailboxMenu.shared

        // MailMate's Message menu and shortcuts, for the commands MailMateJ has.
        let message = submenu(main, "Message")
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!), up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        func add(
            _ menu: NSMenu, _ title: String, _ action: Selector, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command
        ) {
            menu.addItem(withTitle: title, action: action, keyEquivalent: key).keyEquivalentModifierMask = modifiers
        }
        add(message, "Send", #selector(ComposeWindowController.sendMessage(_:)), "d", [.command, .shift])
        message.addItem(.separator())
        add(message, "Reply", #selector(MainWindowController.reply(_:)), "r")
        add(message, "Reply All", #selector(MainWindowController.replyAll(_:)), "r", [.command, .shift])
        add(message, "Forward", #selector(MainWindowController.forward(_:)), "f", [.command, .shift])
        add(message, "Move to Archive", #selector(MainWindowController.archiveMessages(_:)), "m", [.command, .shift])
        add(message, "Move to Junk", #selector(MainWindowController.junkMessages(_:)), "j", [.command, .shift])
        add(message, "Move to Mailbox…", #selector(MainWindowController.moveToMailbox(_:)), "t", [.command, .option])
        add(message, "Delete", #selector(MainWindowController.deleteMessages(_:)), "\u{8}", [])  // Shown as ⌫; the key itself is handled by the key bindings.
        message.addItem(.separator())
        let flag = NSMenu(title: "Flag")
        add(flag, "Flag", #selector(MainWindowController.flagMessages(_:)))
        add(flag, "Unflag", #selector(MainWindowController.unflagMessages(_:)))
        message.addItem(withTitle: "Flag", action: nil, keyEquivalent: "").submenu = flag
        add(message, "Mark as Unread", #selector(MainWindowController.toggleReadState(_:)), "u", [.command, .shift])
        message.addItem(.separator())
        add(message, "Next Message", #selector(MainWindowController.nextMessage(_:)), down)
        add(message, "Previous Message", #selector(MainWindowController.previousMessage(_:)), up)
        add(message, "Next Unread Message", #selector(MainWindowController.nextUnreadMessage(_:)), down, [.command, .option])
        add(message, "Previous Unread Message", #selector(MainWindowController.previousUnreadMessage(_:)), up, [.command, .option])
        message.addItem(.separator())
        add(message, "Next Thread", #selector(MainWindowController.nextThread(_:)), down, [.command, .control])
        add(message, "Previous Thread", #selector(MainWindowController.previousThread(_:)), up, [.command, .control])
        add(message, "Next Unread Thread", #selector(MainWindowController.nextUnreadThread(_:)), down, [.command, .control, .option])
        add(message, "Previous Unread Thread", #selector(MainWindowController.previousUnreadThread(_:)), up, [.command, .control, .option])
        add(message, "Root of Thread", #selector(MainWindowController.rootOfThread(_:)), "r", [.command, .control])
        add(message, "Last of Thread", #selector(MainWindowController.lastOfThread(_:)), "l", [.command, .control])
        message.addItem(.separator())
        add(message, "Save Attachments…", #selector(MainWindowController.saveAttachments(_:)), "a", [.command, .option, .shift])
        add(message, "Quick Look Attachments…", #selector(MainWindowController.quickLookAttachments(_:)), "y")
        add(message, "Open Attachments", #selector(MainWindowController.openAttachments(_:)), "\r", [.command, .option])
        message.addItem(.separator())
        add(message, "Show in Finder", #selector(MainWindowController.showInFinder(_:)))
        message.addItem(.separator())
        add(message, "Go to Mailbox…", #selector(MainWindowController.goToMailbox(_:)), "t")

        let window = submenu(main, "Window")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        NSApp.windowsMenu = window

        return main
    }

    /// Fills the Mailbox menu with the selected mailbox's commands each time it opens, between New Smart
    /// Mailbox and Synchronize (which stay, for their shortcuts), naming the mailbox in Synchronize.
    @MainActor
    final class MailboxMenu: NSObject, NSMenuDelegate, NSMenuItemValidation {
        static let shared = MailboxMenu()

        /// Apply Rules of “…”, kept too for its submenu's shortcuts: put in place of the one made for the
        /// selected mailbox, taking its title. Its own action, so validation can grey it out for a mailbox
        /// without rules (a submenu's item is otherwise always enabled), which turns the shortcuts off too.
        lazy var applyRules: NSMenuItem = {
            let item = NSMenuItem(title: "Apply Rules", action: nil, keyEquivalent: "")
            item.submenu = SidebarViewController.applyRulesMenu(for: nil)
            item.target = self
            item.action = #selector(applyRulesParent(_:))
            return item
        }()

        @objc private func applyRulesParent(_ sender: Any?) {}  // never sent: the item opens its submenu

        func validateMenuItem(_ item: NSMenuItem) -> Bool {
            item.action != #selector(applyRulesParent(_:)) || controller?.shownMailboxHasRules == true
        }

        private var controller: MainWindowController? {
            NSApp.mainWindow?.windowController as? MainWindowController
                ?? NSApp.windows.lazy.compactMap { $0.windowController as? MainWindowController }.first
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            guard let newSmart = menu.items.first(where: { $0.action == #selector(MainWindowController.newSmartMailbox(_:)) }),
                let synchronize = menu.items.first(where: { $0.action == #selector(MainWindowController.synchronize(_:)) })
            else { return }
            menu.removeAllItems()
            menu.addItem(newSmart)
            let controller = self.controller
            let groups = controller?.mailboxMenuGroups ?? []
            for group in groups {
                menu.addItem(.separator())
                for item in group {
                    if item.identifier == SidebarViewController.applyRulesID {
                        applyRules.title = item.title
                        menu.addItem(applyRules)
                    } else {
                        menu.addItem(item)
                    }
                }
            }
            menu.addItem(.separator())
            synchronize.title = controller?.synchronizeTitle ?? "Synchronize"
            menu.addItem(synchronize)
            controller?.syncStatusItems.forEach(menu.addItem)
        }
    }

    private static func submenu(_ main: NSMenu, _ title: String) -> NSMenu {
        let menu = NSMenu(title: title)
        main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = menu
        return menu
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
#if DEBUG
    debugLaunchSleep("main")
#endif
app.run()
