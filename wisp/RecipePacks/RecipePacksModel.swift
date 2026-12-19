import Foundation
import Observation

enum RecipePacksTab: String, CaseIterable, Identifiable {
    case discover, mine, saved
    var id: String { rawValue }
}

/// What a tab shows.
enum RecipePacksScreen: Equatable {
    case loading
    /// Only from a complete read.
    case none
    case failed
    case packs([RecipePack], notices: [RecipePacksNotice])
    /// Saved only: there is a list, but none of its packs loaded.
    case onlyNotices([RecipePacksNotice])
}

enum RecipePacksNotice: Hashable {
    /// The read wasn't complete.
    case mayBeMissing
    case savedNotLoaded(Int)
    case savedNotFound(Int)

    /// Trying again can help.
    var canRetry: Bool {
        if case .savedNotFound = self { return false }
        return true
    }
}

/// Discover, Mine and Saved for one account, fixed when it's made. Switching makes a
/// new one (`RecipePacksSession`), so nothing can carry over.
///
/// Port of Android `RecipePackRepository.kt` and `RecipePacksViewModel.kt`, except
/// that a failed load never looks like "no packs".
@Observable
@MainActor
final class RecipePacksModel {

    /// Coming back to a tab within this many seconds doesn't ask again.
    static let returnDelay: TimeInterval = 15

    private enum Outcome { case found, notFound, failed }

    private struct TabState {
        /// The newest version of everything seen, with a valid signature.
        var events: [RecipeAddress: NostrEvent] = [:]
        var isLoading = false
        var complete = false
        var provesNone = false
        var lastAsked: TimeInterval?
    }

    let pubkey: String
    var tab: RecipePacksTab = .discover

    private var tabs: [RecipePacksTab: TabState] = [:]
    private var savedList: NostrEvent?
    /// How each saved pack ended. Missing while it loads.
    private var outcomes: [RecipeAddress: Outcome] = [:]

    @ObservationIgnored private let env: RecipePacksEnvironment
    @ObservationIgnored private let loader: RecipePackLoader
    @ObservationIgnored private var loads: [RecipePacksTab: Task<Void, Never>] = [:]
    @ObservationIgnored private var ended = false

    init(pubkey: String, env: RecipePacksEnvironment? = nil) {
        let env = env ?? .live
        self.pubkey = pubkey
        self.env = env
        loader = RecipePackLoader(env: env)
    }

    /// The account isn't on screen any more. Nothing that arrives later is used.
    func end() {
        ended = true
        loads.values.forEach { $0.cancel() }
        loads.removeAll()
    }

    // MARK: - Loading

    /// The tab is on screen, or back on it.
    func open(_ tab: RecipePacksTab) {
        guard !ended, loads[tab] == nil else { return }
        let state = tabs[tab] ?? TabState()
        if let asked = state.lastAsked, !failed(tab), env.reader.clock.now() - asked < Self.returnDelay { return }
        start(tab)
    }

    /// Pull to refresh, or Try again.
    func refresh(_ tab: RecipePacksTab) async {
        guard !ended else { return }
        if loads[tab] == nil { start(tab) }
        await loads[tab]?.value
    }

    private func failed(_ tab: RecipePacksTab) -> Bool {
        guard tabs[tab]?.complete == true, screen(tab) != .failed else { return true }
        return tab == .saved && outcomes.values.contains(.failed)
    }

    private func start(_ tab: RecipePacksTab) {
        tabs[tab, default: TabState()].isLoading = true
        tabs[tab]?.lastAsked = env.reader.clock.now()
        loads[tab] = Task {
            switch tab {
            case .discover: await loadDiscover()
            case .mine: await loadMine()
            case .saved: await loadSaved()
            }
            guard !ended else { return }
            tabs[tab]?.isLoading = false
            loads[tab] = nil
        }
    }

    private func loadDiscover() async {
        let stored = await env.storedPacks()
        guard !ended else { return }
        take(stored, in: .discover, trusted: false)
        let read = await loader.discover()
        guard !ended else { return }
        take(read, in: .discover)
    }

    private func loadMine() async {
        let stored = await env.storedPacks()
        guard !ended else { return }
        take(stored, in: .mine, trusted: false)
        let read = await loader.mine(pubkey)
        guard !ended else { return }
        take(read, in: .mine)
    }

