import Observation
import SwiftUI

/// The chef hat after a member's name. Same tiers, drawing and colors as
/// `MemberBadge.svelte` on the website.
nonisolated enum MemberBadge: Equatable, Sendable {
    case member
    case founder
    case proKitchen

    /// The server decides who is a Founder. A tier the app doesn't know is
    /// still an active member.
    init(tier: String?) {
        let words = (tier ?? "").lowercased().split { $0 == " " || $0 == "_" || $0 == "-" }
        switch words.joined(separator: "_") {
        case "founders", "founder", "genesis_founder": self = .founder
        case "pro_kitchen", "pro": self = .proKitchen
        default: self = .member
        }
    }

    /// Read out by VoiceOver. "Pro Kitchen" is never named in the app (build
    /// spec §4.3).
    var label: String {
        self == .founder ? "Founders Club" : "Cook+"
    }

    var hat: Color {
        switch self {
        case .member: Color(red: 0xEC / 255, green: 0x47 / 255, blue: 0)
        case .founder: Color(red: 0xF5 / 255, green: 0xB8 / 255, blue: 0)
        case .proKitchen: Color(red: 0x8B / 255, green: 0x5C / 255, blue: 0xF6 / 255)
        }
    }

    /// The check and the band on the hat.
    var mark: Color {
        self == .founder ? Color(red: 0x33 / 255, green: 0x20 / 255, blue: 0x1A / 255) : .white
    }
}

/// One person's entry in the public `/api/membership` answer. `active` is nil
/// when the server didn't say, which is not the same as "not a member".
nonisolated struct MemberBadgeAnswer: Decodable, Equatable, Sendable {
    var active: Bool?
    var tier: String?
}

/// Who gets a badge, on the US storefront only (build spec §4.3): anywhere
/// else, or while the country isn't known, there is no badge and no lookup.
///
/// Answers are kept by public key, so a late answer can only
/// ever show on the person it is about. They live in memory only.
///
/// "Left out of the answer" and "the lookup failed" are never taken as "not a
/// member": what was known before stays, and the question is asked again the
/// next time the profile opens after a short wait.
@Observable
@MainActor
final class MemberBadges {
    static let shared = MemberBadges()

    // The website's times (`membershipStatus.ts`).
    nonisolated static let memberWait: Duration = .seconds(10 * 60)
    nonisolated static let notAMemberWait: Duration = .seconds(60)
    nonisolated static let noAnswerWait: Duration = .seconds(30)

    /// Active members only, by lowercase public key.
    private var badges: [String: MemberBadge] = [:]

    @ObservationIgnored private var asking: Set<String> = []
    @ObservationIgnored private var askAgainAt: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private let isUS: @MainActor () -> Bool
    @ObservationIgnored private let now: () -> ContinuousClock.Instant
    /// The answer for one lowercase public key, or nil if it was left out.
    @ObservationIgnored private var ask: (String) async throws -> MemberBadgeAnswer?

    init(
        isUS: @escaping @MainActor () -> Bool = { CookPlusRegion.shared.isUSStorefront },
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now },
        ask: @escaping (String) async throws -> MemberBadgeAnswer? = {
            try await ZapCookingApi.getMemberBadgeAnswer(pubkeyHex: $0)
        }
    ) {
        self.isUS = isUS
        self.now = now
        self.ask = ask
    }

    func badge(for pubkey: String) -> MemberBadge? {
        isUS() ? badges[pubkey.lowercased()] : nil
    }

    /// Ask about `pubkey`, unless that is already under way or was answered a
    /// short time ago. Not tied to the screen that asked, so closing a profile
    /// doesn't throw its answer away.
    @discardableResult
    func look(_ pubkey: String) -> Task<Void, Never>? {
        guard isUS() else { return nil }
        let key = pubkey.lowercased()
        guard key.utf8.count == 64, Hex.decode(key) != nil, !asking.contains(key) else { return nil }
        if let next = askAgainAt[key], now() < next { return nil }
        asking.insert(key)
        return Task {
            let answer = try? await ask(key)
            asking.remove(key)
            record(answer, for: key)
        }
    }

    private func record(_ answer: MemberBadgeAnswer?, for key: String) {
        let wait: Duration
        switch answer?.active {
        case true?:
            badges[key] = MemberBadge(tier: answer?.tier)
            wait = Self.memberWait
        case false?:
            badges[key] = nil
            wait = Self.notAMemberWait
        case nil:
            wait = Self.noAnswerWait
        }
        askAgainAt[key] = now().advanced(by: wait)
    }

    #if DEBUG
    /// For the screenshot screens: this answer for everyone, and no server.
    func useHarnessAnswer(_ answer: MemberBadgeAnswer) {
        ask = { _ in answer }
    }
    #endif
}

