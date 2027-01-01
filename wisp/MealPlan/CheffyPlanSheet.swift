import SwiftUI

/// Plan with Cheffy: the form, the wait and the preview. Port of Android
/// `CheffyPlanSheet.kt`.
struct CheffyPlanSheet: View {
    let model: CheffyPlanModel

    @FocusState private var isTyping: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        content
                        // Fixed at the bottom, it would leave no room at the largest sizes.
                        if typeSize.isAccessibilitySize { mainButton }
                    }
                    .padding(16)
                    .frame(maxWidth: 640, alignment: .leading)
                    .frame(maxWidth: .infinity)
                    .id("top")
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: model.step) { proxy.scrollTo("top", anchor: .top) }
                .onChange(of: model.message) { proxy.scrollTo("top", anchor: .top) }
            }
            .background(Color.wispBackground)
            .safeAreaInset(edge: .bottom) {
                if !typeSize.isAccessibilitySize, hasMainButton {
                    mainButton
                        .frame(maxWidth: 640)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                        .background(Color.wispBackground)
                }
            }
            .navigationTitle(CheffyPlanText.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.step == .form ? "Cancel" : "Close") { model.close() }
                        .accessibilityIdentifier("cheffy-close")
                }
                // The iPhone number pad has no key that closes it.
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { isTyping = false }
                }
            }
        }
        .interactiveDismissDisabled(model.blocksSwipe)
        .onChange(of: model.step) { _, step in
            isTyping = false
            announce(CheffyPlanText.announcement(step, meals: model.meals.count, notes: model.previewNotes))
        }
        .onChange(of: model.message) { _, message in announce(message) }
        .onChange(of: model.isSigning) { _, isSigning in
            if isSigning { announce(CheffyPlanText.signing) }
        }
    }

    private func announce(_ text: String?) {
        if let text { AccessibilityNotification.Announcement(text).post() }
    }

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case .opening, .closed:
            ProgressView().tint(Color.wispPrimary)
                .accessibilityLabel("Loading")
                .frame(maxWidth: .infinity, minHeight: 240)
        case .form:
            CheffyPlanFormView(form: Bindable(model).form, message: model.message, isTyping: $isTyping)
        case .askingConsent:
            AiConsentView(onAllow: model.allowConsent, onDecline: model.declineConsent)
        case .working:
            if model.isSigning {
                notice(.thinking, CheffyPlanText.signing, CheffyPlanText.signingBody)
            } else {
                CheffyPlanWorking()
            }
        case .membersOnly:
            notice(.neutral, CheffyPlanText.membersTitle, CheffyPlanText.membersBody)
            CookPlusMembershipLink().frame(maxWidth: .infinity)
        case .problem(let problem):
            notice(.concerned, CheffyPlanText.problem(problem), nil)
            secondary("Back", id: "cheffy-back") { model.editPreferences() }.frame(maxWidth: .infinity)
        case .preview:
            preview
        }
    }

    private func notice(_ expression: Cheffy.Expression, _ title: String, _ text: String?) -> some View {
        CheffyPlanNotice(expression: expression, title: title, text: text)
    }

    // MARK: - Buttons

    private var hasMainButton: Bool {
        switch model.step {
        case .form, .problem, .preview: true
        default: false
        }
    }

    @ViewBuilder
    private var mainButton: some View {
        switch model.step {
        case .form: primary(CheffyPlanText.title, id: "cheffy-submit", action: model.submit)
        case .problem: primary(PlannerText.tryAgain, id: "cheffy-retry", action: model.submit)
        case .preview: primary("Add to planner", id: "cheffy-add", action: model.add).disabled(!model.canAdd)
        default: EmptyView()
        }
    }

    private func primary(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(PlannerFont.title).frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color.wispPrimary)
        .accessibilityIdentifier(id)
    }

    private func secondary(_ title: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(PlannerFont.body.weight(.medium)).frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.wispPrimary)
        .accessibilityIdentifier(id)
    }

    // MARK: - Preview

    @ViewBuilder
    private var preview: some View {
        if let message = model.message {
            PlannerNoticeRow(text: message).accessibilityIdentifier("cheffy-message")
        }
        ForEach(model.previewNotes, id: \.self) { note in
            Text(note)
                .font(PlannerFont.small)
                .foregroundStyle(Color.wispOnSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
        }
        if model.meals.isEmpty {
            Text(CheffyPlanText.previewEmpty).font(PlannerFont.body).foregroundStyle(Color.wispOnSurfaceVariant)
        }
        ForEach(model.meals) { meal in
            CheffyPlanMealCard(meal: meal, onView: { model.view(meal) }, onRemove: { model.remove(meal) })
        }
        secondary("Edit preferences", id: "cheffy-edit") { model.editPreferences() }
    }
}

