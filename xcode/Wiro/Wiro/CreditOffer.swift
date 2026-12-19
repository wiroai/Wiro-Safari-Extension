//
//  CreditOffer.swift
//  Wiro AI
//
//  The offer the Wiro panel hands over with store.open: Wiro-Api's
//  Apps/Iap/Products answer for the signed-in wallet. Read leniently: unknown
//  fields are ignored, and a missing product list falls back to the products
//  this app sells on the App Store.
//

import Foundation

nonisolated struct CreditOffer {
    struct Plan {
        /// Wiro's plan id: weekly or monthly.
        let id: String
        let productID: String
        let monthly: Bool
        /// Credits each period.
        let credits: Int
    }

    struct Pack {
        let productID: String
        let credits: Int
    }

    /// The wallet's plan as Wiro sees it.
    struct WalletPlan {
        let id: String
        /// active, payment-issue, paused, pending or expired.
        let status: String
        let autoRenew: Bool
        let periodEnd: Date?
        /// The plan the next period renews into; another id than `id` is a switch waiting for the renewal.
        let nextID: String?
    }

    static let fallbackPlans = [
        Plan(id: "weekly", productID: "ai.wiro.safari.plan.weekly", monthly: false, credits: 350),
        Plan(id: "monthly", productID: "ai.wiro.safari.plan.monthly", monthly: true, credits: 1_050),
    ]

    static let fallbackPacks = [
        Pack(productID: "ai.wiro.safari.credit.10", credits: 700),
        Pack(productID: "ai.wiro.safari.credit.20", credits: 1_400),
        Pack(productID: "ai.wiro.safari.credit.50", credits: 3_500),
        Pack(productID: "ai.wiro.safari.credit.100", credits: 7_000),
    ]

    /// How long an offer is used after the panel sent it. Its account token picks the wallet a purchase credits and
    /// its plan decides whether extra credit is for sale, so an older one sends the person back to the panel.
    static let lifetime: TimeInterval = 30 * 60

    /// The wallet's account token exactly as Apps/Iap/Products sent it (lowercase): Roasit's customer id, as Wiro-Api
    /// reports each purchase under this string.
    let accountTokenText: String?
    /// The same token for StoreKit's appAccountToken.
    let accountToken: UUID?
    let plans: [Plan]
    let packs: [Pack]
    let extrasNeedPlan: Bool
    let walletPlan: WalletPlan?
    /// The wallet's balance in credits.
    let balance: Int?
    let savedAt: Date

    init(json: [String: Any], savedAt: Date) {
        self.savedAt = savedAt
        accountTokenText = (json["accountToken"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        accountToken = accountTokenText.flatMap { UUID(uuidString: $0) }
        extrasNeedPlan = json["extrasNeedPlan"] as? Bool ?? true
        balance = (Self.number(json["totalUsd"]) ?? Self.number(json["balanceUsd"]) ?? Self.number(json["balance"])).map(Self.credits)

        if let list = json["plans"] as? [Any] {
            plans = list.compactMap { item in
                guard let plan = item as? [String: Any], let productID = plan["productId"] as? String, !productID.isEmpty else { return nil }
                let id = plan["id"] as? String ?? ""
                let known = Self.fallbackPlans.first { $0.productID == productID || (!id.isEmpty && $0.id == id) }
                let monthly: Bool
                switch plan["period"] as? String {
                case "P1M": monthly = true
                case "P1W": monthly = false
                default: monthly = known?.monthly ?? (id == "monthly")
                }
                guard let credits = Self.number(plan["periodCreditUsd"]).map(Self.credits) ?? known?.credits else { return nil }
                return Plan(id: id.isEmpty ? known?.id ?? productID : id, productID: productID, monthly: monthly, credits: credits)
            }
        } else {
            plans = Self.fallbackPlans
        }

        if let list = json["products"] as? [Any] {
            packs = list.compactMap { item in
                guard let pack = item as? [String: Any], let productID = pack["productId"] as? String, !productID.isEmpty else { return nil }
                let known = Self.fallbackPacks.first { $0.productID == productID }
                guard let credits = Self.number(pack["creditUsd"]).map(Self.credits) ?? known?.credits else { return nil }
                return Pack(productID: productID, credits: credits)
            }
        } else {
            packs = Self.fallbackPacks
        }

        if let plan = json["plan"] as? [String: Any], let id = plan["id"] as? String {
            walletPlan = WalletPlan(
                id: id,
                status: plan["status"] as? String ?? "expired",
                autoRenew: plan["autoRenew"] as? Bool ?? true,
                periodEnd: Self.number(plan["periodEnd"]).map(Self.date),
                nextID: plan["nextId"] as? String
            )
        } else {
            walletPlan = nil
        }
    }

    /// Sent within the last `lifetime`, with a wallet to credit.
    var usable: Bool {
        let age = Date().timeIntervalSince(savedAt)
        return accountToken != nil && age > -60 && age < Self.lifetime
    }

    /// Extra credit is sold only while the wallet's plan is active.
    var extrasOpen: Bool {
        !extrasNeedPlan || walletPlan?.status == "active"
    }

    func plan(id: String) -> Plan? {
        plans.first { $0.id == id } ?? Self.fallbackPlans.first { $0.id == id }
    }

    /// Dollars to credits: 1 credit = $0.01.
    static func credits(_ usd: Double) -> Int {
        Int((usd * 100).rounded())
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let text = value as? String { return Double(text) }
        return nil
    }

    /// Wiro sends seconds since 1970; a value in milliseconds is read as such.
    private static func date(_ value: Double) -> Date {
        Date(timeIntervalSince1970: value > 100_000_000_000 ? value / 1000 : value)
    }
}
