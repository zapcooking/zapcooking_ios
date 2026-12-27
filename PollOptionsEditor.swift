import SwiftUI

/// Duration presets for the poll end-date chip row.
enum PollDurationPreset: CaseIterable, Identifiable {
    case oneHour, sixHours, twelveHours, oneDay, threeDays, sevenDays

    var id: Self { self }

    var label: String {
        switch self {
        case .oneHour:     return "1h"
        case .sixHours:    return "6h"
        case .twelveHours: return "12h"
        case .oneDay:      return "1d"
        case .threeDays:   return "3d"
        case .sevenDays:   return "7d"
        }
    }

    var seconds: TimeInterval {
        switch self {
        case .oneHour:     return 3_600
        case .sixHours:    return 6 * 3_600
        case .twelveHours: return 12 * 3_600
        case .oneDay:      return 24 * 3_600
        case .threeDays:   return 3 * 24 * 3_600
        case .sevenDays:   return 7 * 24 * 3_600
        }
    }
}

/// Inline composer block shown when `pollEnabled` is true. Lets the user pick
/// Standard vs Zap, edit 2–10 option labels, toggle single/multi-choice (standard
/// only), and set min/max sats (zap only). Duration is chosen via a preset chip
/// row that defaults to 1 day; ∞ removes the end date; Custom reveals a DatePicker.
struct PollOptionsEditor: View {
    @Bindable var viewModel: ComposeViewModel

    @State private var minSatsText: String = ""
    @State private var maxSatsText: String = ""
    // The duration choice (preset / ∞ / custom date) lives on the view model
    // — see `ComposeViewModel.pollDurationPreset` — because this editor is
    // torn down whenever the poll is toggled off.

    private static let endDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("Poll type", selection: Binding(
                get: { viewModel.isZapPoll },
                set: { newValue in
                    if newValue != viewModel.isZapPoll { viewModel.toggleZapPoll() }
                }
            )) {
                Text("Standard").tag(false)
                Text("Zap").tag(true)
            }
            .pickerStyle(.segmented)

