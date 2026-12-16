import XCTest
@testable import AudioSub

final class StreamThresholdTests: XCTestCase {
    /// Пороги клиента не «улучшаются»: 30 мс, очередь около 3 с, ping 5 с и таймаут 10 с.
    func testClientKeepsCurrentFrameQueueAndPing() {
        XCTAssertEqual(SubtitleSocket.frameBytes, 960)
        XCTAssertEqual(SubtitleSocket.queuedFrames, 100)
        XCTAssertEqual(SubtitleSocket.pingInterval, 5_000_000_000)
        XCTAssertEqual(SubtitleSocket.pingTimeout, 10)
    }
}
