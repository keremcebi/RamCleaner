import XCTest
@testable import RamCleanerCore

final class LargeProcessHintTests: XCTestCase {
    func testVSCodeHelpersPointToTheirOwnRemedy() {
        XCTAssertEqual(LargeProcessHint.hint(category: .vscode, name: "Code Helper (Renderer)"),
                       "One VS Code window. Close windows you aren't using.")
        XCTAssertTrue(LargeProcessHint.hint(category: .vscode, name: "Code Helper (Plugin)")!.contains("Restart Extension Host"))
        XCTAssertNotNil(LargeProcessHint.hint(category: .vscode, name: "Code Helper (GPU)"))
        XCTAssertNil(LargeProcessHint.hint(category: .vscode, name: "Code Helper"))
    }

    func testChromeRendererPointsToTaskManager() {
        XCTAssertTrue(LargeProcessHint.hint(category: .chrome, name: "Google Chrome Helper (Renderer)")!.contains("Task Manager"))
    }

    func testUnrecognizedProcessesGetNoHint() {
        XCTAssertNil(LargeProcessHint.hint(category: .other, name: "Code Helper (Renderer)"))
        XCTAssertNil(LargeProcessHint.hint(category: .safari, name: "Safari"))
    }
}