            // Polls publish as a dedicated kind (1068 / zap poll), which
            // clients without poll support hide from feeds entirely.
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("On clients that don't display polls, this post won't be visible.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 8) {
                ForEach(viewModel.pollOptions.indices, id: \.self) { idx in
                    HStack(spacing: 8) {
                        TextField("Option \(idx + 1)", text: Binding(
                            get: { viewModel.pollOptions[idx] },
                            set: { viewModel.updatePollOption(at: idx, $0) }
                        ))
                        .textFieldStyle(.roundedBorder)
                        if viewModel.pollOptions.count > 2 {
                            Button {
                                viewModel.removePollOption(at: idx)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                if viewModel.pollOptions.count < 10 {
                    Button {
                        viewModel.addPollOption()
                    } label: {
                        Label("Add option", systemImage: "plus.circle")
                            .font(.subheadline)
                            .foregroundStyle(Color.wispPrimary)
                    }
                    .buttonStyle(.plain)
                }
            }

            if viewModel.isZapPoll {
                zapControls
            } else {
                standardControls
            }

            durationRow
        }
        .padding(12)
        .background(Color.wispSurfaceVariant.opacity(0.3),
                    in: RoundedRectangle(cornerRadius: 12))
        .onAppear {
            // A reopened draft may already have limits; the fields start empty.
            minSatsText = viewModel.zapPollMinSats.map(String.init) ?? ""
            maxSatsText = viewModel.zapPollMaxSats.map(String.init) ?? ""
            // Stamp the default only for a fresh composer: a preset chosen but
            // no end timestamp yet. Anything the user already picked — another
            // preset, ∞ (preset nil), or a custom date — is left exactly as is
            // when this editor is re-mounted.
            if viewModel.pollEndsAt == nil,
               !viewModel.pollDurationIsCustom,
               let preset = viewModel.pollDurationPreset {
                applyPreset(preset)
            }
        }
    }

    static func label(seconds: Int) -> String {
        if seconds >= 86_400 { return "\(seconds / 86_400)d" }
        return seconds >= 3_600 ? "\(seconds / 3_600)h" : "\(max(1, seconds / 60))m"
    }

    private var standardControls: some View {
        Toggle(isOn: Binding(
            get: { viewModel.pollType == .multiplechoice },
            set: { _ in viewModel.togglePollType() }
        )) {
            Text("Multiple choice").font(.subheadline)
        }
        .tint(Color.wispPrimary)
    }

    private var zapControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TextField("Min sats", text: $minSatsText)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                    .onChange(of: minSatsText) { _, new in
                        viewModel.zapPollMinSats = Int(new)
                    }
                TextField("Max sats", text: $maxSatsText)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.numberPad)
                    .onChange(of: maxSatsText) { _, new in
                        viewModel.zapPollMaxSats = Int(new)
                    }
            }
            Text("Optional. Voters can zap any amount within this range.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var durationRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Duration")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(PollDurationPreset.allCases) { preset in
                        chip(label: preset.label, selected: viewModel.pollDurationPreset == preset && !viewModel.pollDurationIsCustom) {
                            viewModel.pollDurationIsCustom = false
                            applyPreset(preset)
                        }
                    }
                    // From a draft made in an app that offers other lengths.
                    if let other = viewModel.pollOtherLength {
                        chip(label: Self.label(seconds: other), selected: viewModel.pollLength == other) {
                            viewModel.pollDurationIsCustom = false
                            viewModel.pollDurationPreset = nil
                            viewModel.pollIsOpenEnded = false
                            viewModel.setPollEndsAt(NostrClock.now() + other)
                        }
                    }
                    chip(label: "∞", selected: viewModel.pollLength == nil && !viewModel.pollDurationIsCustom) {
                        viewModel.pollDurationIsCustom = false
                        viewModel.pollDurationPreset = nil
                        viewModel.pollIsOpenEnded = true
                        viewModel.setPollEndsAt(nil)
                    }
                }
                .padding(.vertical, 2)
            }

            Toggle(isOn: $viewModel.pollDurationIsCustom) {
                Text("Custom end date")
                    .font(.subheadline)
            }
            .tint(Color.wispPrimary)
            .onChange(of: viewModel.pollDurationIsCustom) { _, custom in
                if custom {
                    viewModel.pollDurationPreset = nil
                    viewModel.setPollEndsAt(Int(viewModel.pollCustomEndDate.timeIntervalSince1970))
                } else {
                    applyPreset(.oneDay)
                }
            }

            if viewModel.pollDurationIsCustom {
                DatePicker(
                    "",
                    selection: $viewModel.pollCustomEndDate,
                    in: Date()...,
                    displayedComponents: [.date, .hourAndMinute]
                )
                .labelsHidden()
                .onChange(of: viewModel.pollCustomEndDate) { _, new in
                    viewModel.setPollEndsAt(Int(new.timeIntervalSince1970))
                }
            }

            // As it will be published: for a scheduled poll a preset counts
            // from the publish time, not from now.
            if let endsAt = viewModel.pollEndsAtForPublish {
                let endDate = Date(timeIntervalSince1970: TimeInterval(endsAt))
                Text("Ends \(Self.endDateFormatter.string(from: endDate))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("poll-ends")
            }
            if viewModel.pollClosesBeforeScheduledPublish {
                Text(ComposeViewModel.pollClosesBeforePublishMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("poll-closes-early")
            }
        }
    }

    private func chip(label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(selected ? Color.white : Color.wispPrimary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    selected ? Color.wispPrimary : Color.wispPrimary.opacity(0.12),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    private func applyPreset(_ preset: PollDurationPreset) {
        viewModel.pollDurationPreset = preset
        let ts = Int(Date().addingTimeInterval(preset.seconds).timeIntervalSince1970)
        viewModel.setPollEndsAt(ts)
    }
}
