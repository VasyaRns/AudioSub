import XCTest
@testable import AudioSub

final class CaptionDecodeTests: XCTestCase {
    func testMissingSourceIsSysAndMicQueryIsPreserved() throws {
        let missing = try JSONDecoder().decode(
            Subtitle.self,
            from: Data(#"{"id":1,"start":0.1,"end":0.2,"text":"привет","partial":true}"#.utf8)
        )
        XCTAssertEqual(missing.source, .sys)
        XCTAssertEqual(missing.text, "привет")
        let mic = try JSONDecoder().decode(
            Subtitle.self,
            from: Data(#"{"id":1,"start":0.1,"end":0.2,"text":"да","source":"mic"}"#.utf8)
        )
        XCTAssertEqual(mic.source, .mic)
        XCTAssertFalse(mic.partial)
        let unknown = try JSONDecoder().decode(
            Subtitle.self,
            from: Data(#"{"id":1,"start":0.1,"end":0.2,"text":"да","source":"other"}"#.utf8)
        )
        XCTAssertEqual(unknown.source, .sys)
    }
}
