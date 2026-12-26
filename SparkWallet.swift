import Foundation
import BreezSdkSpark
import BigNumber
import CryptoKit
import os

/// What the confirm step shows before a payment fires: the fee, and whether
/// Spark will convert USDB to Bitcoin to fund it. Phase 4 of the stablecoin
/// plan — the SDK auto-converts on send when sats are short; the disclosure
/// exists so that conversion is confirmed, not silent.
struct SendPaymentPreview: Equatable {
    let feeSats: UInt64
    /// True when Spark will convert USDB → BTC to fund this payment.
    let willConvert: Bool
}

/// What the send screen does once the preview is back.
enum SendPreviewStep {
    case pay
    case confirm(SendPaymentPreview)
    /// Show why, and ask for nothing more until the member taps again.
    case stop(WalletError)

    init(_ result: Result<SendPaymentPreview?, WalletError>) {
        switch result {
        case .success(.some(let preview)) where preview.willConvert: self = .confirm(preview)
        case .success: self = .pay
        case .failure(let error): self = .stop(error)
        }
    }
}

/// Bridges the SDK's buffered log lines into the unified log so connect
/// failures carry their real cause instead of a terse one-liner. Registered
/// via `initLogging` before the first connect; lives at file scope because
/// the SDK invokes it from Rust worker threads. The SDK's `Logger` protocol
/// is class-constrained, hence `final class`.
private let sparkSdkLog = os.Logger(subsystem: "wisp", category: "breez-sdk")

private final class SparkSdkLogBridge: BreezSdkSpark.Logger {
    func log(l: LogEntry) {
        sparkSdkLog.log("\(l.level, privacy: .public): \(l.line, privacy: .public)")
    }
}

/// Embedded self-custodial Lightning wallet via the Breez Spark SDK.
/// Mirrors the Android `SparkRepository` semantics: the mnemonic is the source of truth
/// (stored in Keychain), the SDK is reconnected each launch, and balance / payments
/// are surfaced via async streams.
@MainActor
final class SparkWallet: Wallet {
    private let pubkey: String
    private var sdk: BreezSdk?
    private var listenerId: String?
    /// The SDK buffers its own log lines until a logger is registered via
    /// `initLogging`; without it every connect failure surfaces only as a
    /// terse "Connection failed: …" with nothing behind it.
    private static var sdkLoggingInitialized = false

    /// Register the SDK's log stream once, before the first connect, so its
    /// buffered lines flush into the unified log.
    static func initializeSdkLogging() {
        guard !sdkLoggingInitialized else { return }
        sdkLoggingInitialized = true
        do {
            try initLogging(logDir: nil, appLogger: SparkSdkLogBridge(), logFilter: "info")
        } catch {
            sparkSdkLog.error("initLogging failed: \(error.localizedDescription)")
        }
    }

    private(set) var balanceMsats: Int64?
    /// The wallet's USD (USDB) stablecoin balance and whether USD mode is on.
    /// Never summed with [balanceMsats] — sats and tokens are distinct piles
    /// of money. Nil before the first balance refresh.
    private(set) var stableBalance: StableBalanceState?
    private(set) var isConnected: Bool = false
    /// Whether a full sync has landed this session. Until it has, a zero from
    /// the SDK means "nothing loaded yet", not "no funds".
    private var hasSyncedOnce = false

    let statusLog: AsyncStream<String>
    let paymentReceived: AsyncStream<Int64>
    let balanceUpdates: AsyncStream<Int64>
    private let statusContinuation: AsyncStream<String>.Continuation
    private let paymentContinuation: AsyncStream<Int64>.Continuation
    private let balanceContinuation: AsyncStream<Int64>.Continuation

    init(pubkey: String) {
        self.pubkey = pubkey
        var sCont: AsyncStream<String>.Continuation!
        self.statusLog = AsyncStream { c in sCont = c }
        self.statusContinuation = sCont
        var pCont: AsyncStream<Int64>.Continuation!
        self.paymentReceived = AsyncStream { c in pCont = c }
        self.paymentContinuation = pCont
        var bCont: AsyncStream<Int64>.Continuation!
        self.balanceUpdates = AsyncStream { c in bCont = c }
        self.balanceContinuation = bCont
    }

    // MARK: - Mnemonic management

    func hasConnection() -> Bool {
        WalletKeychain.loadSparkMnemonic(for: pubkey) != nil
    }

