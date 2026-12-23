import SwiftUI
import UIKit

/// The editor for one meal or one note. It belongs to the week, day and meal it was
/// opened for. If that week can't be edited any more, it stays open with Save off, so
/// typed text can still be copied.
struct PlannerEditorSheet: View {
    let store: PlannerStore
    let target: PlannerEditTarget
    let recipes: RecipeRepository
    let bookmarks: RecipeBookmarkRepository
    var onBrowseRecipes: () -> Void
    var onCreateRecipe: () -> Void

    @State private var text: String
    @State private var picking = false
    @State private var asksToDiscard = false
    @Environment(\.dismiss) private var dismiss

    private let original: String
    private let entry: MealPlanJSON.Object?

    init(
        store: PlannerStore, target: PlannerEditTarget, recipes: RecipeRepository,
        bookmarks: RecipeBookmarkRepository, onBrowseRecipes: @escaping () -> Void,
        onCreateRecipe: @escaping () -> Void
    ) {
        self.store = store
        self.target = target
        self.recipes = recipes
        self.bookmarks = bookmarks
        self.onBrowseRecipes = onBrowseRecipes
        self.onCreateRecipe = onCreateRecipe

        let plan = store.weeks[target.weekId]?.plan
        var entry: MealPlanJSON.Object?
        switch target.part {
        case .meal(let day, let meal):
            entry = plan?.slot(day, meal)
            original = entry?["type"]?.stringValue == "text" ? entry?["text"]?.stringValue ?? "" : ""
        case .dayNotes(let day):
            original = plan?.dayNotes(day) ?? ""
        case .weekNotes:
            original = plan?.notes ?? ""
        }
        self.entry = entry
        _text = State(initialValue: original)
    }

    private var canEdit: Bool { store.canEdit(target.weekId) }
    private var cleaned: String { PlannerText.clean(text) }
    private var isChanged: Bool { text != original }

    private var canSave: Bool {
        guard canEdit else { return false }
        // A meal is emptied with Clear. Saving an empty note removes it.
        if case .meal = target.part { return !cleaned.isEmpty }
        return true
    }

