//
//  SharedPurchases.swift
//  Wiro AI
//
//  What the app and its Safari extension share through their App Group:
//  - the offer the Wiro panel sent last (store.open), for the purchase window;
//  - the verified purchases the app has not finished (store.pending);
//  - the purchases Wiro credited, which the app then finishes (store.finish).
//  The panel talks to Wiro. Neither native side holds a Wiro token.
//
//  One JSON file in the group container, changed only under an exclusive
//  flock(2) on a lock file next to it, so neither process drops the other's
//  changes. Both targets compile this file.
//

import Foundation

/// A verified StoreKit transaction the Wiro panel still has to send to Wiro.
nonisolated struct PendingPurchase: Equatable {
    let transactionId: String
    let productId: String
    /// StoreKit 2's JWS (VerificationResult.jwsRepresentation).
    let signedTransaction: String
    /// Milliseconds since 1970.
    let purchaseDate: Int64

    init(transactionId: String, productId: String, signedTransaction: String, purchaseDate: Int64) {
        self.transactionId = transactionId
        self.productId = productId
        self.signedTransaction = signedTransaction
        self.purchaseDate = purchaseDate
    }

    init?(json: Any) {
        guard let object = json as? [String: Any],
              let transactionId = object["transactionId"] as? String, !transactionId.isEmpty,
              let signedTransaction = object["signedTransaction"] as? String, !signedTransaction.isEmpty
        else { return nil }
        self.transactionId = transactionId
        self.productId = object["productId"] as? String ?? ""
        self.signedTransaction = signedTransaction
        self.purchaseDate = (object["purchaseDate"] as? NSNumber)?.int64Value ?? 0
    }

    var json: [String: Any] {
        ["transactionId": transactionId, "productId": productId, "signedTransaction": signedTransaction, "purchaseDate": purchaseDate]
    }
}

nonisolated struct SharedPurchaseState {
    /// The most entries each list keeps. A purchase dropped from the pending list is still unfinished in
    /// StoreKit, so the app holds it again at its next launch.
    static let limit = 200

    /// The offer the panel sent with store.open: Wiro-Api's Apps/Iap/Products answer, kept as sent.
    var offer: [String: Any]?
    /// When the extension saved the offer, in milliseconds since 1970.
    var offerSavedAt: Int64?
    /// Verified transactions the app has not finished, oldest first.
    var pending: [PendingPurchase] = []
    /// Transaction ids Wiro credited (store.finish) that the app has not finished yet.
    var credited: [String] = []

    init() {}

    init(json: [String: Any]) {
        offer = json["offer"] as? [String: Any]
        offerSavedAt = (json["offerSavedAt"] as? NSNumber)?.int64Value
        pending = (json["pending"] as? [Any] ?? []).compactMap(PendingPurchase.init(json:))
        credited = (json["credited"] as? [Any] ?? []).compactMap { $0 as? String }
    }

    var json: [String: Any] {
        var json: [String: Any] = ["version": 1, "pending": pending.map(\.json), "credited": credited]
        if let offer { json["offer"] = offer }
        if let offerSavedAt { json["offerSavedAt"] = offerSavedAt }
        return json
    }

    /// Adds a purchase once. A newer copy of the same transaction (a refund, say) replaces the older one.
    mutating func hold(_ purchase: PendingPurchase) {
        if let index = pending.firstIndex(where: { $0.transactionId == purchase.transactionId }) {
            pending[index] = purchase
        } else {
            pending.append(purchase)
        }
        if pending.count > Self.limit { pending.removeFirst(pending.count - Self.limit) }
    }

    /// Records the purchases Wiro credited and takes them off the pending list.
    mutating func markCredited(_ ids: [String]) {
        let ids = Set(ids)
        pending.removeAll { ids.contains($0.transactionId) }
        credited.append(contentsOf: ids.filter { !credited.contains($0) }.sorted())
        if credited.count > Self.limit { credited.removeFirst(credited.count - Self.limit) }
    }
}

nonisolated enum SharedPurchases {
    enum Failure: Error {
        case noAppGroup(String)
        case lock(Int32)
    }

    /// The link the extension opens the app with: it shows the purchase window.
    static let appLink = URL(string: "wiro-safari://credits")!

    /// The App Group both targets are entitled to. Info.plist's WiroAppGroup holds it, filled at build time from
    /// $(TeamIdentifierPrefix)ai.wiro.safari, the same value as the entitlements (WB7Z7272NK.ai.wiro.safari for Wiro).
    static var appGroup: String {
        let group = Bundle.main.object(forInfoDictionaryKey: "WiroAppGroup") as? String ?? ""
        return group.isEmpty || group.contains("$(") ? "ai.wiro.safari" : group
    }

    static func now() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }

    /// The group container. It holds purchases.json and purchases.lock.
    static func folder() throws -> URL {
        guard let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else {
            throw Failure.noAppGroup(appGroup)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    static func read() throws -> SharedPurchaseState {
        try locked(LOCK_SH) { file in load(file) }
    }

    /// Reads, changes and writes the shared state while holding the lock.
    @discardableResult
    static func update<T>(_ change: (inout SharedPurchaseState) throws -> T) throws -> T {
        try locked(LOCK_EX) { file in
            var state = load(file)
            let result = try change(&state)
            let data = try JSONSerialization.data(withJSONObject: state.json, options: [.sortedKeys])
            try data.write(to: file, options: .atomic)
            return result
        }
    }

    private static func locked<T>(_ operation: Int32, _ body: (URL) throws -> T) throws -> T {
        let folder = try folder()
        let descriptor = open(folder.appendingPathComponent("purchases.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw Failure.lock(errno) }
        defer { close(descriptor) }
        while flock(descriptor, operation) != 0 {
            guard errno == EINTR else { throw Failure.lock(errno) }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body(folder.appendingPathComponent("purchases.json"))
    }

    /// A missing or unreadable file reads as an empty state: whatever it held comes back, because the app holds every
    /// unfinished transaction again at launch and Wiro answers a purchase it credited before as already credited.
    private static func load(_ file: URL) -> SharedPurchaseState {
        guard let data = try? Data(contentsOf: file),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return SharedPurchaseState() }
        return SharedPurchaseState(json: json)
    }
}
