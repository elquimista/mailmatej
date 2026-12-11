import AppKit
import JMAPKit
import MailStore
import MailSync
import QuickLookThumbnailing
import Quartz
import UniformTypeIdentifiers

/// A compose window: From, To, Cc, Bcc, Subject and a plain-text body. Sends through the account's server
/// (JMAP submission, or Gmail).
@MainActor
final class ComposeWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSTokenFieldDelegate,
    NSMenuDelegate, NSTextStorageDelegate, NSTextViewDelegate
{
    /// What the window starts with.
    struct Setup {
        var identities: [IdentityRecord]
        var identity: IdentityRecord?
        var draft = Compose.Draft()
        var attachments: [MessagePart] = []
        /// The account the attachments' blobs live in.
        var attachmentsAccountId: String?
        var inReplyTo: [String] = []
        var references: [String] = []
        /// The message replied to or forwarded, and the keyword to set on it once sent.
        var original: (id: Int64, keyword: String)?
        var bcc: [EmailAddress] = []
        var replyTo: [EmailAddress] = []
        /// The format it's written in; nil: Markdown, MailMate's default.
        var isMarkdown: Bool?
        /// The draft it was opened from (Drafts): kept as it was until the message is saved or sent.
        var openedDraft: AppModel.DraftRef?
        /// A From of the user's own (Customize…), sent through `identity`'s account.
        var customFrom: EmailAddress?
        /// What it's written as, for choosing its signature (nil: a draft opened again, which has its own).
        var kind: ComposeKind?
    }

    /// A From typed in Customize…, sent through `identity`'s account (an item of the From menu).
    private struct CustomFrom: Hashable {
        var identity: IdentityRecord
        var address: EmailAddress
    }

    /// The From menu's last item, MailMate's Customize….
    private static let customizeItem = "customize"

    /// Open compose windows; each removes itself when closed.
    private static var open: Set<ComposeWindowController> = []

    private let model: AppModel
    private var setup: Setup
    private let fromPopup = NSPopUpButton()
    /// The From menu's item chosen last (not Customize…, which only opens its sheet).
    private var fromIndex = 0
    private let toField = AddressTokenField()
    private let ccField = AddressTokenField()
    private let bccField = AddressTokenField()
    private let replyToField = AddressTokenField()
    private let subjectField: NSTextField = {
        let field = NSTextField()
        field.cell = LoweredTextFieldCell(textCell: "")
        field.isEditable = true
        field.isBezeled = true
        return field
    }()
    private let textView = ComposeTextView()
    private let attachmentsView = ComposeAttachmentsView()
    private let formatPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let signaturePopup = NSPopUpButton(frame: .zero, pullsDown: true)
    /// The signature in the text (nil: none), whether it's above the quoted text, and whether it was
    /// chosen here (then changing the From or the recipient leaves it).
    private var signatureId: String?
    private var signatureTop = SignatureSettings.top
    private var signatureChosen = false
    /// Cached range of `.mmjSignature` in `textView.textStorage`, kept in sync incrementally on edits.
    private var cachedSignatureRange: NSRange?
    private var signatureRangeDirty = true
    /// Expected unmodified text of the active signature (avoids querying signatures on every edit).
    private var expectedSignatureBlock: String?
    /// Last committed valid primary recipient in To, so typing partial characters doesn't re-query history.
    private var lastPrimaryRecipient: String?
    /// Set while the signature changes without asking: put in or out, or as the warning's OK made it.
    private var changingSignature = false
    /// Where the text cursor starts.
    private var initialCaret = 0
    private var isMarkdown: Bool { formatPopup.indexOfSelectedItem == 0 }
    /// The Content-IDs of pictures embedded in the Markdown (dropped on the text), by file.
    private var contentIDs: [URL: String] = [:]
    /// The format bar's paperclip and total attachment size, shown while there are attachments.
    private let attachedSize = NSTextField(labelWithString: "")
    private let attachedClip = NSImageView()
    /// Files shown in Quick Look.
    private var previewURLs: [URL] = []
    private var rows: [HeaderRow: NSView] = [:]
    private var files: [URL] = []
    private var sending = false
    /// The fields as the window opened, to tell whether the message was edited.
    private var savedState = ""
    /// Fast dirty flag so typing doesn't concatenate the entire body on every keystroke.
    private var edited = false

    // Drafts: a few seconds after each change the message is saved in its account's Drafts, replacing
    // the previous save, so a crash or Force Quit loses little. A draft it was opened from is kept as it
    // was until the message is saved (closing with Save, or quitting) or sent, so Don't Save leaves it.
    private var openedDraft: AppModel.DraftRef?
    private var autosaved: AppModel.DraftRef?
    /// The fields as last saved as a draft (as opened, before any save).
    private var draftState = ""
    private var autosaveTimer: Timer?
    /// Saves run one after another; the last one's result.
    private var saveTask: Task<Error?, Never>?
    /// Sent, saved and closed, or not kept: a save finishing after this isn't kept either.
    private var finished = false
    /// Header rows the list menu can show or hide (MailMate hides Cc and Bcc until asked).
    private enum HeaderRow: String, CaseIterable {
        case cc = "Cc", bcc = "Bcc", replyTo = "Reply-To"
    }

    static func show(model: AppModel, setup: Setup) {
        model.refreshKnownAddresses(ifOlderThan: 600)
        let controller = ComposeWindowController(model: model, setup: setup)
        open.insert(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.focusFirstField()
    }

    private init(model: AppModel, setup: Setup) {
        self.model = model
        self.setup = setup
        // MailMate's default composer: 878 × 455 pt of content below the toolbar.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 878, height: 456),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.minSize = NSSize(width: 480, height: 320)
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed  // only viewer windows tab (MailMate's default)
        super.init(window: window)
        window.delegate = self
        buildContent()
        buildToolbar()
        window.setContentSize(NSSize(width: 878, height: 456))  // The toolbar's line covers the top row.
        fill()
        window.setFrameAutosaveName("ComposeWindow")
        cascade(window)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func cascade(_ window: NSWindow) {
        if let last = Self.open.compactMap(\.window).last(where: \.isVisible) {
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: last.frame.minX, y: last.frame.maxY)))
        } else if !window.setFrameUsingName("ComposeWindow") {
            window.center()
        }
    }

    // MARK: Layout
    //
    // Measured from MailMate at 1x: a 22 pt format bar (under the toolbar line); header labels SF 13 ending at x 65; fields
    // from x 72 to 16 pt from the right edge, 19 pt tall, 8 pt apart; Menlo 11 body with text at x 8;
    // a 45 pt bottom bar with a 17 pt add-attachment button.

    private static let labelEdge: CGFloat = 67
    private static let fieldStart: CGFloat = 72
    /// The square bezel draws 19 pt tall inside a 21 pt frame.
    private static let fieldHeight: CGFloat = 21
    private static let popupWidth: CGFloat = 300  // Draws 301 pt.
    /// AppKit draws token text 4 pt below the token's top, MailMate 2 pt: the token field is laid out 2 pt down and
    /// 18 pt tall (text where MailMate's is), then clipped to MailMate's 15 pt token band.
    private static let tokenInset = (top: CGFloat(2), left: CGFloat(8), height: CGFloat(18), clipTop: CGFloat(4), clipHeight: CGFloat(15), labelBaseline: CGFloat(13))

    private func buildContent() {
        let formatBar = buildFormatBar()
        let header = buildHeader()
        let headerLine = Self.separator()
        let formatLine = Self.separator()

        textView.isRichText = false
        textView.allowsUndo = true
        textView.font = NSFont(name: "Menlo-Regular", size: 11) ?? .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textContainerInset = NSSize(width: 3, height: 7)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        // Spelling is checked and corrected as you type, following the system's text settings, as in MailMate.
        textView.isContinuousSpellCheckingEnabled = true
        textView.isAutomaticSpellingCorrectionEnabled = NSSpellChecker.isAutomaticSpellingCorrectionEnabled
        textView.isAutomaticTextReplacementEnabled = NSSpellChecker.isAutomaticTextReplacementEnabled
        textView.delegate = self
        textView.textStorage?.delegate = self
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        let scroll = NSScrollView()
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        // The bottom bar: darker than the window, under a separator: the attachments, or an add button.
        let bottomBar = BottomBar()
        bottomBar.translatesAutoresizingMaskIntoConstraints = false
        let bottomLine = Self.separator()
        attachmentsView.onAdd = { [weak self] in self?.attachFiles(nil) }
        attachmentsView.onRemove = { [weak self] in self?.removeAttachments($0) }
        attachmentsView.onQuickLook = { [weak self] in self?.quickLookAttachments($0) }
        attachmentsView.onToggleSize = { [weak self] in self?.toggleSizeKind(nil) }
        attachmentsView.onOpen = { [weak self] row in
            self?.withAttachmentFiles([row]) { urls in urls.forEach { NSWorkspace.shared.open($0) } }
        }
        textView.onDropFiles = { [weak self] urls, index in self?.drop(urls, at: index) }
        textView.onPaste = { [weak self] in self?.paste($0) }
        textView.signatureRange = { [weak self] in self?.signatureRange }

        let content = FileDropView()
        content.onDropFiles = { [weak self] in self?.attach($0) }
        for view in [formatBar, formatLine, header, headerLine, scroll, bottomLine, bottomBar, attachmentsView] {
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            formatBar.topAnchor.constraint(equalTo: content.topAnchor),
            formatBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            formatBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            formatBar.heightAnchor.constraint(equalToConstant: 22),
            formatLine.topAnchor.constraint(equalTo: formatBar.bottomAnchor),
            formatLine.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            formatLine.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            header.topAnchor.constraint(equalTo: formatLine.bottomAnchor),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            headerLine.topAnchor.constraint(equalTo: header.bottomAnchor),
            headerLine.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            headerLine.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: headerLine.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottomLine.topAnchor.constraint(equalTo: scroll.bottomAnchor),
            bottomLine.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bottomLine.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottomBar.topAnchor.constraint(equalTo: bottomLine.bottomAnchor),
            bottomBar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            attachmentsView.topAnchor.constraint(equalTo: bottomBar.topAnchor),
            attachmentsView.bottomAnchor.constraint(equalTo: bottomBar.bottomAnchor),
            attachmentsView.leadingAnchor.constraint(equalTo: bottomBar.leadingAnchor),
            attachmentsView.trailingAnchor.constraint(equalTo: bottomBar.trailingAnchor),
        ])
        let controller = NSViewController()
        controller.view = content
        window?.contentViewController = controller
    }

    private static func separator() -> NSView {
        let line = SeparatorLine()
        line.translatesAutoresizingMaskIntoConstraints = false
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        return line
    }

    /// The bar under the toolbar: header fields menu | Signature | format.
    private func buildFormatBar() -> NSView {
        let fields = NSPopUpButton(frame: .zero, pullsDown: true)
        fields.isBordered = false
        let title = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        title.image = NSImage(systemSymbolName: "list.bullet", accessibilityDescription: "Header Fields")?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .regular))
        fields.menu?.addItem(title)
        for row in HeaderRow.allCases {
            let item = NSMenuItem(title: row.rawValue, action: #selector(toggleHeaderRow(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = row.rawValue
            fields.menu?.addItem(item)
        }
        fields.menu?.delegate = self
        fields.toolTip = "Header Fields"
        fields.contentTintColor = .secondaryLabelColor

        // MailMate's Signature menu, filled as it opens (see `updateSignatureMenu`).
        let signature = signaturePopup
        signature.addItem(withTitle: "Signature")
        signature.menu?.delegate = self
        signature.menu?.autoenablesItems = false

        // MailMate's formats: Markdown (its default: sent as text plus the HTML it makes) or Plain Text.
        formatPopup.addItems(withTitles: ["Markdown", "Plain Text"])
        let format = formatPopup

        for popup in [signature, format] {
            popup.isBordered = false
            popup.font = .systemFont(ofSize: 11)
            (popup.cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
        }
        let dividers = [FadingDivider(), FadingDivider()]
        let stack = NSStackView(views: [fields, dividers[0], signature, dividers[1], format])
        stack.spacing = 8
        stack.setCustomSpacing(9, after: fields)
        stack.setCustomSpacing(7, after: dividers[0])
        stack.setCustomSpacing(8, after: signature)
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 5, bottom: 0, right: 0)
        stack.alignment = .centerY
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)
        // At the right, as MailMate: a paperclip and the total size in 11 pt regular (fitted to its pixels at
        // 1x), ending 6 pt from the edge.
        attachedClip.image = NSImage(systemSymbolName: "paperclip", accessibilityDescription: "Attachments")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .regular))
        attachedClip.contentTintColor = .textColor
        attachedSize.font = .systemFont(ofSize: 11)
        attachedSize.textColor = .textColor
        for view in [attachedClip, attachedSize] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(toggleSizeKind(_:))))
            bar.addSubview(view)
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            attachedSize.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -5),
            attachedSize.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            attachedClip.trailingAnchor.constraint(equalTo: attachedSize.leadingAnchor, constant: -3),
            attachedClip.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        return bar
    }

    private func buildHeader() -> NSView {
        for field in [subjectField] {
            field.font = .systemFont(ofSize: 13)
            field.textColor = .labelColor  // MailMate's field text is label grey, not white.
            field.bezelStyle = .squareBezel
            field.cell?.usesSingleLineMode = true
            field.lineBreakMode = .byTruncatingTail
            field.delegate = self
        }
        for field in [toField, ccField, bccField, replyToField] {
            // Drawn without a bezel inside a separate one (see headerRow), so tokens sit inset as in MailMate.
            field.font = .systemFont(ofSize: 13)
            field.isBezeled = false
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.tokenStyle = .squared
            field.delegate = self
        }
        fromPopup.font = .systemFont(ofSize: 13)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        func add(_ label: String, _ control: NSView, row: HeaderRow? = nil, height: CGFloat? = Self.fieldHeight) {
            let view = headerRow(label, control, height: height)
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            if let row { rows[row] = view }
        }
        add("From:", fromPopup, height: nil)
        stack.setCustomSpacing(6, after: stack.arrangedSubviews[0])
        add("To:", toField)
        add("Cc:", ccField, row: .cc)
        add("Bcc:", bccField, row: .bcc)
        add("Reply-To:", replyToField, row: .replyTo)
        add("Subject:", subjectField)
        let header = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: header.topAnchor),
            stack.bottomAnchor.constraint(equalTo: header.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: header.trailingAnchor),
        ])
        return header
    }

    /// A label ending at x 65 and its control from x 72 to the right margin, baselines aligned.
    private func headerRow(_ text: String, _ control: NSView, height: CGFloat?) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13)
        label.alignment = .right
        label.translatesAutoresizingMaskIntoConstraints = false
        control.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(label)
        var constraints = [label.trailingAnchor.constraint(equalTo: row.leadingAnchor, constant: Self.labelEdge)]
        if let tokens = control as? NSTokenField {
            // MailMate's address fields: 15 pt tokens 8 pt in from the bezel's left edge and 3 pt down from its top,
            // label cap height level with the top of the tokens.
            let bezel = NSTextField()
            bezel.bezelStyle = .squareBezel
            bezel.isEditable = false
            bezel.isSelectable = false
            bezel.refusesFirstResponder = true
            bezel.translatesAutoresizingMaskIntoConstraints = false
            let clip = NSView()
            clip.wantsLayer = true
            clip.layer?.masksToBounds = true
            clip.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(bezel)
            row.addSubview(clip)
            clip.addSubview(tokens)
            (tokens as? AddressTokenField)?.completionAnchor = bezel
            let inset = Self.tokenInset
            NSLayoutConstraint.activate(constraints + [
                bezel.topAnchor.constraint(equalTo: row.topAnchor),
                bezel.bottomAnchor.constraint(equalTo: row.bottomAnchor),
                bezel.heightAnchor.constraint(equalToConstant: Self.fieldHeight),
                bezel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: Self.fieldStart),
                bezel.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -16),
                clip.topAnchor.constraint(equalTo: bezel.topAnchor, constant: inset.clipTop),
                clip.heightAnchor.constraint(equalToConstant: inset.clipHeight),
                clip.leadingAnchor.constraint(equalTo: bezel.leadingAnchor, constant: inset.left),
                clip.trailingAnchor.constraint(equalTo: bezel.trailingAnchor, constant: -2),
                tokens.topAnchor.constraint(equalTo: clip.topAnchor, constant: inset.top - inset.clipTop),
                tokens.heightAnchor.constraint(equalToConstant: inset.height),
                tokens.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
                tokens.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
                label.firstBaselineAnchor.constraint(equalTo: bezel.topAnchor, constant: inset.labelBaseline),
            ])
            return row
        }
        row.addSubview(control)
        constraints += [
            control.topAnchor.constraint(equalTo: row.topAnchor),
            control.bottomAnchor.constraint(equalTo: row.bottomAnchor),
            label.firstBaselineAnchor.constraint(equalTo: control.firstBaselineAnchor),
        ]
        if control === fromPopup {
            // MailMate's pop-up is a fixed width, whatever the identity.
            constraints.append(control.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: Self.fieldStart))
            constraints.append(control.widthAnchor.constraint(equalToConstant: Self.popupWidth))
        } else {
            constraints.append(control.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: Self.fieldStart))
            constraints.append(control.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -16))
        }
        if let height { constraints.append(control.heightAnchor.constraint(equalToConstant: height)) }
        NSLayoutConstraint.activate(constraints)
        return row
    }

    private func fill() {
        // "Name <address>", as MailMate lists identities. An account with several addresses gets its name
        // as a heading over them; one with a single address is listed plainly (when there are several accounts).
        let names = Dictionary(uniqueKeysWithValues: ((try? model.store.accounts()) ?? []).map { ($0.id, $0.name) })
        let perAccount = Dictionary(grouping: setup.identities, by: \.accountId)
        let grouped = perAccount.count > 1
        var lastAccount: String?
        for identity in setup.identities {
            let nested = grouped && (perAccount[identity.accountId]?.count ?? 0) > 1
            if nested, identity.accountId != lastAccount {
                fromPopup.menu?.addItem(.mmjSectionHeader(title: names[identity.accountId] ?? ""))
            }
            lastAccount = identity.accountId
            fromPopup.addItem(withTitle: Compose.format(EmailAddress(name: identity.name, email: identity.email)))
            fromPopup.lastItem?.representedObject = identity
            if nested { fromPopup.lastItem?.indentationLevel = 1 }
        }
        if let identity = setup.identity {
            let index = fromPopup.indexOfItem(withRepresentedObject: identity)
            if index >= 0 { fromPopup.selectItem(at: index) }
        }
        // MailMate's Customize…: any From, at the very bottom.
        fromPopup.menu?.addItem(.separator())
        fromPopup.addItem(withTitle: "Customize\u{2026}")
        fromPopup.lastItem?.representedObject = Self.customizeItem
        fromIndex = fromPopup.indexOfSelectedItem
        if let custom = setup.customFrom { showCustomFrom(custom) }
        toField.addresses = setup.draft.to
        ccField.addresses = setup.draft.cc
        subjectField.stringValue = setup.draft.subject
        textView.string = setup.draft.text
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        bccField.addresses = setup.bcc
        replyToField.addresses = setup.replyTo
        rows[.cc]?.isHidden = setup.draft.cc.isEmpty
        rows[.bcc]?.isHidden = setup.bcc.isEmpty
        rows[.replyTo]?.isHidden = setup.replyTo.isEmpty
        formatPopup.selectItem(at: setup.isMarkdown == false ? 1 : 0)
        for popup in [fromPopup, formatPopup] {
            popup.target = self
            popup.action = #selector(popupChanged(_:))
        }
        openedDraft = setup.openedDraft
        lastPrimaryRecipient = primaryRecipient
        startSignature()
        updateAttached()
        updateTitle()
        savedState = currentState
        draftState = savedState
        edited = false
    }

    @objc private func popupChanged(_ sender: Any?) {
        if sender as? NSPopUpButton === fromPopup {
            if fromPopup.selectedItem?.representedObject as? String == Self.customizeItem { return customizeFrom() }
            fromIndex = fromPopup.indexOfSelectedItem
            signatureContextChanged()
        }
        updateEdited()
    }

    /// The identity sending the message: the one chosen, or the one a custom From goes through.
    private var chosenIdentity: IdentityRecord? {
        let chosen = fromPopup.selectedItem?.representedObject
        return (chosen as? CustomFrom)?.identity ?? chosen as? IdentityRecord
    }

    /// The From as chosen: the identity's, or the one typed in Customize….
    private var chosenFrom: EmailAddress? {
        let chosen = fromPopup.selectedItem?.representedObject
        if let custom = chosen as? CustomFrom { return custom.address }
        return (chosen as? IdentityRecord).map { EmailAddress(name: $0.name, email: $0.email) }
    }

    /// MailMate's Customize…: a sheet to type the From as "Name <address>", starting from the one chosen.
    /// Cancel goes back to it.
    private func customizeFrom() {
        fromPopup.selectItem(at: fromIndex)
        let current = chosenFrom.map(Compose.format) ?? ""
        fromPopup.selectItem(at: fromPopup.indexOfItem(withRepresentedObject: Self.customizeItem))  // shown meanwhile
        guard let window else { return fromPopup.selectItem(at: fromIndex) }
        CustomFromSheet.ask(over: window, value: current) { [weak self] address in
            guard let self else { return }
            fromPopup.selectItem(at: fromIndex)
            guard let address else { return }
            showCustomFrom(address)
            signatureContextChanged()
            updateEdited()
        }
    }

    /// Makes `address` the From: an identity's own (name and address) is simply chosen; anything else is
    /// shown above Customize… and sent through the identity with that address, if there's one, else
    /// through the account of the identity chosen before.
    private func showCustomFrom(_ address: EmailAddress) {
        let same = { (identity: IdentityRecord) in identity.email.caseInsensitiveCompare(address.email ?? "") == .orderedSame }
        if let identity = setup.identities.first(where: { same($0) && $0.name == (address.name ?? "") }) {
            fromPopup.selectItem(at: fromPopup.indexOfItem(withRepresentedObject: identity))
            fromIndex = fromPopup.indexOfSelectedItem
            return
        }
        guard let base = setup.identities.first(where: { same($0) }) ?? chosenIdentity, let menu = fromPopup.menu else { return }
        for item in menu.items where item.representedObject is CustomFrom { menu.removeItem(item) }
        let item = NSMenuItem(title: Compose.format(address), action: nil, keyEquivalent: "")
        item.representedObject = CustomFrom(identity: base, address: address)
        menu.insertItem(item, at: max(0, fromPopup.indexOfItem(withRepresentedObject: Self.customizeItem) - 1))  // above the line
        fromPopup.select(item)
        fromIndex = fromPopup.indexOfSelectedItem
    }

    // MARK: Attachments

    /// The forwarded message's attachments, then files added here, in the bottom bar; their total size
    /// in the format bar.
    private func updateAttached() {
        let parts = setup.attachments.map { part in
            ComposeAttachmentsView.Item(
                name: AppModel.fileName(for: part), size: part.size,
                icon: NSWorkspace.shared.icon(for: UTType(mimeType: part.type) ?? .data))
        }
        let added = files.map { url -> ComposeAttachmentsView.Item in
            let size: Int?
            if let cached = fileSizes[url] {
                size = cached
            } else if let fetched = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
                fileSizes[url] = fetched
                size = fetched
            } else {
                size = nil
            }
            return ComposeAttachmentsView.Item(
                name: url.lastPathComponent, size: size,
                icon: thumbnails[url] ?? NSWorkspace.shared.icon(forFile: url.path))
        }
        for url in files where thumbnails[url] == nil && !inFlightThumbnails.contains(url) && !failedThumbnails.contains(url) {
            makeThumbnail(url)
        }
        attachmentsView.items = parts + added
        let sizes = attachmentsView.items.compactMap(\.size)
        let encoded = showsEncodedSize
        attachmentsView.showsEncodedSize = encoded
        let total = encoded ? sizes.map(ComposeAttachmentsView.encodedSize).reduce(0, +) : sizes.reduce(0, +)
        attachedSize.stringValue = ComposeAttachmentsView.byteCount(total)
        attachedSize.toolTip = encoded ? "Encoded size" : "File size"
        attachedClip.toolTip = attachedSize.toolTip
        attachedSize.isHidden = attachmentsView.items.isEmpty
        attachedClip.isHidden = attachmentsView.items.isEmpty
    }

    /// Whether this window's attachment sizes (the format bar's total and each row's) are shown once
    /// encoded for sending, as MailMate starts (what a server's size limit counts), rather than as the
    /// files' sizes. A click on any of them switches all of them; every window starts encoded.
    private var showsEncodedSize = true

    @objc private func toggleSizeKind(_ sender: Any?) {
        showsEncodedSize.toggle()
        updateAttached()
    }

    /// Files' Quick Look thumbnails, once made: the picture fitted in 17 × 19 pt with a 1 pt white
    /// border, as MailMate shows images (measured at 1x).
    private var thumbnails: [URL: NSImage] = [:]
    private var inFlightThumbnails: Set<URL> = []
    private var failedThumbnails: Set<URL> = []
    private var fileSizes: [URL: Int] = [:]

    private func makeThumbnail(_ url: URL) {
        guard let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) else {
            failedThumbnails.insert(url)
            return
        }
        inFlightThumbnails.insert(url)
        let request = QLThumbnailGenerator.Request(
            fileAt: url, size: CGSize(width: 17, height: 19), scale: window?.backingScaleFactor ?? 2,
            representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] thumbnail, _ in
            let image = thumbnail.map { Self.framed($0.nsImage) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlightThumbnails.remove(url)
                guard self.files.contains(url) else { return }
                if let image {
                    self.thumbnails[url] = image
                    self.updateAttached()
                } else {
                    self.failedThumbnails.insert(url)
                }
            }
        }
    }

    private nonisolated static func framed(_ picture: NSImage) -> NSImage {
        let fit = min(17 / picture.size.width, 19 / picture.size.height, 1)
        let size = NSSize(width: (picture.size.width * fit).rounded(), height: (picture.size.height * fit).rounded())
        return NSImage(size: size, flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            picture.draw(in: rect.insetBy(dx: 1, dy: 1))
            return true
        }
    }

    /// Adds files (from the open panel or dropped on the window). An empty subject takes the first file's
    /// name, as in MailMate.
    /// Files dropped on the text: in Markdown, pictures are embedded where they're dropped, as MailMate does
    /// (`![](cid:… "name")`, the picture sent inline with that Content-ID); anything else is attached.
    /// `selection`: pasted over it (a picture's reference replaces the text selected); `namesSubject`: an
    /// empty subject takes the first file's name (not a pasted picture's).
    private func drop(_ urls: [URL], at index: Int, replacing selection: NSRange? = nil, namesSubject: Bool = true) {
        guard isMarkdown else { return attach(urls, namesSubject: namesSubject) }
        let pictures = urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .image) == true }
        attach(urls, namesSubject: namesSubject)
        guard !pictures.isEmpty else { return }
        let domain = chosenFrom?.email?.split(separator: "@").last
            .map(String.init) ?? "mailmatej.local"
        let references = pictures.map { url -> String in
            let cid = contentIDs[url] ?? "\(UUID().uuidString)@\(domain)"
            contentIDs[url] = cid
            let title = url.lastPathComponent.replacingOccurrences(of: "\"", with: "'")
            return "![](cid:\(cid) \"\(title)\")"
        }
        let text = references.joined(separator: "\n\n")
        let location = min(index, (textView.string as NSString).length)
        let range = selection.map { NSIntersectionRange($0, NSRange(location: 0, length: (textView.string as NSString).length)) }
            ?? NSRange(location: location, length: 0)
        textView.setSelectedRange(range)
        textView.insertText(text, replacementRange: range)  // undoable, as typing
        window?.makeFirstResponder(textView)
    }

    /// Edit ▸ Paste of files or a picture: attached where pasted, as if dropped there. A picture is saved
    /// first, under the name MailMate gives it (PastedImage.png).
    private func paste(_ pasted: ComposeTextView.Pasted) {
        let selection = textView.selectedRange()
        switch pasted {
        case .files(let urls):
            drop(urls, at: selection.location, replacing: selection)
        case .image(let data, let name):
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Compose/Pasted", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            let url = folder.appendingPathComponent(name)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try data.write(to: url)
            } catch {
                return NSSound.beep()
            }
            drop([url], at: selection.location, replacing: selection, namesSubject: false)
        }
    }

    private func attach(_ urls: [URL], namesSubject: Bool = true) {
        let new = urls.filter { url in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
                && !files.contains(url)
        }
        guard !new.isEmpty else { return }
        files += new
        if namesSubject, subjectField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty {
            subjectField.stringValue = new[0].lastPathComponent
            updateTitle()
        }
        updateAttached()
        updateEdited()
    }

    /// Rows of the bottom bar: the forwarded attachments first, then the files.
    private func removeAttachments(_ rows: IndexSet) {
        let partCount = setup.attachments.count
        setup.attachments = setup.attachments.enumerated().filter { !rows.contains($0.offset) }.map(\.element)
        var kept: [URL] = []
        for (offset, url) in files.enumerated() {
            if rows.contains(offset + partCount) {
                thumbnails.removeValue(forKey: url)
                inFlightThumbnails.remove(url)
                failedThumbnails.remove(url)
                fileSizes.removeValue(forKey: url)
                contentIDs.removeValue(forKey: url)
            } else {
                kept.append(url)
            }
        }
        files = kept
        updateAttached()
        updateEdited()
    }

    private func quickLookAttachments(_ rows: IndexSet) {
        withAttachmentFiles(rows) { [weak self] urls in
            guard let self, let panel = QLPreviewPanel.shared() else { return }
            previewURLs = urls
            window?.makeFirstResponder(window?.contentView)
            if panel.isVisible { panel.reloadData() } else { panel.makeKeyAndOrderFront(nil) }
        }
    }

    /// The attachments in these rows as files: added files as they are, forwarded ones fetched (usually
    /// from disk) into temporary files.
    private func withAttachmentFiles(_ rows: IndexSet, _ body: @escaping @MainActor ([URL]) -> Void) {
        let parts = setup.attachments, added = files, accountId = setup.attachmentsAccountId
        Task { @MainActor in
            var urls: [URL] = []
            for row in rows {
                if row >= parts.count {
                    urls.append(added[row - parts.count])
                } else if let accountId {
                    // A forwarded attachment: fetched (usually from disk) into a temporary file.
                    let part = parts[row]
                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Compose", isDirectory: true)
                        .appendingPathComponent(part.blobId, isDirectory: true)
                    guard let url = try? await model.partFile(accountId: accountId, part: part, in: folder, quarantined: false) else { continue }
                    urls.append(url)
                }
            }
            if !urls.isEmpty { body(urls) }
        }
    }

    // QuickLookUI declares these outside any actor; AppKit calls them on the main thread.
    override nonisolated func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { !previewURLs.isEmpty }
    }

    override nonisolated func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { panel.dataSource = self }
    }

    override nonisolated func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            previewURLs = []
        }
    }

    @objc private func toggleHeaderRow(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, let row = HeaderRow(rawValue: name), let view = rows[row]
        else { return }
        view.isHidden.toggle()
        if !view.isHidden { window?.makeFirstResponder(view.subviews.last) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === signaturePopup.menu { return updateSignatureMenu(menu) }
        for item in menu.items {
            guard let name = item.representedObject as? String, let row = HeaderRow(rawValue: name) else { continue }
            item.state = rows[row]?.isHidden == false ? .on : .off
        }
    }

    @objc private func attachFiles(_ sender: Any?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Attach"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let self else { return }
            attach(panel.urls)
        }
    }

    private func focusFirstField() {
        if toField.addresses.isEmpty {
            window?.makeFirstResponder(toField)
        } else {
            window?.makeFirstResponder(textView)
            textView.setSelectedRange(NSRange(location: initialCaret, length: 0))
            textView.scrollRangeToVisible(NSRange(location: initialCaret, length: 0))
        }
    }

    private func updateTitle() {
        let subject = subjectField.stringValue.trimmingCharacters(in: .whitespaces)
        window?.title = subject.isEmpty ? "New Message" : subject
    }

    /// Address completion, as MailMate's (see AddressCompleter); AppKit's own is off.
    private lazy var completer = AddressCompleter { [weak self] typed, present in
        guard let self else { return [] }
        return Compose.completions(for: typed, in: model.knownAddressIndex, excluding: present)
    }

    /// First valid recipient address in To (lowercased), for detecting when signature history context changes.
    private var primaryRecipient: String? {
        guard let first = toField.addresses.first, Compose.isValid(first) else { return nil }
        return first.email?.lowercased()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard let field = control as? AddressTokenField else { return false }
        return completer.handle(commandSelector, in: field)
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if let field = notification.object as? AddressTokenField {
            completer.close()
            if field === toField {
                let primary = primaryRecipient
                if primary != lastPrimaryRecipient {
                    lastPrimaryRecipient = primary
                    signatureContextChanged()
                }
            }
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        if completer.isApplying { return }
        if let field = notification.object as? AddressTokenField { completer.textChanged(in: field) }
        if (notification.object as? NSTextField) === subjectField { updateTitle() }
        if (notification.object as? NSTextField) === toField {
            let primary = primaryRecipient
            if primary != lastPrimaryRecipient {
                lastPrimaryRecipient = primary
                signatureContextChanged()
            }
        }
        updateEdited()
    }

    func textDidChange(_ notification: Notification) { updateEdited() }

    func textViewDidChangeSelection(_ notification: Notification) {
        // Text typed just after the signature isn't part of it.
        guard textView.typingAttributes[.mmjSignature] != nil else { return }
        let at = textView.selectedRange().location
        if let range = signatureRange, at > range.location, at < NSMaxRange(range) { return }
        textView.typingAttributes[.mmjSignature] = nil
    }

    // MARK: Signatures

    /// The signature's text, marked as the signature (see `ComposeTextView`), cached across edits.
    private var signatureRange: NSRange? {
        if signatureRangeDirty {
            cachedSignatureRange = textView.textStorage?.range(of: .mmjSignature)
            signatureRangeDirty = false
        }
        return cachedSignatureRange
    }

    /// Where the quoted message starts (its attribution or Forwarded message line), in a reply or forward.
    private var quoteStart: Int? { textView.textStorage?.range(of: .mmjQuoted)?.location }

    /// The signatures the From may use (Settings › Signatures' Address(es)).
    private func allowedSignatures() -> [SignatureRecord] {
        guard let email = chosenFrom?.email else { return [] }
        return model.signatures().filter { $0.isFor(email) }
    }

    /// Whether the signature in the text was edited (then it isn't replaced or sent as its HTML variant).
    private var signatureEdited: Bool {
        guard let range = signatureRange, let id = signatureId else { return false }
        let shown = (textView.string as NSString).substring(with: range)
        if let expected = expectedSignatureBlock { return shown != expected }
        return model.signatures().first { $0.id == id }.map { shown != Self.block($0) } ?? true
    }

    /// A signature's text as it's put in: ending its last line.
    private static func block(_ signature: SignatureRecord) -> String {
        signature.text.hasSuffix("\n") ? signature.text : signature.text + "\n"
    }

    /// MailMate's choice, as the window opens: the signature last sent to the main recipient (with its
    /// placement), else the one sent most from the From, by Signature based on history; else, where
    /// Default signature covers this kind of message, the first the From may use.
    private func derivedSignature(_ allowed: [SignatureRecord]) -> (signature: SignatureRecord?, top: Bool) {
        let top = SignatureSettings.top
        guard let kind = setup.kind else { return (nil, top) }
        let reply = kind == .reply || kind == .replyAll
        let history = SignatureSettings.history
        let byId = Dictionary(allowed.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if history == .newAndReplies || history == .separately || (history == .newOnly && !reply) {
            // "" is No Signature.
            if let recipient = toField.addresses.first?.email,
                let last = try? model.store.lastSignatureUsage(recipient: recipient, isReply: history == .separately ? reply : nil),
                last.signatureId.isEmpty || byId[last.signatureId] != nil
            {
                return (byId[last.signatureId], last.isTop)
            }
            if let from = chosenFrom?.email, let id = try? model.store.mostUsedSignature(fromEmail: from), id.isEmpty || byId[id] != nil {
                return (byId[id], top)
            }
        }
        let byDefault = switch SignatureSettings.defaultFor {
        case .none: false
        case .new: kind == .new
        case .newAndForwards: kind == .new || kind == .forward
        case .all: true
        }
        return (byDefault ? allowed.first : nil, top)
    }

    /// Puts the signature in as the window opens; the cursor goes above it (Caret placement). A draft
    /// opened again has its signature found by its text.
    private func startSignature() {
        guard let storage = textView.textStorage else { return }
        textView.undoManager?.disableUndoRegistration()
        defer { textView.undoManager?.enableUndoRegistration() }
        if setup.kind == nil {
            for signature in allowedSignatures() {
                let block = Self.block(signature)
                let range = (textView.string as NSString).range(of: block)
                guard range.location != NSNotFound else { continue }
                storage.addAttribute(.mmjSignature, value: signature.id, range: range)
                signatureId = signature.id
                expectedSignatureBlock = block
                cachedSignatureRange = range
                signatureRangeDirty = false
                signatureChosen = true
                break
            }
            return
        }
        // A reply's or forward's quoted message starts after the two lines the reply is written in.
        if setup.kind != .new, storage.length > 2 {
            storage.addAttribute(.mmjQuoted, value: true, range: NSRange(location: 2, length: storage.length - 2))
        }
        let (signature, top) = derivedSignature(allowedSignatures())
        placeSignature(signature, top: top)
        initialCaret = 0
        if !top || quoteStart == nil, SignatureSettings.caret == .aboveSignature, let range = signatureRange, setup.kind != .new {
            initialCaret = max(0, range.location - 2)  // the line after the quoted text, with a blank one before it
        }
        textView.setSelectedRange(NSRange(location: initialCaret, length: 0))  // also for the body reached later
    }

    /// The From or the main recipient changed: the signature history or the defaults choose then goes
    /// in, unless one was chosen here (kept while the From may use it) or the signature was edited.
    private func signatureContextChanged() {
        guard setup.kind != nil, !signatureEdited else { return }
        let allowed = allowedSignatures()
        if signatureChosen, signatureId.map({ id in allowed.contains { $0.id == id } }) ?? true { return }
        let (signature, top) = derivedSignature(allowed)
        if signature?.id != signatureId || (quoteStart != nil && top != signatureTop) {
            placeSignature(signature, top: top)
            updateEdited()
        }
    }

    /// Puts `signature` in place of the one in the text (nil: none): above the quoted text (`top`), or
    /// at the end; after a blank line, as MailMate does, and undoably.
    private func placeSignature(_ signature: SignatureRecord?, top: Bool) {
        guard let storage = textView.textStorage else { return }
        changingSignature = true
        defer { changingSignature = false }
        func change(_ range: NSRange, to text: NSAttributedString) {
            guard textView.shouldChangeText(in: range, replacementString: text.string) else { return }
            storage.replaceCharacters(in: range, with: text)
            textView.didChangeText()
        }
        var attributes = textView.typingAttributes
        attributes[.mmjSignature] = nil
        attributes[.mmjQuoted] = nil
        attributes[.font] = textView.font
        attributes[.foregroundColor] = NSColor.textColor
        let plain = { (text: String) in NSAttributedString(string: text, attributes: attributes) }
        var block: NSAttributedString?
        if let signature {
            var marked = attributes
            marked[.mmjSignature] = signature.id
            block = NSAttributedString(string: Self.block(signature), attributes: marked)
        }
        let text = { storage.string as NSString }
        let wasTop = signatureTop
        signatureId = signature?.id
        expectedSignatureBlock = signature.map(Self.block)
        signatureTop = top
        defer { signatureRangeDirty = true }
        if let range = signatureRange {
            if let block, top == wasTop || quoteStart == nil { return change(range, to: block) }
            // Out, with the blank line put in with it.
            var gone = range
            let after = NSMaxRange(range)
            if wasTop, quoteStart != nil, after < text().length, text().character(at: after) == 10 {
                gone.length += 1
            } else {
                while gone.location > 0, range.location - gone.location < 2, text().character(at: gone.location - 1) == 10 {
                    gone.location -= 1
                    gone.length += 1
                }
            }
            change(gone, to: plain(""))
        }
        guard let block else { return }
        if top, let start = quoteStart {
            let inserted = NSMutableAttributedString(attributedString: block)
            inserted.append(plain("\n"))
            change(NSRange(location: start, length: 0), to: inserted)
        } else {
            // At the end, after a blank line (after a line to write on, when the text ends with a line).
            let inserted = NSMutableAttributedString(attributedString: plain("\n\n"))
            inserted.append(block)
            change(NSRange(location: text().length, length: 0), to: inserted)
        }
    }

    /// A change to the signature in the text (typed, deleted or pasted into it) asks first, as MailMate's
    /// does; an undo or redo, a signature already edited, and with the warning turned off go ahead.
    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString: String?) -> Bool {
        guard replacementString != nil, !changingSignature, let signature = signatureRange,
            range.length > 0
                ? NSIntersectionRange(range, signature).length > 0
                : range.location > signature.location && range.location < NSMaxRange(signature),
            textView.undoManager.map({ !$0.isUndoing && !$0.isRedoing }) ?? true,
            SignatureSettings.editWarning, !signatureEdited, let window
        else { return true }
        askToChangeSignature(range, to: replacementString ?? "", in: window)
        return false
    }

    /// MailMate's warning; OK makes the change asked about.
    private func askToChangeSignature(_ range: NSRange, to string: String, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = "Do you really want to change the signature?"
        alert.informativeText = "You have tried to edit the signature. If you want to permanently change the signature "
            + "or create a new one then it’s better to explicitly do that."
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Do not show this warning again"
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            if alert.suppressionButton?.state == .on { SignatureSettings.editWarning = false }
            // An attachment's character can't be put back as text; it's dropped or pasted again.
            guard response == .alertFirstButtonReturn, !string.contains("\u{FFFC}") else { return }
            changingSignature = true
            defer { changingSignature = false }
            textView.insertText(string, replacementRange: range)
        }
    }

    /// Signature: those the From may use and No Signature (the one in the text checked), Placement (for a
    /// reply or forward), Store Selection as Signature… and Edit Signatures…, as MailMate's.
    private func updateSignatureMenu(_ menu: NSMenu) {
        while menu.items.count > 1 { menu.removeItem(at: 1) }
        func add(_ title: String, _ action: Selector?, on: Bool = false, enabled: Bool = true) -> NSMenuItem {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.state = on ? .on : .off
            item.isEnabled = enabled && action != nil
            return item
        }
        for signature in allowedSignatures() {
            add(signature.name, #selector(signatureMenuChosen(_:)), on: signature.id == signatureId).representedObject = signature.id
        }
        add("No Signature", #selector(signatureMenuChosen(_:)), on: signatureId == nil).representedObject = ""
        menu.addItem(.separator())
        _ = add("Placement", nil, enabled: false)
        let quoted = quoteStart != nil
        for (index, title) in ["Top", "Bottom"].enumerated() {
            let item = add(title, #selector(placementMenuChosen(_:)), on: (index == 0) == signatureTop, enabled: quoted)
            item.tag = index
            item.indentationLevel = 1
        }
        menu.addItem(.separator())
        _ = add("Store Selection as Signature\u{2026}", #selector(storeSelectionAsSignature(_:)), enabled: textView.selectedRange().length > 0)
        _ = add("Edit Signatures\u{2026}", #selector(editSignatures(_:)))
    }

    @objc private func signatureMenuChosen(_ sender: NSMenuItem) {
        let id = sender.representedObject as? String ?? ""
        signatureChosen = true
        placeSignature(model.signatures().first { $0.id == id }, top: signatureTop)
        updateEdited()
    }

    @objc private func placementMenuChosen(_ sender: NSMenuItem) {
        signatureChosen = true
        placeSignature(signatureId.flatMap { id in model.signatures().first { $0.id == id } }, top: sender.tag == 0)
        updateEdited()
    }

    @objc private func storeSelectionAsSignature(_ sender: Any?) {
        let selected = (textView.string as NSString).substring(with: textView.selectedRange())
        SettingsWindowController.shared.showSignatures(new: SignatureRecord(
            id: UUID().uuidString, name: "", text: selected, addresses: chosenFrom?.email ?? ""))
    }

    @objc private func editSignatures(_ sender: Any?) {
        SettingsWindowController.shared.showSignatures(new: nil)
    }

    // MARK: Quotes

    /// Colours every line starting with ">" as a quote, as MailMate's editor does.
    nonisolated func textStorage(
        _ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions, range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        if editedMask.contains(.editedCharacters) {
            let text = textStorage.string as NSString
            let lines = text.paragraphRange(for: editedRange)
            text.enumerateSubstrings(in: lines, options: [.byParagraphs, .substringNotRequired]) { _, range, enclosing, _ in
                let quoted = range.length > 0 && text.character(at: range.location) == UInt16(UInt8(ascii: ">"))
                textStorage.addAttribute(.foregroundColor, value: quoted ? quoteColor : NSColor.textColor, range: enclosing)
            }
        }
        let totalLength = textStorage.length
        MainActor.assumeIsolated {
            updateCachedSignatureRange(editedMask: editedMask, editedRange: editedRange, delta: delta, length: totalLength)
        }
    }

    private func updateCachedSignatureRange(
        editedMask: NSTextStorageEditActions, editedRange: NSRange, delta: Int, length: Int
    ) {
        guard !signatureRangeDirty else { return }
        if editedMask.contains(.editedAttributes), !editedMask.contains(.editedCharacters) {
            signatureRangeDirty = true
            return
        }
        guard editedMask.contains(.editedCharacters) else { return }
        if textView.undoManager?.isUndoing == true || textView.undoManager?.isRedoing == true {
            signatureRangeDirty = true
            return
        }
        guard var sig = cachedSignatureRange else { return }
        let oldStart = editedRange.location
        let oldEnd = editedRange.location + editedRange.length - delta
        if oldStart >= NSMaxRange(sig) {
            return  // edit is strictly after the signature
        } else if oldEnd <= sig.location {
            sig.location += delta
            if sig.location >= 0 && NSMaxRange(sig) <= length {
                cachedSignatureRange = sig
            } else {
                signatureRangeDirty = true
            }
        } else {
            signatureRangeDirty = true  // edit overlaps the signature
        }
    }

    // MARK: Address tokens

    /// MailMate's tokens start their text 17 pt in; AppKit's 5 pt. En, four-per-em and six-per-em spaces fill the gap.
    private static let tokenLeadIn = "\u{2002}\u{2005}\u{2006}"
    /// And end 3 pt later than AppKit's.
    private static let tokenTail = "\u{2005}"

    func tokenField(_ tokenField: NSTokenField, displayStringForRepresentedObject representedObject: Any) -> String? {
        // The whole "Name <address>", after the blank lead-in MailMate's tokens have.
        guard let text = representedObject as? String else { return nil }
        return Self.tokenLeadIn + text + Self.tokenTail
    }

    func tokenField(_ tokenField: NSTokenField, editingStringForRepresentedObject representedObject: Any) -> String? {
        representedObject as? String
    }

    func tokenField(_ tokenField: NSTokenField, representedObjectForEditing editingString: String) -> Any? {
        Compose.parseAddresses(editingString).first.map(Compose.format) ?? editingString
    }

    func tokenField(_ tokenField: NSTokenField, hasMenuForRepresentedObject representedObject: Any) -> Bool { true }

    func tokenField(_ tokenField: NSTokenField, menuForRepresentedObject representedObject: Any) -> NSMenu? {
        let menu = NSMenu()
        let address = (representedObject as? String).flatMap { Compose.parseAddresses($0).first }
        if let email = address?.email {
            let header = NSMenuItem(title: email, action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
        }
        let copy = NSMenuItem(title: "Copy Address", action: #selector(copyAddress(_:)), keyEquivalent: "")
        copy.target = self
        copy.representedObject = representedObject
        menu.addItem(copy)
        return menu
    }

    @objc private func copyAddress(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Toolbar

    private static let sendItem = NSToolbarItem.Identifier("send")

    private func buildToolbar() {
        let toolbar = NSToolbar(identifier: "ComposeToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window?.toolbar = toolbar
        window?.toolbarStyle = .expanded  // Title row above the toolbar, as in MailMate.
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.sendItem] }
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] { [Self.sendItem] }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        guard id == Self.sendItem else { return nil }
        // Same button style as the main window's message buttons.
        let button = NSButton()
        button.bezelStyle = .toolbar
        button.showsBorderOnlyWhileMouseInside = true
        button.image = NSImage(systemSymbolName: "paperplane", accessibilityDescription: "Send")?
            .withSymbolConfiguration(.init(pointSize: 16, weight: .regular))
        button.imagePosition = .imageOnly
        button.toolTip = "Send (⇧⌘D)"
        button.target = self
        button.action = #selector(sendMessage(_:))
        button.translatesAutoresizingMaskIntoConstraints = false
        // 40 pt wide puts the glyph where MailMate's is (17 pt from the window edge).
        button.widthAnchor.constraint(equalToConstant: 40).isActive = true
        let item = NSToolbarItem(itemIdentifier: id)
        item.view = button
        item.label = "Send"
        return item
    }

    // MARK: Sending

    /// Why the message can't be sent (or saved), as an alert says it.
    private struct Problem: Error, Sendable {
        var message: String
        var detail: String?
    }

    private struct OutgoingPayload: Sendable {
        struct FileSpec: Sendable {
            var url: URL
            var name: String
            var type: String
            var cid: String?
        }

        var message: OutgoingMessage
        var accountId: String
        var asDraft: Bool
        var isMarkdown: Bool
        var bodyText: String
        var signatureRange: NSRange?
        var signatureHTML: String?
        var files: [FileSpec]
    }

    /// Validates and snapshots the composer state on `@MainActor` without blocking on disk I/O or Markdown rendering.
    private func prepareOutgoing(asDraft: Bool) throws -> OutgoingPayload {
        guard let identity = chosenIdentity, let from = chosenFrom else {
            throw Problem(message: "Choose who the message is from.")
        }
        let to = toField.addresses
        let cc = rows[.cc]?.isHidden == false ? ccField.addresses : []
        let bcc = rows[.bcc]?.isHidden == false ? bccField.addresses : []
        let replyTo = rows[.replyTo]?.isHidden == false ? replyToField.addresses : []
        // Forwarded attachments are blobs in the account the message is in.
        let partsUsable = setup.attachmentsAccountId == nil || setup.attachmentsAccountId == identity.accountId
        if !asDraft {
            if let bad = (to + cc + bcc + replyTo).first(where: { !Compose.isValid($0) }) {
                throw Problem(message: "“\(Compose.format(bad))” isn’t a valid email address.")
            }
            guard !(to + cc + bcc).isEmpty else { throw Problem(message: "Add at least one recipient.") }
            if !setup.attachments.isEmpty, !partsUsable {
                throw Problem(message: "The forwarded attachments can only be sent from the account the message is in.")
            }
        }
        let body = textView.string
        var message = OutgoingMessage(
            identityId: identity.remoteId, from: from,
            to: to, cc: cc, bcc: bcc, subject: subjectField.stringValue, text: body,
            attachments: partsUsable ? setup.attachments : [], inReplyTo: setup.inReplyTo, references: setup.references)
        if isMarkdown, asDraft {
            message.draftFormat = "markdown"  // the text as typed
        }
        message.replyTo = replyTo
        // The envelope sender is the identity's own address, whatever the From says (Customize…).
        message.mailFrom = identity.envelopeEmail ?? identity.email
        var sigRange: NSRange?
        var sigHTML: String?
        if !asDraft, let range = signatureRange, !signatureEdited, let id = signatureId,
            let html = model.signatures().first(where: { $0.id == id })?.html
        {
            sigRange = range
            sigHTML = html
        }
        let fileSpecs = files.map { url in
            OutgoingPayload.FileSpec(
                url: url,
                name: url.lastPathComponent,
                type: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream",
                cid: contentIDs[url])
        }
        return OutgoingPayload(
            message: message, accountId: identity.accountId, asDraft: asDraft, isMarkdown: isMarkdown,
            bodyText: body, signatureRange: sigRange, signatureHTML: sigHTML, files: fileSpecs)
    }

    /// Runs off `@MainActor`: renders Markdown HTML/plain text and reads attachment files from disk.
    private nonisolated static func buildOutgoing(_ payload: OutgoingPayload) throws -> OutgoingMessage {
        var message = payload.message
        if !payload.asDraft {
            if let range = payload.signatureRange, let html = payload.signatureHTML {
                message.html = payload.isMarkdown
                    ? MarkdownMail.html(payload.bodyText, signature: range, signatureHTML: html)
                    : MarkdownMail.plainHTML(payload.bodyText, signature: range, signatureHTML: html)
            } else if payload.isMarkdown {
                message.html = MarkdownMail.html(payload.bodyText)
            }
            if payload.isMarkdown {
                message.text = MarkdownMail.plainText(payload.bodyText)  // pictures as [ "name" ], as MailMate
            }
        }
        if !payload.files.isEmpty {
            let shown = payload.isMarkdown ? MarkdownMail.imageContentIDs(payload.bodyText) : []
            do {
                message.files = try payload.files.map { spec in
                    OutgoingFile(
                        name: spec.name,
                        type: spec.type,
                        data: try Data(contentsOf: spec.url),
                        // still in the text: inline (a draft keeps every picture's, to show it when reopened)
                        cid: spec.cid.flatMap { payload.asDraft || shown.contains($0) ? $0 : nil })
                }
            } catch {
                throw Problem(message: "An attached file couldn’t be read.", detail: AppModel.describe(error))
            }
        }
        return message
    }

    @objc func sendMessage(_ sender: Any?) {
        guard !sending, let window else { return }
        let payload: OutgoingPayload
        do {
            payload = try prepareOutgoing(asDraft: false)
        } catch let problem as Problem {
            return fail(problem.message, detail: problem.detail)
        } catch {
            return fail("The message couldn’t be sent.", detail: AppModel.describe(error))
        }

        // As MailMate: the window goes at once and the message is sent in the background; if sending
        // fails, the window comes back with the message as it was and says why. Its drafts go once it's sent.
        sending = true
        autosaveTimer?.invalidate()
        window.orderOut(nil)
        Task {
            _ = await saveTask?.value  // a save under way: its draft goes too
            do {
                let message = try await Task.detached(priority: .userInitiated) {
                    try Self.buildOutgoing(payload)
                }.value
                try await model.send(
                    message, accountId: payload.accountId, original: setup.original,
                    replacingDrafts: [openedDraft, autosaved].compactMap { $0 })
                sending = false
                finished = true
                // For choosing the signature by history next time.
                if let recipient = message.to.first?.email {
                    try? model.store.recordSignatureUsage(
                        recipient: recipient, fromEmail: message.from.email ?? "", signatureId: signatureId ?? "",
                        isReply: !setup.inReplyTo.isEmpty, isTop: signatureTop)
                }
                window.close()
            } catch let problem as Problem {
                sending = false
                window.makeKeyAndOrderFront(nil)
                fail(problem.message, detail: problem.detail)
            } catch {
                #if DEBUG
                    NSLog("MMJ compose: send failed: \(AppModel.describe(error))")
                #endif
                sending = false
                window.makeKeyAndOrderFront(nil)
                fail("The message couldn’t be sent.", detail: AppModel.describe(error))
            }
        }
    }

    // MARK: Drafts

    private static var autosaveDelay: TimeInterval {
        #if DEBUG
            if let seconds = Double(ProcessInfo.processInfo.environment["MMJ_DEBUG_AUTOSAVE"] ?? "") { return seconds }
        #endif
        return 3
    }

    private func scheduleAutosave() {
        autosaveTimer?.invalidate()
        guard !sending, !finished else { return }
        autosaveTimer = Timer.scheduledTimer(withTimeInterval: Self.autosaveDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.saveDraft(final: false) }
        }
    }

    /// Saves the message as a draft, replacing the previous save; `final` (kept on closing or quitting)
    /// also replaces the draft it was opened from. Returns the error, if it couldn't be saved.
    private func saveDraft(final: Bool) -> Task<Error?, Never> {
        autosaveTimer?.invalidate()
        let previous = saveTask
        let task = Task { () -> Error? in
            _ = await previous?.value
            guard !finished, !sending else { return nil }
            let state = currentState
            let nowEdited = state != savedState
            edited = nowEdited
            window?.isDocumentEdited = nowEdited
            if state == draftState {
                // Nothing new to save. Kept: what was autosaved replaces the draft it was opened from.
                if final, autosaved != nil, let opened = openedDraft {
                    openedDraft = nil
                    model.discardDrafts([opened])
                }
                return nil
            }
            do {
                let payload = try prepareOutgoing(asDraft: true)
                let message = try await Task.detached(priority: .userInitiated) {
                    try Self.buildOutgoing(payload)
                }.value
                guard !finished, !sending else { return nil }
                let old = [autosaved, final ? openedDraft : nil].compactMap { $0 }
                let saved = try await model.saveDraft(message, accountId: payload.accountId, replacing: old)
                guard !finished, !sending else {
                    model.discardDrafts([saved])  // not kept after all
                    return nil
                }
                autosaved = saved
                if final { openedDraft = nil }
                draftState = state
                return nil
            } catch {
                #if DEBUG
                    NSLog("MMJ compose: draft not saved: \(AppModel.describe(error))")
                #endif
                return error
            }
        }
        saveTask = task
        return task
    }

    /// Saves the message as a draft and closes the window (at once; it comes back if the save fails).
    private func saveAndClose(_ done: ((Bool) -> Void)? = nil) {
        guard let window else { return }
        window.orderOut(nil)
        Task {
            if let error = await saveDraft(final: true).value {
                window.makeKeyAndOrderFront(nil)
                let detail = (error as? Problem)?.detail ?? AppModel.describe(error)
                fail("The draft couldn’t be saved.", detail: detail)
                done?(false)
            } else {
                finished = true
                window.close()
                done?(true)
            }
        }
    }

    /// Brings forward the window editing a draft, if one is.
    #if DEBUG
        /// The compose window opened last.
        /// Pastes test data from a pasteboard of its own (never the user's): "png", "tiff", "jpeg",
        /// "wordtext" (text with a picture of it, as Word copies), "url+png" (a browser's Copy Image),
        /// "file" (a file copied in Finder); logs what was attached and the text.
        func debugPaste(_ kind: String) {
            let board = NSPasteboard(name: NSPasteboard.Name("mmj-debug-paste"))
            board.clearContents()
            let image = NSImage(size: NSSize(width: 40, height: 30), flipped: false) { rect in
                NSColor.systemRed.setFill()
                rect.fill()
                return true
            }
            let tiff = image.tiffRepresentation ?? Data()
            let rep = NSBitmapImageRep(data: tiff)
            let png = rep?.representation(using: .png, properties: [:]) ?? Data()
            switch kind {
            case "empty": break
            case "text": board.setString("plain words", forType: .string)
            case "png": board.setData(png, forType: .png)
            case "tiff": board.setData(tiff, forType: .tiff)
            case "jpeg":
                board.setData(rep?.representation(using: .jpeg, properties: [:]) ?? Data(), forType: .init(UTType.jpeg.identifier))
            case "wordtext":
                board.setString("Hello from Word", forType: .string)
                board.setData(tiff, forType: .tiff)
            case "url+png":
                board.setString("https://example.com/a.png", forType: .string)
                board.setData(png, forType: .png)
            case "file":
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("mmj-paste-test/Report.txt")
                try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data("report".utf8).write(to: url)
                board.writeObjects([url as NSURL])
            default: return NSLog("MMJ paste: no kind \(kind)")
            }
            // Through Edit ▸ Paste as the menu does it: validated (greyed out or not), then sent.
            textView.pasteboard = board
            defer { textView.pasteboard = .general }
            let item = NSApp.mainMenu?.item(withTitle: "Edit")?.submenu?.items.first { $0.action == #selector(NSText.paste(_:)) }
            let enabled = item.map { textView.validateMenuItem($0) } ?? false
            let pasted = ComposeTextView.pasted(from: board)
            let what = switch pasted {
            case .files(let urls)?: "files \(urls.map(\.lastPathComponent))"
            case .image(let data, let name)?: "image \(name) (\(data.count) bytes)"
            case nil: "text"
            }
            if enabled { NSApp.sendAction(#selector(NSText.paste(_:)), to: textView, from: item) }
            NSLog("MMJ paste \(kind): Edit ▸ Paste \(enabled ? "on" : "greyed out"), pastes \(what)")
            board.clearContents()
            NSLog("MMJ paste \(kind): \(what) → attachments \(files.map(\.lastPathComponent)) subject “\(subjectField.stringValue)” "
                + "format \(isMarkdown ? "Markdown" : "Plain") body “\(textView.string.prefix(120).replacingOccurrences(of: "\n", with: "⏎"))”")
        }

        /// Markdown or Plain Text, as chosen in the format menu.
        func debugFormat(markdown: Bool) {
            formatPopup.selectItem(at: markdown ? 0 : 1)
            if let action = formatPopup.action { NSApp.sendAction(action, to: formatPopup.target, from: formatPopup) }
        }

        static var debugNewest: ComposeWindowController? { open.max { ($0.window?.windowNumber ?? 0) < ($1.window?.windowNumber ?? 0) } }

        /// The text with the signature in ⟦ ⟧ and the cursor as |, lines as ⏎.
        var debugSignatureText: String {
            let text = NSMutableString(string: textView.string)
            if let range = signatureRange {
                text.insert("⟧", at: NSMaxRange(range))
                text.insert("⟦", at: range.location)
            }
            let caret = textView.selectedRange().location
            let shift = (signatureRange.map { caret >= NSMaxRange($0) ? 2 : caret > $0.location ? 1 : 0 }) ?? 0
            text.insert("|", at: min(caret + shift, text.length))
            return (text as String).replacingOccurrences(of: "\n", with: "⏎")
        }

        /// The Signature menu as it opens: "✓" before the checked, "(off)" after the disabled.
        var debugSignatureMenu: [String] {
            guard let menu = signaturePopup.menu else { return [] }
            updateSignatureMenu(menu)
            return menu.items.dropFirst().map { item in
                item.isSeparatorItem ? "—" : (item.state == .on ? "✓ " : "") + item.title + (item.isEnabled ? "" : " (off)")
            }
        }

        func debugChooseSignatureMenu(_ title: String) {
            guard let menu = signaturePopup.menu else { return }
            updateSignatureMenu(menu)
            guard let item = menu.items.first(where: { $0.title == title }), let action = item.action else { return }
            NSApp.sendAction(action, to: item.target, from: item)
        }

        func debugSetTo(_ address: String) {
            toField.addresses = [EmailAddress(name: nil, email: address)]
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: toField)
        }

        func debugSetSubject(_ subject: String) {
            subjectField.stringValue = subject
            updateTitle()
        }

        func debugSelectAll() { textView.setSelectedRange(NSRange(location: 0, length: (textView.string as NSString).length)) }

        /// Puts the cursor `offset` characters into the signature.
        func debugCaretInSignature(_ offset: Int) {
            guard let range = signatureRange else { return }
            textView.setSelectedRange(NSRange(location: range.location + offset, length: 0))
        }

        /// Types `text` at the cursor as the keyboard does ("⌫": Delete, "⌘Z": Undo).
        func debugType(_ text: String) {
            window?.makeFirstResponder(textView)
            switch text {
            case "⌫": textView.deleteBackward(nil)
            case "⌘Z": textView.undoManager?.undo()
            default: textView.insertText(text, replacementRange: textView.selectedRange())
            }
        }

        /// The sheet on the window: its texts, then its buttons in [ ].
        var debugSheet: String {
            guard let view = window?.attachedSheet?.contentView else { return "none" }
            func labels(_ view: NSView) -> [String] {
                view.subviews.flatMap { ($0 as? NSTextField).map { [$0.stringValue] } ?? labels($0) }
            }
            return (labels(view) + Self.debugButtons(view).map { "[\($0.title)]" }).joined(separator: " / ")
        }

        /// Clicks the sheet's buttons with these titles, in turn.
        func debugAnswerSheet(_ titles: [String]) {
            guard let view = window?.attachedSheet?.contentView else { return NSLog("MMJ sigcompose: no sheet") }
            for title in titles { Self.debugButtons(view).first { $0.title == title }?.performClick(nil) }
        }
    #endif

    static func bringForward(editing draft: AppModel.DraftRef) -> Bool {
        guard let controller = open.first(where: { $0.openedDraft == draft || $0.autosaved == draft }) else { return false }
        controller.window?.makeKeyAndOrderFront(nil)
        return true
    }

    /// Whether an unsent, edited message is open on screen (one that couldn't be sent is back in its window).
    static var hasUnsentWindow: Bool { open.contains { $0.isEdited && !$0.sending && $0.window?.isVisible == true } }

    private func fail(_ message: String, detail: String? = nil) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail ?? ""
        if let window { alert.beginSheetModal(for: window, completionHandler: nil) } else { alert.runModal() }
    }

    // MARK: Closing

    /// Everything the user can change, including an address still being typed.
    private var currentState: String {
        let addresses = [toField, ccField, bccField, replyToField].map { field in
            "\(field.objectValue ?? "")|\(field.currentEditor()?.string ?? "")"
        }
        let popups = "\(fromPopup.titleOfSelectedItem ?? "")|\(formatPopup.indexOfSelectedItem)"
        let shown = HeaderRow.allCases.map { rows[$0]?.isHidden == false ? "1" : "0" }.joined()
        return ([subjectField.stringValue, textView.string, popups, shown] + addresses + files.map(\.path))
            .joined(separator: "\u{1}")
    }

    private var isEdited: Bool { currentState != savedState }

    /// Shows the edited dot in the close button, as MailMate does, without copying the entire body on every keystroke.
    private func updateEdited() {
        if !edited || textView.undoManager?.isUndoing == true || textView.undoManager?.isRedoing == true {
            edited = isEdited
            window?.isDocumentEdited = edited
        }
        scheduleAutosave()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if finished { return true }
        if sending { return false }
        guard isEdited else {
            // Back as it was opened: an autosave of edits since undone isn't kept.
            finished = true
            autosaveTimer?.invalidate()
            if let autosaved { model.discardDrafts([autosaved]) }
            return true
        }
        let alert = NSAlert()
        alert.messageText = "Do you want to save this message as a draft?"
        alert.informativeText = "It’s kept in the Drafts mailbox of the account it’s from."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Don’t Save")
        alert.buttons[2].hasDestructiveAction = true
        alert.beginSheetModal(for: sender) { [weak self] response in
            guard let self else { return }
            switch response {
            case .alertFirstButtonReturn:
                saveAndClose()
            case .alertThirdButtonReturn:
                // Not kept: its autosave goes; a draft it was opened from stays as it was.
                finished = true
                autosaveTimer?.invalidate()
                Task {
                    _ = await self.saveTask?.value
                    if let autosaved = self.autosaved { self.model.discardDrafts([autosaved]) }
                }
                sender.close()
            default:
                break
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        autosaveTimer?.invalidate()
        Self.open.remove(self)
    }

    /// Asked when the app quits: unsent messages are saved as drafts, as MailMate keeps them, and their
    /// windows close. Returns whether there were any; `done` says whether all were saved (one that
    /// couldn't be is back in its window, saying why, and the app stays).
    static func saveUnsentBeforeQuit(_ done: @escaping (Bool) -> Void) -> Bool {
        for controller in open where !controller.isEdited && !controller.sending {
            // Back as opened: an autosave of edits since undone isn't kept.
            controller.autosaveTimer?.invalidate()
            if let autosaved = controller.autosaved {
                controller.model.discardDrafts([autosaved])
                controller.autosaved = nil
                controller.draftState = controller.savedState
            }
        }
        let unsent = open.filter { $0.isEdited && !$0.sending && !$0.finished }
        guard !unsent.isEmpty else { return false }
        var left = unsent.count
        var allSaved = true
        for controller in unsent {
            controller.saveAndClose { saved in
                allSaved = allSaved && saved
                left -= 1
                if left == 0 { done(allSaved) }
            }
        }
        return true
    }

    #if DEBUG
        /// Fills fields as a user would (MMJ_DEBUG_FROM/TO/SUBJECT/BODY) and sends, for scripted tests.
        static func debugSendFrontmost(_ env: [String: String]) {
            guard let c = open.first(where: { $0.window?.isVisible == true }) else {
                return NSLog("MMJ compose: no compose window")
            }
            if let from = env["MMJ_DEBUG_FROM"],
                let identity = c.setup.identities.first(where: { $0.email == from.lowercased() })
            {
                c.fromPopup.selectItem(at: c.fromPopup.indexOfItem(withRepresentedObject: identity))
            }
            if let custom = env["MMJ_DEBUG_CUSTOM_FROM"] {
                // Customize… chosen, its sheet answered with `custom` ("show": left up and captured to
                // <snapshot>-sheet.png, nothing sent).
                c.fromPopup.selectItem(at: c.fromPopup.indexOfItem(withRepresentedObject: Self.customizeItem))
                c.popupChanged(c.fromPopup)
                NSLog("MMJ custom from: sheet starts from \"\(CustomFromSheet.debugValue ?? "-")\"")
                if custom == "show" {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        guard let path = env["MMJ_SNAPSHOT"], let sheet = c.window?.attachedSheet else { return NSLog("MMJ custom from: no sheet") }
                        let capture = Process()
                        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                        capture.arguments = ["-x", "-o", "-l\(sheet.windowNumber)", path.replacingOccurrences(of: ".png", with: "-sheet.png")]
                        try? capture.run()
                        capture.waitUntilExit()
                        NSLog("MMJ custom from: sheet \(NSStringFromRect(sheet.frame)), pop-up shows \(c.fromPopup.titleOfSelectedItem ?? "-")")
                    }
                    return
                }
                CustomFromSheet.debugFinish(custom)
                NSLog("MMJ custom from: menu ends \(c.fromPopup.itemTitles.suffix(4)), shows \(c.fromPopup.titleOfSelectedItem ?? "-")")
            }
            if let to = env["MMJ_DEBUG_TO"] { c.toField.addresses = Compose.parseAddresses(to) }
            if let bcc = env["MMJ_DEBUG_BCC"] {
                c.bccField.addresses = Compose.parseAddresses(bcc)
                c.rows[.bcc]?.isHidden = false
            }
            if let paths = env["MMJ_DEBUG_ATTACH"] {  // comma-separated, attached as a drop would
                c.attach(paths.split(separator: ",").map { URL(fileURLWithPath: String($0)) })
            }
            if env["MMJ_DEBUG_TOGGLE_SIZE"] != nil { c.toggleSizeKind(nil) }  // as a click on a size does
            if let row = Int(env["MMJ_DEBUG_SELECT_ATTACHMENT"] ?? "") { c.attachmentsView.debugSelect(row) }
            if let subject = env["MMJ_DEBUG_SUBJECT"] { c.subjectField.stringValue = subject }
            if let body = env["MMJ_DEBUG_BODY"] { c.textView.string = body + c.textView.string }
            if let typed = env["MMJ_DEBUG_TYPE_TO"], let window = c.window {
                // Keys typed into To as a user would; then what the field shows (inline completion selected).
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                window.makeFirstResponder(c.toField)
                for (i, char) in typed.enumerated() {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3 * Double(i)) {
                        let (key, code): (String, UInt16) = switch char {  // ⇥: Tab, ⌫: Delete
                        case "⇥": ("\t", 48)
                        case "⌫": ("\u{7f}", 51)
                        default: (String(char), 0)
                        }
                        if let event = NSEvent.keyEvent(
                            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: window.windowNumber, context: nil, characters: key,
                            charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)
                        {
                            NSApp.postEvent(event, atStart: false)
                        }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3 * Double(typed.count) + 1.5) {
                    let editor = c.toField.currentEditor() as? NSTextView
                    if let path = env["MMJ_SNAPSHOT"] {  // the window and the list, captured as the screen shows them
                        for (number, suffix) in [(window.windowNumber, "-compose"), (c.completer.debugPanelNumber ?? 0, "-list")] where number > 0 {
                            let capture = Process()
                            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                            capture.arguments = ["-x", "-o", "-l\(number)", path.replacingOccurrences(of: ".png", with: suffix + ".png")]
                            try? capture.run()
                            capture.waitUntilExit()
                        }
                    }
                    NSLog("MMJ completion: field shows \"\(editor?.string ?? "-")\" selected \(editor.map { NSStringFromRange($0.selectedRange()) } ?? "-"); \(c.completer.debugState); To holds \(c.toField.addresses.map(Compose.format))")
                }
                return
            }
            if let path = env["MMJ_DEBUG_DROP"] {  // a picture dropped at the end of the text
                c.drop([URL(fileURLWithPath: path)], at: (c.textView.string as NSString).length)
            }
            NSLog("MMJ compose: from=\(c.fromPopup.titleOfSelectedItem ?? "-") to=\(c.toField.addresses) cc=\(c.ccField.addresses) subject=\(c.subjectField.stringValue) attachments=\(c.setup.attachments.count) inReplyTo=\(c.setup.inReplyTo) references=\(c.setup.references)\n---\n\(c.textView.string)\n---")
            c.updateTitle()
            c.window?.makeFirstResponder(c.textView)
            if let typed = env["MMJ_DEBUG_TYPE"] {
                c.textView.setSelectedRange(NSRange(location: 0, length: 0))
                c.textView.insertText(typed, replacementRange: c.textView.selectedRange())  // As typing does.
            }
            c.updateEdited()
            NSLog("MMJ compose: edited=\(c.window?.isDocumentEdited ?? false) spellcheck=\(c.textView.isContinuousSpellCheckingEnabled) autocorrect=\(c.textView.isAutomaticSpellingCorrectionEnabled) replacement=\(c.textView.isAutomaticTextReplacementEnabled)")
            if env["MMJ_DEBUG_NOSEND"] == nil {
                c.sendMessage(nil)
                NSLog("MMJ compose: window visible right after Send: \(c.window?.isVisible ?? false)")
                DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                    NSLog("MMJ compose: 8 s later visible \(c.window?.isVisible ?? false), sheet \(c.window?.attachedSheet != nil), still open \(open.contains(c))")
                }
            }
        }

        /// On the frontmost compose window: types `text` at the end, waits for the autosave, then
        /// "send", "dontsave" (closes with Don't Save) or "save" (closes with Save).
        static func debugEditThen(_ action: String, text: String) async {
            guard let c = open.first(where: { $0.window?.isVisible == true }) else { return NSLog("MMJ draft: no window") }
            c.textView.setSelectedRange(NSRange(location: (c.textView.string as NSString).length, length: 0))
            c.textView.insertText(text, replacementRange: c.textView.selectedRange())
            try? await Task.mmjSleep(for: .seconds(Self.autosaveDelay + 3))
            NSLog("MMJ draft: autosaved=\(c.autosaved?.remoteId ?? "-") opened=\(c.openedDraft?.remoteId ?? "-")")
            switch action {
            case "send":
                c.sendMessage(nil)
            case "dontsave", "save":
                c.window?.performClose(nil)
                try? await Task.mmjSleep(for: .milliseconds(800))
                // The alert's buttons: Save, Cancel, Don't Save.
                if let sheet = c.window?.attachedSheet {
                    let buttons = sheet.contentView.map(debugButtons) ?? []
                    buttons.first { $0.title == (action == "save" ? "Save" : "Don’t Save") }?.performClick(nil)
                } else {
                    NSLog("MMJ draft: no prompt")
                }
            default:
                break
            }
            try? await Task.mmjSleep(for: .seconds(4))
            NSLog("MMJ draft: after \(action): windows=\(open.count)")
        }

        private static func debugButtons(_ view: NSView) -> [NSButton] {
            view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? debugButtons($0) }
        }

        /// Logs what the compose windows show: fields, format, attachments and drafts.
        static func debugLogFrontmost() {
            NSLog("MMJ compose windows: \(open.count)")
            for c in open {
                let shown = HeaderRow.allCases.filter { c.rows[$0]?.isHidden == false }.map(\.rawValue)
                NSLog("""
                    MMJ compose: from=\(c.fromPopup.titleOfSelectedItem ?? "-") to=\(c.toField.addresses.map(Compose.format)) \
                    cc=\(c.ccField.addresses.map(Compose.format)) bcc=\(c.bccField.addresses.map(Compose.format)) \
                    rows=\(shown) subject=\(c.subjectField.stringValue) format=\(c.formatPopup.titleOfSelectedItem ?? "-") \
                    attachments=\(c.setup.attachments.map { "\($0.name ?? "-") cid=\($0.cid ?? "-")" }) \
                    inReplyTo=\(c.setup.inReplyTo) opened=\(c.openedDraft?.remoteId ?? "-") edited=\(c.isEdited)
                    ---
                    \(c.textView.string)
                    ---
                    """)
            }
        }

        static func debugSnapshotFrontmost() -> NSWindow? { open.first(where: { $0.window?.isVisible == true })?.window }
    #endif
}

/// MailMate's colour for quoted lines in the editor: the system blue (on screen it peaks at rgb 0, 154, 255).
private let quoteColor = NSColor.systemBlue

/// An address field: one token per address, kept as "Name <email>" strings.
final class AddressTokenField: NSTokenField {
    /// The view the completion list hangs under (the field's outline).
    weak var completionAnchor: NSView?

    var addresses: [EmailAddress] {
        get {
            ((objectValue as? [Any]) ?? []).compactMap { $0 as? String }.flatMap(Compose.parseAddresses)
        }
        set { objectValue = newValue.map(Compose.format) }
    }
}

/// A 1 pt separator line in the system separator color.
final class SeparatorLine: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        bounds.fill()
    }
}

/// MailMate's divider between format bar items: a vertical line that fades out at both ends.
final class FadingDivider: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: 1, height: 18) }

    override func draw(_ dirtyRect: NSRect) {
        // 16 pt tall, 1 pt below the bar's center.
        let color = NSColor.labelColor
        NSGradient(colors: [color.withAlphaComponent(0), color.withAlphaComponent(0.28), color.withAlphaComponent(0)])?
            .draw(in: NSRect(x: 0, y: 0, width: 1, height: 16), angle: 90)
    }
}

/// A text field cell whose text sits 1 pt lower than AppKit's, as in MailMate's Subject field.
final class LoweredTextFieldCell: NSTextFieldCell {
    override func drawingRect(forBounds rect: NSRect) -> NSRect {
        super.drawingRect(forBounds: rect).offsetBy(dx: 0, dy: 1)
    }
}

/// The compose window's bottom bar, a shade darker than the window as in MailMate.
final class BottomBar: NSView {
    override func draw(_ dirtyRect: NSRect) {
        // MailMate's bar is 11 levels darker than the window background.
        NSColor.black.withAlphaComponent(0.2).setFill()
        bounds.fill()
    }
}

extension ComposeWindowController: QLPreviewPanelDataSource {
    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        MainActor.assumeIsolated { previewURLs.count }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        MainActor.assumeIsolated { previewURLs[index] as NSURL }
    }
}
