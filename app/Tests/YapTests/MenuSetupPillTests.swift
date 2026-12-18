import XCTest
@testable import Yap

@MainActor
final class MenuSetupPillTests: XCTestCase {
    /// Pocket installed and Kokoro deleted on purpose: Yap can speak, so the
    /// menu must show the real status pill, not "Set up".
    func testPocketInstalledWithoutKokoroHidesSetupPill() {
        XCTAssertFalse(MenuContent.showsSetupPill(modelsPresent: false,
                                                  hdInstalled: true,
                                                  preparing: false))
    }

    func testNoEngineInstalledShowsSetupPill() {
        XCTAssertTrue(MenuContent.showsSetupPill(modelsPresent: false,
                                                 hdInstalled: false,
                                                 preparing: false))
    }

    func testKokoroInstalledHidesSetupPill() {
        XCTAssertFalse(MenuContent.showsSetupPill(modelsPresent: true,
                                                  hdInstalled: false,
                                                  preparing: false))
    }

    func testPreparingHidesSetupPill() {
        XCTAssertFalse(MenuContent.showsSetupPill(modelsPresent: false,
                                                  hdInstalled: false,
                                                  preparing: true))
    }
}
