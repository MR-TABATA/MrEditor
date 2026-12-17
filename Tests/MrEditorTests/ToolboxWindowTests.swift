import AppKit
import XCTest
@testable import MrEditorCore

final class ToolboxWindowTests: XCTestCase {

    private func buttons(in view: NSView) -> [NSButton] {
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap(buttons(in:))
    }

    /// 押したボタンの操作だけが、1 回呼ばれる（分類をまたいで番号がずれない）。
    func testEachButtonRunsItsOwnAction() throws {
        var calls: [String] = []
        func item(_ name: String) -> ToolboxWindowController.Item {
            .init(title: name) { calls.append(name) }
        }
        let toolbox = ToolboxWindowController(sections: [
            .init(title: "A", items: [item("one"), item("two")]),
            .init(title: "B", items: [item("three")]),
        ])
        let found = buttons(in: try XCTUnwrap(toolbox.window?.contentView))
            .filter { ["one", "two", "three"].contains($0.title) }
        XCTAssertEqual(found.count, 3)
        for button in found {
            calls = []
            button.performClick(nil)
            XCTAssertEqual(calls, [button.title])
        }
    }
}