    private var title: String {
        switch target.part {
        case .meal(let day, let meal): "\(PlannerText.day(day)) · \(PlannerText.meal(meal))"
        case .dayNotes(let day): "\(PlannerText.day(day)) notes"
        case .weekNotes: "Week notes"
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !canEdit { PlannerNoticeRow(text: cannotEditText, symbol: "lock.fill") }
                    if case .meal = target.part { mealFields } else { noteField }
                }
                .padding(16)
            }
            .background(Color.wispBackground)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { if isChanged { asksToDiscard = true } else { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(!canSave)
                        .accessibilityIdentifier("planner-editor-save")
                }
            }
            .navigationDestination(isPresented: $picking) {
                RecipePickerView(
                    pubkey: store.pubkey, canPick: canEdit, recipes: recipes, bookmarks: bookmarks,
                    onPick: pick,
                    onBrowseRecipes: { dismiss(); onBrowseRecipes() },
                    onCreateRecipe: { dismiss(); onCreateRecipe() }
                )
            }
        }
        .presentationDetents([.medium, .large])
        .background(SwipeDownGuard(isOn: isChanged) { asksToDiscard = true })
        .confirmationDialog("Discard your changes?", isPresented: $asksToDiscard, titleVisibility: .visible) {
            Button("Discard changes", role: .destructive) { dismiss() }
            Button("Keep editing", role: .cancel) {}
        }
    }

    private var cannotEditText: String {
        if store.conflicts[target.weekId] != nil { return PlannerText.choiceNeeded }
        return switch store.weeks[target.weekId] {
        case .loaded: PlannerText.readOnly
        case .decryptFailed: PlannerText.locked
        default: PlannerText.notConfirmedWithPlan
        }
    }

    // MARK: - Fields

    @ViewBuilder
    private var mealFields: some View {
        let recipeTitle = PlannerRecipe.address(of: entry).flatMap { address in
            PlannerRecipe.held(address, in: recipes)?.title ?? entry.flatMap(PlannerRecipe.title)
        }
        if let recipeTitle {
            Text("🍽 \(recipeTitle)")
                .font(PlannerFont.body)
                .foregroundStyle(Color.wispOnSurfaceVariant)
                .accessibilityLabel(recipeTitle)
        }
        Button { picking = true } label: {
            Label(recipeTitle == nil ? "Add recipe" : "Replace recipe", systemImage: "fork.knife")
                .font(PlannerFont.body.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Color.wispSurfaceVariant.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.wispPrimary)
        .disabled(!canEdit)
        .accessibilityIdentifier("planner-editor-recipe")

        TextField("e.g. Leftovers, Eating out…", text: $text)
            .font(PlannerFont.body)
            .submitLabel(.done)
            .onSubmit { if canSave, isChanged { save() } }
            .padding(12)
            .background(Color.wispSurface, in: RoundedRectangle(cornerRadius: 10))
            .accessibilityIdentifier("planner-editor-text")

        if entry != nil {
            Button("Clear", role: .destructive, action: clear)
                .font(PlannerFont.body)
                .frame(minWidth: 44, minHeight: 44)
                .disabled(!canEdit)
                .accessibilityIdentifier("planner-editor-clear")
        }
    }

    private var noteField: some View {
        TextField(
            target.part == .weekNotes ? "Notes for this week…" : "Notes for this day…",
            text: $text, axis: .vertical
        )
        .font(PlannerFont.body)
        .lineLimit(3...)
        .padding(12)
        .background(Color.wispSurface, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityIdentifier("planner-editor-text")
    }

    // MARK: - Actions

    private func save() {
        guard canSave else { return }
        switch target.part {
        case .meal(let day, let meal): apply(.setSlot(day, meal, PlannerMutations.textSlot(cleaned)))
        case .dayNotes(let day): apply(.dayNotes(day, cleaned))
        case .weekNotes: apply(.weekNotes(cleaned))
        }
    }

    private func clear() {
        guard case .meal(let day, let meal) = target.part else { return }
        apply(.clearSlot(day, meal))
    }

    private func pick(_ recipe: PlannerRecipe) {
        guard case .meal(let day, let meal) = target.part else { return }
        apply(.setSlot(day, meal, RecipePickerLogic.entry(recipe)))
    }

    private func apply(_ edit: PlannerEdit) {
        // The week may have become read-only since the button was drawn.
        guard canEdit else { return }
        store.edit(target.weekId, edit)
        dismiss()
    }
}

/// While on, swiping the sheet down calls `onAttempt` instead of closing it. SwiftUI
/// can block the swipe but doesn't say it happened, so this stands in front of the
/// sheet's own delegate and passes everything else on to it.
private struct SwipeDownGuard: UIViewControllerRepresentable {
    let isOn: Bool
    let onAttempt: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.delegate.isOn = isOn
        controller.delegate.onAttempt = onAttempt
        controller.install()
    }

    final class Controller: UIViewController {
        let delegate = Delegate()

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            install()
        }

        func install() {
            var root: UIViewController = self
            while let parent = root.parent { root = parent }
            guard root.presentingViewController != nil, let presentation = root.presentationController,
                  presentation.delegate !== delegate else { return }
            delegate.original = presentation.delegate
            presentation.delegate = delegate
        }
    }

    final class Delegate: NSObject, UIAdaptivePresentationControllerDelegate {
        var isOn = false
        var onAttempt: () -> Void = {}
        nonisolated(unsafe) weak var original: UIAdaptivePresentationControllerDelegate?

        func presentationControllerShouldDismiss(_ controller: UIPresentationController) -> Bool {
            !isOn && original?.presentationControllerShouldDismiss?(controller) ?? true
        }

        func presentationControllerDidAttemptToDismiss(_ controller: UIPresentationController) {
            if isOn { onAttempt() } else { original?.presentationControllerDidAttemptToDismiss?(controller) }
        }

        override nonisolated func responds(to selector: Selector!) -> Bool {
            super.responds(to: selector) || original?.responds(to: selector) == true
        }

        override nonisolated func forwardingTarget(for selector: Selector!) -> Any? {
            original?.responds(to: selector) == true ? original : super.forwardingTarget(for: selector)
        }
    }
}
