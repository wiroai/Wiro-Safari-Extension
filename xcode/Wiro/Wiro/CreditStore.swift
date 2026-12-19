//
//  CreditStore.swift
//  Wiro AI
//
//  StoreKit 2 for Wiro credits. The app sells the plans and the extra credit
//  and keeps every verified transaction it has not finished in the App
//  Group's pending list. The Wiro panel in Safari sends those to Wiro, which
//  checks each one with Apple and credits the wallet, then tells the
//  extension which ones it credited (store.finish). Only then does the app
//  finish them, and report them to Roasit (Attribution). The app never grants
//  credit itself and never calls Wiro.
//

import AppKit
import StoreKit
import os

@MainActor
final class CreditStore {
    enum Phase: Equatable {
        case idle, loading, ready, unavailable, purchasesOff
        case buying(String)
        case purchased, switched, pending, cancelled, failed, unverified, notSaved
        case restoring, restored, nothingRestored, restoreFailed
    }

    static let shared = CreditStore()

    /// Called on every change the purchase window shows.
    var changed: (() -> Void)?

    private(set) var phase: Phase = .idle {
        didSet { changed?() }
    }
    /// The offer the panel saved last; the window uses it only while `usable`.
    private(set) var offer: CreditOffer?
    private(set) var products: [String: Product] = [:]
    /// The plan this Apple Account subscribes to in this app now.
    private(set) var heldPlan: String?

    private let log = Logger(subsystem: "ai.wiro.safari", category: "store")
    private var updates: Task<Void, Never>?
    private var watcher: DispatchSourceFileSystemObject?
    private var productsFor: Int64?
    private var finishing = false
    private var finishAgain = false

    var busy: Bool {
        switch phase {
        case .loading, .buying, .restoring: true
        default: false
        }
    }

    var buying: String? {
        if case .buying(let id) = phase { return id }
        return nil
    }

    /// At launch: listens for transactions, finishes what Wiro credited, holds every other unfinished transaction for
    /// the panel and watches the shared store for the extension's messages.
    func start() {
        guard updates == nil else { return }
        updates = Task { [weak self] in
            for await result in Transaction.updates {
                await self?.hold(result)
            }
        }
        watch()
        Task {
            let state = try? SharedPurchases.read()
            syncWallet(state)
            let credited = Set(state?.credited ?? [])
            await finishCredited()
            var count = 0
            for await result in Transaction.unfinished {
                if await hold(result) { count += 1 }
            }
            // A credited id still listed is no unfinished transaction at launch: StoreKit has nothing left to finish.
            if !credited.isEmpty {
                _ = try? SharedPurchases.update { state in state.credited.removeAll { credited.contains($0) } }
            }
            log.info("launch: \(count) unfinished transactions held for the Wiro panel")
        }
    }

    /// Reads the offer the panel saved last and loads its App Store products.
    func prepare() async {
        guard !busy else {
            changed?()
            return
        }
        let state = try? SharedPurchases.read()
        let savedAt = state?.offerSavedAt ?? 0
        offer = state?.offer.map { CreditOffer(json: $0, savedAt: Date(timeIntervalSince1970: Double(savedAt) / 1000)) }
        guard let offer, offer.usable else {
            log.info("no usable offer: \(self.offer == nil ? "none saved" : "too old or no account token", privacy: .public)")
            phase = .idle
            return
        }
        if productsFor == savedAt, !products.isEmpty {
            changed?()
            return
        }
        await load()
        if phase == .ready { productsFor = savedAt }
    }

    func load() async {
        guard let offer else { return }
        phase = .loading
        guard AppStore.canMakePayments else {
            phase = .purchasesOff
            return
        }
        let ids = offer.plans.map(\.productID) + offer.packs.map(\.productID)
        do {
            let list = try await Product.products(for: ids)
            products = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        } catch {
            log.error("products did not load: \(String(describing: error), privacy: .public)")
            phase = .unavailable
            return
        }
        heldPlan = await currentPlan()
        Attribution.wallet(offer.accountTokenText)
        log.info("\(self.products.count) of \(ids.count) products loaded, plan held here: \(self.heldPlan ?? "none", privacy: .public)")
        phase = products.isEmpty ? .unavailable : .ready
    }

