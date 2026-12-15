import AppKit
import DotCore
import XCTest
@testable import Dot

/// The chip row reads its widths on every body evaluation; the widths are
/// measured once per title and must equal a fresh measurement.
@MainActor
final class RewriteChipMetricsCacheTests: XCTestCase {
    override func setUp() {
        super.setUp()
        XCTAssertTrue(FontFixture.register(), "Satoshi must be registered so the widths are the drawn ones")
    }

    /// Twenty titles a person could give their own styles: Latin, accented,
    /// non-Latin scripts, right-to-left, combining marks and emoji.
    static let customTitles: [String] = [
        "Formal",
        "Make it shorter",
        "Résumé tone",
        "Straße",
        "日本語で",
        "简体中文",
        "한국어",
        "Русский",
        "Ελληνικά",
        "العربية",
        "עברית",
        "हिन्दी",
        "ภาษาไทย",
        "e\u{0301}le\u{0300}ve",
        "Launch \u{1F680}",
        "\u{1F44D}\u{1F3FD} Friendly",
        "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467} Family",
        "\u{1F1EF}\u{1F1F5} Flag",
        "A very long custom style title that runs past the row",
        " ",
    ]

    static var allTitles: [String] {
        ["Original"] + RewriteStyle.builtIns.map(\.title) + customTitles
    }

    func testTheRememberedWidthEqualsAFreshMeasurementForEveryTitle() {
        XCTAssertEqual(Self.customTitles.count, 20)
        for title in Self.allTitles {
            let remembered = RewriteChipMetrics.chipWidth(title)
            let again = RewriteChipMetrics.chipWidth(title)
            let fresh = RewriteChipMetrics.measuredChipWidth(title)
            XCTAssertEqual(remembered, fresh, "the remembered width of \"\(title)\" is not the measured one")
            XCTAssertEqual(again, fresh, "the second read of \"\(title)\" is not the measured one")
        }
    }

    func testASecondReadMeasuresNothing() {
        let unique = "Style \(UUID().uuidString)"
        let titles = Self.allTitles + [unique]
        for title in titles {
            _ = RewriteChipMetrics.chipWidth(title)
        }
        let before = RewriteChipMetrics.debugMeasurements
        for title in titles {
            _ = RewriteChipMetrics.chipWidth(title)
        }
        _ = RewriteChipMetrics.rowWidth(titles)
        XCTAssertEqual(RewriteChipMetrics.debugMeasurements, before, "a remembered title was measured again")

        let fresh = "Style \(UUID().uuidString)"
        _ = RewriteChipMetrics.chipWidth(fresh)
        XCTAssertEqual(RewriteChipMetrics.debugMeasurements, before + 1, "a new title was not measured exactly once")
    }

    func testTheMemoryHoldsAtMostItsLimit() {
        for index in 0 ..< RewriteChipMetrics.cacheLimit * 2 {
            _ = RewriteChipMetrics.chipWidth("Bound \(index)")
            XCTAssertLessThanOrEqual(RewriteChipMetrics.cachedTitleCount, RewriteChipMetrics.cacheLimit)
        }
        XCTAssertEqual(RewriteChipMetrics.cacheLimit, 256)
        let title = "Bound 3"
        XCTAssertEqual(RewriteChipMetrics.chipWidth(title), RewriteChipMetrics.measuredChipWidth(title))
    }
}
