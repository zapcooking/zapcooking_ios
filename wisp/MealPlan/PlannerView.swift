import Combine
import SwiftUI

/// My Kitchen › Planner. Finds the account's store, which outlives this view, and
/// rebuilds the week view when the account changes, so nothing one account had open
/// is ever shown to another.
struct PlannerSection: View {
    let keypair: Keypair
    var session: PlannerSession = .shared
    var recipes: RecipeRepository = .shared
    var bookmarks: RecipeBookmarkRepository = .shared
    var onBrowseRecipes: () -> Void
    var onCreateRecipe: () -> Void
    /// Something is open on top of My Kitchen.
    var isCovered = false
    var onOpenRecipe: (RecipeRoute) -> Void = { _ in }

    @State private var store: PlannerStore?

    var body: some View {
        Group {
            if let store, store.pubkey == keypair.pubkey {
                PlannerView(
                    store: store, recipes: recipes, bookmarks: bookmarks,
                    onBrowseRecipes: onBrowseRecipes, onCreateRecipe: onCreateRecipe,
                    isCovered: isCovered, onOpenRecipe: onOpenRecipe
                )
                .id(ObjectIdentifier(store))
            } else {
                Color.clear
            }
        }
        .task(id: keypair.pubkey) { store = session.store(for: keypair) }
    }
}

/// What a planner editor is open for. It keeps the week it was opened on.
struct PlannerEditTarget: Identifiable, Hashable {
    enum Part: Hashable {
        case meal(MealPlanDayKey, MealSlotKey)
        case dayNotes(MealPlanDayKey)
        case weekNotes
    }

    let weekId: String
    let part: Part
    var id: Self { self }
}

/// One week: seven days with four meals each, day notes and a week note. Port of
/// Android `PlannerSection.kt`, without its grocery button.
///
/// Unlike Android, a week that didn't fully load says so and can't be edited, and a
/// failed save stays on screen until it's solved.
struct PlannerView: View {
    let store: PlannerStore
    var recipes: RecipeRepository = .shared
    var bookmarks: RecipeBookmarkRepository = .shared
    var currentDay: () -> MealPlanWeek.Day = { MealPlanWeek.Day(Date(), timeZone: .current) }
    var onBrowseRecipes: () -> Void = {}
    var onCreateRecipe: () -> Void = {}
    var isCovered = false
    var onOpenRecipe: (RecipeRoute) -> Void = { _ in }
    var cheffy = CheffyPlanModel.Environment()

    @State private var today: MealPlanWeek.Day?
    @State private var target: PlannerEditTarget?
    /// True until today's card was scrolled to. Set again by the Today button.
    @State private var scrollToToday = true
    @State private var announcer = PlannerAnnouncer()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize

    private var weekId: String { store.currentWeekId }
    private var state: PlannerWeekState? { store.weeks[weekId] }
    private var day: MealPlanWeek.Day { today ?? currentDay() }
    private var todayKey: MealPlanDayKey? { PlannerText.today(in: weekId, today: day) }

    private var notices: [PlannerNotice] {
        PlannerNotice.all(
            visible: weekId, unsaved: store.unsaved, dropped: store.droppedChange, refreshFailed: store.refreshFailed,
            conflicts: store.conflicts
        )
    }

    /// At the largest text sizes, notices scroll with the week. Fixed ones would
    /// leave no room for it.
    private var pinsNotices: Bool { !typeSize.isAccessibilitySize }

