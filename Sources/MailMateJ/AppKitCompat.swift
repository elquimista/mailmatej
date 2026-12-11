import AppKit

extension NSMenuItem {
    /// macOS 12-compatible menu section header (uses native `NSMenuItem.sectionHeader(title:)` on macOS 14+).
    @MainActor
    static func mmjSectionHeader(title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) {
            return .sectionHeader(title: title)
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        item.attributedTitle = NSAttributedString(
            string: title,
            attributes: [
                .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
        return item
    }
}