    func buy(_ productID: String, in window: NSWindow?) async {
        guard !busy else { return }
        guard let offer, offer.usable, let token = offer.accountToken else {
            phase = .idle
            return
        }
        guard let product = products[productID] else { return }
        let plan = product.type == .autoRenewable
        guard plan || offer.extrasOpen else {
            log.info("\(productID, privacy: .public) is sold only while a plan is active")
            return
        }
        let switching = plan && heldPlan != nil && heldPlan != productID
        phase = .buying(productID)
        log.info("buying \(productID, privacy: .public)")
        do {
            let options: Set<Product.PurchaseOption> = [.appAccountToken(token)]
            let result: Product.PurchaseResult
            if #available(macOS 15.2, *), let window {
                result = try await product.purchase(confirmIn: window, options: options)
            } else {
                result = try await product.purchase(options: options)
            }
            switch result {
            case .success(let verification):
                guard case .verified = verification else {
                    log.error("the purchase of \(productID, privacy: .public) did not verify on this Mac; left unfinished")
                    phase = .unverified
                    return
                }
                guard await hold(verification) else {
                    phase = .notSaved
                    return
                }
                // A switch starts at the renewal; a first plan is held at once (the entitlements can lag behind).
                if plan, !switching { heldPlan = productID }
                phase = switching ? .switched : .purchased
            case .pending:
                log.info("the purchase of \(productID, privacy: .public) waits for approval")
                phase = .pending
            case .userCancelled:
                phase = .cancelled
            @unknown default:
                phase = .failed
            }
        } catch StoreKitError.userCancelled {
            phase = .cancelled
        } catch {
            log.error("the purchase of \(productID, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            phase = .failed
        }
    }

    /// Restore Purchases: syncs with the App Store, then holds this Apple Account's current entitlements and unfinished
    /// transactions for the panel. Wiro knows which of them it credited before.
    func restore() async {
        guard !busy else { return }
        let before = phase
        phase = .restoring
        var synced = true
        do {
            try await AppStore.sync()
        } catch StoreKitError.userCancelled {
            phase = before
            return
        } catch {
            synced = false
            log.error("restore: the App Store did not sync: \(String(describing: error), privacy: .public)")
        }
        var held = Set<UInt64>()
        for await result in Transaction.currentEntitlements {
            if await hold(result) { held.insert(result.unsafePayloadValue.id) }
        }
        for await result in Transaction.unfinished {
            if await hold(result) { held.insert(result.unsafePayloadValue.id) }
        }
        heldPlan = await currentPlan()
        log.info("restore: \(held.count) purchases held for the Wiro panel")
        phase = !held.isEmpty ? .restored : synced ? .nothingRestored : .restoreFailed
    }

    /// Finishes the transactions Wiro credited, as the extension recorded them (store.finish).
    func finishCredited() async {
        if finishing {
            finishAgain = true
            return
        }
        finishing = true
        repeat {
            finishAgain = false
            await finishCreditedNow()
        } while finishAgain
        finishing = false
    }

