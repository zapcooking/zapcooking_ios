import Foundation
import os

/// Who a relay request belongs to.
nonisolated enum RelayRequest {
    /// Set while one account's work runs, so anything it asks relays for still belongs to
    /// that account after a switch. Tasks started inside inherit it, detached ones don't.
    @TaskLocal static var account: String?
}

/// Whose login a publish may use.
nonisolated enum RelayPublishAccount {
    /// The event's author.
    case author
    /// For an event signed with another key: a gift wrap, or someone else's note.
    case sender(String)
    /// Never logs in.
    case nobody
}

/// Answers relays that ask for a login (NIP-42), only ever as the account that started
/// the request. Once that account isn't the active one, it stops answering: a login
/// from the new account on the old one's connection would tell the relay that both
/// belong to the same person.
@MainActor
final class RelayLogins {
    /// How the account on screen logs in.
    struct Login {
        let pubkey: String
        /// Whether the person allowed this relay, for when not every relay is.
        let isApproved: @MainActor (_ relayUrl: String) -> Bool
        /// Can take a while, and fail: a signer app signs over the network.
        let sign: @MainActor (_ relayUrl: String, _ challenge: String) async throws -> NostrEvent
    }

    static let shared = RelayLogins(activeAccount: { NostrKey.load()?.pubkey })

    /// Nil until `MainView` sets it, and after signing out.
    var login: Login?

    private let activeAccount: @MainActor () -> String?

    init(activeAccount: @escaping @MainActor () -> String?) {
        self.activeAccount = activeAccount
    }

    /// The account a request started now belongs to.
    var requestAccount: String? { RelayRequest.account ?? activeAccount() }

    func isActive(_ account: String) -> Bool { activeAccount() == account }

    /// The signed answer, or nil to stay logged out.
    func answer(challenge: String, relayUrl: String, account: String?) async -> NostrEvent? {
        guard let account, isActive(account), let login, login.pubkey == account else { return nil }
        let allowsAll = UserDefaults.standard.object(forKey: "wisp_settings_auto_approve_relay_auth") as? Bool ?? true
        guard allowsAll || login.isApproved(relayUrl) else { return nil }
        do {
            let event = try await login.sign(relayUrl, challenge)
            // The switch can come while a signer app is being asked.
            return isActive(account) && event.pubkey == account ? event : nil
        } catch {
            #if DEBUG
            relayPoolLog.log("NIP-42 AUTH signing failed for \(relayUrl, privacy: .public): \(String(describing: error), privacy: .public)")
            #endif
            return nil
        }
    }
}
