import Foundation
import Observation

/// Scores recipes, one request per tap. Shared by all recipe pages, so a request
/// carries on when its page closes and the page shows it again when it comes back.
///
/// Nothing is ever sent twice by itself. A timeout doesn't mean the server did
/// nothing, so Try again reads pantry first and only sends when pantry answers that
/// there's still no score.
@Observable
@MainActor
final class NourishScorer {
    static let shared = NourishScorer()

    struct Environment {
        var isVisible: (_ keypair: Keypair) -> Bool = {
            NourishScoringGate.visible(canSign: Signer.canSign($0))
        }
        var activePubkey: () -> String? = { NostrKey.load()?.pubkey }
        var consent = AiConsentStore()
        var readMembership: (Nip98Signing) async throws -> MembershipStatus = {
            try await ZapCookingApi.checkMembershipStatus(signer: $0)
        }
        var readPantry: (_ author: String, _ dTag: String) async -> NourishFetchResult = {
            await NourishRepository.shared.fetchScore(author: $0, dTag: $1)
        }
        var send: (NourishScoreRequest, Nip98Signing) async -> NourishScoreReply = {
            await NourishScoreService().score($0, signer: $1)
        }
        var keep: (_ score: NourishScore, _ author: String, _ dTag: String) -> Void = {
            NourishRepository.shared.keep($0, author: $1, dTag: $2)
        }
    }

    private struct Job {
        let request: NourishScoreRequest
        let keypair: Keypair
        /// What to go back to if the person changes their mind.
        let before: NourishStep?
        var sent = false
        var task: Task<Void, Never>?
    }

    /// By recipe, for `account` only.
    private var steps: [String: NourishStep] = [:]
    private var account: String?
    @ObservationIgnored private var jobs: [String: Job] = [:]
    @ObservationIgnored private let env: Environment

    init(env: Environment? = nil) { self.env = env ?? Environment() }

    static func key(author: String, dTag: String) -> String {
        RecipeRepository.coordinate(kind: RecipeParser.recipeKind, author: author, dTag: dTag)
    }

    // MARK: - The page

    func isVisible(_ keypair: Keypair) -> Bool { env.isVisible(keypair) }

    func step(_ key: String, keypair: Keypair) -> NourishStep? {
        account == keypair.pubkey ? steps[key] : nil
    }

    /// The page opened. The person may have joined Cook+ since they were told it's
    /// for members, so let them ask again.
    func opened(_ key: String) {
        if steps[key] == .membersOnly { steps[key] = nil }
    }

    /// The page closed. A request that was sent carries on; anything before that stops.
    func closed(_ key: String) {
        guard let job = jobs[key], !job.sent else { return }
        stop(key)
    }

    /// The button, and Try again.
    func score(_ event: NostrEvent, keypair: Keypair) {
        guard env.isVisible(keypair), env.activePubkey() == keypair.pubkey,
              let request = NourishScoreRequest(event) else { return }
        use(keypair.pubkey)
        let key = Self.key(author: request.recipePubkey, dTag: request.recipeDTag)
        guard jobs[key] == nil else { return }
        let before = steps[key]
        switch before {
        case nil: steps[key] = .checking
        case .problem: steps[key] = .scoring
        default: return
        }
        jobs[key] = Job(request: request, keypair: keypair, before: before)
        jobs[key]?.task = Task { await self.start(key) }
    }

    func allowConsent(_ key: String) {
        guard steps[key] == .askingConsent, let job = jobs[key] else { return }
        guard isActive(job) else { return drop(key) }
        env.consent.grant(pubkey: job.keypair.pubkey)
        jobs[key]?.task = Task { await self.send(key) }
        steps[key] = .scoring
    }

    func declineConsent(_ key: String) {
        if steps[key] == .askingConsent { stop(key) }
    }

    // MARK: - Steps

    private func start(_ key: String) async {
        guard let job = jobs[key] else { return }
        if job.before != nil {
            let pantry = await env.readPantry(job.request.recipePubkey, job.request.recipeDTag)
            guard goOn(key) else { return }
            switch pantry {
            case .scored(let score): return finish(key, .done(score))
            case .miss: break
            case .noAnswer, .unreadable, .authRequired: return finish(key, job.before)
            }
        }
        let signer = signer(for: job)
        let decision = await env.consent.preflight(pubkey: job.keypair.pubkey) { [env] in
            try await env.readMembership(signer)
        }
        guard goOn(key) else { return }
        switch decision {
        case .send: await send(key)
        case .ask: steps[key] = .askingConsent
        case .notMember: finish(key, .membersOnly)
        }
    }

    private func send(_ key: String) async {
        guard goOn(key), let job = jobs[key] else { return }
        steps[key] = .scoring
        jobs[key]?.sent = true
        let signer = signer(for: job)
        let reply = await env.send(job.request, signer)
        guard goOn(key) else { return }
        switch reply {
        case .scored(let score):
            env.keep(score, job.request.recipePubkey, job.request.recipeDTag)
            finish(key, .done(score))
        case .forbidden:
            let status = try? await env.readMembership(signer)
            guard goOn(key) else { return }
            let confirmed = AiConsent.preflight(forMembership: status) == .notMember
            finish(key, confirmed ? .membersOnly : .problem(.unavailable))
        case .problem(let problem): finish(key, .problem(problem))
        case .accountChanged: drop(key)
        }
    }

    // MARK: - Accounts

    /// Called after every wait. A job for an account that's no longer active ends
    /// without showing or keeping anything.
    private func goOn(_ key: String) -> Bool {
        guard !Task.isCancelled, let job = jobs[key] else { return false }
        if isActive(job) { return true }
        drop(key)
        return false
    }

    private func isActive(_ job: Job) -> Bool { env.activePubkey() == job.keypair.pubkey }

    private func signer(for job: Job) -> ActiveAccountSigner {
        let pubkey = job.keypair.pubkey
        return ActiveAccountSigner(delegate: LocalNip98Signer(keypair: job.keypair)) {
            self.env.activePubkey() == pubkey
        }
    }

    private func use(_ pubkey: String) {
        guard account != pubkey else { return }
        for job in jobs.values { job.task?.cancel() }
        jobs = [:]
        steps = [:]
        account = pubkey
    }

    private func finish(_ key: String, _ step: NourishStep?) {
        jobs[key] = nil
        steps[key] = step
    }

    private func stop(_ key: String) {
        jobs[key]?.task?.cancel()
        finish(key, jobs[key]?.before)
    }

    private func drop(_ key: String) { finish(key, nil) }
}
