import Foundation
import XCTest
import KioskCore

final class PrivacyInfoTests: XCTestCase {
    func testPrivacyManifestResourceExistsInKioskCoreResources() {
        let rootURL = KioskCoreResources.bundle.url(forResource: "PrivacyInfo", withExtension: "xcprivacy")
        XCTAssertNotNil(rootURL, "Expected PrivacyInfo.xcprivacy at the top-level bundle root")

        let url = KioskCoreResources.privacyManifestURL
        XCTAssertNotNil(url, "Expected PrivacyInfo.xcprivacy resource URL to resolve")
        XCTAssertEqual(url, rootURL)
        if let url {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            XCTAssertEqual(url.lastPathComponent, "PrivacyInfo.xcprivacy")
        }
    }

    func testPrivacyManifestXMLPlistDeclaresZeroTrackingAndNoCollectedData() throws {
        let url = try XCTUnwrap(KioskCoreResources.privacyManifestURL)
        let data = try Data(contentsOf: url)

        var format = PropertyListSerialization.PropertyListFormat.binary
        let rawPlist = try PropertyListSerialization.propertyList(from: data, options: [], format: &format)
        XCTAssertEqual(format, .xml)

        let dict = try XCTUnwrap(rawPlist as? [String: Any])
        XCTAssertEqual(dict["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual((dict["NSPrivacyTrackingDomains"] as? [String])?.count, 0)
        XCTAssertEqual((dict["NSPrivacyCollectedDataTypes"] as? [Any])?.count, 0)
    }

    func testPrivacyManifestDeclaresSystemBootTime35F9_1AndUserDefaultsCA92_1() throws {
        let url = try XCTUnwrap(KioskCoreResources.privacyManifestURL)
        let data = try Data(contentsOf: url)
        let rawPlist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        let dict = try XCTUnwrap(rawPlist as? [String: Any])
        let apiTypes = try XCTUnwrap(dict["NSPrivacyAccessedAPITypes"] as? [[String: Any]])

        var reasonsByCategory: [String: [String]] = [:]
        for entry in apiTypes {
            if let category = entry["NSPrivacyAccessedAPIType"] as? String,
               let reasons = entry["NSPrivacyAccessedAPITypeReasons"] as? [String]
            {
                reasonsByCategory[category] = reasons
            }
        }

        XCTAssertEqual(
            reasonsByCategory,
            [
                "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"],
                "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
            ]
        )
    }
}
