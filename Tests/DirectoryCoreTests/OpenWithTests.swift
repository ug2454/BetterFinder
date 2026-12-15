import XCTest
@testable import DirectoryCore

final class OpenWithTests: XCTestCase {
    func testDefaultAppIsFirstAndRemainingAppsAreAlphabetical() {
        let quickTime = URL(fileURLWithPath: "/System/Applications/QuickTime Player.app")
        let vlc = URL(fileURLWithPath: "/Applications/VLC.app")
        let iina = URL(fileURLWithPath: "/Applications/IINA.app")
        let duplicateVLC = URL(fileURLWithPath: "/Applications/../Applications/VLC.app")

        let apps = OpenWith.orderedApps(
            candidatesByFile: [[vlc, quickTime, iina, duplicateVLC]],
            defaultAppByFile: [quickTime]
        )

        XCTAssertEqual(apps.map(\.displayTitle), [
            "QuickTime Player (default)",
            "IINA",
            "VLC"
        ])
        XCTAssertEqual(apps.map(\.isDefault), [true, false, false])
    }

    func testMultiFileSelectionUsesCommonAppsAndSharedDefaultOnlyWhenMatching() {
        let quickTime = URL(fileURLWithPath: "/System/Applications/QuickTime Player.app")
        let vlc = URL(fileURLWithPath: "/Applications/VLC.app")
        let preview = URL(fileURLWithPath: "/System/Applications/Preview.app")

        // Different defaults: neither should be marked (default), only common apps remain.
        let mixed = OpenWith.orderedApps(
            candidatesByFile: [[quickTime, vlc], [preview, vlc]],
            defaultAppByFile: [quickTime, preview]
        )
        XCTAssertEqual(mixed.map(\.displayTitle), ["VLC"])
        XCTAssertEqual(mixed.map(\.isDefault), [false])

        // Same default across all selected files: marked (default) and placed first.
        let shared = OpenWith.orderedApps(
            candidatesByFile: [[vlc, quickTime], [quickTime, vlc, preview]],
            defaultAppByFile: [vlc, vlc]
        )
        XCTAssertEqual(shared.map(\.displayTitle), ["VLC (default)", "QuickTime Player"])
        XCTAssertEqual(shared.map(\.isDefault), [true, false])
    }

    func testDuplicateAppNamesAreDisambiguatedByVersionOrFolder() {
        let vlcNew = URL(fileURLWithPath: "/Applications/VLC.app")
        let vlcOld = URL(fileURLWithPath: "/Users/test/Applications/VLC.app")

        let withVersions = OpenWith.orderedApps(
            candidatesByFile: [[vlcOld, vlcNew]],
            defaultAppByFile: [vlcNew],
            versionForApp: { $0 == vlcNew ? "3.0.21" : "3.0.18" }
        )
        XCTAssertEqual(withVersions.map(\.displayTitle), [
            "VLC (3.0.21) (default)",
            "VLC (3.0.18)"
        ])

        let withoutVersions = OpenWith.orderedApps(
            candidatesByFile: [[vlcOld, vlcNew]],
            defaultAppByFile: [nil],
            versionForApp: { _ in nil }
        )
        XCTAssertEqual(withoutVersions.map(\.displayTitle), [
            "VLC (Applications)",
            "VLC (Applications)"
        ])
    }

    func testEmptySelectionReturnsEmptyList() {
        XCTAssertTrue(OpenWith.orderedApps(candidatesByFile: [], defaultAppByFile: []).isEmpty)
    }
}
