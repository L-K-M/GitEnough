// Settings is SwiftUI, so only the Xcode project compiles these tests.
#if canImport(AppKit) && !SWIFT_PACKAGE
import AppKit
import SwiftUI
import XCTest
@testable import GitEnough

/// What Save in the AI settings does to the stored key, with the real controls and a
/// Keychain that is only pretended.
@MainActor
final class AISettingsViewTests: XCTestCase {

    private var savedKeys: [String] = []
    private var window: NSWindow!
    private let suite = "GitEnough.AISettingsViewTests"

    override func setUp() async throws {
        savedKeys = []
    }

    override func tearDown() async throws {
        window?.close()
        window = nil
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    func testAKeyThatCouldNotBeReadIsLeftAlone() throws {
        try open(.unavailable)
        try pressReturn()
        XCTAssertEqual(savedKeys, [])
    }

    func testANewKeyIsSavedAlsoWhenTheOldOneCouldNotBeRead() throws {
        try open(.unavailable)
        try type("sk-new")
        try pressReturn()
        XCTAssertEqual(savedKeys, ["sk-new"])
    }

    func testClearingTheFieldRemovesTheKey() throws {
        try open(.found("sk-old"))
        try type("")
        try pressReturn()
        XCTAssertEqual(savedKeys, [""])
    }

    // MARK: -

    private func open(_ storedKey: SecretLookup) throws {
        let view = AISettingsView(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)),
                                  storedKey: storedKey,
                                  saveAPIKey: { [unowned self] in savedKeys.append($0) })
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 600),
                          styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.layoutIfNeeded()
        settle()
    }

    /// Replaces the text of the key field.
    private func type(_ text: String) throws {
        let field = try XCTUnwrap(keyField(in: window.contentView!))
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        settle()
    }

    /// Save is the default button.
    private func pressReturn() throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        XCTAssertTrue(window.performKeyEquivalent(with: event), "Return has to press Save")
        settle()
    }

    private func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    private func keyField(in view: NSView) -> NSSecureTextField? {
        if let field = view as? NSSecureTextField { return field }
        for subview in view.subviews {
            if let field = keyField(in: subview) { return field }
        }
        return nil
    }
}
#endif
