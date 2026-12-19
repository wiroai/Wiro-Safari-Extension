//
//  SafariWebExtensionHandler.swift
//  Wiro Extension
//
//  Answers the Wiro panel's native messages (browser.runtime.sendNativeMessage):
//  - store.open: saves the panel's offer for the app and opens the app on its
//    purchase window;
//  - store.pending: lists the purchases the app holds and has not finished;
//  - store.finish: records the purchases Wiro credited, so the app finishes them;
//  - store.signout: forgets the offer when the panel signs out, so the app
//    clears the wallet it reports to Roasit.
//  It never holds a Wiro token and never calls Wiro: the panel does.
//

import AppKit
import SafariServices
import os

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {

    private let log = Logger(subsystem: "ai.wiro.safari", category: "extension")

    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any] ?? [:]
        let type = message["type"] as? String ?? ""
        log.info("message \(type, privacy: .public)")

        switch type {
        case "store.open":
            open(offer: message["offer"]) { answer in
                Self.reply(context, answer)
            }
        case "store.pending":
            Self.reply(context, pending())
        case "store.finish":
            Self.reply(context, finish(message["transactionIds"]))
        case "store.signout":
            Self.reply(context, signOut())
        default:
            Self.reply(context, ["ok": false, "error": "UNKNOWN_MESSAGE"])
        }
    }

    /// Saves the offer, then opens the app that carries this extension with the link that shows its purchase window.
    private func open(offer: Any?, then answer: @escaping ([String: Any]) -> Void) {
        guard let offer = offer as? [String: Any], JSONSerialization.isValidJSONObject(offer) else {
            answer(["ok": false, "error": "OFFER_MISSING"])
            return
        }
        do {
            try SharedPurchases.update { state in
                state.offer = offer
                state.offerSavedAt = SharedPurchases.now()
            }
        } catch {
            log.error("store.open: the offer was not saved: \(String(describing: error), privacy: .public)")
            answer(["ok": false, "error": "NOT_SAVED"])
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let log = self.log
        let opened: (NSRunningApplication?, Error?) -> Void = { _, error in
            if let error {
                log.error("store.open: the app did not open: \(String(describing: error), privacy: .public)")
                answer(["ok": false, "error": "APP_NOT_OPENED"])
            } else {
                answer(["ok": true])
            }
        }
        if let app = containingApp() {
            NSWorkspace.shared.open([SharedPurchases.appLink], withApplicationAt: app, configuration: configuration, completionHandler: opened)
        } else {
            NSWorkspace.shared.open(SharedPurchases.appLink, configuration: configuration, completionHandler: opened)
        }
    }

    /// The purchases the app holds that Wiro has not credited yet.
    private func pending() -> [String: Any] {
        do {
            let state = try SharedPurchases.read()
            let credited = Set(state.credited)
            return ["purchases": state.pending.filter { !credited.contains($0.transactionId) }.map(\.json)]
        } catch {
            log.error("store.pending: the purchases were not read: \(String(describing: error), privacy: .public)")
            return ["purchases": [Any](), "error": "NOT_READ"]
        }
    }

    /// Records the purchases Wiro credited. The app finishes them at once if it runs, else at its next launch.
    private func finish(_ ids: Any?) -> [String: Any] {
        let ids = (ids as? [Any] ?? []).compactMap { id -> String? in
            if let id = id as? String { return id.isEmpty ? nil : id }
            if let id = id as? NSNumber { return String(id.int64Value) }
            return nil
        }
        guard !ids.isEmpty else { return ["ok": true] }
        do {
            try SharedPurchases.update { $0.markCredited(ids) }
            return ["ok": true]
        } catch {
            log.error("store.finish: \(ids.count) purchases were not recorded: \(String(describing: error), privacy: .public)")
            return ["ok": false, "error": "NOT_SAVED"]
        }
    }

    /// Forgets the offer: the purchase window has no wallet to buy for until the panel sends store.open again.
    private func signOut() -> [String: Any] {
        do {
            try SharedPurchases.update { state in
                state.offer = nil
                state.offerSavedAt = SharedPurchases.now()
            }
            return ["ok": true]
        } catch {
            log.error("store.signout: the offer was not forgotten: \(String(describing: error), privacy: .public)")
            return ["ok": false, "error": "NOT_SAVED"]
        }
    }

    /// The app that carries this extension: Wiro AI.app/Contents/PlugIns/Wiro Extension.appex.
    private func containingApp() -> URL? {
        let app = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return app.pathExtension == "app" ? app : nil
    }

    private static func reply(_ context: NSExtensionContext, _ message: [String: Any]) {
        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: message]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }

}
