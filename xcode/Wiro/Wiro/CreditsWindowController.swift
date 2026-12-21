//
//  CreditsWindowController.swift
//  Wiro AI
//
//  The purchase window: Store.html in a web view, drawn like the setup
//  window. CreditStore holds the state; render() hands the page what to show,
//  fits the window to it, and the page posts back the button that was clicked.
//  The page is not named Credits.html: the standard About panel shows a file
//  by that name from the app bundle under the version line.
//

import Cocoa
import StoreKit
import WebKit

enum AppLinks {
    static let terms = URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!
    static let privacy = URL(string: "https://wiro.ai/agreement/ios-privacy-policy")!
    static let subscriptions = URL(string: "https://apps.apple.com/account/subscriptions")!

    static func openSafari() {
        if let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Safari") {
            NSWorkspace.shared.openApplication(at: safari, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

final class CreditsWindowController: NSWindowController, WKNavigationDelegate, WKScriptMessageHandler {

    static let shared = CreditsWindowController()

    private let store = CreditStore.shared
    private let webView: WKWebView
    private var pageLoaded = false
    /// show() came before the page had loaded: the window comes up once it is drawn and fitted.
    private var showWhenDrawn = false

    private init() {
        let frame = NSRect(x: 0, y: 0, width: 500, height: 560)
        webView = WKWebView(frame: frame, configuration: WKWebViewConfiguration())
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Wiro credits"
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.fullScreenNone]
        window.contentView = webView
        window.center()
        super.init(window: window)

        webView.navigationDelegate = self
        webView.configuration.userContentController.add(self, name: "credits")
        if let page = Bundle.main.url(forResource: "Store", withExtension: "html"), let folder = Bundle.main.resourceURL {
            webView.loadFileURL(page, allowingReadAccessTo: folder)
        }
        store.changed = { [weak self] in self?.render() }
    }

    required init?(coder: NSCoder) {
        fatalError("CreditsWindowController is made in code")
    }

    /// Brings the purchase window forward with the offer the Wiro panel saved last.
    func show() {
        if pageLoaded {
            present()
        } else {
            showWhenDrawn = true
            Task {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if showWhenDrawn { present() }
            }
        }
        Task { await store.prepare() }
    }

    private func present() {
        showWhenDrawn = false
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        if #available(macOS 14, *) {
            NSApp.activate()
        } else {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded = true
        render()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let action = body["action"] as? String else { return }
        switch action {
        case "buy":
            guard let productID = body["productId"] as? String else { return }
            Task { await store.buy(productID, in: window) }
        case "retry":
            Task { await store.load() }
        case "restore":
            Task { await store.restore() }
        case "manage":
            NSWorkspace.shared.open(AppLinks.subscriptions)
        case "terms":
            NSWorkspace.shared.open(AppLinks.terms)
        case "privacy":
            NSWorkspace.shared.open(AppLinks.privacy)
        case "open-safari":
            AppLinks.openSafari()
        default:
            return
        }
    }

    private func render() {
        guard pageLoaded,
              let data = try? JSONSerialization.data(withJSONObject: page()),
              let json = String(data: data, encoding: .utf8)
        else { return }
        webView.evaluateJavaScript("render(\(json)); document.querySelector('main').offsetHeight") { [weak self] height, _ in
            guard let self else { return }
            if let height = height as? Double { fit(CGFloat(height)) }
            if showWhenDrawn { present() }
        }
    }

    /// Sizes the window to the page, keeping its top edge, within the screen; a longer page scrolls.
    private func fit(_ height: CGFloat) {
        guard let window else { return }
        let screen = (window.screen ?? NSScreen.main)?.visibleFrame
        let height = min(max(height.rounded(.up), 300), (screen?.height ?? 900) - 40)
        let content = window.contentRect(forFrameRect: window.frame)
        guard abs(content.height - height) >= 1 else { return }
        var frame = window.frameRect(forContentRect: NSRect(x: content.minX, y: content.maxY - height, width: content.width, height: height))
        if let screen, frame.minY < screen.minY { frame.origin.y = screen.minY }
        window.setFrame(frame, display: true, animate: window.isVisible)
        if !window.isVisible { window.center() }
    }

    /// What Store.js draws.
    private func page() -> [String: Any] {
        var page: [String: Any] = ["busy": store.busy, "retry": store.phase == .unavailable]
        if let buying = store.buying { page["buying"] = buying }
        if let status = status() { page["status"] = ["text": status.text, "tone": status.tone] }

        guard let offer = store.offer, offer.usable else {
            page["offer"] = false
            page["hint"] = "Open the Wiro panel in Safari and choose Get credits."
            return page
        }
        page["offer"] = true
        if let balance = offer.balance { page["balance"] = "Balance: \(Self.credits(balance))" }
        if let plan = planState(offer) { page["plan"] = ["text": plan.text, "problem": plan.problem] as [String: Any] }

        // Until the App Store's products are in, the rows stand without prices; after that, a product it does not
        // know is left out.
        let loaded = !store.products.isEmpty
        let plans: [[String: Any]] = offer.plans.compactMap { plan in
            let product = store.products[plan.productID]
            if loaded, product == nil { return nil }
            let monthly = product?.subscription.map { $0.subscriptionPeriod.unit == .month } ?? plan.monthly
            let unit = monthly ? "month" : "week"
            let title = monthly ? "Monthly" : "Weekly"
            let detail = "\(Self.credits(plan.credits)) each \(unit)"
            guard let product else {
                return ["productId": plan.productID, "title": title, "detail": detail, "price": "…", "disabled": true]
            }
            let price = "\(product.displayPrice)/\(unit)"
            return [
                "productId": plan.productID,
                "title": title,
                "detail": detail,
                "price": price,
                "label": "\(title) plan, \(detail), \(price)",
                "current": store.heldPlan == plan.productID,
            ]
        }
        page["plans"] = plans
        if !plans.isEmpty { page["planNote"] = "Plans renew until you cancel. Plan credit ends with each period." }

        if offer.extrasOpen {
            page["packs"] = offer.packs.compactMap { pack -> [String: Any]? in
                guard let product = store.products[pack.productID] else {
                    return loaded ? nil : ["productId": pack.productID, "title": Self.credits(pack.credits), "price": "…", "disabled": true]
                }
                return [
                    "productId": pack.productID,
                    "title": Self.credits(pack.credits),
                    "price": product.displayPrice,
                    "label": "\(Self.credits(pack.credits)), \(product.displayPrice)",
                ]
            }
        } else if !offer.packs.isEmpty, !plans.isEmpty {
            page["extrasLater"] = "With a plan, you can also buy extra credit. It never expires."
        }
        return page
    }

    private func status() -> (text: String, tone: String)? {
        switch store.phase {
        case .idle, .ready, .buying:
            nil
        case .loading:
            ("Loading prices…", "busy")
        case .unavailable:
            ("Prices did not load. Try again.", "error")
        case .purchasesOff:
            ("Purchases are turned off on this Mac.", "info")
        case .purchased:
            ("Done. Your credit shows in the Wiro panel in Safari.", "ok")
        case .switched:
            ("Done. Your plan changes at the next renewal.", "ok")
        case .pending:
            ("Waiting for approval. Once it is approved, your credit shows in the Wiro panel in Safari.", "info")
        case .cancelled:
            ("Purchase cancelled.", "info")
        case .failed:
            ("The purchase did not go through. Try again.", "error")
        case .unverified:
            ("The App Store could not confirm the purchase. Try again later.", "error")
        case .notSaved:
            ("The purchase went through but was not saved. Quit and reopen Wiro AI.", "error")
        case .restoring:
            ("Restoring purchases…", "busy")
        case .restored:
            ("Purchases restored. The Wiro panel in Safari adds any credit that is missing.", "ok")
        case .nothingRestored:
            ("No purchases to restore.", "info")
        case .restoreFailed:
            ("Purchases could not be restored. Try again.", "error")
        }
    }

    /// The wallet's plan in one line, with a switch that waits for the renewal.
    private func planState(_ offer: CreditOffer) -> (text: String, problem: Bool)? {
        guard let plan = offer.walletPlan else { return nil }
        let name = planName(plan.id, offer)
        switch plan.status {
        case "active":
            guard let end = plan.periodEnd.map(Self.day) else { return ("Your \(name) is active.", false) }
            if !plan.autoRenew { return ("Your \(name) ends on \(end).", false) }
            if let next = plan.nextID, !next.isEmpty, next != plan.id {
                return ("Your \(name) changes to the \(planName(next, offer)) on \(end).", false)
            }
            return ("Your \(name) renews on \(end).", false)
        case "payment-issue":
            return ("The last payment for your \(name) did not go through. Check it in Manage subscription.", true)
        case "paused":
            return ("Your \(name) is paused.", false)
        case "pending":
            return ("Your \(name) is waiting for payment.", false)
        case "expired":
            guard let end = plan.periodEnd, end.timeIntervalSinceNow > -30 * 86_400 else { return nil }
            return ("Your \(name) ended on \(Self.day(end)).", false)
        default:
            return nil
        }
    }

    private func planName(_ id: String, _ offer: CreditOffer) -> String {
        guard let plan = offer.plan(id: id) else { return "plan" }
        return plan.monthly ? "monthly plan" : "weekly plan"
    }

    private static let counter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        return formatter
    }()

    /// 1050 → "1,050 credits".
    private static func credits(_ count: Int) -> String {
        let number = counter.string(from: NSNumber(value: count)) ?? String(count)
        return count == 1 ? "\(number) credit" : "\(number) credits"
    }

    nonisolated private static func day(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .omitted)
    }
}
