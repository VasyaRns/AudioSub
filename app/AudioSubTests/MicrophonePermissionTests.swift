import XCTest
@testable import AudioSub

final class MicrophonePermissionTests: XCTestCase {
    func testShowingCaptionsDoesNotRequestMicrophone() {
        XCTAssertFalse(
            MicrophonePermission.shouldRequest(
                showingCaptions: true,
                startingRecord: false,
                microphoneEnabled: true))
        XCTAssertTrue(
            MicrophonePermission.shouldRequest(
                showingCaptions: false,
                startingRecord: true,
                microphoneEnabled: true))
        XCTAssertFalse(
            MicrophonePermission.shouldRequest(
                showingCaptions: false,
                startingRecord: true,
                microphoneEnabled: false))
    }
}
