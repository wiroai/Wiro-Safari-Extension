//
//  Attribution.swift
//  Wiro AI
//
//  Install and purchase attribution with the Roasit SDK (Vendor/Roasit), as
//  Wiro Translate's iPhone app has it:
//  - production only for the Mac App Store's own install of a release build,
//    sandbox everywhere else;
//  - the customer id is the wallet's account token from the panel's offer
//    (Apps/Iap/Products), exactly the string Wiro sent (lowercase, never
//    turned into a UUID and back: uuidString is uppercase), as Wiro-Api
//    reports each purchase under it; cleared when the panel signs out;
//  - a purchase goes to Roasit only after Wiro credited it (store.finish), only
//    a purchased, unrevoked one, and of a plan only its first period, as
//    Wiro-Api reports the renewals; with the transaction's own price, currency
//    and StoreKit 2 id, the id Wiro-Api gives Adapty.
//  No IDFA and no App Tracking Transparency: a Mac has neither.
//

import Foundation
import StoreKit
import os

enum Attribution {
    static let endpoint = "https://roasit.com"
    /// Roasit's app "Wiro AI for Safari" (package_macos ai.wiro.safari). Not a secret: it ships in every build.
    static let appToken = "b6215f5c82a9"

    private static let log = Logger(subsystem: "ai.wiro.safari", category: "attribution")
    private static let reportedKey = "attributionReported"
    private static var started = false
    private static var walletSent = false
    private static var walletID: String?

    static var dev: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }

    /// At launch. Production only when the Mac App Store installed this build and it is not a dev build. The SDK's
    /// storeInstall() answers at once, and from macOS 13 it says no for every build with a receipt until StoreKit's
    /// AppTransaction has named the store (README, On macOS): there that answer decides, waited for two seconds at
    /// most as the SDK waits for it, and a build it leaves unanswered is taken for the App Store's, as the SDK takes it.
    static func start() {
        guard !appToken.isEmpty else {
            log.info("Roasit is not started: no app token")
            return
        }
        guard !dev else {
            begin(production: false)
            return
        }
        let receipt = Bundle.main.appStoreReceiptURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        if #available(macOS 13, *), receipt {
            Task { begin(production: await appStoreProduction()) }
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                begin(production: true)
            }
        } else {
            begin(production: Roasit.storeInstall())
        }
    }

    /// The wallet the panel's offer names, as Wiro sent its account token; nil when the panel signed out.
    static func wallet(_ token: String?) {
        guard !appToken.isEmpty else { return }
        let id = token.flatMap { $0.isEmpty ? nil : $0 }
        guard !walletSent || id != walletID else { return }
        walletSent = true
        walletID = id
        Roasit.setCustomerUserId(id)
        log.info("wallet \(id == nil ? "cleared" : "set", privacy: .public)")
    }

    /// A purchase Wiro credited, which the app has just finished. Reported once.
    static func credited(_ transaction: Transaction, product: Product?) async {
        guard !appToken.isEmpty, transaction.ownershipType == .purchased, transaction.revocationDate == nil,
              transaction.productType != .autoRenewable || firstPeriod(transaction)
        else { return }
        let id = String(transaction.id)
        var reported = UserDefaults.standard.stringArray(forKey: reportedKey) ?? []
        guard !reported.contains(id) else { return }
        reported.append(id)
        UserDefaults.standard.set(Array(reported.suffix(200)), forKey: reportedKey)

        var product = product
        if product == nil, transaction.price == nil || currency(transaction) == nil {
            product = try? await Product.products(for: [transaction.productID]).first
        }
        let listed = product.map { $0.price * Decimal(transaction.purchasedQuantity) }
        let charged = transaction.price ?? (hasOffer(transaction) ? 0 : listed)
        guard let charged, charged > 0, let currency = currency(transaction) ?? product?.priceFormatStyle.currencyCode else {
            log.info("\(id, privacy: .public) not reported: the charge is unknown")
            return
        }
        Roasit.trackIap(productId: transaction.productID, price: NSDecimalNumber(decimal: charged).doubleValue,
                        currency: currency, transactionId: id)
        log.info("\(id, privacy: .public) reported: \(NSDecimalNumber(decimal: charged).stringValue, privacy: .public) \(currency, privacy: .public)")
    }

    private static func begin(production: Bool) {
        guard !started else { return }
        started = true
        Roasit.initialize(endpoint: endpoint, appToken: appToken, environment: production ? .production : .sandbox, debug: dev)
        log.info("Roasit started in \(production ? "production" : "sandbox", privacy: .public)")
    }

    @available(macOS 13, *)
    private static func appStoreProduction() async -> Bool {
        guard let result = try? await AppTransaction.shared else { return true }
        switch result {
        case .verified(let transaction), .unverified(let transaction, _):
            return transaction.environment == .production
        }
    }

    /// A plan's first period. Its renewals are Wiro-Api's to report.
    private static func firstPeriod(_ transaction: Transaction) -> Bool {
        if #available(macOS 14, *) { return transaction.reason == .purchase }
        return transaction.id == transaction.originalID
    }

    private static func currency(_ transaction: Transaction) -> String? {
        if #available(macOS 13, *) { return transaction.currency?.identifier }
        return transaction.currencyCode
    }

    private static func hasOffer(_ transaction: Transaction) -> Bool {
        if #available(macOS 14.2, *) { return transaction.offer != nil }
        return transaction.offerType != nil
    }
}
