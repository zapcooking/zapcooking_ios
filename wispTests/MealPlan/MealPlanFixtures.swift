import CryptoKit
import Foundation
import Testing
@testable import wisp

/// Web's cross-platform fixtures, copied byte for byte from zapcooking/frontend
/// `src/test/fixtures/`. Don't edit them here: the contract lists their sha256.
enum MealPlanFixtures {

    private final class Probe {}

    static func data(_ name: String) throws -> Data {
        let bundle = Bundle(for: Probe.self)
        let url = bundle.url(forResource: name, withExtension: "json", subdirectory: "mealplan")
            ?? bundle.url(forResource: name, withExtension: "json")
        return try Data(contentsOf: #require(url, "\(name).json isn't in the test bundle"))
    }

    static func load(_ name: String) throws -> MealPlanJSON {
        try JSONDecoder().decode(MealPlanJSON.self, from: data(name))
    }
}

/// Short test-only readers for fixture JSON.
extension MealPlanJSON {
    subscript(_ key: String) -> MealPlanJSON? { objectValue?[key] }
    var items: [MealPlanJSON] {
        if case .array(let items) = self { return items }
        return []
    }
    var flag: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }
}

struct MealPlanFixtureChecksumTests {
    /// From web `docs/mealplan-contract.md`. A mismatch means the copy drifted.
    @Test(arguments: [
        ("week.vectors", "de5c75e648548f0fe38ebe021a03da17a1f3a977ec7b103642bbf0fd066faf30"),
        ("mealplan-schema.vectors", "d8a34927d30a8a636bbc84ed3a384ee5f975d65827ae3302aceffb0239373e18"),
        ("mealplan-eligibility.vectors", "36e19caaa2ecc7df9005c1dc6f342a92a7cbe4b685faa3461c236fd3c39f531d"),
    ])
    func fixtureMatchesContractChecksum(name: String, expected: String) throws {
        let digest = SHA256.hash(data: try MealPlanFixtures.data(name))
        #expect(digest.map { String(format: "%02x", $0) }.joined() == expected)
    }
}
