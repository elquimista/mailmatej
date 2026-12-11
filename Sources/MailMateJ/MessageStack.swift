import AppKit
import MailStore
import MailSync
import WebKit

/// Several selected messages shown together, as MailMate shows them (see `MessageStackPage`): one page
/// in one web view, so a hundred messages take one web process, not a hundred (WebKit starts one per
/// web view). The page and each message's content are served from here (the mmj-stack scheme, so the
/// frames load with scripts off and share the page's origin); the app's scripts, in their own world,
/// size each message's frame to its content and pass on clicks on the bars and attachments.
@MainActor
final class MessageStack: NSObject, WKURLSchemeHandler, WKScriptMessageHandler, WKNavigationDelegate {
    private let model: AppModel
    private(set) var webView: MessageWebView!
    private let partHandler: EmbeddedPartSchemeHandler
    /// The page's height changed (points).
    var onHeight: (CGFloat) -> Void = { _ in }
    /// The page or a message's content loaded (what's marked goes on it too).
    var onContentLoaded: () -> Void = {}

    /// The messages shown, oldest first.
    private(set) var ids: [Int64] = []
    private var selectionSet: Set<Int64> = []
    private var page = ""
    /// Bumped with each new set of messages: work for an earlier one is dropped.
    private var generation = 0
    private var accounts: [Int64: String] = [:]
    /// Messages whose remote content the user loaded.
    private var remoteIDs: Set<Int64> = []
    /// Each message's frame's content, bumped when it's to load anew.
    private var frameGenerations: [Int64: Int] = [:]
    private var bars: [Int64: MessagePage.Bar] = [:]
    private var parts: [Int64: [MessagePart]] = [:]
    private var files: [Int64: [MessageStackPage.Attachment]] = [:]
    private var shownDownloadAll = 0
    private var appliedBlockAll: Bool?
    private var stopped = Set<ObjectIdentifier>()
    private var loadTask: Task<Void, Never>?
    private var downloadAllTask: Task<Void, Never>?
    private var frameTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    /// Bodies being downloaded, a few at a time (a hundred at once would flood the server).
    private var fetching = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    /// Local body/HTML preparations in flight, bounded so 100 iframes don't stampede the pool.
    private var preparing = 0
    private var waitingPrepare: [CheckedContinuation<Void, Never>] = []