    func loadMnemonic() -> String? {
        WalletKeychain.loadSparkMnemonic(for: pubkey)
    }

    /// A different phrase already stored is kept. Throws if that or the save fails; nothing has changed then.
    func saveMnemonic(_ mnemonic: String) throws {
        try WalletKeychain.saveSparkMnemonic(Nip78Backup.normalizeMnemonic(mnemonic), for: pubkey)
        UserDefaults.standard.removeObject(forKey: "spark_seed_acked_\(pubkey)")
    }

    func clearMnemonic() {
        WalletKeychain.deleteSparkMnemonic(for: pubkey)
        UserDefaults.standard.removeObject(forKey: "spark_seed_acked_\(pubkey)")
        balanceMsats = nil
        stableBalance = nil
        isConnected = false
    }

    // MARK: - nsec-derived default wallet

    /// Derive the default Spark wallet deterministically from the user's Nostr
    /// private key so it is recoverable on any device by signing in with the
    /// same key. The mnemonic is HKDF-SHA256(privkey) → 16 bytes entropy →
    /// BIP-39, matching Android `Keys.deriveSparkEntropy` /
    /// `SparkRepository.generateDefaultFromPrivkey`.
    @discardableResult
    func generateDefaultFromPrivkey(_ privkey: Data) throws -> String {
        let entropy = Self.deriveSparkEntropy(privkey: privkey)
        let mnemonic = try Bip39.mnemonic(fromEntropy: entropy)
        try saveMnemonic(mnemonic)
        return mnemonic
    }

    /// True when the currently-saved mnemonic matches the deterministic
    /// `Bip39.mnemonic(fromEntropy: deriveSparkEntropy(privkey))` for this
    /// account — i.e. the wallet is recoverable on any device by signing
    /// in with the same key. Computed by comparing the stored mnemonic
    /// against the deterministic derivation rather than reading a sticky
    /// flag, so a wallet restored from a non-default NIP-78 backup
    /// correctly reports `false` even on a device where the user had
    /// previously generated the default wallet (a stale flag was
    /// surfacing the "default wallet" banner over a non-default
    /// restored wallet).
    func isDefaultWallet(privkey: Data) -> Bool {
        guard let current = loadMnemonic() else { return false }
        let entropy = Self.deriveSparkEntropy(privkey: privkey)
        guard let derived = try? Bip39.mnemonic(fromEntropy: entropy) else { return false }
        return Nip78Backup.normalizeMnemonic(current) == Nip78Backup.normalizeMnemonic(derived)
    }

    /// HKDF-SHA256 entropy derivation. Byte-for-byte equivalent to Android
    /// `Keys.deriveSparkEntropy`: PRK = HMAC-SHA256(salt: "wisp-spark-wallet-v1",
    /// ikm: privkey); OKM = HKDF-Expand(PRK, info: "entropy", 16).
    private static func deriveSparkEntropy(privkey: Data) -> Data {
        precondition(privkey.count == 32, "Private key must be 32 bytes")
        let prk = HKDF<SHA256>.extract(
            inputKeyMaterial: SymmetricKey(data: privkey),
            salt: Data("wisp-spark-wallet-v1".utf8)
        )
        let okm = HKDF<SHA256>.expand(
            pseudoRandomKey: prk,
            info: Data("entropy".utf8),
            outputByteCount: 16
        )
        return okm.withUnsafeBytes { Data($0) }
    }

    func isSeedBackupAcknowledged() -> Bool {
        UserDefaults.standard.bool(forKey: "spark_seed_acked_\(pubkey)")
    }

    func setSeedBackupAcknowledged(_ acked: Bool) {
        UserDefaults.standard.set(acked, forKey: "spark_seed_acked_\(pubkey)")
    }

    // MARK: - Lifecycle

