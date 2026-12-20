@testable import ChatOSApp
import XCTest

final class DeliveryFileLinksTests: XCTestCase {
    func testOnlyProjectFileCandidatesAreLinked() {
        let links = DeliveryFileLinks.paths([
            "输出 `docs/guide.md`，数据.csv  docs/guide.md", "../outside.txt %2e%2e/out.txt",
            "https://example.com/file.md file:///tmp/file.pdf //server/doc.csv 1.23"
        ])
        XCTAssertEqual(links, ["docs/guide.md", "数据.csv"])
    }
}