    init(model: AppModel) {
        self.model = model
        partHandler = EmbeddedPartSchemeHandler(model: model)
        super.init()
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        config.setURLSchemeHandler(self, forURLScheme: MessageStackPage.scheme)
        config.setURLSchemeHandler(partHandler, forURLScheme: MessageHTML.cidScheme)
        let scripts = config.userContentController
        scripts.addUserScript(WKUserScript(
            source: MessageViewController.heightScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        // The single message's marking, then the stack's own over it (every card's fields and content).
        scripts.addUserScript(WKUserScript(
            source: MessageViewController.markScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        scripts.addUserScript(WKUserScript(source: Self.pageScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        scripts.addUserScript(WKUserScript(source: Self.frameScript, injectionTime: .atDocumentEnd, forMainFrameOnly: false, in: .defaultClient))
        scripts.add(WeakMessageHandler(self), contentWorld: .defaultClient, name: "mmjHeight")
        scripts.add(WeakMessageHandler(self), contentWorld: .defaultClient, name: "mmjStack")
        webView = MessageWebView(frame: .zero, configuration: config)
        // Clear between the cards, so the pane's background shows there (WebKit otherwise paints its own).
        webView.setValue(false, forKey: "drawsBackground")
        webView.navigationDelegate = self
        webView.allowsMagnification = true
    }

    /// Shows these messages, oldest first as MailMate stacks them (the same ones again change nothing).
    /// Returns whether the selection changed.
    @discardableResult
    func show(_ selection: [Int64]) -> Bool {
        let wanted = Set(selection)
        guard wanted != selectionSet else { return false }
        cancelWork()
        generation += 1
        selectionSet = wanted
        ids = []
        page = ""
        (accounts, remoteIDs, frameGenerations, bars, parts, files, shownDownloadAll) = ([:], [], [:], [:], [:], [:], 0)
        partHandler.allowedMessageIDs = wanted
        webView.resetHover()
        let current = generation
        let unique = Array(wanted)
        let store = model.store
        let detailsOpen = UserDefaults.standard.bool(forKey: "RemoteContentDetailsShown")
        loadTask = Task {
            let details = await Task.detached(priority: .userInitiated) {
                (try? store.details(ids: unique)) ?? [:]
            }.value
            guard !Task.isCancelled, current == generation else { return }
            let ordered = details.values.sorted { ($0.receivedAt, $0.id) < ($1.receivedAt, $1.id) }
            ids = ordered.map(\.id)
            var cards: [MessageStackPage.Card] = []
            cards.reserveCapacity(ordered.count)
            for detail in ordered {
                accounts[detail.id] = detail.accountId
                let fields = MessageViewController.fields(of: detail).map { MessageStackPage.Field($0.label, $0.value, searched: $0.searched) }
                cards.append(MessageStackPage.Card(id: detail.id, fields: fields))
            }
            partHandler.allowedMessageIDs = Set(ids)
            page = MessageStackPage.html(cards: cards, detailsOpen: detailsOpen)
            await applyRules()
            guard !Task.isCancelled, current == generation else { return }
            webView.load(URLRequest(url: URL(string: MessageStackPage.pageURL.absoluteString + "?\(current)")!))
        }
        return true
    }

    /// Shows nothing (another view took its place).
    func clear() {
        guard !selectionSet.isEmpty || !ids.isEmpty else { return }
        cancelWork()
        generation += 1
        selectionSet = []
        ids = []
        page = ""
        (accounts, remoteIDs, frameGenerations, bars, parts, files, shownDownloadAll) = ([:], [], [:], [:], [:], [:], 0)
        partHandler.allowedMessageIDs = []
        webView.loadHTMLString("", baseURL: nil)
    }

    private func cancelWork() {
        loadTask?.cancel()
        loadTask = nil
        downloadAllTask?.cancel()
        downloadAllTask = nil
        for task in frameTasks.values { task.cancel() }
        frameTasks.removeAll()
    }

    // MARK: Remote content

    /// Remote content loads only for messages the user loaded it for, and only with the strict and
    /// script rules in place (fail closed). The rest stay blocked by their own page's policy; the block-all
    /// rules go too while none is loaded.
    private func remoteAllowed(_ id: Int64) -> Bool {
        remoteIDs.contains(id) && MessageViewController.strictRules != nil && MessageViewController.scriptRules != nil
    }

    private func applyRules() async {
        if let preparing = MessageViewController.preparingRules { await preparing.value }
        let blockAll = remoteIDs.isEmpty
        guard appliedBlockAll != blockAll else { return }
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        if let scripts = MessageViewController.scriptRules { controller.add(scripts) }
        if let strict = MessageViewController.strictRules { controller.add(strict) }
        if blockAll, let all = MessageViewController.blockAllRules { controller.add(all) }
        if MessageViewController.scriptRules != nil && MessageViewController.strictRules != nil && MessageViewController.blockAllRules != nil {
            appliedBlockAll = blockAll
        }
    }

    /// Loads (or blocks again) the messages' remote content: their frames load anew.
    private func setRemote(_ changed: [Int64], _ on: Bool) {
        guard !changed.isEmpty else { return }
        for id in changed {
            if on { remoteIDs.insert(id) } else { remoteIDs.remove(id) }
        }
        let current = generation
        Task {
            await applyRules()
            guard current == generation else { return }
            for id in changed {
                let next = (frameGenerations[id] ?? 0) + 1
                frameGenerations[id] = next
                webView.callAsyncJavaScript(
                    "window.mmjFrame && mmjFrame(id, url)", arguments: ["id": id, "url": MessageStackPage.frameURL(id: id, generation: next)],
                    in: nil, in: .defaultClient)
            }
        }
    }

    /// What Download All loads: the remote content not loaded yet that isn't strictly blocked.
    private var downloadAll: Int {
        bars.values.filter { !$0.loaded }.reduce(0) { $0 + $1.remote - $1.strict }
    }

    /// Puts the message's attachments and bar in its card; updates other cards' Download All buttons
    /// in place once via a short debounce instead of rebuilding every card's DOM on every frame load.
    private func fill(_ id: Int64) {
        guard parts[id] != nil else { return }
        let total = downloadAll
        let html = MessageStackPage.extras(attachments: files[id] ?? [], bar: bars[id], downloadAll: total)
        webView.callAsyncJavaScript("window.mmjFill && mmjFill(id, html)", arguments: ["id": id, "html": html], in: nil, in: .defaultClient)
        guard total != shownDownloadAll else { return }
        shownDownloadAll = total
        scheduleDownloadAllSync()
    }

    private func scheduleDownloadAllSync() {
        downloadAllTask?.cancel()
        let current = generation
        downloadAllTask = Task { [weak self] in
            try? await Task.mmjSleep(for: .milliseconds(50))
            guard !Task.isCancelled, let self, current == self.generation else { return }
            self.downloadAllTask = nil
            let total = self.downloadAll
            self.shownDownloadAll = total
            let showIDs = self.ids.filter { id in
                guard let bar = self.bars[id], !bar.loaded else { return false }
                return total > bar.remote - bar.strict
            }
            self.webView.callAsyncJavaScript(
                "window.mmjUpdateDownloadAll && mmjUpdateDownloadAll(total, showIDs)",
                arguments: ["total": total, "showIDs": showIDs], in: nil, in: .defaultClient)
        }
    }

    // MARK: Serving

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url else { return task.didFailWithError(URLError(.badURL)) }
        if url.path.isEmpty || url.path == "/" { return respond(task, page, policy: nil) }
        guard let (id, _) = MessageStackPage.frame(of: url), ids.contains(id) else {
            return task.didFailWithError(URLError(.fileDoesNotExist))
        }
        let key = ObjectIdentifier(task)
        let current = generation
        frameTasks[key] = Task {
            defer {
                frameTasks.removeValue(forKey: key)
                stopped.remove(key)
            }
            let (html, remote) = await content(of: id)
            guard !Task.isCancelled, !stopped.contains(key), current == generation else { return }
            respond(task, html, policy: MessagePage.csp(remote: remote))
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        let key = ObjectIdentifier(task)
        stopped.insert(key)
        frameTasks.removeValue(forKey: key)?.cancel()
    }

    private func respond(_ task: any WKURLSchemeTask, _ html: String, policy: String?) {
        guard let url = task.request.url else { return }
        var headers = ["Content-Type": "text/html; charset=utf-8"]
        if let policy { headers["Content-Security-Policy"] = policy }
        task.didReceive(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!)
        task.didReceive(Data(html.utf8))
        task.didFinish()
    }

    /// A message's page, as the single message view makes it (downloaded first if it isn't stored), and
    /// whether its remote content may load; its attachments and bar go in its card meanwhile.
    private func content(of id: Int64) async -> (String, Bool) {
        let current = generation
        guard let accountId = accounts[id] else { return (status("Message Not Found"), false) }
        await startPreparing()
        defer { finishPreparing() }
        guard !Task.isCancelled, current == generation else { return ("", false) }
        let store = model.store
        let remote = remoteAllowed(id)
        var body = await Task.detached(priority: .userInitiated) {
            try? store.body(messageId: id)
        }.value
        guard !Task.isCancelled, current == generation else { return ("", false) }
        if body == nil {
            await startFetching()
            defer { finishFetching() }
            guard !Task.isCancelled, current == generation else { return ("", false) }
            do {
                body = try await model.fetchBody(messageId: id, accountId: accountId)
            } catch let offline as SyncCoordinator.AccountOffline {
                return (status(offline.localizedDescription), false)
            } catch {
                return (status("Couldn’t load this message. " + AppModel.describe(error)), false)
            }
        }
        guard let body, !Task.isCancelled, current == generation else { return ("", false) }
        let (messageParts, prepared, renderedPage) = await Task.detached(priority: .userInitiated) { () -> ([MessagePart], PreparedHTML?, String) in
            let messageParts = MessageViewController.attachments(messageId: id, html: body.html, store: store)
            guard let html = body.html else {
                let plainPage = MessagePage.html(content: MessagePage.plainHTML(body.text ?? ""), plain: true, remote: false, adaptive: true, stacked: true)
                return (messageParts, nil, plainPage)
            }
            let prepared = MessageHTML.prepare(html, messageId: id, blockRemote: !remote)
            let adaptive = MessagePage.adapts(prepared.html, plain: false)
            let page = MessagePage.html(content: prepared.html, plain: false, remote: remote, adaptive: adaptive, stacked: true)
            return (messageParts, prepared, page)
        }.value
        guard !Task.isCancelled, current == generation else { return ("", false) }
        parts[id] = messageParts
        files[id] = messageParts.map { part in
            let shown = MessageViewController.headerAttachment(part)
            return MessageStackPage.Attachment(name: shown.name, size: shown.size, icon: Self.dataURL(shown.icon))
        }
        if let prepared {
            bars[id] = prepared.remoteCount == 0 ? nil : MessagePage.Bar(resources: prepared.resources, loaded: remote)
        } else {
            bars[id] = nil
        }
        fill(id)
        return (renderedPage, prepared != nil ? remote : false)
    }

    private func status(_ text: String) -> String {
        MessagePage.html(content: "<p class=\"status\">\(MessagePage.escape(text))</p>", plain: false, remote: false, adaptive: true, stacked: true)
    }

    private func startFetching() async {
        if fetching < 4 {
            fetching += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func finishFetching() {
        if waiting.isEmpty { fetching -= 1 } else { waiting.removeFirst().resume() }
    }

    private func startPreparing() async {
        if preparing < 6 {
            preparing += 1
            return
        }
        await withCheckedContinuation { waitingPrepare.append($0) }
    }

    private func finishPreparing() {
        if waitingPrepare.isEmpty { preparing -= 1 } else { waitingPrepare.removeFirst().resume() }
    }

    /// The icon as a data: URL, made once per icon (the single view keeps one per file type).
    private static var iconURLs: [ObjectIdentifier: String] = [:]

    private static func dataURL(_ image: NSImage) -> String? {
        if let known = iconURLs[ObjectIdentifier(image)] { return known }
        guard let rep = image.representations.first as? NSBitmapImageRep, let png = rep.representation(using: .png, properties: [:])
        else { return nil }
        let url = "data:image/png;base64," + png.base64EncodedString()
        iconURLs[ObjectIdentifier(image)] = url
        return url
    }

    // MARK: The page's messages

    nonisolated func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        MainActor.assumeIsolated {
            if message.name == "mmjHeight" {
                if let height = (message.body as? NSNumber)?.doubleValue { onHeight(min(CGFloat(height) * webView.magnification, 2_000_000)) }
                return
            }
            if (message.body as? [String: Any])?["action"] as? String == "loaded" { return onContentLoaded() }
            guard let body = message.body as? [String: Any], let id = (body["id"] as? NSNumber)?.int64Value, ids.contains(id),
                let action = body["action"] as? String
            else { return }
            switch action {
            case MessagePage.Action.load.rawValue: setRemote([id], true)
            case MessagePage.Action.reload.rawValue: setRemote([id], false)
            case "loadAll": setRemote(ids.filter { bars[$0].map { !$0.loaded && $0.remote > $0.strict } ?? false }, true)
            case "toggle": UserDefaults.standard.set(body["open"] as? Bool ?? false, forKey: "RemoteContentDetailsShown")
            case "open": openAttachment(of: id, (body["index"] as? NSNumber)?.intValue ?? -1)
            default: break
            }
        }
    }

    private func openAttachment(of id: Int64, _ index: Int) {
        guard let parts = parts[id], parts.indices.contains(index), let accountId = accounts[id] else { return }
        let part = parts[index]
        Task {
            do {
                NSWorkspace.shared.open(try await model.attachmentFile(messageId: id, index: index, accountId: accountId, part: part))
            } catch {
                let alert = NSAlert()
                alert.messageText = "Couldn’t get “\(AppModel.fileName(for: part))”."
                alert.informativeText = AppModel.describe(error)
                if let window = webView.window { alert.beginSheetModal(for: window, completionHandler: nil) } else { alert.runModal() }
            }
        }
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if !ids.isEmpty { onContentLoaded() }
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url else { return decisionHandler(.cancel) }
        if navigationAction.navigationType == .linkActivated {
            // Clicked links open in the browser (only web and mail links).
            if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
            return decisionHandler(.cancel)
        }
        // Only the pages served here (and the empty one). Anything else, such as a meta refresh to a
        // remote page where the message's policy would no longer apply, is refused.
        decisionHandler(url.scheme == "about" || url.scheme == MessageStackPage.scheme ? .allow : .cancel)
    }

    #if DEBUG
        /// Each card as drawn: its frame's height, its bar and buttons, its attachments, and its content's
        /// background (white for a light-only email in a dark stack).
        func debugCards() async -> String {
            let result = try? await webView.callAsyncJavaScript(
                """
                return [...document.querySelectorAll('mmj-card')].map(c => {
                  const f = c.querySelector('iframe'), d = f && f.contentDocument, bar = c.querySelector('mmj-bar');
                  const buttons = [...c.querySelectorAll('mmj-button')].map(b => b.textContent).join('+');
                  const bg = d && d.documentElement ? getComputedStyle(d.documentElement).backgroundColor : '-';
                  return c.id + ' frame=' + (f ? f.style.height : '-') + ' files=' + c.querySelectorAll('mmj-file').length
                    + ' bar=' + (bar ? bar.className + ':' + bar.querySelector('span').textContent + ' [' + buttons + ']' : '-') + ' bg=' + bg;
                }).join(' | ');
                """, arguments: [:], in: nil, contentWorld: .defaultClient)
            return result as? String ?? "-"
        }
    #endif

    // MARK: Scripts

    /// The page's own: fills in a card's attachments and bar (`mmjFill`), loads a frame anew
    /// (`mmjFrame`), and passes on clicks: a bar's buttons, the bar itself (its details, for every
    /// card), and a double-click on an attachment.
    static let pageScript = """
        (() => {
          const post = (m) => window.webkit.messageHandlers.mmjStack.postMessage(m);
          window.mmjFill = (id, html) => { const c = document.getElementById('c' + id); if (c) c.querySelector('mmj-extras').innerHTML = html; };
          window.mmjUpdateDownloadAll = (total, showIDs) => {
            const show = new Set(showIDs);
            for (const card of document.querySelectorAll('mmj-card')) {
              const bar = card.querySelector('mmj-bar');
              if (!bar) continue;
              const id = Number(card.id.slice(1));
              const existing = bar.querySelector('mmj-button[data-act="loadAll"]');
              if (show.has(id)) {
                const label = 'Download All (' + total + ')';
                if (existing) { existing.textContent = label; }
                else {
                  const btn = document.createElement('mmj-button');
                  btn.dataset.act = 'loadAll';
                  btn.textContent = label;
                  const span = bar.querySelector('span');
                  if (span) span.after(btn); else bar.appendChild(btn);
                  bar.classList.remove('bare');
                }
              } else if (existing) {
                existing.remove();
                if (!bar.querySelector('mmj-button')) bar.classList.add('bare');
              }
            }
          };
          window.mmjFrame = (id, url) => { const f = document.getElementById('f' + id); if (f) f.src = url; };
          const cardOf = (e) => { const c = e.target.closest && e.target.closest('mmj-card'); return c ? Number(c.id.slice(1)) : null; };
          document.addEventListener('click', (e) => {
            const id = cardOf(e);
            if (id === null) return;
            const button = e.target.closest('mmj-button');
            if (button) return post({ id, action: button.dataset.act });
            if (e.target.closest('mmj-bar')) post({ id, action: 'toggle', open: document.body.classList.toggle('mmj-open') });
          }, true);
          document.addEventListener('dblclick', (e) => {
            const id = cardOf(e), file = e.target.closest && e.target.closest('mmj-file');
            if (id !== null && file) post({ id, action: 'open', index: Number(file.dataset.i) });
          }, true);
          // What a search or Find marks, card by card: the fields (all of them for Find, not the Date for a
          // search, as the single message's header), then the content. One numbering for the whole stack.
          const contentOf = (card) => {
            const f = card.querySelector(':scope > iframe'), d = f && f.contentDocument;
            return d ? d.querySelector('mmj-content') : null;
          };
          window.mmjMark = (terms, joinSpaced) => {
            mmjUnmark(document);
            const cards = [...document.querySelectorAll('mmj-card')];
            for (const card of cards) { const root = contentOf(card); if (root) mmjUnmark(root.ownerDocument); }
            if (!terms.length) return 0;
            let count = 0;
            for (const card of cards) {
              for (const row of card.querySelectorAll(':scope > table tr')) {
                if (joinSpaced && row.hasAttribute('data-nosearch')) continue;
                if (row.cells[1]) count += mmjMarkIn(row.cells[1], terms, joinSpaced, count);
              }
              const root = contentOf(card);
              if (root) count += mmjMarkIn(root, terms, joinSpaced, count);
            }
            return count;
          };
          // Find's current match, in the page or a frame; its top and bottom on the page.
          window.mmjCurrent = (n) => {
            const target = String(n);
            let top = Infinity, bottom = -Infinity;
            const visit = (doc, offsetY) => {
              let dy = null;
              for (const mark of doc.querySelectorAll('mmj-mark')) {
                const on = mark.dataset.n === target;
                mark.toggleAttribute('current', on);
                if (on) {
                  if (dy === null) dy = offsetY();
                  const b = mark.getBoundingClientRect();
                  top = Math.min(top, b.top + dy);
                  bottom = Math.max(bottom, b.bottom + dy);
                }
              }
            };
            visit(document, () => window.scrollY);
            for (const card of document.querySelectorAll('mmj-card')) {
              const root = contentOf(card);
              if (root) visit(root.ownerDocument, () => card.querySelector(':scope > iframe').getBoundingClientRect().top + window.scrollY);
            }
            return top === Infinity ? null : [top, bottom];
          };
        })();
        """

    /// Each message's frame: as tall as its content, kept so as it changes (images loading, the pane
    /// resized). The frames share the page's origin, so this sets the frame's own height.
    static let frameScript = """
        (() => {
          if (window === window.top || !window.frameElement) return;
          const frame = window.frameElement;
          let last = -1, pending = false;
          const fit = () => {
            pending = false;
            const end = document.querySelector('mmj-end');
            const height = Math.ceil(end ? end.getBoundingClientRect().top + window.scrollY : document.documentElement.scrollHeight);
            if (height !== last) { last = height; frame.style.height = height + 'px'; }
          };
          const schedule = () => { if (!pending) { pending = true; setTimeout(fit, 0); } };
          const observer = new ResizeObserver(schedule);
          observer.observe(document.documentElement);
          if (document.body) observer.observe(document.body);
          document.addEventListener('load', schedule, true);
          schedule();
          window.webkit.messageHandlers.mmjStack.postMessage({ action: 'loaded' });
        })();
        """
}
