import AppKit
import GmailKit
import IMAPKit
import JMAPKit
import MailStore

/// "JMAP Account Settings" / "Gmail Account Settings" / "Yahoo Mail Account Settings" / "IMAP Account Settings".
/// Account Type is worked out from the first email address (see `detectType`) unless chosen by hand.
///
/// Laid out with fixed frames at MailMate's positions (measured at 1x, y from the top of the content):
/// labels right-aligned at 131 pt, fields from 143 pt, 306 pt wide (200 pt beside Port and Require SSL),
/// 28 pt row pitch, a 360 pt separator, the help button bottom left and 82 pt Cancel and Add buttons.
@MainActor
final class AccountSettingsWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    private let model: AppModel
    private let onClose: () -> Void
    /// The account being edited; nil when adding one.
    let editing: AccountRecord?

    private let descriptionField = NSTextField()
    private let fullNameField = NSTextField()
    private let emailField = NSTextField()
    private let serverLabel = NSTextField(labelWithString: "JMAP Server:")
    private let serverField = NSTextField()
    private let portCheckbox = NSButton(checkboxWithTitle: "Port", target: nil, action: nil)
    private let portField = NSTextField()
    private let imapLabel = NSTextField(labelWithString: "IMAP Server:")
    private let imapServerField = NSTextField()
    private let imapPortField = NSTextField()
    private let imapSecurityPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let smtpLabel = NSTextField(labelWithString: "SMTP Server:")
    private let smtpServerField = NSTextField()
    private let smtpPortField = NSTextField()
    private let smtpSecurityPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let customServerCheckbox = NSButton(checkboxWithTitle: "Custom Server Settings", target: nil, action: nil)
    private let resetServerButton = NSButton(title: "Reset Defaults", target: nil, action: nil)
    private let userLabel = NSTextField(labelWithString: "User Name:")
    private let userField = NSTextField()
    private let sslCheckbox = NSButton(checkboxWithTitle: "Require SSL", target: nil, action: nil)
    private let passwordLabel = NSTextField(labelWithString: "Password:")
    private let passwordField = NSSecureTextField()
    private let cancelButton = NSButton(title: "Cancel", target: nil, action: nil)
    private let addButton = NSButton(title: "Add", target: nil, action: nil)
    private let progress = NSProgressIndicator()
    private var isAdding = false
    private let typePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let yahooAppPasswordCheckbox = NSButton(checkboxWithTitle: "Use App Password", target: nil, action: nil)
    private let gmailNote = NSTextField(wrappingLabelWithString: "")
    private let yahooNote = NSTextField(wrappingLabelWithString: "")
    private let helpButton = NSButton(title: "", target: nil, action: nil)
    /// Account Type was picked by hand, so the address no longer decides it.
    private var typeChosen = false
    /// The server was filled in from the address (not typed), so a new address may replace it.
    private var serverFilledIn = false
    /// True while IMAP/SMTP fields hold an unedited provider preset (so switching to generic IMAP clears them).
    private var imapFieldsFromPreset = false
    private var lastIMAPSecurity: IMAPAccountConfig.Security = .tls
    private var lastSMTPSecurity: IMAPAccountConfig.Security = .tls
    private var detectTask: Task<Void, Never>?

    enum AccountType: Int { case jmap, gmail, yahoo, aol, outlook, icloud, yandex, imap }

    init(model: AppModel, editing: AccountRecord? = nil, onClose: @escaping () -> Void) {
        self.model = model
        self.editing = editing
        self.onClose = onClose
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 288), styleMask: [.titled, .closable],
            backing: .buffered, defer: false)
        window.title = "JMAP Account Settings"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.contentView = buildContent()
        window.initialFirstResponder = descriptionField
        if let editing { fill(from: editing) } else { applyType() }
        // The fields are placed by frame, so let the window order Tab by position: row by row, left to right.
        window.autorecalculatesKeyViewLoop = true
        updateAddButton()
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(over parent: NSWindow?) {
        if let parent, window?.isVisible != true, let window {
            let frame = parent.frame
            window.setFrameOrigin(NSPoint(
                x: frame.midX - window.frame.width / 2, y: frame.maxY - window.frame.height - frame.height * 0.2))
        }
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) { onClose() }

    // MARK: Layout

    private func buildContent() -> NSView {
        let content = FlippedView(frame: NSRect(x: 0, y: 0, width: 470, height: 288))

        // MailMate's server-section labels end 2 pt further right than the top section's.
        @discardableResult
        func label(_ text: String, row y: CGFloat, inset: CGFloat = 0) -> NSTextField {
            let label = NSTextField(labelWithString: text)
            configureLabel(label, row: y, inset: inset)
            return label
        }
        func configureLabel(_ label: NSTextField, row y: CGFloat, inset: CGFloat = 0) {
            label.alignment = .right
            label.frame = NSRect(x: 0, y: y + 1, width: 133 + inset, height: 17)
            content.addSubview(label)
        }
        func field(_ field: NSTextField, x: CGFloat = 143, y: CGFloat, width: CGFloat) {
            field.frame = NSRect(x: x, y: y, width: width, height: 21)
            field.delegate = self
            field.cell?.isScrollable = true
            field.cell?.wraps = false
            content.addSubview(field)
        }
        func separator(y: CGFloat) {
            let box = NSBox(frame: NSRect(x: 55, y: y, width: 360, height: 1))
            box.boxType = .separator
            content.addSubview(box)
        }

        label("Description:", row: 22)
        field(descriptionField, y: 22, width: 306)
        descriptionField.placeholderString = "Optional"
        label("Full Name:", row: 50)
        field(fullNameField, y: 50, width: 306)
        fullNameField.stringValue = NSFullUserName()
        label("Email Address(es):", row: 78)
        field(emailField, y: 78, width: 306)
        emailField.placeholderString = "you@example.com"

        separator(y: 111)

        // Account Type: what the address says (see `detectType`), or the user's choice.
        let typeLabel = label("Account Type:", row: 125, inset: 2)
        typePopup.addItems(withTitles: ["JMAP", "Gmail", "Yahoo Mail", "AOL Mail", "Outlook", "iCloud Mail", "Yandex Mail", "IMAP"])
        typePopup.sizeToFit()
        let baseline = typeLabel.frame.minY + typeLabel.firstBaselineOffsetFromTop
        typePopup.frame = NSRect(
            x: 141, y: (baseline - typePopup.firstBaselineOffsetFromTop).rounded() - 1, width: 130, height: typePopup.frame.height)
        typePopup.target = self
        typePopup.action = #selector(typeChosen(_:))
        content.addSubview(typePopup)

        yahooAppPasswordCheckbox.frame = NSRect(x: 282, y: 127, width: 168, height: 18)
        yahooAppPasswordCheckbox.state = AppModel.yahooClient == nil ? .on : .off
        yahooAppPasswordCheckbox.target = self
        yahooAppPasswordCheckbox.action = #selector(yahooAuthToggled(_:))
        yahooAppPasswordCheckbox.isHidden = true
        content.addSubview(yahooAppPasswordCheckbox)

        configureLabel(serverLabel, row: 153, inset: 2)
        field(serverField, y: 153, width: 200)
        serverField.placeholderString = "mail.example.com"
        portCheckbox.frame = NSRect(x: 350, y: 154, width: 54, height: 18)
        portCheckbox.target = self
        portCheckbox.action = #selector(portToggled(_:))
        content.addSubview(portCheckbox)
        field(portField, x: 407, y: 153, width: 42)
        portField.isEnabled = false

        customServerCheckbox.frame = NSRect(x: 143, y: 200, width: 190, height: 18)
        customServerCheckbox.target = self
        customServerCheckbox.action = #selector(customServerToggled(_:))
        customServerCheckbox.isHidden = true
        content.addSubview(customServerCheckbox)

        resetServerButton.bezelStyle = .rounded
        resetServerButton.controlSize = .small
        resetServerButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        resetServerButton.frame = NSRect(x: 353, y: 199, width: 96, height: 20)
        resetServerButton.target = self
        resetServerButton.action = #selector(resetServerDefaults(_:))
        resetServerButton.isHidden = true
        content.addSubview(resetServerButton)

        func configureSecurityPopup(_ popup: NSPopUpButton, action: Selector, toolTip: String) {
            popup.addItems(withTitles: ["SSL/TLS", "STARTTLS", "None"])
            popup.sizeToFit()
            popup.frame = NSRect(x: 355, y: 151, width: 94, height: popup.frame.height)
            popup.target = self
            popup.action = action
            popup.toolTip = toolTip
            popup.isHidden = true
            content.addSubview(popup)
        }

        configureLabel(imapLabel, row: 153, inset: 2)
        field(imapServerField, y: 153, width: 154)
        imapServerField.placeholderString = "imap.example.com"
        field(imapPortField, x: 302, y: 153, width: 48)
        imapPortField.placeholderString = "993"
        imapPortField.toolTip = "IMAP Port"
        configureSecurityPopup(imapSecurityPopup, action: #selector(imapSecurityChanged(_:)), toolTip: "IMAP Security")

        configureLabel(smtpLabel, row: 182, inset: 2)
        field(smtpServerField, y: 182, width: 154)
        smtpServerField.placeholderString = "Same as IMAP"
        field(smtpPortField, x: 302, y: 182, width: 48)
        smtpPortField.placeholderString = "465"
        smtpPortField.toolTip = "SMTP Port"
        configureSecurityPopup(smtpSecurityPopup, action: #selector(smtpSecurityChanged(_:)), toolTip: "SMTP Security")

        configureLabel(userLabel, row: 182, inset: 2)
        field(userField, y: 182, width: 200)
        sslCheckbox.frame = NSRect(x: 350, y: 183, width: 100, height: 18)
        sslCheckbox.state = .on
        content.addSubview(sslCheckbox)

        configureLabel(passwordLabel, row: 211, inset: 2)
        field(passwordField, y: 211, width: 200)

        // In place of the server rows for Gmail.
        gmailNote.stringValue = "Sign In opens Google’s sign-in in your browser. Choose the account there and allow MailMateJ access to its mail."
        gmailNote.textColor = .secondaryLabelColor
        gmailNote.frame = NSRect(x: 143, y: 155, width: 306, height: 48)
        gmailNote.isHidden = true
        content.addSubview(gmailNote)

        // Under App Password for Yahoo Mail.
        yahooNote.stringValue = "Yahoo Mail requires an App Password: in Yahoo Account Info → Account Security, choose Generate app password."
        yahooNote.textColor = .secondaryLabelColor
        yahooNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        yahooNote.frame = NSRect(x: 143, y: 213, width: 306, height: 34)
        yahooNote.isHidden = true
        content.addSubview(yahooNote)

        helpButton.target = self
        helpButton.action = #selector(showHelp(_:))
        helpButton.bezelStyle = .helpButton
        helpButton.frame = NSRect(x: 17, y: 248, width: 25, height: 25)
        content.addSubview(helpButton)

        for (button, x) in [(cancelButton, 271.0), (addButton, 367.0)] {
            button.bezelStyle = .push
            button.frame = NSRect(x: x - 6, y: 244, width: 94, height: 32)
            button.target = self
            content.addSubview(button)
        }
        cancelButton.action = #selector(cancel(_:))
        cancelButton.keyEquivalent = "\u{1b}"
        addButton.action = #selector(add(_:))
        addButton.keyEquivalent = "\r"

        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        progress.frame = NSRect(x: 245, y: 252, width: 16, height: 16)
        content.addSubview(progress)

        // The bottom row stays at the bottom as the window fits its type (a flipped view's top margin).
        for view in [helpButton, cancelButton, addButton, progress] { view.autoresizingMask = .minYMargin }

        return content
    }

    #if DEBUG
        /// Edits the open account as a user would: a new description and, if given, a password; then Save.
        func debugEdit(description: String, password: String, emails: String? = nil) {
            if let emails { emailField.stringValue = emails }
            NSLog("MMJ edit window: server=\(serverField.stringValue) port=\(portCheckbox.state == .on ? portField.stringValue : "-") ssl=\(sslCheckbox.state == .on) user=\(userField.stringValue) desc=\(descriptionField.stringValue) button=\(addButton.title) enabled=\(addButton.isEnabled)")
            descriptionField.stringValue = description
            passwordField.stringValue = password
            updateAddButton()
            add(nil)
        }

        /// Types an email address as a user would, then logs User Name; with `user`, types that user name
        /// first (so the address no longer fills it in).
        func debugTypeEmail(_ email: String, user: String?) {
            if let user {
                userField.stringValue = user
                controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: userField))
            }
            for end in email.indices {
                emailField.stringValue = String(email[...end])
                controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: emailField))
            }
            NSLog("MMJ add account: email \(emailField.stringValue) user \(userField.stringValue) placeholder \(userField.placeholderString ?? "") used \(userName)")
        }

        /// The window's account type, title, server and button, for checking detection.
        var debugTypeState: String {
            "type \(typePopup.titleOfSelectedItem ?? "-") title \"\(window?.title ?? "")\" server \"\(serverField.stringValue)\" button \(addButton.title)"
        }

        /// Fills the form as a user would ("server|port|user|password|email"; empty port = none) and adds.
        func debugAdd(_ spec: String) {
            let p = spec.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            descriptionField.stringValue = "Dave (window test)"
            emailField.stringValue = p[4]
            serverField.stringValue = p[0]
            portCheckbox.state = p[1].isEmpty ? .off : .on
            portField.isEnabled = !p[1].isEmpty
            portField.stringValue = p[1]
            sslCheckbox.state = .off
            userField.stringValue = p[2]
            passwordField.stringValue = p[3]
            updateAddButton()
            // Tab order as the window computes it from the first field.
            window?.recalculateKeyViewLoop()
            var order: [String] = []
            var view: NSView? = descriptionField
            for _ in 0..<12 {
                guard let current = view else { break }
                order.append((current as? NSTextField)?.placeholderString ?? (current as? NSButton)?.title ?? "\(type(of: current))")
                view = current.nextValidKeyView
                if view === descriptionField { break }
            }
            NSLog("MMJ account window tab order: \(order)")
            NSLog("MMJ account window: add enabled=\(addButton.isEnabled) url=\(sessionURL?.absoluteString ?? "nil") user=\(userName)")
            add(nil)
        }
    #endif

    /// Shows an account's settings. The password stays empty: it's kept unless one is typed.
    private func fill(from account: AccountRecord) {
        descriptionField.stringValue = account.name
        fullNameField.stringValue = account.fullName
        emailField.stringValue = account.emailAddresses
        let kind: AccountType =
            if account.isGmail { .gmail }
            else if account.isYahoo { .yahoo }
            else if account.isAOL { .aol }
            else if account.isOutlook { .outlook }
            else if account.isICloud { .icloud }
            else if account.isYandex { .yandex }
            else if account.isIMAP { .imap }
            else { .jmap }
        typePopup.selectItem(at: kind.rawValue)
        typePopup.isEnabled = false  // an account keeps its type
        typeChosen = true
        if account.isGmail || account.isOutlook {
            addButton.title = "Save"
            applyType()
            updateAddButton()
            return
        }
        if account.isIMAP, let config = account.imapConfig {
            populateIMAPFields(from: config, fromPreset: false)
            if account.isYahoo || account.isAOL {
                yahooAppPasswordCheckbox.state = account.authKind == .basic ? .on : .off
                let preset: IMAPAccountConfig = account.isAOL ? .aol : .yahoo
                customServerCheckbox.state = config.hasSameEndpoints(as: preset) ? .off : .on
            } else if account.isICloud {
                customServerCheckbox.state = config.hasSameEndpoints(as: .iCloud) ? .off : .on
            } else if account.isYandex {
                customServerCheckbox.state = config.hasSameEndpoints(as: .yandex) ? .off : .on
            }
            userField.stringValue = account.username
            updateUserPlaceholder()
            passwordField.placeholderString = "Unchanged"
            addButton.title = "Save"
            applyType()
            updateAddButton()
            return
        }
        if let url = URLComponents(string: account.sessionURL) {
            let path = url.path == "/.well-known/jmap" ? "" : url.path
            serverField.stringValue = (url.host ?? "") + path
            sslCheckbox.state = url.scheme == "http" ? .off : .on
            if let port = url.port {
                portCheckbox.state = .on
                portField.isEnabled = true
                portField.stringValue = String(port)
            }
        }
        userField.stringValue = account.authKind == .basic ? account.username : ""
        updateUserPlaceholder()
        passwordField.placeholderString = "Unchanged"
        addButton.title = "Save"
        applyType()
        updateAddButton()
    }

    // MARK: Actions

    @objc private func portToggled(_ sender: NSButton) {
        portField.isEnabled = sender.state == .on
        if portField.isEnabled { window?.makeFirstResponder(portField) }
        updateAddButton()
    }

    @objc private func yahooAuthToggled(_ sender: NSButton) {
        applyType()
        updateAddButton()
    }

    @objc private func customServerToggled(_ sender: NSButton) {
        if sender.state == .on, imapServerField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty,
            let preset = presetConfig(for: accountType)
        {
            populateIMAPFields(from: preset, fromPreset: true)
        }
        applyType()
        updateAddButton()
    }

    @objc private func resetServerDefaults(_ sender: NSButton) {
        guard let preset = presetConfig(for: accountType) else { return }
        populateIMAPFields(from: preset, fromPreset: true)
        updateAddButton()
    }

    @objc private func imapSecurityChanged(_ sender: NSPopUpButton) {
        let next = selectedSecurity(in: sender)
        let current = imapPortField.stringValue.trimmingCharacters(in: .whitespaces)
        if !current.isEmpty && Int(current) == lastIMAPSecurity.defaultIMAPPort {
            imapPortField.stringValue = String(next.defaultIMAPPort)
        }
        imapPortField.placeholderString = String(next.defaultIMAPPort)
        lastIMAPSecurity = next
        imapFieldsFromPreset = false
        updateAddButton()
    }

    @objc private func smtpSecurityChanged(_ sender: NSPopUpButton) {
        let next = selectedSecurity(in: sender)
        let current = smtpPortField.stringValue.trimmingCharacters(in: .whitespaces)
        if !current.isEmpty && Int(current) == lastSMTPSecurity.defaultSMTPPort {
            smtpPortField.stringValue = String(next.defaultSMTPPort)
        }
        smtpPortField.placeholderString = String(next.defaultSMTPPort)
        lastSMTPSecurity = next
        imapFieldsFromPreset = false
        updateAddButton()
    }

    func controlTextDidChange(_ notification: Notification) {
        let sender = notification.object as? NSTextField
        if sender === emailField {
            updateUserPlaceholder()
            scheduleDetection()
        }
        if sender === serverField { serverFilledIn = false }
        if sender === imapServerField || sender === imapPortField
            || sender === smtpServerField || sender === smtpPortField
        {
            imapFieldsFromPreset = false
        }
        updateAddButton()
    }

    // MARK: Account type

    /// Works out the account type from the first address once typing pauses, unless it was chosen.
    private func scheduleDetection() {
        detectTask?.cancel()
        guard editing == nil, let address = emailAddresses.first else { return }
        detectTask = Task { [weak self] in
            try? await Task.mmjSleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            let detected = await Self.detectType(address)
            guard !Task.isCancelled, let self else { return }
            if !self.typeChosen { self.setType(detected.type) }
            // A server the domain announces fills an empty server field, or replaces one filled in for an
            // earlier address (which goes when the new address announces none).
            if self.serverField.stringValue.isEmpty || self.serverFilledIn {
                self.serverField.stringValue = detected.server ?? ""
                self.serverFilledIn = detected.server != nil
                self.updateAddButton()
            }
        }
    }

    /// An address's account type: Gmail for gmail.com / Google Workspace; AOL Mail for aol.*/aim.com/
    /// verizon.net; Yahoo Mail for yahoo.*/ymail.com/rocketmail.com/myyahoo.com or Yahoo MX; Outlook for
    /// outlook.*/hotmail.*/live.*/msn.com or Microsoft 365 MX; iCloud Mail for icloud.com/me.com/mac.com
    /// or iCloud+ MX; otherwise JMAP (Fastmail or `_jmap._tcp` SRV).
    static func detectType(_ address: String) async -> (type: AccountType, server: String?) {
        guard let at = address.lastIndex(of: "@") else { return (.jmap, nil) }
        let domain = address[address.index(after: at)...].lowercased()
        if domain == "gmail.com" || domain == "googlemail.com" { return (.gmail, nil) }
        if IMAPAccountConfig.isAOLDomain(domain) { return (.aol, nil) }
        if IMAPAccountConfig.isYahooDomain(domain) { return (.yahoo, nil) }
        if IMAPAccountConfig.isOutlookDomain(domain) { return (.outlook, nil) }
        if IMAPAccountConfig.isICloudDomain(domain) { return (.icloud, nil) }
        if IMAPAccountConfig.isYandexDomain(domain) { return (.yandex, nil) }
        let mx = await DNSLookup.mailServers(domain)
        if mx.contains(where: { $0.hasSuffix("google.com") || $0.hasSuffix("googlemail.com") }) { return (.gmail, nil) }
        if mx.contains(where: { $0.hasSuffix("aol.com") }) { return (.aol, nil) }
        if mx.contains(where: { $0.hasSuffix("yahoodns.net") }) { return (.yahoo, nil) }
        if mx.contains(where: { $0.hasSuffix("mail.protection.outlook.com") }) { return (.outlook, nil) }
        if mx.contains(where: { $0.hasSuffix("mail.icloud.com") }) { return (.icloud, nil) }
        if mx.contains(where: { $0.hasSuffix("yandex.net") || $0.hasSuffix("yandex.ru") }) { return (.yandex, nil) }
        if domain.hasPrefix("fastmail.") || mx.contains(where: { $0.hasSuffix("messagingengine.com") }) { return (.jmap, "fastmail.com") }
        if let jmap = await DNSLookup.jmapServer(domain) {
            return (.jmap, jmap.port == 443 ? jmap.host : "\(jmap.host):\(jmap.port)")
        }
        return (.jmap, nil)
    }

    /// User Name shows the first email address in grey: what's used while it's left empty (see `userName`).
    private func updateUserPlaceholder() {
        userField.placeholderString = emailAddresses.first ?? ""
    }

    private var accountType: AccountType {
        AccountType(rawValue: typePopup.indexOfSelectedItem) ?? .jmap
    }

    private var isFastmail: Bool {
        accountType == .jmap && serverField.stringValue.lowercased().contains("fastmail.com")
    }

    private var isYahooOAuth: Bool {
        (accountType == .yahoo || accountType == .aol) && yahooAppPasswordCheckbox.state == .off
    }

    private func presetConfig(for type: AccountType) -> IMAPAccountConfig? {
        switch type {
        case .yahoo: .yahoo
        case .aol: .aol
        case .icloud: .iCloud
        case .yandex: .yandex
        default: nil
        }
    }

    private func selectedSecurity(in popup: NSPopUpButton) -> IMAPAccountConfig.Security {
        switch popup.indexOfSelectedItem {
        case 1: .startTLS
        case 2: .none
        default: .tls
        }
    }

    private func selectSecurity(_ security: IMAPAccountConfig.Security, in popup: NSPopUpButton) {
        let idx = switch security {
        case .tls: 0
        case .startTLS: 1
        case .none: 2
        }
        popup.selectItem(at: idx)
    }

    private func populateIMAPFields(from config: IMAPAccountConfig, fromPreset: Bool) {
        imapServerField.stringValue = config.imapHost
        imapPortField.stringValue = String(config.imapPort)
        selectSecurity(config.imapSecurity, in: imapSecurityPopup)
        lastIMAPSecurity = config.imapSecurity
        imapPortField.placeholderString = String(config.imapSecurity.defaultIMAPPort)

        smtpServerField.stringValue = config.smtpHost
        smtpPortField.stringValue = String(config.smtpPort)
        selectSecurity(config.smtpSecurity, in: smtpSecurityPopup)
        lastSMTPSecurity = config.smtpSecurity
        smtpPortField.placeholderString = String(config.smtpSecurity.defaultSMTPPort)
        imapFieldsFromPreset = fromPreset
    }

    private func prepareIMAPFieldsForSelectedType() {
        guard editing == nil else { return }
        if let preset = presetConfig(for: accountType) {
            customServerCheckbox.state = .off
            populateIMAPFields(from: preset, fromPreset: true)
        } else if accountType == .imap && imapFieldsFromPreset {
            imapServerField.stringValue = ""
            imapPortField.stringValue = ""
            selectSecurity(.tls, in: imapSecurityPopup)
            lastIMAPSecurity = .tls
            imapPortField.placeholderString = String(IMAPAccountConfig.Security.tls.defaultIMAPPort)
            smtpServerField.stringValue = ""
            smtpPortField.stringValue = ""
            selectSecurity(.tls, in: smtpSecurityPopup)
            lastSMTPSecurity = .tls
            smtpPortField.placeholderString = String(IMAPAccountConfig.Security.tls.defaultSMTPPort)
            imapFieldsFromPreset = false
        }
    }

    private func positionPopup(_ popup: NSPopUpButton, alignedTo label: NSTextField) {
        let baseline = label.frame.minY + label.firstBaselineOffsetFromTop
        popup.frame.origin.y = (baseline - popup.firstBaselineOffsetFromTop).rounded() - 1
    }

    /// Shows the window for its account type, laying out the rows cleanly and resizing height to fit.
    private func applyType() {
        let type = accountType
        let yahooOAuth = isYahooOAuth
        let isPresetIMAP = type == .yahoo || type == .aol || type == .icloud || type == .yandex
        window?.title = switch type {
        case .jmap: "JMAP Account Settings"
        case .gmail: "Gmail Account Settings"
        case .yahoo: "Yahoo Mail Account Settings"
        case .aol: "AOL Mail Account Settings"
        case .outlook: "Outlook Account Settings"
        case .icloud: "iCloud Mail Account Settings"
        case .yandex: "Yandex Mail Account Settings"
        case .imap: "IMAP Account Settings"
        }

        let showJMAPServer = type == .jmap
        let showCustomToggle = isPresetIMAP
        let showIMAPRows = type == .imap || (isPresetIMAP && customServerCheckbox.state == .on)
        let showCreds = type != .gmail && type != .outlook && !yahooOAuth

        passwordLabel.stringValue = switch type {
        case .yahoo, .aol, .icloud, .yandex: "App Password:"
        default: "Password:"
        }

        yahooAppPasswordCheckbox.isHidden = (type != .yahoo && type != .aol) || editing != nil
        for view in [serverLabel, serverField, portCheckbox, portField, sslCheckbox] as [NSView] {
            view.isHidden = !showJMAPServer
        }
        customServerCheckbox.isHidden = !showCustomToggle
        resetServerButton.isHidden = !(isPresetIMAP && customServerCheckbox.state == .on)
        for view in [
            imapLabel, imapServerField, imapPortField, imapSecurityPopup,
            smtpLabel, smtpServerField, smtpPortField, smtpSecurityPopup,
        ] as [NSView] {
            view.isHidden = !showIMAPRows
        }
        for view in [userLabel, userField, passwordLabel, passwordField] as [NSView] { view.isHidden = !showCreds }
        gmailNote.isHidden = (type != .gmail && type != .outlook) || editing != nil
        yahooNote.isHidden = !isPresetIMAP || (yahooOAuth && editing != nil)

        if type == .outlook {
            gmailNote.stringValue = "Sign In opens Microsoft’s sign-in in your browser. Choose your Outlook or Microsoft 365 account and allow MailMateJ access to its mail."
        } else {
            gmailNote.stringValue = "Sign In opens Google’s sign-in in your browser. Choose the account there and allow MailMateJ access to its mail."
        }

        if type == .icloud {
            yahooNote.stringValue = "iCloud Mail requires an App-Specific Password: at account.apple.com → Sign-In and Security → App-Specific Passwords."
            yahooNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        } else if type == .yandex {
            yahooNote.stringValue = "Enable IMAP in Yandex Mail → Settings → Email clients, and generate an App Password at id.yandex.com → Security → App passwords."
            yahooNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        } else if yahooOAuth {
            let brand = type == .aol ? "AOL" : "Yahoo"
            yahooNote.stringValue = "Sign In opens \(brand)’s sign-in in your browser. Choose your \(brand) account there and allow MailMateJ access to its mail."
            yahooNote.font = .systemFont(ofSize: NSFont.systemFontSize)
        } else if type == .aol {
            yahooNote.stringValue = "AOL Mail App Passwords are generated in AOL Account Info → Account Security → Generate app password."
            yahooNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        } else {
            yahooNote.stringValue = "Yahoo Mail App Passwords are generated in Yahoo Account Info → Account Security → Generate app password."
            yahooNote.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        }

        // Position rows according to the active account type.
        let userY: CGFloat = switch type {
        case .jmap, .gmail, .outlook: 182
        case .yahoo, .aol, .icloud, .yandex: 153
        case .imap: 211
        }
        let passwordY = userY + 29

        userLabel.frame.origin.y = userY + 1
        userField.frame.origin.y = userY
        sslCheckbox.frame.origin.y = userY + 1
        passwordLabel.frame.origin.y = passwordY + 1
        passwordField.frame.origin.y = passwordY
        yahooNote.frame.origin.y = yahooOAuth ? 155 : passwordY + 29

        let imapRowY: CGFloat
        if isPresetIMAP {
            let toggleY: CGFloat
            if !yahooNote.isHidden {
                let noteHeight = yahooNote.cell!.cellSize(
                    forBounds: NSRect(x: 0, y: 0, width: yahooNote.frame.width, height: 1000)).height
                yahooNote.frame.size.height = ceil(noteHeight)
                toggleY = ceil(yahooNote.frame.minY + noteHeight) + 8
            } else {
                toggleY = 154
            }
            customServerCheckbox.frame.origin.y = toggleY
            resetServerButton.frame.origin.y = toggleY - 1
            imapRowY = toggleY + 26
        } else {
            imapRowY = 153
        }
        let smtpRowY = imapRowY + 29

        imapLabel.frame.origin.y = imapRowY + 1
        imapServerField.frame.origin.y = imapRowY
        imapPortField.frame.origin.y = imapRowY
        positionPopup(imapSecurityPopup, alignedTo: imapLabel)

        smtpLabel.frame.origin.y = smtpRowY + 1
        smtpServerField.frame.origin.y = smtpRowY
        smtpPortField.frame.origin.y = smtpRowY
        positionPopup(smtpSecurityPopup, alignedTo: smtpLabel)

        if editing == nil { addButton.title = (type == .gmail || type == .outlook || yahooOAuth) ? "Sign In…" : "Add" }
        fitHeight()
        window?.recalculateKeyViewLoop()
    }

    /// Ends the window 12 pt below its last visible row.
    private func fitHeight() {
        guard let window else { return }
        let last: CGFloat
        switch accountType {
        case .jmap, .imap:
            last = passwordField.frame.maxY
        case .yahoo, .aol, .icloud, .yandex:
            if customServerCheckbox.state == .on {
                last = smtpServerField.frame.maxY
            } else {
                last = customServerCheckbox.frame.maxY
            }
        case .gmail, .outlook:
            if !gmailNote.isHidden {
                last = gmailNote.frame.minY + gmailNote.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: gmailNote.frame.width, height: 1000)).height
            } else {
                last = 125 + 21  // Account Type's row
            }
        }
        let height = (last + 12 + 32 + 12).rounded()  // the buttons, then MailMate's 12 pt margin
        guard let content = window.contentView, content.frame.height != height else { return }
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: content.frame.width, height: height)))
        frame.origin = NSPoint(x: window.frame.minX, y: window.frame.maxY - frame.height)  // the top stays put
        window.setFrame(frame, display: true, animate: window.isVisible)
    }

    private func setType(_ type: AccountType) {
        guard typePopup.indexOfSelectedItem != type.rawValue else { return }
        typePopup.selectItem(at: type.rawValue)
        prepareIMAPFieldsForSelectedType()
        applyType()
        updateAddButton()
    }

    @objc private func typeChosen(_ sender: NSPopUpButton) {
        typeChosen = true
        prepareIMAPFieldsForSelectedType()
        applyType()
        updateAddButton()
    }

    private func isValidOptionalPort(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || Int(trimmed).map { (1...65535).contains($0) } == true
    }

    private var hasValidIMAPServerFields: Bool {
        let server = !Self.cleanHost(imapServerField.stringValue).isEmpty
        return server && isValidOptionalPort(imapPortField.stringValue) && isValidOptionalPort(smtpPortField.stringValue)
    }

    private func updateAddButton() {
        if let preset = presetConfig(for: accountType), customServerCheckbox.state == .on {
            resetServerButton.isEnabled = imapConfig.map { !$0.hasSameEndpoints(as: preset) } ?? true
        }
        switch accountType {
        case .gmail, .outlook:
            addButton.isEnabled = !isAdding
        case .yahoo, .aol:
            let serversOK = customServerCheckbox.state == .off || hasValidIMAPServerFields
            if isYahooOAuth {
                addButton.isEnabled = serversOK && !isAdding
            } else {
                let user = !userName.isEmpty
                let password = editing != nil || !passwordField.stringValue.isEmpty
                addButton.isEnabled = serversOK && user && password && !isAdding
            }
        case .icloud, .yandex:
            let serversOK = customServerCheckbox.state == .off || hasValidIMAPServerFields
            let user = !userName.isEmpty
            let password = editing != nil || !passwordField.stringValue.isEmpty
            addButton.isEnabled = serversOK && user && password && !isAdding
        case .imap:
            let user = !userName.isEmpty
            let password = editing != nil || !passwordField.stringValue.isEmpty
            addButton.isEnabled = hasValidIMAPServerFields && user && password && !isAdding
        case .jmap:
            let server = !serverField.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
            let user = isFastmail || !userName.isEmpty
            let port = portCheckbox.state == .off || Int(portField.stringValue).map { (1...65535).contains($0) } == true
            let password = editing != nil || !passwordField.stringValue.isEmpty
            addButton.isEnabled = server && user && port && password && !isAdding
        }
    }

    /// The user name, or (left empty) the first email address, as servers usually expect it.
    private var userName: String {
        let typed = userField.stringValue.trimmingCharacters(in: .whitespaces)
        return typed.isEmpty ? emailAddresses.first ?? "" : typed
    }

    private var emailAddresses: [String] { AccountRecord.addresses(in: emailField.stringValue) }

    /// The formatted Email Address(es) string, preserving any display names typed.
    private var formattedEmailAddresses: String {
        AccountRecord.namedAddresses(in: emailField.stringValue).map { entry in
            guard let name = entry.name else { return entry.email }
            let quoted = name.contains(",") || name.contains(";") ? "\"\(name)\"" : name
            return "\(quoted) <\(entry.email)>"
        }.joined(separator: ", ")
    }

    /// The server's JMAP session URL: Fastmail's fixed one, else the server's `.well-known/jmap`,
    /// with the scheme from Require SSL and the port if one is set.
    private var sessionURL: URL? {
        if isFastmail { return URL(string: "https://api.fastmail.com/jmap/session") }
        let scheme = sslCheckbox.state == .on ? "https" : "http"
        var text = serverField.stringValue.trimmingCharacters(in: .whitespaces)
        if let range = text.range(of: "://") { text = String(text[range.upperBound...]) }
        guard var url = JMAPClient.sessionURL(from: scheme + "://" + text),
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        if portCheckbox.state == .on, let port = Int(portField.stringValue) { components.port = port }
        url = components.url ?? url
        return url
    }

    /// Builds an `IMAPAccountConfig` for Yahoo Mail, AOL Mail, iCloud Mail, or generic IMAP.
    private var imapConfig: IMAPAccountConfig? {
        if let preset = presetConfig(for: accountType), customServerCheckbox.state == .off {
            return preset
        }
        let rawHost = Self.cleanHost(imapServerField.stringValue)
        guard !rawHost.isEmpty else { return nil }
        let imapSecurity = selectedSecurity(in: imapSecurityPopup)
        let imapPort = Int(imapPortField.stringValue.trimmingCharacters(in: .whitespaces)) ?? imapSecurity.defaultIMAPPort
        let rawSMTP = Self.cleanHost(smtpServerField.stringValue)
        let smtpHost = rawSMTP.isEmpty ? rawHost : rawSMTP
        let smtpSecurity = selectedSecurity(in: smtpSecurityPopup)
        let smtpPort = Int(smtpPortField.stringValue.trimmingCharacters(in: .whitespaces)) ?? smtpSecurity.defaultSMTPPort
        return IMAPAccountConfig(
            imapHost: rawHost, imapPort: imapPort, imapSecurity: imapSecurity,
            smtpHost: smtpHost, smtpPort: smtpPort, smtpSecurity: smtpSecurity,
            provider: presetConfig(for: accountType)?.provider)
    }

    private static func cleanHost(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespaces)
        if let range = s.range(of: "://") { s = String(s[range.upperBound...]) }
        if let slash = s.firstIndex(of: "/") { s = String(s[..<slash]) }
        return s.trimmingCharacters(in: .whitespaces)
    }

    @objc private func add(_ sender: Any?) {
        switch accountType {
        case .gmail: return addGmail()
        case .outlook: return addOutlookOAuth()
        case .yahoo where isYahooOAuth, .aol where isYahooOAuth: return addYahooOAuth()
        case .yahoo, .aol, .icloud, .yandex, .imap: return addIMAP()
        case .jmap: break
        }
        guard let url = sessionURL else {
            return showError("That doesn’t look like a server address.")
        }
        let draft = AccountDraft(
            name: descriptionField.stringValue.trimmingCharacters(in: .whitespaces), sessionURL: url,
            username: isFastmail ? "" : userName, authKind: isFastmail ? .bearer : .basic,
            secret: passwordField.stringValue.trimmingCharacters(in: isFastmail ? .whitespacesAndNewlines : []),
            fullName: fullNameField.stringValue.trimmingCharacters(in: .whitespaces),
            emailAddresses: formattedEmailAddresses)
        isAdding = true
        progress.startAnimation(nil)
        updateAddButton()
        Task {
            defer {
                isAdding = false
                progress.stopAnimation(nil)
                updateAddButton()
            }
            do {
                let accountId: String
                if let editing {
                    try await model.updateAccount(editing, with: draft)
                    accountId = editing.id
                } else {
                    accountId = try await model.addAccount(draft).id
                }
                _ = await model.ensureIdentities(accountId: accountId)
                close()
            } catch {
                showError(AppModel.describe(error))
            }
        }
    }

    /// Adds (or saves) a Yahoo Mail or generic IMAP account, validating IMAP credentials first.
    private func addIMAP() {
        guard let config = imapConfig else {
            return showError("That doesn’t look like a server address.")
        }
        // Yahoo / AOL App Passwords are often copied with spaces; iCloud App-Specific Passwords keep hyphens.
        let rawSecret = passwordField.stringValue
        let secret =
            if config.isYahoo || config.isAOL { rawSecret.filter { !$0.isWhitespace } }
            else if config.isICloud || config.isYandex { rawSecret.trimmingCharacters(in: .whitespacesAndNewlines) }
            else { rawSecret }
        let draft = AccountDraft(
            name: descriptionField.stringValue.trimmingCharacters(in: .whitespaces),
            sessionURL: config.sessionURL,
            username: userName, authKind: .basic, secret: secret,
            fullName: fullNameField.stringValue.trimmingCharacters(in: .whitespaces),
            emailAddresses: formattedEmailAddresses.isEmpty && userName.contains("@") ? userName : formattedEmailAddresses)
        isAdding = true
        progress.startAnimation(nil)
        updateAddButton()
        Task {
            defer {
                isAdding = false
                progress.stopAnimation(nil)
                updateAddButton()
            }
            do {
                if let editing {
                    try await model.updateAccount(editing, with: draft)
                } else {
                    try await model.addIMAPAccount(draft)
                }
                close()
            } catch {
                showError(AppModel.describe(error))
            }
        }
    }

    /// Adds (or saves) a Yahoo or AOL Mail OAuth account: opens sign-in in the browser (`mailmatej://oauth/yahoo`).
    private func addYahooOAuth() {
        guard let config = imapConfig else {
            return showError("That doesn’t look like a server address.")
        }
        let draft = AccountDraft(
            name: descriptionField.stringValue.trimmingCharacters(in: .whitespaces),
            sessionURL: config.sessionURL, username: "", authKind: .bearer,
            secret: "", fullName: fullNameField.stringValue.trimmingCharacters(in: .whitespaces),
            emailAddresses: formattedEmailAddresses)
        isAdding = true
        progress.startAnimation(nil)
        updateAddButton()
        Task {
            defer {
                isAdding = false
                progress.stopAnimation(nil)
                updateAddButton()
            }
            do {
                if let editing {
                    try await model.updateAccount(editing, with: draft)
                } else {
                    try await model.addYahooOAuthAccount(draft, config: config, loginHint: emailAddresses.first)
                    NSApp.activate(ignoringOtherApps: true)
                }
                close()
            } catch YahooOAuthError.cancelled {
                NSApp.activate(ignoringOtherApps: true)
            } catch {
                NSApp.activate(ignoringOtherApps: true)
                showError(AppModel.describe(error))
            }
        }
    }

    /// Adds (or saves) an Outlook / Microsoft 365 OAuth account: opens Microsoft sign-in in the browser (`mailmatej://oauth/outlook`).
    private func addOutlookOAuth() {
        let draft = AccountDraft(
            name: descriptionField.stringValue.trimmingCharacters(in: .whitespaces),
            sessionURL: URL(string: "https://graph.microsoft.com/v1.0/me")!, username: "", authKind: .bearer,
            secret: "", fullName: fullNameField.stringValue.trimmingCharacters(in: .whitespaces),
            emailAddresses: formattedEmailAddresses)
        isAdding = true
        progress.startAnimation(nil)
        updateAddButton()
        Task {
            defer {
                isAdding = false
                progress.stopAnimation(nil)
                updateAddButton()
            }
            do {
                if let editing {
                    try await model.updateAccount(editing, with: draft)
                } else {
                    try await model.addOutlookOAuthAccount(draft, loginHint: emailAddresses.first)
                    NSApp.activate(ignoringOtherApps: true)
                }
                close()
            } catch OutlookOAuthError.cancelled {
                NSApp.activate(ignoringOtherApps: true)
            } catch {
                NSApp.activate(ignoringOtherApps: true)
                showError(AppModel.describe(error))
            }
        }
    }

    /// Adds (or saves) a Gmail account: the browser opens Google's sign-in for the first address typed.
    private func addGmail() {
        let draft = AccountDraft(
            name: descriptionField.stringValue.trimmingCharacters(in: .whitespaces),
            sessionURL: URL(string: "https://gmail.googleapis.com/gmail/v1/users/me")!, username: "", authKind: .bearer,
            secret: "", fullName: fullNameField.stringValue.trimmingCharacters(in: .whitespaces),
            emailAddresses: emailField.stringValue.trimmingCharacters(in: .whitespaces))
        isAdding = true
        progress.startAnimation(nil)
        updateAddButton()
        Task {
            defer {
                isAdding = false
                progress.stopAnimation(nil)
                updateAddButton()
            }
            do {
                if let editing {
                    try await model.updateAccount(editing, with: draft)
                } else {
                    try await model.addGmailAccount(draft, loginHint: emailAddresses.first)
                    NSApp.activate(ignoringOtherApps: true)  // back from the browser
                }
                close()
            } catch GoogleOAuthError.cancelled {
                NSApp.activate(ignoringOtherApps: true)
            } catch {
                NSApp.activate(ignoringOtherApps: true)
                showError(AppModel.describe(error))
            }
        }
    }

    @objc private func cancel(_ sender: Any?) { close() }

    private func showError(_ text: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = editing == nil ? "Couldn’t add the account." : "Couldn’t save the account."
        alert.informativeText = text
        alert.beginSheetModal(for: window, completionHandler: nil)
    }

    @objc private func showHelp(_ sender: NSButton) {
        let text = NSTextField(wrappingLabelWithString: """
            Description is the name shown in the sidebar (optional).
            Full Name is the sender name for your mail, where the server doesn’t set one.
            Email Address(es) are your addresses on this account, comma-separated; the first one is also \
            the user name if you leave User Name empty.

            Account Type follows the first email address: Gmail for gmail.com and Google Workspace, \
            Yahoo Mail for yahoo.com, ymail.com, rocketmail.com and myyahoo.com, AOL Mail for aol.com, \
            aim.com and verizon.net, Outlook for outlook.com, hotmail.com, live.com, msn.com and Microsoft 365, \
            iCloud Mail for icloud.com, me.com, mac.com and iCloud+ domains, Yandex Mail for yandex.*, \
            ya.ru, narod.ru and Yandex 360 domains, and JMAP for Fastmail and \
            domains with a JMAP record. You can also choose it, including generic IMAP with explicit \
            SSL/TLS, STARTTLS, or unencrypted security per server.

            JMAP Server is the server’s host name, e.g. mail.example.com. For Fastmail, enter fastmail.com \
            and an API token (Settings → Privacy & Security → API tokens) as the password.

            For iCloud Mail, generate an App-Specific Password at account.apple.com → Sign-In and Security. \
            For Yandex Mail, turn on IMAP in Settings → Email clients and generate an App Password at \
            id.yandex.com → Security → App passwords. For Yahoo or AOL Mail, use Sign In or an App Password \
            from Account Info → Account Security. Check Custom Server Settings on Yahoo, AOL, iCloud, or \
            Yandex to override their IMAP/SMTP host, port, or security. For Outlook / Microsoft 365, use \
            Sign In in your browser.
            """)
        text.preferredMaxLayoutWidth = 320
        let controller = NSViewController()
        let container = NSView()
        text.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(text)
        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            text.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            text.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            text.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            text.widthAnchor.constraint(equalToConstant: 320),
        ])
        controller.view = container
        let popover = NSPopover()
        popover.contentViewController = controller
        popover.behavior = .transient
        popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .maxY)
    }
}

/// A view whose y runs top-down, so frames read like the measurements.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}
