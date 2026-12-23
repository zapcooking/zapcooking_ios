import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Runtime singleton holding the currently-active `Nip46Client` for the
/// signed-in account, plus the high-level connection flows (bunker URI paste,
/// nostrconnect:// QR/copy). UI code reaches for `Nip46Manager.shared` rather
/// than constructing clients directly.
@MainActor
final class Nip46Manager {

    static let shared = Nip46Manager()

    /// The client for the currently-active account, if it's a remote-signed
    /// account. `nil` for local accounts and before login restore.
    private(set) var activeClient: Nip46Client?
    private(set) var activeSession: Nip46Session?

    private init() {}

    /// Returns true if the active account is using a remote signer.
    var isRemoteAccountActive: Bool { activeClient != nil }

    // MARK: - Lifecycle

    /// In-flight restore, so concurrent `client(for:)` callers (a feed load
    /// firing several signs at once on cold launch) share one set of sockets.
    private var restoreTask: (pubkey: String, task: Task<Nip46Client?, Never>)?
    /// Bumped by clearActive / a newer restore; an in-flight restore whose
    /// captured generation no longer matches must not install its client.
    private var restoreGeneration = 0

    /// The live client for `pubkey`, restoring its saved session if needed.
    /// Returns nil when the account has no saved session.
    func client(for pubkey: String) async -> Nip46Client? {
        if let activeSession, activeSession.userPubkey == pubkey, let activeClient {
            return activeClient
        }
        _ = await restoreSession(pubkey: pubkey)
        guard activeSession?.userPubkey == pubkey else { return nil }
        return activeClient
    }

    /// Restore the saved session for `pubkey` (if any) and start its relay
    /// listener. Called on launch / account switch for remote-signer accounts
    /// and lazily by `Signer`. Replaces a client belonging to another account.
    @discardableResult
    func restoreSession(pubkey: String) async -> Bool {
        if let active = activeSession, active.userPubkey == pubkey, activeClient != nil {
            return true
        }
        if let inflight = restoreTask, inflight.pubkey == pubkey {
            return await inflight.task.value != nil
        }
        guard let session = Nip46SessionStore.load(pubkey: pubkey),
              let priv = Hex.decode(session.appPrivkeyHex), priv.count == 32 else {
            return false
        }
        // Generation guard: an external clearActive() (logout) or a newer
        // restore invalidates this one mid-flight, so its client is closed
        // instead of being installed over the newer state.
        restoreGeneration += 1
        let generation = restoreGeneration
        let task = Task<Nip46Client?, Never> { @MainActor in
            if let old = activeClient { await old.close() }
            activeClient = nil
            activeSession = nil
            let client = Self.makeClient(appPriv: priv, appPubkey: session.appPubkey,
                                         signerPubkey: session.signerPubkey, relays: session.relays)
            await client.startListening()
            guard restoreGeneration == generation else {
                await client.close()
                return nil
            }
            activeClient = client
            activeSession = session
            return client
        }
        restoreTask = (pubkey, task)
        let client = await task.value
        if restoreTask?.pubkey == pubkey { restoreTask = nil }
        return client != nil
    }

    /// Sign out of a remote account for good: tell the signer (courtesy,
    /// per spec), close the sockets, and delete the app key + session.
    func endSession(pubkey: String) async {
        if activeSession?.userPubkey == pubkey, let activeClient {
            await activeClient.logout()
            await clearActive()
        }
        Nip46SessionStore.delete(pubkey: pubkey)
    }

    /// A signer that just connected. Nothing is saved until the sign-in is finished, so one
    /// that's abandoned leaves the account's earlier session as it was.
    struct NewSession {
        fileprivate let client: Nip46Client
        fileprivate let session: Nip46Session
    }

    private var newSession: NewSession?

    /// Hands over the signer that just connected for `pubkey`, to `keep` or `end`.
    func takeNewSession(pubkey: String) -> NewSession? {
        guard let new = newSession, new.session.userPubkey == pubkey else { return nil }
        newSession = nil
        return new
    }

    func keep(_ new: NewSession) {
        Nip46SessionStore.save(new.session)
    }

    /// Takes the signer out of use first: it can take seconds to answer `logout`, or never does,
    /// and the account on screen may need its own signer in the meantime.
    func end(_ new: NewSession) async {
        if activeSession == new.session {
            activeClient = nil
            activeSession = nil
        }
        await new.client.logout()
        await new.client.close()
    }

    private static func makeClient(appPriv: Data, appPubkey: String,
                                   signerPubkey: String, relays: [String]) -> Nip46Client {
        Nip46Client(appPriv32: appPriv, appPubkey: appPubkey, signerPubkey: signerPubkey,
                    relays: relays, onAuthURL: { url in openAuthURL(url) })
    }

