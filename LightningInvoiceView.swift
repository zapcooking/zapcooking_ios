import SwiftUI
import UIKit
import Combine

/// Hosts a BOLT11 invoice found in note content: decodes it, keeps the clock
/// behind the expiry label, and owns the Pay / QR sheets and the card's
/// settled state. The drawing — every state the card can show — is
/// `LightningInvoiceCardBody`, which the screenshot harness renders directly.
struct LightningInvoiceView: View {
    let invoice: String
    let amountSats: Int64?
    let summary: String?
    var isPreview: Bool = false
    /// The author of the note carrying the invoice and that note's id — the
    /// target of "Zap N sats instead". Both stay nil where there is no note
    /// to zap: a profile bio, a draft, the composer preview.
    var authorPubkey: String? = nil
    var eventId: String? = nil
    /// The author's lightning address as the host already knows it. Looked
    /// up in the profile repository at tap time when nil.
    var authorLud16: String? = nil

    @Environment(WalletStore.self) private var walletStore: WalletStore?
    @State private var showSendSheet = false
    @State private var showWalletSetupPrompt = false
    @State private var showZapWalletSetupPrompt = false
    @State private var showQR = false
    @State private var now = Date()
    @State private var state = LightningInvoiceCardState()
    @State private var resolvingRecipient = false
    @State private var zapStore = ZapAnimationStore.shared

    private let timer = Timer.publish(every: 30, on: .main, in: .common).autoconnect()
    private let decoded: Bolt11.DecodedInvoice?

    init(
        invoice: String,
        amountSats: Int64?,
        summary: String?,
        isPreview: Bool = false,
        authorPubkey: String? = nil,
        eventId: String? = nil,
        authorLud16: String? = nil
    ) {
        self.invoice = invoice
        self.amountSats = amountSats
        self.summary = summary
        self.isPreview = isPreview
        self.authorPubkey = authorPubkey
        self.eventId = eventId
        self.authorLud16 = authorLud16
        self.decoded = Bolt11.decode(invoice)
    }

    private var secondsRemaining: Int64? {
        guard let d = decoded else { return nil }
        return d.timestamp + d.expiry - Int64(now.timeIntervalSince1970)
    }

    /// Off the clock, or because the wallet said so when Pay was tapped.
    private var isExpired: Bool {
        (secondsRemaining ?? Int64.max) <= 0 || state.refusal == .expired
    }

    private var isOwnNote: Bool {
        authorPubkey != nil && authorPubkey == NostrKey.load()?.pubkey
    }

    private var isWatchOnly: Bool {
        NostrKey.load().map { NostrKey.isWatchOnly(pubkey: $0.pubkey) } ?? false
    }

    private var offersZapInstead: Bool {
        state.zapPillAvailable && InvoiceZapInstead.isOffered(
            amountSats: amountSats,
            hasNoteContext: authorPubkey != nil && eventId != nil,
            isOwnNote: isOwnNote,
            isPreview: isPreview,
            isUnpayable: isExpired || state.refusal != nil,
            zapsOnPosts: ZapGate.postZapVisible(),
            isWatchOnly: isWatchOnly
        )
    }

    /// The zap is out: a zap for this note is already in flight, or the
    /// author's lightning address is still being looked up.
    private var isZapping: Bool {
        resolvingRecipient || eventId.map { zapStore.inFlight.contains($0) } == true
    }

