import XCTest
@testable import Yap

final class DeleteSelectedVoiceTests: XCTestCase {
    private func voice(_ id: String, cloned: Bool = false) -> VoiceInfo {
        VoiceInfo(id: id, lang: "en", lang_label: "English", gender: "f",
                  section: cloned ? "✨ Cloned" : "Pocket Voices",
                  needs_cloning: cloned ? true : nil)
    }

    /// Deleting the selected cloned voice must not leave its dead id selected:
    /// the selection moves to the catalog default (Eve), never back to the clone.
    func testDeletingSelectedCloneMovesSelectionToCatalogDefault() {
        let voices = [voice("eve"), voice("marius"), voice("my-clone", cloned: true)]
        let after = AppState.selection(afterDeleting: "my-clone", current: "my-clone", voices: voices)
        XCTAssertEqual(after, "eve")
    }

    /// Deleting a voice that is not selected leaves the selection alone.
    func testDeletingUnselectedVoiceKeepsSelection() {
        let voices = [voice("eve"), voice("my-clone", cloned: true)]
        XCTAssertEqual(AppState.selection(afterDeleting: "my-clone", current: "eve", voices: voices), "eve")
    }

    /// With nothing left to fall back to, the selection is cleared rather than
    /// kept pointing at the deleted file.
    func testDeletingLastVoiceClearsSelection() {
        let voices = [voice("my-clone", cloned: true)]
        XCTAssertEqual(AppState.selection(afterDeleting: "my-clone", current: "my-clone", voices: voices), "")
    }
}