    /// Open a signer's auth-challenge page so the user can approve there.
    static func openAuthURL(_ url: URL) {
        #if canImport(UIKit)
        UIApplication.shared.open(url)
        #endif
    }

    /// Ask the signer for its preferred relays right after connecting (spec:
    /// "compliant clients should send a switch_relays request immediately").
    /// If they differ, move the session over and return the new client.
    private func adoptSignerRelays(client: Nip46Client, appPriv: Data, appPubkey: String,
                                   signerPubkey: String, relays: [String]) async -> (Nip46Client, [String]) {
        guard let preferred = await client.switchRelays(), Set(preferred) != Set(relays) else {
            return (client, relays)
        }
        await client.close()
        let moved = Self.makeClient(appPriv: appPriv, appPubkey: appPubkey,
                                    signerPubkey: signerPubkey, relays: preferred)
        await moved.startListening()
        return (moved, preferred)
    }

    /// Tear down the active session (e.g. on logout). Does NOT delete the
    /// persisted session — call `Nip46SessionStore.delete(pubkey:)` for that.
    func clearActive() async {
        restoreGeneration += 1
        restoreTask = nil
        if let client = activeClient { await client.close() }
        activeClient = nil
        activeSession = nil
    }

    // MARK: - bunker:// flow

    /// Connect from a `bunker://` URI (Clave, Primal, Amber expose these).
    /// Generates fresh ephemeral app keys, performs the `connect` +
    /// `get_public_key` handshake, and installs the resulting client as the
    /// active client. The session isn't saved yet (`takeNewSession`).
    /// - Returns: the user's real pubkey on success.
    func connectBunker(uri: String) async throws -> String {
        guard let parsed = Nip46.parseBunker(uri) else {
            throw Nip46.NipError.invalidBunkerUri(uri)
        }
        guard !parsed.relays.isEmpty else { throw Nip46.NipError.noRelays }

        // Tear down any prior session before opening fresh sockets. If we
        // skip this, the previous client's three per-relay loops stay alive
        // and the new client's REQ subscription can't get through on relays
        // that throttle concurrent connections from one IP — the signer's
        // response then lands on the *old* subscription (different p-tag,
        // so it's silently dropped) and the new `get_public_key` times out.
        await clearActive()

        let appPriv = Schnorr.randomPrivkey()
        let appPubData = try Schnorr.xonlyPubkey(privkey32: appPriv)
        let appPubHex = Hex.encode(appPubData)

        var client = Self.makeClient(appPriv: appPriv, appPubkey: appPubHex,
                                     signerPubkey: parsed.signerPubkey, relays: parsed.relays)
        await client.startListening()

        // `connect` handshake. When the bunker URI carries a `secret`, the
        // signer MUST echo that exact secret in the response (per spec) —
        // a hostile relay can otherwise inject a kind-24133 event from
        // some other pubkey ahead of the legitimate signer's response,
        // and (since our REQ already author-filters to `parsed.signerPubkey`)
        // the wrong actor would still pass the encryption check if they
        // hold the same shared-secret derivation. Accept "ack" too — older
        // Amber and rust-nostr's default reply with that.
        do {
            let ack = try await client.connect(secret: parsed.secret, perms: Nip46.requestedPerms)
            let trimmed = ack.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.lowercased() == "ack" || (parsed.secret != nil && trimmed == parsed.secret) else {
                await client.close()
                throw Nip46.NipError.secretMismatch
            }
        } catch {
            await client.close()
            throw error
        }

        let userPubkey: String
        do {
            userPubkey = try await client.getPublicKey()
        } catch {
            await client.close()
            throw error
        }

        let relays: [String]
        (client, relays) = await adoptSignerRelays(client: client, appPriv: appPriv, appPubkey: appPubHex,
                                                   signerPubkey: parsed.signerPubkey, relays: parsed.relays)

        // Stored without the secret: it's single-use, and the record is for
        // display + reconnection.
        let session = Nip46Session(
            userPubkey: userPubkey,
            appPrivkeyHex: Hex.encode(appPriv),
            appPubkey: appPubHex,
            signerPubkey: parsed.signerPubkey,
            relays: relays,
            bunkerURI: Nip46.buildBunkerURI(signerPubkey: parsed.signerPubkey, relays: relays),
            createdAt: Int(Date().timeIntervalSince1970)
        )
        self.activeClient = client
        self.activeSession = session
        self.newSession = NewSession(client: client, session: session)
        return userPubkey
    }

    // MARK: - nostrconnect:// flow

    /// In-flight nostrconnect handshake state. The view holds one of these
    /// while the QR code is on screen, then awaits `complete()`.
    @MainActor
    final class NostrConnectPending {
        let uri: String
        let appPriv: Data
        let appPubkey: String
        let secret: String
        let relays: [String]
        let appName: String
        fileprivate var listenerClient: Nip46Client?

