#if DEBUG
import SwiftUI

/// Debug-only host for Nourish scoring, reached with `-NourishScoringHarness
/// <scenario>`. No login and no network: the recipe, pantry and server are made up
/// here. The scorer, section and consent step are the real ones.
struct NourishScoringHarness: View {
    enum Scenario: String {
        case score, consent, slow, member, unavailable, unsigned, failed
    }

    private static let keypair: Keypair = {
        let key = Data(repeating: 1, count: 32)
        return Keypair(privkey: Hex.encode(key), pubkey: (try? Schnorr.xonlyPubkey(privkey32: key)).map(Hex.encode) ?? "")
    }()

    private static let event = NostrEvent(
        id: "harness", pubkey: String(repeating: "a", count: 64), kind: RecipeParser.recipeKind, createdAt: 1,
        tags: [["d", "peposo"], ["title", "Tuscan Peposo"], ["t", "zapcooking"]],
        content: "## Ingredients\n\n- 1 kg beef\n- 1 bottle red wine\n- 2 tbsp black pepper\n\n## Directions\n\n1. Cook it slowly.",
        sig: ""
    )

    @State private var scorer: NourishScorer
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(scenario: Scenario) {
        _scorer = State(initialValue: NourishScorer(env: Self.environment(scenario)))
        CookPlusRegion.shared.apply(countryCode: CookPlusRegion.usCountryCode)
    }

    private static func environment(_ scenario: Scenario) -> NourishScorer.Environment {
        let defaults = UserDefaults(suiteName: "nourish-harness") ?? .standard
        defaults.removePersistentDomain(forName: "nourish-harness")
        let wording = AiConsent.wording(nourishScoring: true, mealPlan: false)
        let consent = AiConsentStore(defaults: defaults, version: wording.version)
        if scenario != .consent { consent.grant(pubkey: keypair.pubkey) }
        return NourishScorer.Environment(
            isVisible: { _ in true },
            activePubkey: { keypair.pubkey },
            consent: consent,
            readMembership: { _ in MembershipStatus(found: true, isActive: scenario != .member, owner: true) },
            readPantry: { _, _ in .miss },
            send: { _, _ in
                try? await Task.sleep(for: scenario == .slow ? .seconds(600) : .milliseconds(300))
                return switch scenario {
                case .score, .consent, .slow: .scored(score)
                case .member: .forbidden
                case .unavailable: .problem(.unavailable)
                case .unsigned: .problem(.unsigned)
                case .failed: .problem(.failed)
                }
            },
            keep: { _, _, _ in }
        )
    }

    private static let score = NourishScore(
        overall: 7, overallLabel: "Strong",
        dimensions: zip(NourishParser.dimensions, [8, 5, 9, 4, 6, 5, 4, 6]).map { NourishDimension(name: $0.name, score: $1) },
        improvements: ["Serve it with white beans for more fiber.", "Add a bitter green salad."],
        macros: NourishMacros(
            perServing: NourishMacroPerServing(kcal: 520, proteinG: 46, carbsG: 9, fatG: 24),
            servingsUsed: 4, servingsParsed: true, confidence: "estimate", method: "llm-per100g-v1"
        )
    )

    var body: some View {
        let settings = AppSettings.shared
        let resolved = settings.resolveTheme(systemColorScheme: systemColorScheme, contrast: contrast)
        ResolvedThemeProxy.update(resolved)
        let recipe = RecipeParser.parse(Self.event)
        let key = NourishScorer.key(author: Self.event.pubkey, dTag: recipe.dTag)
        let step = NourishStep.shown(
            scorer.step(key, keypair: Self.keypair), pantryHasNoScore: true, hasIngredients: true, visible: true
        )
        return ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(recipe.title ?? "").font(AppFont.titleLarge).foregroundStyle(Color.wispOnSurface).padding(.horizontal, 16)
                ForEach(recipe.content.ingredients, id: \.self) { line in
                    Text("•  \(line)").font(AppFont.bodyLarge).foregroundStyle(Color.wispOnSurface).padding(.horizontal, 16)
                }
                if let step {
                    NourishScoringSection(step: step) { scorer.score(Self.event, keypair: Self.keypair) }
                }
            }
            .padding(.vertical, 24)
        }
        .nourishScoring(scorer, key: key, step: step)
        .background(Color.wispBackground)
        .environment(settings)
        .environment(\.theme, resolved)
        .preferredColorScheme(settings.preferredColorScheme)
    }
}
#endif
