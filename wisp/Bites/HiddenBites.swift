import Foundation

/// Clips the website has taken out of Bites (`GET /api/bites/hidden`). No defaults on purpose:
/// an answer without these lists is a failure, not an empty list.
nonisolated struct HiddenBites: Codable, Equatable, Sendable {
    var version: Int
    var pubkeys: Set<String>
    var addresses: Set<String>
    var ids: Set<String>

    /// Goes up only if an older app would misread the new format.
    static let version = 1
    static let none = HiddenBites(version: version, pubkeys: [], addresses: [], ids: [])

    func has(_ event: NostrEvent) -> Bool {
        pubkeys.contains(event.pubkey) || ids.contains(event.id) || addresses.contains(BiteRules.clipKey(event))
    }
}

/// The hidden list, with the last good copy kept on the phone, so a clip that was taken out
/// stays out when the website can't be reached. The same for every account.
@MainActor
final class HiddenBitesList {
    static let shared = HiddenBitesList()

    private(set) var hidden: HiddenBites

    private var hasCopy: Bool
    private var refreshing: Task<Void, Never>?
    private let defaults: UserDefaults
    private let now: () -> TimeInterval
    /// The status and body of the website's answer.
    private let fetch: () async throws -> (status: Int, body: Data)

    static let listKey = "bites_hidden_list"
    static let fetchedAtKey = "bites_hidden_fetched_at"
    private static let freshSeconds: TimeInterval = 60 * 60

    init(
        defaults: UserDefaults = .standard,
        now: @escaping () -> TimeInterval = { Date().timeIntervalSince1970 },
        fetch: @escaping () async throws -> (status: Int, body: Data) = { try await HiddenBitesList.ask() }
    ) {
        self.defaults = defaults
        self.now = now
        self.fetch = fetch
        let saved = defaults.data(forKey: Self.listKey).flatMap { try? JSONDecoder().decode(HiddenBites.self, from: $0) }
        hidden = saved ?? .none
        hasCopy = saved != nil
    }

    /// Call when Bites opens. Asks at most once an hour, counted from the last good copy.
    func refresh() async {
        if let refreshing { return await refreshing.value }
        // Its own task: a screen that closes meanwhile doesn't end it for the next one.
        let task = Task {
            await askIfOld()
            refreshing = nil
        }
        refreshing = task
        await task.value
    }

    private func askIfOld() async {
        // Below zero when the phone's clock was set back.
        let age = now() - defaults.double(forKey: Self.fetchedAtKey)
        if hasCopy, age >= 0, age < Self.freshSeconds { return }
        guard let answer = try? await fetch(), answer.status == 200,
              let fresh = try? JSONDecoder().decode(HiddenBites.self, from: answer.body),
              fresh.version == HiddenBites.version, let copy = try? JSONEncoder().encode(fresh) else { return }
        defaults.set(copy, forKey: Self.listKey)
        defaults.set(now(), forKey: Self.fetchedAtKey)
        hasCopy = true
        hidden = fresh
    }

    /// Says nothing about who asks.
    static let request: URLRequest = {
        var request = URLRequest(url: URL(string: "https://zap.cooking/api/bites/hidden")!)
        request.httpShouldHandleCookies = false
        return request
    }()

    private static func ask() async throws -> (status: Int, body: Data) {
        let (body, response) = try await HttpClientFactory.shortTimeoutClient.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, body)
    }
}