    private func loadSaved() async {
        let storedList = await env.storedList(pubkey), storedPacks = await env.storedPacks()
        guard !ended else { return }
        takeList([storedList].compactMap { $0 }, trusted: false)
        take(storedPacks, in: .saved, trusted: false)

        let list = await loader.savedList(pubkey)
        guard !ended else { return }
        takeList(list.events, trusted: true)
        env.keep(list.events)

        let wanted = savedAddresses
        outcomes = outcomes.filter { wanted.contains($0.key) }
        let found = wanted.isEmpty ? [:] : await loader.packs(wanted)
        guard !ended else { return }
        let events = found.values.compactMap(\.event)
        take(events, in: .saved, trusted: true)
        env.keep(events)
        for address in wanted {
            if savedPack(address) != nil {
                outcomes[address] = .found
            } else {
                outcomes[address] = found[address]?.provesNone == true ? .notFound : .failed
            }
        }
        tabs[.saved]?.complete = list.complete
        tabs[.saved]?.provesNone = list.provesNone
    }

    private func take(_ read: RecipePackLoader.ListRead, in tab: RecipePacksTab) {
        take(read.events, in: tab, trusted: true)
        env.keep(read.events)
        tabs[tab]?.complete = read.complete
        tabs[tab]?.provesNone = read.provesNone
    }

    /// Adds to what's there, so a failed refresh never removes a pack. `trusted`: the
    /// signatures were checked by the reader.
    private func take(_ events: [NostrEvent], in tab: RecipePacksTab, trusted: Bool) {
        let usable = events.filter {
            $0.kind == RecipeAddress.packKind && (tab != .mine || $0.pubkey == pubkey)
                && (trusted || $0.hasValidSignature())
        }
        let held = tabs[tab]?.events.values.map { $0 } ?? []
        tabs[tab, default: TabState()].events = RecipePack.newest(held + usable)
    }

    private func takeList(_ events: [NostrEvent], trusted: Bool) {
        for event in events where event.pubkey == pubkey && PlannerLogic.isNewer(event, than: savedList) {
            if trusted || event.hasValidSignature() { savedList = event }
        }
    }

    private var savedAddresses: [RecipeAddress] {
        guard let savedList else { return [] }
        return RecipeAddress.list(in: savedList, kind: RecipeAddress.packKind).filter { RecipePack.isPackID($0.dTag) }
    }

    private func savedPack(_ address: RecipeAddress) -> RecipePack? {
        tabs[.saved]?.events[address].flatMap { RecipePack($0) }
    }

    // MARK: - Showing

    func screen(_ tab: RecipePacksTab) -> RecipePacksScreen {
        let state = tabs[tab] ?? TabState()
        let packs = visiblePacks(tab)
        var notices: [RecipePacksNotice] = []
        if !state.isLoading, state.lastAsked != nil {
            if !state.complete { notices.append(.mayBeMissing) }
            if tab == .saved { notices += savedNotices }
        }
        if !packs.isEmpty { return .packs(packs, notices: notices) }
        if state.isLoading || state.lastAsked == nil { return .loading }
        if tab == .saved, state.complete, !savedNotices.isEmpty { return .onlyNotices(savedNotices) }
        return state.provesNone ? .none : .failed
    }

    private var savedNotices: [RecipePacksNotice] {
        let shown = savedAddresses.filter { !env.visibility.isHidden($0) }.compactMap { outcomes[$0] }
        let failed = shown.count { $0 == .failed }, notFound = shown.count { $0 == .notFound }
        return (failed > 0 ? [.savedNotLoaded(failed)] : []) + (notFound > 0 ? [.savedNotFound(notFound)] : [])
    }

    private func visiblePacks(_ tab: RecipePacksTab) -> [RecipePack] {
        let all: [RecipePack]
        switch tab {
        case .discover:
            all = (tabs[tab]?.events.values.compactMap { RecipePack($0) } ?? []).filter(\.isPublic)
        case .mine:
            all = tabs[tab]?.events.values.compactMap { RecipePack($0) } ?? []
        case .saved:
            all = savedAddresses.compactMap(savedPack)
        }
        let shown = all.filter { pack in
            (tab == .mine || !env.visibility.isHidden(pack.address)) && recipeCount(pack) > 0
        }.sorted { PlannerLogic.isNewer($0.event, than: $1.event) }
        return tab == .discover ? Array(shown.prefix(RecipePackLoader.discoverLimit)) : shown
    }

    /// The number on the card: the same recipes the pack's screen shows.
    func recipeCount(_ pack: RecipePack) -> Int { env.visibility.recipes(in: pack).count }
}

/// Holds the packs of the account on screen, and drops them when it changes.
@Observable
@MainActor
final class RecipePacksSession {
    private(set) var model: RecipePacksModel?
    @ObservationIgnored private let env: RecipePacksEnvironment?

    init(env: RecipePacksEnvironment? = nil) { self.env = env }

    func accountChanged(to pubkey: String) {
        guard model?.pubkey != pubkey else { return }
        model?.end()
        model = RecipePacksModel(pubkey: pubkey, env: env)
    }
}