    var body: some View {
        LightningInvoiceCardBody(
            amountSats: amountSats,
            summary: summary,
            secondsRemaining: secondsRemaining,
            isPreview: isPreview,
            isExpired: isExpired,
            state: state,
            offersZapInstead: offersZapInstead,
            isZapping: isZapping,
            onCopy: {
                UIPasteboard.general.string = invoice
                QuickFollowToast.shared.show("Copied")
            },
            onPay: payTapped,
            onShowQR: { showQR = true },
            onZapInstead: zapInsteadTapped
        )
        .onReceive(timer) { _ in now = Date() }
        .sheet(isPresented: $showQR) {
            VStack(spacing: 20) {
                Text("Lightning Invoice")
                    .font(.headline)
                QRCodeImage(payload: invoice.uppercased(), sideLength: 260)
                if let sats = amountSats {
                    Text(CurrencyFormatter.full(sats: sats))
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Color.wispZapColor)
                }
                if let summary, !summary.isEmpty {
                    Text(summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(24)
            .presentationDetents([.medium])
        }
        .sheet(isPresented: $showSendSheet) {
            if let store = walletStore {
                NavigationStack {
                    SendInvoiceSheet(
                        store: store,
                        dismiss: { showSendSheet = false },
                        initialInvoice: invoice,
                        onPaid: { state = state.updated { $0.paySucceeded() } },
                        onRefused: { refusal in
                            state = state.updated { $0.payRefused(refusal) }
                        }
                    )
                }
            }
        }
        .confirmationDialog(
            "Set up a wallet to pay invoices",
            isPresented: $showWalletSetupPrompt,
            titleVisibility: .visible
        ) {
            Button("Set Up Wallet") {
                NotificationCenter.default.post(name: .openWalletTab, object: nil)
            }
            Button("Open in External Wallet") {
                if let url = URL(string: "lightning:\(invoice)") {
                    UIApplication.shared.open(url)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Connect a Lightning wallet (Spark or NWC) from the Wallet tab to pay invoices in-app, or open this invoice in an external wallet.")
        }
        .walletSetupPrompt(isPresented: $showZapWalletSetupPrompt)
    }

    private func payTapped() {
        if let store = walletStore, store.mode != nil {
            showSendSheet = true
        } else {
            showWalletSetupPrompt = true
        }
    }

    private func zapInsteadTapped() {
        guard !isZapping, let sats = amountSats else { return }
        // Asked before arming: a reader with no wallet should hear it on the
        // first tap, not after confirming a large zap.
        guard let keypair = NostrKey.load(), let store = walletStore, ZapRoute.walletReady(store) else {
            showZapWalletSetupPrompt = true
            return
        }
        if InvoiceZapInstead.exceedsMaxZap(amountSats: sats) {
            state = state.updated {
                $0.zapFailed(message: InvoiceZapInstead.maxZapErrorMessage, definitive: true)
            }
            return
        }
        let needsConfirm = InvoiceZapInstead.needsConfirm(amountSats: sats)
        let sends = state.zapTapSends(needsConfirm: needsConfirm)
        state = state.updated { $0.tapZapPill(needsConfirm: needsConfirm) }
        if sends {
            sendZapInstead(sats: sats, keypair: keypair, store: store)
        }
    }

    /// A zap of the invoice's amount to the note's author, on the note that
    /// carried the invoice. Handed to `ZapAnimationStore` so it outlives this
    /// view and runs the same pulse, burst and toast as any other zap.
    private func sendZapInstead(sats: Int64, keypair: Keypair, store: WalletStore) {
        guard let authorPubkey, let eventId else { return }
        let dispatch: (String?) -> Void = { lud16 in
            zapStore.send(
                keypair: keypair,
                wallet: store,
                recipientPubkey: authorPubkey,
                recipientLud16: lud16,
                eventId: eventId,
                amountSats: sats,
                message: "",
                onSuccessSats: { _ in
                    state = state.updated { $0.zapSucceeded() }
                },
                onFailure: { failure in
                    state = state.updated {
                        $0.zapFailed(
                            message: ZapAnimationStore.friendlyMessage(for: failure.localizedDescription),
                            definitive: InvoiceZapInstead.isDefinitive(failure)
                        )
                    }
                }
            )
        }
        if let knownLud16 = authorLud16 {
            dispatch(knownLud16)
        } else {
            resolvingRecipient = true
            Task { @MainActor in
                let lud16 = await ProfileRepository.shared.ensure([authorPubkey])[authorPubkey]?.lud16
                resolvingRecipient = false
                dispatch(lud16)
            }
        }
    }
}

/// One Lightning invoice card, drawn for the state it is in: the amount and
/// expiry, Pay / Copy / QR, and — once the invoice can no longer be paid —
/// "Zap N sats instead", which sends the same amount to the note's author.
struct LightningInvoiceCardBody: View {
    let amountSats: Int64?
    let summary: String?
    /// Until the invoice expires. Nil when it did not decode, which hides the label.
    let secondsRemaining: Int64?
    let isPreview: Bool
    let isExpired: Bool
    let state: LightningInvoiceCardState
    let offersZapInstead: Bool
    let isZapping: Bool
    let onCopy: () -> Void
    let onPay: () -> Void
    let onShowQR: () -> Void
    let onZapInstead: () -> Void

    private var isPayDisabled: Bool {
        isExpired || isPreview || state.settlement != nil
    }

    private var expiryText: String {
        guard let secondsRemaining, !isExpired else { return "Expired" }
        if secondsRemaining < 60 { return "< 1m left" }
        if secondsRemaining < 3600 { return "\(secondsRemaining / 60)m left" }
        let h = secondsRemaining / 3600
        if h < 24 { return "\(h)h left" }
        return "\(h / 24)d left"
    }

    private var expiryColor: Color {
        guard let secondsRemaining, !isExpired else { return .red }
        if secondsRemaining <= 300 { return .red }
        if secondsRemaining < 3600 { return .orange }
        return Color(uiColor: .secondaryLabel)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "bolt.fill")
                    .foregroundStyle(Color.wispZapColor)
                Text("Lightning Invoice")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                if let settlement = state.settlement {
                    Text(settlement == .paid ? "Paid ✓" : "Zapped ✓")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                } else if secondsRemaining != nil {
                    Text(expiryText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(expiryColor)
                }
            }

            // Amount — large, centred
            if let sats = amountSats {
                Text(CurrencyFormatter.full(sats: sats))
                    .font(.title.weight(.bold))
                    .foregroundStyle(Color.wispZapColor)
                    .frame(maxWidth: .infinity, alignment: .center)
            }

            // Description
            if let summary, !summary.isEmpty {
                Text(summary)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(4)
            }

            // Buttons
            HStack(spacing: 10) {
                Button(action: onCopy) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .background(Color.wispSurfaceVariant, in: Circle())
                }
                .buttonStyle(.plain)

                Button(action: onPay) {
                    Label(state.settlement == .paid ? "Paid" : state.settlement == .zapped ? "Zapped" : "Pay",
                          systemImage: state.settlement == nil ? "bolt.fill" : "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(
                            isPayDisabled ? Color.wispZapColor.opacity(0.3) : Color.wispZapColor,
                            in: Capsule()
                        )
                        .foregroundStyle(isPayDisabled ? Color.white.opacity(0.5) : .white)
                }
                .buttonStyle(.plain)
                .disabled(isPayDisabled || isZapping)

                Button(action: onShowQR) {
                    Image(systemName: "qrcode")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .background(Color.wispSurfaceVariant, in: Circle())
                }
                .buttonStyle(.plain)
            }

            if let error = state.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("invoice-card-error")
            }

            // The invoice can't be paid; the same amount can still reach the
            // author as a zap on the note that carried it.
            if offersZapInstead, let sats = amountSats {
                zapInsteadPill(sats: sats)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.wispSurfaceVariant.opacity(0.4))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(Color.wispZapColor.opacity(0.4), lineWidth: 1)
        )
        // A container in its own right, so its identifier names the card for
        // UI tests without replacing the identifiers of what is inside it.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("invoice-card")
    }

    /// Filled like the Pay pill, except for a zap that still needs its
    /// confirm: that one is outlined until it is armed.
    private func zapInsteadPill(sats: Int64) -> some View {
        let outlined = !state.zapArmed && InvoiceZapInstead.needsConfirm(amountSats: sats)
        return Button(action: onZapInstead) {
            HStack(spacing: 6) {
                if isZapping {
                    ProgressView()
                        .tint(.white)
                        .scaleEffect(0.7)
                    Text("Zapping…")
                } else if state.zapArmed {
                    Text("Send zap")
                } else {
                    Image(systemName: "bolt.fill")
                    Text(InvoiceZapInstead.pillLabel(amountSats: sats))
                }
            }
            .font(.subheadline.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(outlined ? Color.clear : Color.wispZapColor, in: Capsule())
            .foregroundStyle(outlined ? Color.wispZapColor : .white)
            .overlay(
                Capsule()
                    .strokeBorder(Color.wispZapColor, lineWidth: outlined ? 1 : 0)
            )
        }
        .buttonStyle(.plain)
        .disabled(isZapping)
        .accessibilityIdentifier("invoice-zap-instead")
    }
}
