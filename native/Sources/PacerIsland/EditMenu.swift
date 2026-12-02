import AppKit
import PacerCore

/// The standard Edit menu. Its items carry the shortcuts every text field
/// relies on; the actions reach the first responder, so a field without text
/// to cut simply shows the item disabled.
@MainActor
enum EditMenu {
    static let undoTitle = "common.menu.undo", redoTitle = "common.menu.redo", cutTitle = "common.menu.cut",
                copyTitle = "common.menu.copy", pasteTitle = "common.menu.paste", selectAllTitle = "common.menu.select_all"

    /// `undo:` and `redo:` are answered by the responder chain, not declared on a class Swift can see.
    static let undoAction = NSSelectorFromString("undo:"), redoAction = NSSelectorFromString("redo:")

    static func item() -> NSMenuItem {
        let item = NSMenuItem(title: L10n.text("common.edit_menu"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: L10n.text("common.edit_menu"))
        menu.addItem(entry(undoTitle, undoAction, "z", .command))
        menu.addItem(entry(redoTitle, redoAction, "z", [.command, .shift]))
        menu.addItem(.separator())
        menu.addItem(entry(cutTitle, #selector(NSTextView.cut(_:)), "x", .command))
        menu.addItem(entry(copyTitle, #selector(NSTextView.copy(_:)), "c", .command))
        menu.addItem(entry(pasteTitle, #selector(NSTextView.paste(_:)), "v", .command))
        menu.addItem(.separator())
        menu.addItem(entry(selectAllTitle, #selector(NSResponder.selectAll(_:)), "a", .command))
        item.submenu = menu
        return item
    }

    private static func entry(_ title: String, _ action: Selector, _ key: String, _ modifiers: NSEvent.ModifierFlags) -> NSMenuItem {
        let item = NSMenuItem(title: L10n.text(title), action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        return item
    }
}
