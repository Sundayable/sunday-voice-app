import XCTest
@testable import Sunday_Voice

final class LoginItemPolicyTests: XCTestCase {
    func testDebugAndTestBuildsNeverUseProductionBundleIdentifier() {
        let id = Bundle.main.bundleIdentifier ?? ""
        XCTAssertFalse(id.isEmpty)
        XCTAssertNotEqual(
            id,
            "ca.sundayable.sunday-voice",
            "Debug/test builds must never share the production bundle ID"
        )
        XCTAssertTrue(
            id.hasSuffix(".dev") || id.hasSuffix("-qa") || id.hasSuffix(".tests"),
            "Unexpected Debug/test bundle ID: \(id)"
        )
    }

    func testOnlyProductionAppInApplicationsIsEligibleForLoginItem() {
        XCTAssertTrue(
            LoginItemPolicy.isEligible(
                bundleID: "ca.sundayable.sunday-voice",
                bundlePath: "/Applications/Sunday Voice.app",
                isDebugBuild: false,
                environment: [:],
                arguments: ["/Applications/Sunday Voice.app/Contents/MacOS/Sunday Voice"]
            )
        )

        // Debug builds are ALWAYS rejected even if copied into /Applications.
        XCTAssertFalse(
            LoginItemPolicy.isEligible(
                bundleID: "ca.sundayable.sunday-voice",
                bundlePath: "/Applications/Sunday Voice.app",
                isDebugBuild: true,
                environment: [:],
                arguments: []
            )
        )

        // Non-/Applications paths (worktrees, DerivedData, build/dist, ~/Applications, /tmp) are ALWAYS rejected.
        for badPath in [
            "/Users/dan/Desktop/Claude Code/sundayable/.worktrees/sunday-voice-lang-stripe-0320/build/app-tests-0320/Build/Products/Debug/Sunday Voice.app",
            "/Users/dan/Library/Developer/Xcode/DerivedData/SundayVoice-abc/Build/Products/Release/Sunday Voice.app",
            "/Users/dan/Applications/Sunday Voice.app",
            "/private/tmp/sv-qa-0323/Sunday Voice.app",
        ] {
            XCTAssertFalse(
                LoginItemPolicy.isEligible(
                    bundleID: "ca.sundayable.sunday-voice",
                    bundlePath: badPath,
                    isDebugBuild: false,
                    environment: [:],
                    arguments: []
                ),
                "Path must not be eligible: \(badPath)"
            )
        }

        // Dev/QA/test bundle IDs are ALWAYS rejected even in Release under /Applications.
        for badID in [
            "ca.sundayable.sunday-voice.dev",
            "ca.sundayable.sunday-voice.testrun",
            "ca.sundayable.sunday-voice-qa",
            "ca.sundayable.sunday-voice-qa2",
            "ca.sundayable.sunday-voice-audit-b516a8c",
        ] {
            XCTAssertFalse(
                LoginItemPolicy.isEligible(
                    bundleID: badID,
                    bundlePath: "/Applications/Sunday Voice.app",
                    isDebugBuild: false,
                    environment: [:],
                    arguments: []
                ),
                "Bundle ID must not be eligible: \(badID)"
            )
        }

        // XCTest / diagnostic / gallery launches are ALWAYS rejected.
        XCTAssertFalse(
            LoginItemPolicy.isEligible(
                bundleID: "ca.sundayable.sunday-voice",
                bundlePath: "/Applications/Sunday Voice.app",
                isDebugBuild: false,
                environment: ["XCTestConfigurationFilePath": "/tmp/foo.xctestconfiguration"],
                arguments: []
            )
        )
        XCTAssertFalse(
            LoginItemPolicy.isEligible(
                bundleID: "ca.sundayable.sunday-voice",
                bundlePath: "/Applications/Sunday Voice.app",
                isDebugBuild: false,
                environment: [:],
                arguments: ["Sunday Voice", "--tryit-check"]
            )
        )
    }
}
