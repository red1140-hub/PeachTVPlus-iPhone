import XCTest
@testable import PeachTVPlus

final class BugfixBatchTests: XCTestCase {
    func testGuideGridOnlyWithEpgSource() {
        XCTAssertTrue(LiveViewModel.showsGuideGrid(isM3uActive: false))
        XCTAssertFalse(LiveViewModel.showsGuideGrid(isM3uActive: true))
    }

    func testChangelogVersionCompareIsNumeric() {
        XCTAssertEqual(Changelog.compare("1.9", "1.13"), -1)
        XCTAssertEqual(Changelog.compare("1.24", "1.24.0"), 0)
        XCTAssertEqual(Changelog.compare("2.0", "1.99"), 1)
    }

    func testChangelogSortedDescendingUniqueAndCurrentIsMax() {
        let versions = Changelog.sortedEntries.map(\.version)
        XCTAssertEqual(Set(versions).count, versions.count, "versions dupliquées")
        for (a, b) in zip(versions, versions.dropFirst()) {
            XCTAssertEqual(Changelog.compare(a, b), 1)
        }
        XCTAssertEqual(Changelog.currentVersion, versions.first)
        XCTAssertTrue(Changelog.entries.allSatisfy { !$0.lines.isEmpty })
    }

    func testSearchCancelVisibility() {
        XCTAssertFalse(SearchViewModel.showsCancel(focused: false, query: ""))
        XCTAssertTrue(SearchViewModel.showsCancel(focused: true, query: ""))
        XCTAssertTrue(SearchViewModel.showsCancel(focused: false, query: "abc"))
    }
}
