import Foundation
@testable import wisp

/// Suites run side by side and there is one `RelayPool.publishProbe`, so they share it: each
/// answers for its own made-up relays, and one that ends doesn't take another's away.
@MainActor
enum PublishProbes {
    typealias Probe = (NostrEvent, [String]) -> [String]?
    private static var probes: [String: Probe] = [:]

    static func add(_ name: String, _ probe: @escaping Probe) {
        probes[name] = probe
        RelayPool.publishProbe = { event, relays in
            for probe in probes.values {
                if let accepted = probe(event, relays) { return accepted }
            }
            return nil
        }
    }

    static func remove(_ name: String) { probes[name] = nil }
}