    /// Puts a verified transaction in the shared pending list, or finishes it when Wiro already credited it.
    @discardableResult
    private func hold(_ result: VerificationResult<Transaction>) async -> Bool {
        guard case .verified(let transaction) = result else {
            log.error("transaction \(result.unsafePayloadValue.id) did not verify on this Mac; left unfinished")
            return false
        }
        let purchase = PendingPurchase(
            transactionId: String(transaction.id),
            productId: transaction.productID,
            signedTransaction: result.jwsRepresentation,
            purchaseDate: Int64((transaction.purchaseDate.timeIntervalSince1970 * 1000).rounded())
        )
        let credited: Bool
        do {
            credited = try SharedPurchases.update { (state: inout SharedPurchaseState) -> Bool in
                if state.credited.contains(purchase.transactionId) { return true }
                state.hold(purchase)
                return false
            }
        } catch {
            log.error("transaction \(purchase.transactionId, privacy: .public) was not saved: \(String(describing: error), privacy: .public)")
            return false
        }
        if credited {
            await transaction.finish()
            _ = try? SharedPurchases.update { state in state.credited.removeAll { $0 == purchase.transactionId } }
            log.info("finished \(purchase.transactionId, privacy: .public): Wiro credited it before")
            await Attribution.credited(transaction, product: products[transaction.productID])
        } else {
            log.info("holding \(purchase.transactionId, privacy: .public) (\(purchase.productId, privacy: .public)) for the Wiro panel")
        }
        return true
    }

    /// Finishes each credited transaction StoreKit still lists as unfinished, then reports it to Roasit. An id it does
    /// not list stays credited: a later change, a return to the app or the next launch finishes it.
    private func finishCreditedNow() async {
        guard let credited = try? SharedPurchases.read().credited, !credited.isEmpty else { return }
        let wanted = Set(credited)
        var finished = Set<String>()
        for await result in Transaction.unfinished {
            let transaction = result.unsafePayloadValue
            let id = String(transaction.id)
            guard wanted.contains(id), !finished.contains(id) else { continue }
            await transaction.finish()
            finished.insert(id)
            if case .verified(let verified) = result {
                await Attribution.credited(verified, product: products[verified.productID])
            }
        }
        guard !finished.isEmpty else {
            log.debug("none of \(wanted.count) credited transactions is unfinished now")
            return
        }
        do {
            try SharedPurchases.update { state in
                state.credited.removeAll { finished.contains($0) }
                state.pending.removeAll { finished.contains($0.transactionId) }
            }
        } catch {
            log.error("the credited list was not cleared: \(String(describing: error), privacy: .public)")
        }
        log.info("finished \(finished.count) of \(wanted.count) credited transactions")
    }

    /// The extension changed the shared store: finishes what Wiro credited, follows the panel's wallet and, after a
    /// sign-out in the panel (store.signout), drops the offer the window shows.
    private func stateChanged() async {
        await finishCredited()
        let state = try? SharedPurchases.read()
        syncWallet(state)
        if let state, state.offer == nil, offer != nil, !busy {
            offer = nil
            products = [:]
            productsFor = nil
            phase = .idle
        }
        // StoreKit can list a transaction as unfinished a moment late (seen in testing): one more look shortly after.
        if let state, !state.credited.isEmpty {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await finishCredited()
        }
    }

    /// Roasit's customer id follows the wallet of the panel's last offer; a sign-out in the panel clears it.
    private func syncWallet(_ state: SharedPurchaseState?) {
        guard let state, state.offerSavedAt != nil else { return }
        Attribution.wallet(state.offer?["accountToken"] as? String)
    }

    /// The plan product this Apple Account holds in this app now.
    private func currentPlan() async -> String? {
        let plans = Set((offer?.plans ?? CreditOffer.fallbackPlans).map(\.productID))
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result, plans.contains(transaction.productID),
                  transaction.revocationDate == nil, (transaction.expirationDate ?? .distantFuture) > Date()
            else { continue }
            return transaction.productID
        }
        return nil
    }

    /// Watches the group container, so the extension's store.finish and store.signout take effect while the app runs.
    private func watch() {
        guard let folder = try? SharedPurchases.folder() else {
            log.error("the App Group \(SharedPurchases.appGroup, privacy: .public) is not available")
            return
        }
        let descriptor = open(folder.path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in
            Task { await self?.stateChanged() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        watcher = source
    }
}