        fileprivate init(uri: String, appPriv: Data, appPubkey: String,
                         secret: String, relays: [String], appName: String) {
            self.uri = uri
            self.appPriv = appPriv
            self.appPubkey = appPubkey
            self.secret = secret
            self.relays = relays
            self.appName = appName
        }
    }

    /// Default relay set for nostrconnect URIs. Order matters — `relay.primal.net`
    /// is placed first because Primal iOS subscribes to whichever relay appears
    /// first in the URI for the inbound `connect` request, and putting it later
    /// makes the handshake slower or hang. `relay.powr.build` is included because
    /// Clave's notification proxy maintains an always-on subscription to it
    /// ("PRIMARY" path) — listing it in the URI puts Clave's connect-ack publish
    /// on a hot socket and bypasses per-pair secondary-pool setup, which is
    /// otherwise the dominant source of nostrconnect handshake flakiness against
    /// Clave. Other signers ignore relays they don't recognize, so this is a
    /// strict reliability win. Compatible signers we test against today: Clave,
    /// Primal iOS, Amber.
    ///
    /// damus.io is deliberately absent: it rate-limits aggressively (it sent
    /// the operator's block warning mid-testing; see issue #185), so we avoid
    /// dialing it wherever we control the relay set.
    static let defaultNostrConnectRelays: [String] = [
        "wss://relay.primal.net",
        "wss://relay.powr.build",
        "wss://nos.lol"
    ]

    /// Prepare a nostrconnect:// session: fresh app keys, fresh secret, a URI
    /// to display as a QR or copy-paste. Caller hands the URI to the user, then
    /// calls `awaitNostrConnectHandshake(...)` to wait for the signer to scan.
    func prepareNostrConnect(
        relays: [String] = Nip46Manager.defaultNostrConnectRelays,
        appName: String = Nip46.clientName,
        appURL: String? = Nip46.clientURL
    ) throws -> NostrConnectPending {
        guard !relays.isEmpty else { throw Nip46.NipError.noRelays }
        let appPriv = Schnorr.randomPrivkey()
        let appPubData = try Schnorr.xonlyPubkey(privkey32: appPriv)
        let appPubHex = Hex.encode(appPubData)
        let secret = Nip46.randomSecret16Hex()

        // Order relays: primal first, then the rest (matches deadcat behavior
        // for Primal iOS compatibility).
        var ordered: [String] = []
        for r in relays {
            if r.contains("relay.primal.net") { ordered.insert(r, at: 0) }
            else { ordered.append(r) }
        }

        let uri = Nip46.buildNostrconnectURI(
            appPubkey: appPubHex,
            relays: ordered,
            secret: secret,
            name: appName,
            appURL: appURL,
            image: Nip46.clientImage,
            perms: Nip46.nostrconnectPerms
        )
        return NostrConnectPending(uri: uri, appPriv: appPriv, appPubkey: appPubHex,
                                   secret: secret, relays: ordered, appName: appName)
    }

    /// Wait for the signer to scan the URI and respond. Returns the user's
    /// pubkey on success and installs the client. The session isn't saved
    /// yet (`takeNewSession`).
    func awaitNostrConnectHandshake(_ pending: NostrConnectPending) async throws -> String {
        // "Open signer app" backgrounds us while the human approves. The
        // per-request assertion in Nip46Client doesn't cover the initial
        // connect response (it arrives on raw handshake sockets), so hold
        // one for the whole handshake or iOS suspends us mid-approval and
        // the ephemeral response is lost.
        await Nip46BackgroundAssertion.begin()
        defer { Task { await Nip46BackgroundAssertion.end() } }

        // Tear down any prior session before opening fresh sockets — see
        // `connectBunker` for the rationale (orphaned per-relay loops eat
        // the connection budget and the next handshake silently times out).
        await clearActive()

        // Phase 1: subscribe (no signer pubkey known yet) and watch for the
        // first kind-24133 event addressed to us. Accept either secret-echo
        // or "ack" as a successful connect response.
        let signerPubkey = try await listenForHandshake(pending: pending)

        // Phase 2: build a real client now that we know the signer pubkey,
        // ask for the user's pubkey, install.
        var client = Self.makeClient(appPriv: pending.appPriv, appPubkey: pending.appPubkey,
                                     signerPubkey: signerPubkey, relays: pending.relays)
        await client.startListening()
        let userPubkey: String
        do {
            userPubkey = try await client.getPublicKey()
        } catch {
            await client.close()
            throw error
        }
        let relays: [String]
        (client, relays) = await adoptSignerRelays(client: client, appPriv: pending.appPriv,
                                                   appPubkey: pending.appPubkey,
                                                   signerPubkey: signerPubkey, relays: pending.relays)
        let session = Nip46Session(
            userPubkey: userPubkey,
            appPrivkeyHex: Hex.encode(pending.appPriv),
            appPubkey: pending.appPubkey,
            signerPubkey: signerPubkey,
            relays: relays,
            bunkerURI: Nip46.buildBunkerURI(signerPubkey: signerPubkey, relays: relays),
            createdAt: Int(Date().timeIntervalSince1970)
        )
        // A dismissed login sheet cancels its task. An abandoned handshake
        // must not install its client.
        do { try Task.checkCancellation() } catch {
            await client.close()
            throw error
        }
        self.activeClient = client
        self.activeSession = session
        self.newSession = NewSession(client: client, session: session)
        return userPubkey
    }

