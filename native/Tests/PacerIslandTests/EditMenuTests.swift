import AppKit
import XCTest
import PacerCore
@testable import PacerIsland

@MainActor
final class EditMenuTests: XCTestCase {
    func testTheEditMenuCarriesTheShortcutsAndTheyReachAFocusedField() throws {
        let item = EditMenu.item()
        XCTAssertEqual(item.title, L10n.text("common.edit_menu"))
        let entries = try XCTUnwrap(item.submenu?.items.filter { !$0.isSeparatorItem })
        XCTAssertEqual(entries.map(\.title), [EditMenu.undoTitle, EditMenu.redoTitle, EditMenu.cutTitle, EditMenu.copyTitle,
                                              EditMenu.pasteTitle, EditMenu.selectAllTitle].map { L10n.text($0) })
        XCTAssertEqual(entries.map(\.action), [EditMenu.undoAction, EditMenu.redoAction, #selector(NSTextView.cut(_:)),
                                               #selector(NSTextView.copy(_:)), #selector(NSTextView.paste(_:)), #selector(NSResponder.selectAll(_:))])
        XCTAssertEqual(entries.map(\.keyEquivalent), ["z", "z", "x", "c", "v", "a"])
        XCTAssertEqual(entries.map(\.keyEquivalentModifierMask), [.command, [.command, .shift], .command, .command, .command, .command])
        XCTAssertTrue(entries.allSatisfy { $0.target == nil }, "Each action goes to whatever has focus")

        // A test host cannot make a window key, so each action is sent the way NSMenu sends a
        // matched item's: NSApp.sendAction with the item as sender, here to the field's editor.
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 200, height: 60), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        window.contentView = field
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        func perform(_ title: String) throws -> Bool {
            let item = try XCTUnwrap(entries.first { $0.title == L10n.text(title) })
            return NSApp.sendAction(try XCTUnwrap(item.action), to: editor, from: item)
        }
        let pasteboard = NSPasteboard.general
        addTeardownBlock { pasteboard.clearContents() }
        pasteboard.clearContents()
        pasteboard.setString("pasted relay address", forType: .string)
        XCTAssertTrue(try perform(EditMenu.pasteTitle))
        XCTAssertEqual(editor.string, "pasted relay address")
        XCTAssertTrue(try perform(EditMenu.selectAllTitle))
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 0, length: editor.string.utf16.count))
        pasteboard.clearContents(); pasteboard.setString("", forType: .string)
        XCTAssertTrue(try perform(EditMenu.copyTitle))
        XCTAssertEqual(pasteboard.string(forType: .string), "pasted relay address")
        pasteboard.clearContents()
        XCTAssertTrue(try perform(EditMenu.cutTitle))
        XCTAssertEqual(editor.string, "", "Cut removes the selection")
        XCTAssertEqual(pasteboard.string(forType: .string), "pasted relay address", "And puts it on the pasteboard")
        XCTAssertTrue(try perform(EditMenu.pasteTitle))
        XCTAssertEqual(editor.string, "pasted relay address", "Which comes back with the next paste")
        window.close()
    }
}
