import XCTest
@testable import MPCutApp
import MPCutCore

final class AboutVersionTests: XCTestCase {
    func testABundleShowsItsBuildNumberAfterTheVersion() {
        XCTAssertEqual(AboutMPCut.versionLine(info: ["CFBundleVersion": "42"]), "Version \(MPCutRelease.version) (42)")
    }

    func testABuildWithoutABundleNumberSaysItIsADevelopmentBuild() {
        let development = "Version \(MPCutRelease.version) (development build)"
        XCTAssertEqual(AboutMPCut.versionLine(info: nil), development)
        XCTAssertEqual(AboutMPCut.versionLine(info: [:]), development)
        XCTAssertEqual(AboutMPCut.versionLine(info: ["CFBundleVersion": ""]), development)
        // An old bundle stamped the release itself as its build version.
        XCTAssertEqual(AboutMPCut.versionLine(info: ["CFBundleVersion": MPCutRelease.version]), development)
    }
}