    var body: some View {
        VStack(spacing: 0) {
            header
            if pinsNotices { noticeList.padding(.horizontal, 12) }
            content
        }
        .background(Color.wispBackground)
        // In tasks of their own: leaving the tab cancels this one, and a load or a
        // save shouldn't stop halfway because of it.
        .task { await Task { await store.load() }.value }
        .sheet(item: $target) { target in
            PlannerEditorSheet(
                store: store, target: target, recipes: recipes, bookmarks: bookmarks,
                onBrowseRecipes: onBrowseRecipes, onCreateRecipe: onCreateRecipe
            )
        }
        // A recipe opened from the preview goes on the tab's own stack, where sharing and
        // zapping work. The sheet comes back when that recipe is closed.
        .sheet(item: cheffySheet, onDismiss: {
            if let recipe = store.cheffy?.viewing { onOpenRecipe(recipe) }
        }) { CheffyPlanSheet(model: $0) }
        .onChange(of: isCovered, initial: true) { _, covered in
            if !covered { store.cheffy?.viewing = nil }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .active { today = currentDay() } }
        // Midnight, a new time zone, or the clock being set. The week on screen stays.
        .onReceive(
            NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)
                .merge(with: NotificationCenter.default.publisher(for: .NSCalendarDayChanged))
                .receive(on: DispatchQueue.main)
        ) { _ in today = currentDay() }
        .onChange(of: Snapshot(weekId: weekId, state: state, notices: notices, unsaved: store.unsaved), initial: true) { _, now in
            if let text = announcer.update(
                weekId: now.weekId, state: now.state, notices: now.notices, unsaved: now.unsaved
            ) {
                AccessibilityNotification.Announcement(text).post()
            }
        }
    }

    private var cheffySheet: Binding<CheffyPlanModel?> {
        Binding(
            get: { store.cheffy?.viewing == nil ? store.cheffy : nil },
            set: { if $0 == nil, store.cheffy?.viewing == nil { store.cheffy?.close() } }
        )
    }

    private var canPlanWithCheffy: Bool { store.canEdit(weekId) && cheffy.isVisible(store.keypair) }

    private func cheffyButton(_ id: String) -> some View {
        Button { store.cheffy = CheffyPlanModel(store: store, weekId: weekId, env: cheffy) } label: {
            HStack(spacing: 6) {
                CheffyIcon(size: 22, expression: .happy).accessibilityHidden(true)
                Text(CheffyPlanText.title).font(PlannerFont.body.weight(.medium))
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.wispPrimary)
        .accessibilityIdentifier(id)
    }

    private struct Snapshot: Equatable {
        let weekId: String
        let state: PlannerWeekState?
        let notices: [PlannerNotice]
        let unsaved: [String: PlannerUnsaved]
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                weekButton("chevron.left", "Previous week", MealPlanWeek.previous(before: weekId))
                Text(MealPlanWeek.displayRange(weekId) ?? weekId)
                    .font(PlannerFont.title)
                    .foregroundStyle(Color.wispOnSurface)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("planner-week")
                weekButton("chevron.right", "Next week", MealPlanWeek.next(after: weekId))
            }
            headerLayout {
                if MealPlanWeek.weekId(for: day) != weekId {
                    Button {
                        scrollToToday = true
                        go(to: MealPlanWeek.weekId(for: day))
                    } label: {
                        Label("Today", systemImage: "calendar")
                            .font(PlannerFont.body)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.wispPrimary)
                    .accessibilityIdentifier("planner-today")
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                if store.unsaved.values.contains(.saving) {
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text("Saving…")
                            .font(PlannerFont.label)
                            .foregroundStyle(Color.wispOnSurfaceVariant)
                    }
                    .accessibilityElement(children: .combine)
                }
                if canPlanWithCheffy { cheffyButton("planner-cheffy") }
            }
            .padding(.horizontal, 12)
        }
        .padding(.horizontal, 4)
    }

    private var headerLayout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 12))
    }

    private func weekButton(_ symbol: String, _ label: String, _ week: String?) -> some View {
        Button { if let week { go(to: week) } } label: {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.wispOnSurface)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(week == nil)
        .accessibilityLabel(label)
    }

    private func go(to week: String) { Task { await store.goToWeek(week) } }

    // MARK: - Notices

    @ViewBuilder
    private var noticeList: some View {
        VStack(spacing: 8) {
            ForEach(notices) { notice in
                if notice.kind == .conflict {
                    conflictNotice(notice)
                } else {
                    PlannerNoticeRow(
                        text: notice.text, weekLabel: notice.weekLabel,
                        retryTitle: notice.kind == .refreshFailed ? PlannerText.tryAgain : PlannerText.retry,
                        onRetry: notice.canRetry ? { retry(notice.weekId) } : nil,
                        onDismiss: notice.canRetry ? nil : { store.dismissDropped(notice.weekId) }
                    )
                    .accessibilityIdentifier("planner-notice-\(notice.kind.rawValue)")
                }
            }
            switch state {
            case .notConfirmed(.some):
                PlannerNoticeRow(text: PlannerText.notConfirmedWithPlan, onRetry: { retry(weekId) })
                    .accessibilityIdentifier("planner-notice-not-confirmed")
            case .loaded(let plan) where plan.isReadOnly:
                PlannerNoticeRow(text: PlannerText.readOnly, symbol: "lock.fill")
                    .accessibilityIdentifier("planner-notice-read-only")
            default:
                EmptyView()
            }
        }
        .padding(.bottom, 8)
        .frame(maxWidth: 720)
    }

    private func retry(_ week: String) { Task { await store.retry(week) } }

    /// The choice is made on the week itself, where both versions can be looked at.
    @ViewBuilder
    private func conflictNotice(_ notice: PlannerNotice) -> some View {
        let week = notice.weekId
        if week == weekId {
            PlannerConflictNotice(
                text: notice.text, showingOther: store.conflicts[week]?.showingOther == true,
                onShowOther: { store.showOther(week, $0) },
                onKeepMine: { Task { await store.keepMine(week) } },
                onUseOther: { Task { await store.useOther(week) } }
            )
        } else {
            PlannerNoticeRow(
                text: notice.text, weekLabel: notice.weekLabel, retryTitle: "Open", onRetry: { go(to: week) }
            )
            .accessibilityIdentifier("planner-notice-conflict-other-week")
        }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        switch state {
        case nil, .loading:
            centered { ProgressView().tint(Color.wispPrimary).accessibilityLabel("Loading") }
        case .decryptFailed:
            centered {
                message("🔒", PlannerText.locked, PlannerText.lockedBody) { retry(weekId) }
            }
        case .notConfirmed(nil):
            centered { message(nil, nil, PlannerText.notConfirmed) { retry(weekId) } }
        case .empty(let plan):
            week(plan, isEmpty: true)
        case .loaded(let plan):
            week(plan, isEmpty: false)
        case .notConfirmed(let plan?):
            week(plan, isEmpty: false)
        }
    }

    /// In a scroll view, so pull to refresh works and large text fits.
    private func centered(@ViewBuilder _ inner: @escaping () -> some View) -> some View {
        GeometryReader { space in
            ScrollView {
                VStack(spacing: 0) {
                    if !pinsNotices { noticeList }
                    inner()
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 32)
                        .padding(.vertical, 24)
                        .frame(minHeight: pinsNotices ? space.size.height : 0)
                }
            }
            .refreshable { await refresh() }
        }
    }

    private func message(
        _ symbol: String?, _ title: String?, _ text: String, retry: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 8) {
            if let symbol { Text(symbol).font(.largeTitle).accessibilityHidden(true) }
            if let title {
                Text(title).font(PlannerFont.title).foregroundStyle(Color.wispOnSurface)
            }
            Text(text).font(PlannerFont.body).foregroundStyle(Color.wispOnSurfaceVariant)
            Button(action: retry) {
                Text(PlannerText.tryAgain)
                    .font(PlannerFont.body.weight(.medium))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.wispPrimary)
        }
        .multilineTextAlignment(.center)
    }

    private func week(_ plan: MealPlan, isEmpty: Bool) -> some View {
        let canEdit = store.canEdit(weekId)
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 10) {
                    if !pinsNotices { noticeList }
                    if isEmpty { emptyBanner }
                    notesRow(
                        plan.notes ?? "Week notes…", isSet: plan.notes != nil, font: PlannerFont.body,
                        label: "Week notes", symbol: "📝", canEdit: canEdit, part: .weekNotes
                    )
                    ForEach(MealPlanDayKey.allCases, id: \.self) { key in
                        dayCard(key, plan, canEdit: canEdit).id(key)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 96)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
            .refreshable { await refresh() }
            .task(id: ScrollKey(weekId: weekId, wanted: scrollToToday)) {
                guard scrollToToday, let todayKey else { return }
                // After the cards are laid out.
                await Task.yield()
                withAnimation { proxy.scrollTo(todayKey, anchor: .top) }
                scrollToToday = false
            }
        }
        // Every week starts at the top.
        .id(weekId)
    }

    private struct ScrollKey: Equatable {
        let weekId: String
        let wanted: Bool
    }

    private func refresh() async { await Task { await store.refresh() }.value }

    private var emptyBanner: some View {
        VStack(spacing: 4) {
            Text("📅").font(.largeTitle).accessibilityHidden(true)
            Text("Nothing planned this week")
                .font(PlannerFont.title)
                .foregroundStyle(Color.wispOnSurface)
            Text("Tap any slot below to plan a meal.")
                .font(PlannerFont.body)
                .foregroundStyle(Color.wispOnSurfaceVariant)
            if canPlanWithCheffy { cheffyButton("planner-cheffy-empty") }
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, 16)
    }

    /// Stacked when the text is large, so a day's name isn't split over two lines.
    private var dayHeaderLayout: AnyLayout {
        typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 6))
    }

    private func dayCard(_ key: MealPlanDayKey, _ plan: MealPlan, canEdit: Bool) -> some View {
        let isToday = key == todayKey
        return VStack(alignment: .leading, spacing: 4) {
            dayHeaderLayout {
                Text(PlannerText.day(key))
                    .font(PlannerFont.title)
                    .foregroundStyle(Color.wispOnSurface)
                if isToday {
                    Text("Today")
                        .font(PlannerFont.small.weight(.medium))
                        .foregroundStyle(Color.wispPrimary)
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: 4) }
                Text(PlannerText.date(of: key, in: weekId))
                    .font(PlannerFont.small)
                    .foregroundStyle(Color.wispOnSurfaceVariant)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("planner-day-\(key.rawValue)")

            ForEach(MealSlotKey.allCases, id: \.self) { slot in
                PlannerMealRow(
                    day: key, meal: slot, entry: plan.slot(key, slot), canEdit: canEdit, recipes: recipes
                ) { target = PlannerEditTarget(weekId: weekId, part: .meal(key, slot)) }
            }

            if plan.dayNotes(key) != nil || canEdit {
                notesRow(
                    plan.dayNotes(key) ?? "+ Day note", isSet: plan.dayNotes(key) != nil, font: PlannerFont.small,
                    label: "\(PlannerText.day(key)) notes", symbol: nil, canEdit: canEdit, part: .dayNotes(key)
                )
            }
        }
        .padding(12)
        .background(Color.wispSurface, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            if isToday {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.wispPrimary.opacity(0.6), lineWidth: 1.5)
            }
        }
    }

    @ViewBuilder
    private func notesRow(
        _ text: String, isSet: Bool, font: Font, label: String, symbol: String?, canEdit: Bool,
        part: PlannerEditTarget.Part
    ) -> some View {
        let row = HStack(alignment: .firstTextBaseline, spacing: 6) {
            if let symbol { Text(symbol).font(font) }
            Text(text)
                .font(font)
                .foregroundStyle(isSet && part == .weekNotes ? Color.wispOnSurface : Color.wispOnSurfaceVariant)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())

        Group {
            if canEdit {
                Button { target = PlannerEditTarget(weekId: weekId, part: part) } label: { row }
                    .buttonStyle(.plain)
            } else {
                row
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(isSet ? text : "empty")
        .modifier(SpokenButton(isOn: canEdit) { target = PlannerEditTarget(weekId: weekId, part: part) })
    }
}

/// One meal. A recipe shows its current title and photo, or the title saved with the
/// plan when it can't be found, so a week is readable offline.
private struct PlannerMealRow: View {
    let day: MealPlanDayKey
    let meal: MealSlotKey
    let entry: MealPlanJSON.Object?
    let canEdit: Bool
    let recipes: RecipeRepository
    let onTap: () -> Void

    @State private var found: PlannerRecipe?
    @Environment(\.dynamicTypeSize) private var typeSize

    private var address: String? { PlannerRecipe.address(of: entry) }

    private var title: String? {
        guard let entry else { return nil }
        return address == nil ? PlannerRecipe.title(of: entry) : shown?.title ?? PlannerRecipe.title(of: entry)
    }

    private var shown: PlannerRecipe? {
        guard let address else { return nil }
        return found?.address == address ? found : PlannerRecipe.held(address, in: recipes)
    }

    var body: some View {
        Group {
            if canEdit {
                Button(action: onTap) { row }.buttonStyle(.plain)
            } else {
                row
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PlannerText.spoken(day, meal, title))
        .modifier(SpokenButton(isOn: canEdit, action: onTap))
        .accessibilityIdentifier("planner-\(day.rawValue)-\(meal.rawValue)")
        .task(id: address) {
            guard let address else { return }
            if shown == nil { found = await PlannerRecipe.find(address, in: recipes) }
            await PlannerRecipe.keepOnPhone(address, in: recipes)
        }
    }

    private var row: some View {
        // Side by side, or stacked when the text is large.
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
        return layout {
            Text(PlannerText.meal(meal).uppercased())
                .font(PlannerFont.label)
                .foregroundStyle(Color.wispOnSurfaceVariant)
                .frame(minWidth: typeSize.isAccessibilitySize ? nil : 84, alignment: .leading)
            HStack(spacing: 8) {
                content
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var content: some View {
        if let title {
            if let image = shown?.image {
                PlannerThumbnail(url: image, size: 28)
            }
            Text(title)
                .font(PlannerFont.body)
                .foregroundStyle(Color.wispOnSurface)
                .multilineTextAlignment(.leading)
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
        } else if canEdit {
            Image(systemName: "plus")
                .font(PlannerFont.small)
                .foregroundStyle(Color.wispOnSurfaceVariant)
            Text("Add").font(PlannerFont.body).foregroundStyle(Color.wispOnSurfaceVariant)
        } else {
            Text("—").font(PlannerFont.body).foregroundStyle(Color.wispOnSurfaceVariant)
        }
    }
}

/// A button to VoiceOver only while it does something. An action that does nothing
/// would still be announced as one.
private struct SpokenButton: ViewModifier {
    let isOn: Bool
    let action: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if isOn {
            content.accessibilityAddTraits(.isButton).accessibilityAction(.default, action)
        } else {
            content
        }
    }
}

struct PlannerThumbnail: View {
    let url: String
    let size: CGFloat

    static let pixels: CGFloat = 160

    var body: some View {
        RetryingAsyncImage(
            url: URL(string: url),
            maxPixelSize: Self.pixels,
            content: { $0.resizable().scaledToFill() },
            loading: { Color.wispSurfaceVariant },
            failure: { Color.wispSurfaceVariant }
        )
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size / 5))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A message under the header, with the one thing the cook can do about it.
struct PlannerNoticeRow: View {
    let text: String
    var weekLabel: String?
    var symbol = "exclamationmark.triangle.fill"
    var retryTitle = PlannerText.tryAgain
    var onRetry: (() -> Void)?
    var onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: symbol)
                .font(PlannerFont.small)
                .foregroundStyle(Color.wispOnSurfaceVariant)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let weekLabel {
                    Text(weekLabel)
                        .font(PlannerFont.small.weight(.semibold))
                        .foregroundStyle(Color.wispOnSurface)
                }
                Text(text)
                    .font(PlannerFont.small)
                    .foregroundStyle(Color.wispOnSurface)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            if let onRetry {
                Button(action: onRetry) {
                    Text(retryTitle)
                        .font(PlannerFont.small.weight(.semibold))
                        .foregroundStyle(Color.wispPrimary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(PlannerFont.small.weight(.semibold))
                        .foregroundStyle(Color.wispOnSurfaceVariant)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .frame(minHeight: 44)
        .background(Color.wispSurfaceVariant, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }
}

/// Both versions of a week that was changed in two places, and the choice between them.
/// Port of Android `NewerVersionNotice`.
struct PlannerConflictNotice: View {
    let text: String
    let showingOther: Bool
    let onShowOther: (Bool) -> Void
    let onKeepMine: () -> Void
    let onUseOther: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text)
                .font(PlannerFont.small)
                .foregroundStyle(Color.wispOnSurface)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("planner-notice-conflict")
            // One under the other when they don't fit, as with large text.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { showing; Spacer(minLength: 0); see }
                VStack(alignment: .leading, spacing: 0) { showing; see }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) { keep; use }
                VStack(alignment: .leading, spacing: 0) { keep; use }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.wispSurfaceVariant, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }

    private var showing: some View {
        Text(showingOther ? PlannerText.showingOther : PlannerText.showingMine)
            .font(PlannerFont.small.weight(.semibold))
            .foregroundStyle(Color.wispOnSurface)
            .accessibilityIdentifier("planner-conflict-showing")
    }

    private var see: some View {
        button(showingOther ? PlannerText.seeMine : PlannerText.seeOther, "planner-conflict-see") {
            onShowOther(!showingOther)
        }
    }

    private var keep: some View { button(PlannerText.keepMine, "planner-conflict-keep", action: onKeepMine) }
    private var use: some View { button(PlannerText.useOther, "planner-conflict-use", action: onUseOther) }

    private func button(_ title: String, _ id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(PlannerFont.small.weight(.semibold))
                .foregroundStyle(Color.wispPrimary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}
