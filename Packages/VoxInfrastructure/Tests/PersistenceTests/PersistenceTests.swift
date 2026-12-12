import XCTest
import PlatformAdapters

final class PersistenceTests: XCTestCase {
    func testPlaceholder() {
        XCTAssertTrue(true)
    }

    func testMuteRestorationNeverOverridesUserOrDeviceChanges() {
        XCTAssertTrue(SystemAudioMuteRestorePolicy.shouldRestore(
            wasMuted: false, currentMute: true, userChangedMute: false, deviceAvailable: true
        ))
        XCTAssertFalse(SystemAudioMuteRestorePolicy.shouldRestore(
            wasMuted: true, currentMute: true, userChangedMute: false, deviceAvailable: true
        ))
        XCTAssertFalse(SystemAudioMuteRestorePolicy.shouldRestore(
            wasMuted: false, currentMute: false, userChangedMute: true, deviceAvailable: true
        ))
        XCTAssertFalse(SystemAudioMuteRestorePolicy.shouldRestore(
            wasMuted: false, currentMute: nil, userChangedMute: false, deviceAvailable: false
        ))
    }
}
