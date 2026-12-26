import Foundation
import Testing

/// Apple can refuse an upload whose privacy manifest is missing from the app or leaves out an API that needs a reason.
struct PrivacyManifestTests {
    private struct Manifest: Decodable {
        struct Use: Decodable {
            let NSPrivacyAccessedAPIType: String
            let NSPrivacyAccessedAPITypeReasons: [String]
        }
        let NSPrivacyAccessedAPITypes: [Use]
    }

    @Test func theAppCarriesItsReasons() throws {
        let file = try #require(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let uses = try PropertyListDecoder().decode(Manifest.self, from: Data(contentsOf: file)).NSPrivacyAccessedAPITypes
        #expect(Dictionary(uniqueKeysWithValues: uses.map { ($0.NSPrivacyAccessedAPIType, $0.NSPrivacyAccessedAPITypeReasons) }) == [
            "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
            "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"],
            "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"],
            "NSPrivacyAccessedAPICategoryDiskSpace": ["E174.1"],
        ])
    }
}