/// Draws the hat. Not a button, and it leads nowhere: the app sells nothing.
struct MemberBadgeIcon: View {
    let badge: MemberBadge
    @ScaledMetric(relativeTo: .title3) private var size: CGFloat = 20

    var body: some View {
        let scale = size / 24
        ZStack {
            ChefHat.hat.scaled(scale).fill(badge.hat)
            ChefHat.check.scaled(scale)
                .stroke(badge.mark, style: StrokeStyle(lineWidth: 2.5 * scale, lineCap: .round, lineJoin: .round))
            ChefHat.band.scaled(scale)
                .stroke(badge.mark, lineWidth: 1.3 * scale)
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel(badge.label)
        .accessibilityAddTraits(.isImage)
        .accessibilityIdentifier("member-badge")
    }
}

/// The website's drawing, on its 24 by 24 grid.
nonisolated enum ChefHat {
    static let hat: Path = {
        var path = Path()
        path.move(to: CGPoint(x: 5.6, y: 20.6))
        path.addLine(to: CGPoint(x: 5.6, y: 14.4))
        arc(&path, radius: 5.2, to: CGPoint(x: 6.6, y: 4.9))
        arc(&path, radius: 5.9, to: CGPoint(x: 17.4, y: 4.9))
        arc(&path, radius: 5.2, to: CGPoint(x: 18.4, y: 14.4))
        path.addLine(to: CGPoint(x: 18.4, y: 20.6))
        arc(&path, radius: 1.2, to: CGPoint(x: 17.2, y: 21.8))
        path.addLine(to: CGPoint(x: 6.8, y: 21.8))
        arc(&path, radius: 1.2, to: CGPoint(x: 5.6, y: 20.6))
        path.closeSubpath()
        return path
    }()

    static let check: Path = {
        var path = Path()
        path.move(to: CGPoint(x: 8, y: 11))
        path.addLine(to: CGPoint(x: 10.9, y: 13.9))
        path.addLine(to: CGPoint(x: 16.2, y: 8))
        return path
    }()

    static let band: Path = {
        var path = Path()
        path.move(to: CGPoint(x: 5.6, y: 18.2))
        path.addLine(to: CGPoint(x: 18.4, y: 18.2))
        return path
    }()

    /// SVG's `A r r 0 0 1 x y`: the short way round, clockwise.
    private static func arc(_ path: inout Path, radius: CGFloat, to end: CGPoint) {
        guard let start = path.currentPoint else { return }
        let half = CGPoint(x: (start.x - end.x) / 2, y: (start.y - end.y) / 2)
        let square = half.x * half.x + half.y * half.y
        let k = (max(0, radius * radius - square) / square).squareRoot()
        let center = CGPoint(
            x: (start.x + end.x) / 2 + k * half.y,
            y: (start.y + end.y) / 2 - k * half.x
        )
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .radians(atan2(start.y - center.y, start.x - center.x)),
            endAngle: .radians(atan2(end.y - center.y, end.x - center.x)),
            clockwise: false
        )
    }
}

private extension Path {
    func scaled(_ scale: CGFloat) -> Path {
        applying(CGAffineTransform(scaleX: scale, y: scale))
    }
}