    private var storageDir: String {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = support.appendingPathComponent("spark_data", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.path
    }

    func connect() async {
        guard let mnemonic = loadMnemonic() else {
            emit("No mnemonic configured")
            return
        }
        guard BreezConfig.hasApiKey else {
            emit("Breez API key missing — set BREEZ_API_KEY in Secrets.xcconfig")
            return
        }

        emit("Initializing Spark SDK…")
        SparkWallet.initializeSdkLogging()

        do {
            let seed = Seed.mnemonic(mnemonic: mnemonic, passphrase: nil)
            var config = defaultConfig(network: Network.mainnet)
            config.apiKey = BreezConfig.apiKey
            config.lnurlDomain = BreezConfig.lnurlDomain
            // Register USDB so the SDK can run the Bitcoin↔USDB conversions
            // behind the opt-in USD balance. Declaring the token does nothing
            // on its own — nothing converts until the user turns USD mode on
            // via setStableBalanceEnabled(_:), which is what sets
            // `UserSettings.stableBalanceActiveLabel`. Omitting
            // defaultActiveLabel keeps it deactivated at connect.
            config.stableBalanceConfig = StableBalanceConfig(
                tokens: [
                    StableBalanceToken(
                        label: BreezConfig.usdBalanceLabel,
                        tokenIdentifier: BreezConfig.usdTokenIdentifier
                    )
                ]
            )

            let sdk = try await BreezSdkSpark.connect(
                request: ConnectRequest(
                    config: config,
                    seed: seed,
                    storageDir: storageDir
                )
            )
            self.sdk = sdk

            let listener = SparkEventBridge { [weak self] event in
                Task { @MainActor in self?.handle(event: event) }
            }
            self.listenerId = await sdk.addEventListener(listener: listener)

            isConnected = true
            emit("Connected to Spark")
            // Fire-and-forget — don't block connect() on a slow first sync. The SDK's
            // own `.synced` event will trigger another refreshBalance once the wallet
            // has caught up. Until then, the dashboard renders the cached balance from
            // UserDefaults so the user isn't staring at a spinner.
            Task { await self.refreshBalance() }
            // Claim any on-chain deposits that became claimable while the app was closed.
            Task { await self.claimPendingDeposits() }
        } catch {
            emit("Connection failed: \(error.localizedDescription)")
            isConnected = false
        }
    }

    func disconnect() {
        let captured = sdk
        let captuedListener = listenerId
        sdk = nil
        listenerId = nil
        isConnected = false
        guard let captured else { return }
        Task.detached {
            if let id = captuedListener {
                await captured.removeEventListener(id: id)
            }
            try? await captured.disconnect()
        }
    }

    private func handle(event: SdkEvent) {
        switch event {
        case .synced:
            emit("Synced")
            hasSyncedOnce = true
            Task { await self.refreshBalance() }
        case .paymentSucceeded(let payment):
            emit("Payment succeeded")
            let amountSats = Int64(payment.amount.description) ?? 0
            if payment.paymentType == .receive {
                paymentContinuation.yield(amountSats * 1000)
            }
            Task { await self.refreshBalance() }
        case .paymentFailed:
            emit("Payment failed")
        case .paymentPending:
            emit("Payment pending")
        case .unclaimedDeposits(let deposits):
            Task { await self.claimDeposits(deposits) }
        default:
            break
        }
    }

    private func refreshBalance() async {
        guard let sdk else { return }
        do {
            // Always read the SDK's cached balance — never block on a network sync.
            // Fresh data arrives via `.synced` events which trigger another call here.
            let info = try await sdk.getInfo(request: GetInfoRequest(ensureSynced: false))
            let msats = Int64(info.balanceSats) * 1000
            // Before the first sync completes the SDK reports local state,
            // which on a fresh install is zero — and `GetInfoResponse` has no
            // flag distinguishing that from a genuinely empty wallet. Passing
            // it on turns "not known yet" into a stated zero: the dashboard
            // shows a confident 0 sats over a funded wallet, and `WalletStore`
            // caches it so the next cold launch repeats the lie. A non-zero
            // balance is trustworthy whenever it arrives; a zero has to wait
            // for `.synced` to confirm it.
            guard msats != 0 || hasSyncedOnce else { return }
            balanceMsats = msats
            balanceContinuation.yield(msats)
            await refreshStableBalance(sdk, info)
        } catch {
            emit("Balance refresh failed: \(error.localizedDescription)")
        }
    }

    /// Read the USDB token balance and whether USD mode is on off an info
    /// response the caller already fetched. A wallet holding no USDB reports
    /// no token metadata at all, so the ticker falls back to the label and
    /// decimals to USDB's six — getting that wrong would misplace the decimal
    /// point on the first render.
    private func refreshStableBalance(_ sdk: BreezSdk, _ info: GetInfoResponse) async {
        let token = info.tokenBalances[BreezConfig.usdTokenIdentifier]
        var active = false
        if let settings = try? await sdk.getUserSettings() {
            active = settings.stableBalanceActiveLabel == BreezConfig.usdBalanceLabel
        }
        stableBalance = StableBalanceState(
            active: active,
            ticker: token?.tokenMetadata.ticker ?? BreezConfig.usdBalanceLabel,
            baseUnits: token.map { $0.balance.description },
            decimals: token?.tokenMetadata.decimals ?? 6
        )
    }

    /// Turn the USD balance on or off. The conversion itself happens inside
    /// the Spark SDK: enabling converts eligible incoming bitcoin to USDB,
    /// disabling converts the whole USDB balance back. Sync + refresh after
    /// so the dashboard doesn't keep showing the pre-toggle figures — the
    /// conversion can take seconds.
    func setStableBalanceEnabled(_ enabled: Bool) async throws {
        guard let sdk else { throw WalletError.notConnected }
        try await sdk.updateUserSettings(request: UpdateUserSettingsRequest(
            sparkPrivateModeEnabled: nil,
            stableBalanceActiveLabel: enabled
                ? .set(label: BreezConfig.usdBalanceLabel)
                : .unset
        ))
        try await sdk.syncWallet(request: SyncWalletRequest())
        await refreshBalance()
    }

    // MARK: - On-chain deposit claiming

    /// On-chain deposits sit unclaimed (and show as pending in history) until
    /// explicitly claimed once they have enough confirmations. The SDK emits
    /// `.unclaimedDeposits` when deposits become claimable; claim them
    /// automatically so they settle without user action.
    private func claimDeposits(_ deposits: [DepositInfo]) async {
        guard let sdk else { return }
        var claimedAny = false
        for deposit in deposits {
            do {
                _ = try await sdk.claimDeposit(
                    request: ClaimDepositRequest(
                        txid: deposit.txid,
                        vout: deposit.vout,
                        maxFee: MaxFee(onchain: .networkRecommended(leewaySatPerVbyte: 5))
                    )
                )
                claimedAny = true
                emit("Claimed on-chain deposit")
            } catch {
                emit("Failed to claim deposit: \(error.localizedDescription)")
            }
        }
        if claimedAny {
            await refreshBalance()
        }
    }

    /// Claim any deposits that became claimable while the app was closed.
    private func claimPendingDeposits() async {
        guard let sdk else { return }
        do {
            let response = try await sdk.listUnclaimedDeposits(request: ListUnclaimedDepositsRequest())
            if !response.deposits.isEmpty {
                await claimDeposits(response.deposits)
            }
        } catch {
            // Best-effort — the SDK will retry via `.unclaimedDeposits` events.
        }
    }

    // MARK: - Lightning address

    func fetchLightningAddress() async -> String? {
        guard let sdk else { return nil }
        return try? await sdk.getLightningAddress()?.lightningAddress
    }

    func checkLightningAddressAvailable(username: String) async -> Bool {
        guard let sdk else { return false }
        return (try? await sdk.checkLightningAddressAvailable(
            request: CheckLightningAddressRequest(username: username)
        )) ?? false
    }

    func registerLightningAddress(username: String) async throws -> String {
        guard let sdk else { throw WalletError.notConnected }
        let info = try await sdk.registerLightningAddress(
            request: RegisterLightningAddressRequest(username: username)
        )
        return info.lightningAddress
    }

    func deleteLightningAddress() async throws {
        guard let sdk else { throw WalletError.notConnected }
        try await sdk.deleteLightningAddress()
    }

    // MARK: - Wallet ops

    func fetchBalance() async -> Result<Int64, WalletError> {
        guard let sdk else { return .failure(.notConnected) }
        do {
            // Force the SDK to sync with the network before reading. The
            // cached on-disk balance loaded at init is often stale (whatever
            // the previous session ended on), and `.synced` can take tens of
            // seconds to fire after a cold launch — long enough for the user
            // to wonder why the dashboard is showing the wrong number. This
            // path is hit on initial load + pull-to-refresh, so blocking on
            // a sync here trades latency for correctness exactly where it
            // matters. The reactive refresh via the SDK's `.synced` event
            // still uses `ensureSynced: false` since by definition that
            // path runs *after* a sync has already landed.
            let info = try await sdk.getInfo(request: GetInfoRequest(ensureSynced: true))
            // This call waits for the initial full sync, so whatever it
            // returns — zero included — is a real balance.
            hasSyncedOnce = true
            let msats = Int64(info.balanceSats) * 1000
            balanceMsats = msats
            balanceContinuation.yield(msats)
            return .success(msats)
        } catch {
            return .failure(.other(error.localizedDescription))
        }
    }

    /// Parse arbitrary input (bolt11, lightning address, LNURL, …) and return the SDK's
    /// `InputType` so the caller can decide which payment path to use.
    func parseInput(_ input: String) async -> InputType? {
        guard let sdk else { return nil }
        return try? await sdk.parse(input: input)
    }

    /// Parse input and return a `WalletInputType` for the UI layer without exposing SDK types.
    func detectWalletInputType(_ input: String) async -> WalletInputType? {
        guard let parsed = await parseInput(input) else { return nil }
        switch parsed {
        case .bolt11Invoice(let d):
            return .bolt11(amountSats: d.amountMsat.map { Int64(exactly: $0 / 1000)! })
        case .lnurlPay(let d):
            return .sparkLnurl(info: ResolvedLnurlInfo(
                minSats: Int64(exactly: d.minSendable / 1000)!,
                maxSats: Int64(exactly: d.maxSendable / 1000)!,
                label: d.address ?? d.domain
            ))
        case .lightningAddress(let d):
            let pr = d.payRequest
            return .sparkLnurl(info: ResolvedLnurlInfo(
                minSats: Int64(exactly: pr.minSendable / 1000)!,
                maxSats: Int64(exactly: pr.maxSendable / 1000)!,
                label: pr.address ?? pr.domain
            ))
        default:
            return .unknown
        }
    }

    /// Parse input as LNURL/lightning address and pay. Returns nil if the input is not
    /// a LNURL type (caller should fall back to manual resolution).
    func parseAndPayLnurl(_ input: String, amountSats: Int64) async -> Result<String, WalletError>? {
        guard let parsed = await parseInput(input) else { return nil }
        switch parsed {
        case .lnurlPay(let d):
            return await payLnurlPayRequest(d, amountSats: amountSats)
        case .lightningAddress(let d):
            return await payLnurlPayRequest(d.payRequest, amountSats: amountSats)
        default:
            return nil   // not a LNURL input
        }
    }

    /// Pay a resolved LNURL-pay endpoint (from a lightning address or lnurl: URI).
    func payLnurlPayRequest(_ payRequest: LnurlPayRequestDetails, amountSats: Int64) async -> Result<String, WalletError> {
        guard let sdk else { return .failure(.notConnected) }
        if let problem = Self.amountProblem(payRequest, sats: amountSats) { return .failure(problem) }
        var isPrepared = false
        do {
            emit("Preparing LNURL payment…")
            let prepare = try await sdk.prepareLnurlPay(request: PrepareLnurlPayRequest(
                amount: BInt(amountSats),
                payRequest: payRequest
            ))
            guard Self.isForAmount(prepare, askedSats: amountSats) else {
                emit(InvoiceAmountCheck.mismatchMessage)
                return .failure(.invoiceAmountMismatch)
            }
            isPrepared = true
            emit("Sending payment…")
            let response = try await sdk.lnurlPay(request: LnurlPayRequest(prepareResponse: prepare))
            // lnurlPay returns a payment whose status may be FAILED without
            // throwing. Returning .success for it told the user their sats had
            // been sent when they had not.
            switch response.payment.status {
            case .completed:
                emit("Payment completed")
                return .success(response.payment.id)
            case .pending:
                // Accepted but not settled. Reported as success so the caller
                // doesn't show a failure for a payment that may still land —
                // see the note in the PR about surfacing pending distinctly.
                emit("Payment pending")
                return .success(response.payment.id)
            default:
                emit("Payment failed (\(response.payment.status))")
                return .failure(.other("Payment failed — your sats were not sent"))
            }
        } catch {
            // "Nothing was paid" is certain only before the payment is sent.
            let failure = isPrepared ? .other(Self.friendlyPayError(error)) : Self.lnurlPayError(error)
            emit("Payment failed: \(failure.localizedDescription)")
            return .failure(failure)
        }
    }

    func payInvoice(_ bolt11: String) async -> Result<String, WalletError> {
        guard let sdk else { return .failure(.notConnected) }
        do {
            emit("Preparing payment…")
            let prepare = try await sdk.prepareSendPayment(
                request: PrepareSendPaymentRequest(
                    paymentRequest: .input(input: bolt11),
                    amount: nil,
                    tokenIdentifier: nil,
                    conversionOptions: nil,
                    feePolicy: nil
                )
            )
            emit("Sending payment…")
            let response = try await sdk.sendPayment(
                request: SendPaymentRequest(
                    prepareResponse: prepare,
                    options: SendPaymentOptions.bolt11Invoice(preferSpark: false, completionTimeoutSecs: 30),
                    idempotencyKey: nil
                )
            )
            // sendPayment waits up to completionTimeoutSecs and then returns
            // whatever status it has — a FAILED payment comes back WITHOUT
            // throwing, so it never reaches the catch below. Returning
            // .success for it told the user their sats had been sent when
            // they had not.
            switch response.payment.status {
            case .completed:
                emit("Payment completed")
                return .success(response.payment.id)
            case .pending:
                // Accepted but not settled. Reported as success so the caller
                // doesn't show a failure for a payment that may still land —
                // see the note in the PR about surfacing pending distinctly.
                emit("Payment pending")
                return .success(response.payment.id)
            default:
                emit("Payment failed (\(response.payment.status))")
                return .failure(.other("Payment failed — your sats were not sent"))
            }
        } catch {
            let friendly = Self.friendlyPayError(error)
            emit("Payment failed: \(friendly)")
            return .failure(.other(friendly))
        }
    }

    /// Translates raw Spark SDK errors into user-readable strings. The SDK
    /// surfaces full gRPC envelopes including internal field names and byte
    /// arrays — exposing those in the Send sheet is hostile. Falls back to
    /// `localizedDescription` for unknown errors.
    // MARK: - Payment preview (phase 4)

    /// Run the SDK's prepare step without paying, so the send sheet can
    /// disclose the fee and a USDB→Bitcoin conversion before the user
    /// commits. Handles bolt11 invoices and LNURL-pay/lightning addresses.
    func preparePayment(input: String, amountSats: UInt64?) async -> Result<SendPaymentPreview, WalletError> {
        guard let sdk else { return .failure(.notConnected) }
        guard let parsed = await parseInput(input) else {
            return await prepareInvoicePayment(bolt11: input)
        }
        switch parsed {
        case .bolt11Invoice:
            return await prepareInvoicePayment(bolt11: input)
        case .lnurlPay(let details):
            return await prepareLnurlPayment(payRequest: details, amountSats: amountSats)
        case .lightningAddress(let details):
            return await prepareLnurlPayment(payRequest: details.payRequest, amountSats: amountSats)
        default:
            return await prepareInvoicePayment(bolt11: input)
        }
    }

    private func prepareInvoicePayment(bolt11: String) async -> Result<SendPaymentPreview, WalletError> {
        guard let sdk else { return .failure(.notConnected) }
        do {
            let prepare = try await sdk.prepareSendPayment(request: PrepareSendPaymentRequest(
                paymentRequest: .input(input: bolt11),
                amount: nil,
                tokenIdentifier: nil,
                conversionOptions: nil,
                feePolicy: nil
            ))
            var feeSats: UInt64 = 0
            if case .bolt11Invoice(_, let sparkFee, let lightningFee) = prepare.paymentMethod {
                feeSats = (sparkFee ?? 0) + lightningFee
            }
            return .success(SendPaymentPreview(
                feeSats: feeSats,
                willConvert: prepare.conversionEstimate != nil
            ))
        } catch {
            return .failure(.other(Self.friendlyPayError(error)))
        }
    }

    private static func isForAmount(_ prepared: PrepareLnurlPayResponse, askedSats: Int64) -> Bool {
        InvoiceAmountCheck.passes(
            preparedSats: prepared.amountSats, invoiceMsats: prepared.invoiceDetails.amountMsat,
            feeOnTop: prepared.feePolicy == .feesExcluded, askedSats: askedSats
        )
    }

    private func prepareLnurlPayment(payRequest: LnurlPayRequestDetails, amountSats: UInt64?) async -> Result<SendPaymentPreview, WalletError> {
        guard let sdk else { return .failure(.notConnected) }
        guard let amountSats else { return .failure(.other("Enter an amount first")) }
        if let problem = Self.amountProblem(payRequest, sats: Int64(clamping: amountSats)) { return .failure(problem) }
        do {
            let prepare = try await sdk.prepareLnurlPay(request: PrepareLnurlPayRequest(
                amount: BInt(Int64(clamping: amountSats)),
                payRequest: payRequest
            ))
            guard Self.isForAmount(prepare, askedSats: Int64(clamping: amountSats)) else {
                return .failure(.invoiceAmountMismatch)
            }
            return .success(SendPaymentPreview(
                feeSats: prepare.feeSats,
                willConvert: prepare.conversionEstimate != nil
            ))
        } catch {
            return .failure(Self.lnurlPayError(error))
        }
    }

    private static func amountProblem(_ payRequest: LnurlPayRequestDetails, sats: Int64) -> WalletError? {
        guard (1...Bolt11.maxSats).contains(sats) else { return .other("Enter an amount first") }
        return InvoiceAmountCheck.rangeProblem(
            askedMsats: sats * 1000,
            min: Int64(clamping: payRequest.minSendable), max: Int64(clamping: payRequest.maxSendable)
        ).map { .other($0) }
    }

    /// An error from the SDK while it prepared an LNURL payment. The amount was in the
    /// recipient's range already, so what the SDK says about it is about the invoice that came back.
    static func lnurlPayError(_ error: Error) -> WalletError {
        let raw = error.localizedDescription.lowercased()
        let aboutTheInvoice = [
            "invoice amount is different than the user chosen amount",
            "amount is bigger than the maximum allowed", // also said of an invoice that names no amount
            "amount is smaller than the minimum allowed",
            "invalid invoice",
        ]
        return aboutTheInvoice.contains { raw.contains($0) } ? .invoiceAmountMismatch : .other(friendlyPayError(error))
    }

    private static func friendlyPayError(_ error: Error) -> String {
        // Matched by case: the Swift bindings describe an SDK error as a dump of
        // its fields, which carries no readable text for this one.
        if case SdkError.ConversionAmountOutOfRange(_, let tooSmall, _, _) = error {
            return tooSmall
                ? "The amount to convert from your USD balance is below the minimum."
                : "The amount to convert from your USD balance is above the maximum. Try a smaller payment."
        }
        let raw = error.localizedDescription
        let lower = raw.lowercased()
        if lower.contains("alreadyexists") || lower.contains("preimage request already exists") {
            return "This invoice has already been paid."
        }
        if lower.contains("insufficient") {
            return "Insufficient balance to pay this invoice."
        }
        if lower.contains("expired"),
           !lower.contains("paymentexpired"),
           !lower.contains("payment expired") {
            return "This invoice has expired."
        }
        if lower.contains("route") && lower.contains("not found") {
            return "Could not find a payment route. Try again in a moment."
        }
        return raw
    }

    func makeInvoice(amountMsats: Int64, description: String, expirySecs: Int64) async -> Result<String, WalletError> {
        guard let sdk else { return .failure(.notConnected) }
        do {
            let amountSats = UInt64(max(amountMsats / 1000, 1))
            let response = try await sdk.receivePayment(
                request: ReceivePaymentRequest(
                    paymentMethod: ReceivePaymentMethod.bolt11Invoice(
                        description: .memo(memo: description.isEmpty ? "Zap Cooking wallet" : description),
                        amountSats: amountSats,
                        expirySecs: UInt32(min(expirySecs, Int64(UInt32.max))),
                        paymentHash: nil,
                        receiverIdentityPublicKey: nil,
                        preimage: nil
                    )
                )
            )
            return .success(response.paymentRequest)
        } catch {
            return .failure(.other(error.localizedDescription))
        }
    }

    func listTransactions(limit: Int, offset: Int) async -> Result<[WalletTransaction], WalletError> {
        guard let sdk else { return .failure(.notConnected) }
        do {
            let response = try await sdk.listPayments(
                request: ListPaymentsRequest(
                    offset: UInt32(offset),
                    limit: UInt32(limit),
                    sortAscending: false
                )
            )
            let txs: [WalletTransaction] = response.payments.map { payment in
                var paymentHash = payment.id
                var description: String? = nil
                var bitcoinTxId: String? = nil

                // Direct token transfers carry their own metadata: ticker and
                // decimals come from the token's definition, and the row's
                // payment hash is the token tx hash — the identifier that
                // matches what the network shows for it.
                var tokenMetadata: PaymentTokenMetadata?
                if case .token(let metadata, let txHash, _, _, _) = payment.details {
                    tokenMetadata = metadata
                    paymentHash = txHash
                }

                // One leg of a Bitcoin↔USDB conversion, flattened for the
                // extraction helpers. A conversion row reads in the
                // denomination of what the conversion produced: "Converted
                // from Bitcoin" arrived as USDB (token row), "Converted from
                // USDB" arrived as sats (plain sats row). Applying the token
                // side to both legs — the web client's current rule — makes a
                // USD-mode round-trip read as two identical "1.20 USDB" rows
                // with the sats leg's outcome invisible.
                let conversions = (payment.conversionDetails?.conversions ?? []).map { conversion in
                    SparkConversion(
                        from: ConversionAssetSide(from: conversion.from),
                        to: ConversionAssetSide(from: conversion.to)
                    )
                }
                let toBitcoin = conversionDestinedForBitcoin(conversions)
                let asset = toBitcoin
                    ? nil
                    : extractPaymentAsset(
                        amountBaseUnits: payment.amount.description,
                        isTokenMethod: payment.method == .token,
                        tokenTicker: tokenMetadata?.ticker,
                        tokenDecimals: tokenMetadata.map { $0.decimals },
                        conversions: conversions
                    )
                let hasConversion = !conversions.isEmpty
                let amountBaseUnits = payment.amount.description
                let amountSats: Int64
                let feeSats: Int64
                if asset != nil || toBitcoin {
                    // A token row has no honest sats value; a to-bitcoin
                    // conversion's sats come off the conversion's bitcoin leg
                    // — payment.amount may hold the token units that left.
                    amountSats = extractPaymentSats(
                        amountBaseUnits: amountBaseUnits,
                        hasAsset: asset != nil || toBitcoin,
                        conversions: conversions
                    )
                    // Fees on an asset row live in [assetFee] or nowhere;
                    // never in the sats field alongside a token amount.
                    // Conversion rows drop them too — payment.fees' denomination
                    // isn't stated for them.
                    feeSats = 0
                } else {
                    // `.toLong()` on a u128 BigInteger wraps silently past
                    // Int64.MAX_VALUE — the description parse returns nil
                    // instead, which reads as zero rather than garbage.
                    amountSats = Int64(amountBaseUnits) ?? 0
                    feeSats = Int64(payment.fees.description) ?? 0
                }
                let assetFee: String?
                if let asset, asset.feeInAsset, payment.fees.description != "0" {
                    assetFee = StableBalanceState.scaleTokenAmount(
                        baseUnits: payment.fees.description,
                        decimals: asset.decimals
                    )
                } else {
                    assetFee = nil
                }

                if let details = payment.details {
                    switch details {
                    case .lightning(let desc, let invoice, _, _, _, _, _, _):
                        if let decoded = Bolt11.decode(invoice) {
                            paymentHash = decoded.paymentHash ?? payment.id
                            description = desc ?? decoded.description
                        } else {
                            description = desc
                        }
                    case .deposit(let txId, _):
                        bitcoinTxId = txId
                    case .withdraw(let txId, _, _):
                        bitcoinTxId = txId
                    default:
                        break
                    }
                }

                let isOnchain = bitcoinTxId != nil
                var tx = WalletTransaction(
                    type: payment.paymentType == .send ? .outgoing : .incoming,
                    description: description,
                    paymentHash: paymentHash,
                    amountMsats: amountSats * 1000,
                    feeMsats: feeSats * 1000,
                    createdAt: Int64(payment.timestamp),
                    settledAt: Int64(payment.timestamp),
                    counterpartyPubkey: nil
                )
                // On-chain payments made outside this app instance (another wallet on
                // the same seed) aren't tracked by this SDK session, so PaymentStatus
                // can stay stuck at .pending long after the underlying transaction is
                // confirmed. Wisp doesn't initiate on-chain send/receive itself, so
                // don't trust that flag for on-chain rows.
                tx.pending = !isOnchain && payment.status == .pending
                tx.bitcoinTxId = bitcoinTxId
                tx.assetTicker = asset?.ticker
                tx.assetAmount = asset.map {
                    StableBalanceState.scaleTokenAmount(
                        baseUnits: $0.baseUnits,
                        decimals: $0.decimals
                    )
                }
                tx.assetFee = assetFee
                tx.conversionFrom = extractConversionFrom(conversions)
                return tx
            }
            return .success(txs)
        } catch {
            return .failure(.other(error.localizedDescription))
        }
    }

    private func emit(_ message: String) {
        sparkSdkLog.info("status: \(message, privacy: .public)")
        statusContinuation.yield(message)
    }
}

// Bridge struct so the SDK's non-Sendable `EventListener` protocol can be implemented
// without forcing `SparkWallet` itself into a non-isolated context.
private final class SparkEventBridge: EventListener {
    private let onEvent: (SdkEvent) -> Void
    init(onEvent: @escaping (SdkEvent) -> Void) { self.onEvent = onEvent }
    func onEvent(event: SdkEvent) async { onEvent(event) }
}