    private func listenForHandshake(pending: NostrConnectPending) async throws -> String {
        let appPriv = pending.appPriv
        let appPub = pending.appPubkey
        let secret = pending.secret
        let relays = pending.relays
        let urls = relays.compactMap(RelayPool.wsURL)
        guard !urls.isEmpty else { throw Nip46.NipError.noRelays }

        // Filter: kind 24133 events p-tagged to our app pubkey. We don't know
        // the signer pubkey yet, so we leave `authors` open.
        let filter = NostrFilter(kinds: [Nip46.kind], pTags: [appPub], limit: 0)
        let req = "[\"REQ\",\"nip46-hs-\(String(UUID().uuidString.prefix(8)).lowercased())\",\(filter.toJSON())]"

        return try await withThrowingTaskGroup(of: String?.self) { group in
            // Per-relay listener: returns nil on socket error (don't fail
            // the whole group; another relay may still complete).
            for url in urls {
                group.addTask {
                    return await Self.listenForHandshakeOnRelay(
                        url: url, req: req, appPriv: appPriv, secret: secret
                    )
                }
            }
            // Timeout sentinel: throws to surface as the failure when no
            // relay produces a real signer pubkey in time. If the group is
            // cancelled (e.g. a relay returned a pubkey first), exit silently
            // — sleep throws CancellationError; we swallow that.
            group.addTask {
                do {
                    try await Task.sleep(for: .seconds(Nip46.nostrconnectHandshakeTimeoutSeconds))
                } catch {
                    return nil
                }
                throw Nip46.NipError.timeout(method: "nostrconnect handshake")
            }
            defer { group.cancelAll() }
            while let result = try await group.next() {
                if let pubkey = result { return pubkey }
                // socket dead — keep waiting for the next responder
            }
            throw Nip46.NipError.timeout(method: "nostrconnect handshake")
        }
    }

    private static func listenForHandshakeOnRelay(
        url: URL, req: String, appPriv: Data, secret: String
    ) async -> String? {
        let session = URLSession(configuration: .default)
        let ws = session.webSocketTask(with: url)
        ws.resume()
        // `URLSessionWebSocketTask.receive()` does NOT respect Swift task
        // cancellation natively — without this handler, cancelling the parent
        // task (e.g. user dismisses the sheet) would leave receive() pending
        // until the relay drops the socket. The cancellation handler tears
        // the socket down so receive() throws and we exit cleanly.
        return await withTaskCancellationHandler {
            do { try await ws.send(.string(req)) } catch {
                ws.cancel(with: .normalClosure, reason: nil)
                return nil
            }
            defer { ws.cancel(with: .normalClosure, reason: nil) }
            while !Task.isCancelled {
                do {
                    let msg = try await ws.receive()
                    guard case .string(let text) = msg else { continue }
                    guard let data = text.data(using: .utf8),
                          let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
                          let type = arr.first as? String else { continue }
                    if type == "EVENT", arr.count >= 3,
                       let obj = arr[2] as? [String: Any],
                       let event = NostrEvent(json: obj),
                       event.kind == Nip46.kind {
                        let signerPubkey = event.pubkey.lowercased()
                        let plaintext: String
                        do {
                            plaintext = try Nip46.decryptFromSigner(
                                payload: event.content,
                                appPriv32: appPriv,
                                signerPubkeyHex: signerPubkey
                            )
                        } catch {
                            continue
                        }
                        guard let decoded = Nip46.decodeResponse(plaintext) else { continue }
                        if decoded.error != nil { continue }
                        // The secret is the only thing proving this reply came
                        // from the signer the user scanned our code into — the
                        // spec makes validating it a MUST, so a bare "ack" (or
                        // anything else) is not accepted here.
                        if decoded.result == secret {
                            return signerPubkey
                        }
                    }
                } catch {
                    return nil
                }
            }
            return nil
        } onCancel: {
            ws.cancel(with: .normalClosure, reason: nil)
        }
    }
}