private struct CheffyPlanNotice: View {
    let expression: Cheffy.Expression
    let title: String
    let text: String?

    var body: some View {
        VStack(spacing: 8) {
            CheffyIcon(size: 72, expression: expression).accessibilityHidden(true)
            Text(title).font(PlannerFont.title).foregroundStyle(Color.wispOnSurface)
            if let text { Text(text).font(PlannerFont.body).foregroundStyle(Color.wispOnSurfaceVariant) }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
    }
}

/// The line changes while you wait. VoiceOver reads the fixed text only.
private struct CheffyPlanWorking: View {
    @State private var line = Cheffy.pickLine(Cheffy.thinkingLines)

    var body: some View {
        CheffyPlanNotice(expression: .cooking, title: line, text: CheffyPlanText.workingBody)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(CheffyPlanText.workingBody)
            .accessibilityIdentifier("cheffy-working")
            .task {
                while (try? await Task.sleep(for: .seconds(2.5))) != nil {
                    line = Cheffy.pickLine(Cheffy.thinkingLines, avoid: line)
                }
            }
    }
}

private struct CheffyPlanMealCard: View {
    let meal: MealPlanGeneration.Meal
    let onView: () -> Void
    let onRemove: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 10))
        layout {
            if let image = meal.image {
                PlannerThumbnail(url: image, size: 56)
            } else {
                Text("🍽")
                    .frame(width: 56, height: 56)
                    .background(Color.wispSurfaceVariant, in: RoundedRectangle(cornerRadius: 11))
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(PlannerText.day(meal.day)) · \(PlannerText.meal(meal.slot))")
                        .font(PlannerFont.small)
                        .foregroundStyle(Color.wispOnSurfaceVariant)
                    Text(meal.title).font(PlannerFont.title).foregroundStyle(Color.wispOnSurface)
                    if let reason = meal.reason {
                        Text(reason).font(PlannerFont.small).foregroundStyle(Color.wispOnSurfaceVariant)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                HStack(spacing: 20) {
                    button("View", action: onView)
                    button("Remove", action: onRemove)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(Color.wispSurface, in: RoundedRectangle(cornerRadius: 12))
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(PlannerFont.small.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.wispPrimary)
        .accessibilityLabel("\(title) \(CheffyPlanText.spoken(meal))")
        .accessibilityIdentifier("cheffy-\(title.lowercased())-\(meal.id)")
    }
}

// MARK: - Form

private struct CheffyPlanFormView: View {
    @Binding var form: CheffyPlanForm
    let message: String?
    var isTyping: FocusState<Bool>.Binding

    var body: some View {
        if let message { PlannerNoticeRow(text: message).accessibilityIdentifier("cheffy-message") }

        section("Meals to plan") {
            chips(MealSlotKey.allCases, { PlannerText.meal($0) }, isOn: { form.meals.contains($0) }) { form.toggle($0) }
        }
        section("Days") {
            chips(
                MealPlanDayKey.allCases, { String(PlannerText.day($0).prefix(3)) }, spoken: { PlannerText.day($0) },
                isOn: { form.days.contains($0) }
            ) { form.toggle($0) }
        }
        section("Quick preferences", hint: "Pick one or more. Cheffy will weigh them together.") {
            chips(MealPlanGeneration.Style.allCases, { $0.label }, isOn: { form.styles.contains($0) }) { form.toggle($0) }
        }
        section("Maximum cooking time") {
            field("Maximum cooking time", "Minutes (optional)", $form.maxMinutes, id: "cheffy-minutes").keyboardType(.numberPad)
        }
        section("Servings") {
            field("Servings", "Optional", $form.servings, id: "cheffy-servings").keyboardType(.numberPad)
        }
        section("Ingredients to avoid") {
            field("Ingredients to avoid", CheffyPlanText.avoidExample, $form.avoid, id: "cheffy-avoid")
            small(CheffyPlanText.avoidWarning)
        }
        section("Anything else?") {
            field(
                "Anything else?",
                "Keep weekdays easy. Give me something nicer Friday and Saturday. Don't use chicken more than twice.",
                $form.notes, axis: .vertical, id: "cheffy-notes"
            )
            .lineLimit(3...)
            .onChange(of: form.notes) { _, typed in
                let capped = MealPlanGeneration.capped(typed, MealPlanGeneration.maxNotes)
                if capped != typed { form.notes = capped }
            }
        }
        section("Recipe source") {
            ForEach(MealPlanGeneration.Source.allCases, id: \.self) { source in
                choice(CheffyPlanText.source(source), isOn: form.source == source) { form.source = source }
            }
        }
        section("Existing meals") {
            choice(
                "Fill empty slots", hint: "Leave meals that are already on the planner.",
                isOn: form.strategy == .fillEmpty
            ) { form.strategy = .fillEmpty }
            choice(
                "Replace selected slots", hint: "Overwrite the days and meals you chose above.",
                isOn: form.strategy == .replaceSelected
            ) { form.strategy = .replaceSelected }
        }
    }

    private func section(_ title: String, hint: String? = nil, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(PlannerFont.title)
                .foregroundStyle(Color.wispOnSurface)
                .accessibilityAddTraits(.isHeader)
            if let hint { small(hint) }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func small(_ text: String) -> some View {
        Text(text)
            .font(PlannerFont.small)
            .foregroundStyle(Color.wispOnSurfaceVariant)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func chips<Key: Hashable>(
        _ keys: [Key], _ label: @escaping (Key) -> String, spoken: ((Key) -> String)? = nil,
        isOn: @escaping (Key) -> Bool, toggle: @escaping (Key) -> Void
    ) -> some View {
        FlowLayout(spacing: 8) {
            ForEach(keys, id: \.self) { key in
                let on = isOn(key)
                Button { toggle(key) } label: {
                    HStack(spacing: 4) {
                        // Not by color alone.
                        if on { Image(systemName: "checkmark").font(PlannerFont.small) }
                        Text(label(key)).font(PlannerFont.body.weight(.medium))
                    }
                    .padding(.horizontal, 14)
                    .frame(minWidth: 44, minHeight: 44)
                    .foregroundStyle(on ? Color.wispPrimary : Color.wispOnSurface)
                    .background(on ? Color.wispPrimary.opacity(0.15) : Color.wispSurface, in: Capsule())
                    .overlay(Capsule().strokeBorder(on ? Color.wispPrimary : Color.wispOnSurfaceVariant.opacity(0.4)))
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(spoken?(key) ?? label(key))
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }

    private func field(
        _ label: String, _ example: String, _ text: Binding<String>, axis: Axis = .horizontal, id: String
    ) -> some View {
        TextField(label, text: text, prompt: Text(example), axis: axis)
            .font(PlannerFont.body)
            .focused(isTyping)
            .padding(12)
            .background(Color.wispSurface, in: RoundedRectangle(cornerRadius: 10))
            .accessibilityLabel(label)
            .accessibilityIdentifier(id)
    }

    private func choice(_ title: String, hint: String? = nil, isOn: Bool, choose: @escaping () -> Void) -> some View {
        Button(action: choose) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: isOn ? "largecircle.fill.circle" : "circle")
                    .font(PlannerFont.body)
                    .foregroundStyle(isOn ? Color.wispPrimary : Color.wispOnSurfaceVariant)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(PlannerFont.body).foregroundStyle(Color.wispOnSurface)
                    if let hint { small(hint) }
                }
                Spacer(minLength: 0)
            }
            .multilineTextAlignment(.leading)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
