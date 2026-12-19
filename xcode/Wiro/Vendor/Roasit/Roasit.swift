import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if os(macOS)
import AppKit
import Security
#endif
#if canImport(StoreKit)
import StoreKit
#endif
// Apple Ads, App Attest and its hash: iPhone and iPad's alone. A Mac build
// does not import them, so a Mac app does not link them for the SDK.
#if canImport(AdServices) && !os(macOS) && !targetEnvironment(macCatalyst)
import AdServices
#endif
#if canImport(DeviceCheck) && !os(macOS) && !targetEnvironment(macCatalyst)
import DeviceCheck
#endif
#if canImport(CryptoKit) && !os(macOS) && !targetEnvironment(macCatalyst)
import CryptoKit
#endif
// AppDistributor is iPhone and iPad's alone: Mac apps come from the Mac App
// Store or their developer, and a Mac's build says which itself (macStoreSandbox).
#if canImport(MarketplaceKit) && !os(macOS) && !targetEnvironment(macCatalyst)
import MarketplaceKit
#endif

/// roasit.com tracking SDK.
///
/// Sends install (first open), session_start, ad_revenue, iap and custom events. Events are
/// queued on disk and flushed in batches every 15 s or when 40 events accumulate; failed
/// batches are retried with backoff.
public final class Roasit {
    public static let shared = Roasit()

    private init() {
        #if os(macOS) || targetEnvironment(macCatalyst)
        // On a Mac the App Store's build and TestFlight's both have a receipt
        // named `receipt`, so a build with one that Xcode did not sign to run
        // here asks StoreKit's AppTransaction which it is (macStoreSandbox),
        // in AppDistributor's place: its purchases and every batch, whose
        // store_install depends on it, wait for the answer, distributorWait
        // at most. An answer that comes after the wait still counts, for the
        // purchases tracked after it (macLateAnswer).
        if !distributorKnown && !Roasit.developmentBuild {
            Roasit.macStoreSandbox { [weak self] sandbox in
                self?.distributorAnswered(veto: !sandbox)
                // The batch flushNow held for it goes now, not on the next tick.
                self?.work.async { [weak self] in if let s = self, s.backoff <= 0 { s.flushNow() } }
            } late: { [weak self] sandbox in
                self?.macLateAnswer(sandbox: sandbox)
            }
            return
        }
        #elseif canImport(MarketplaceKit)
        // Where the build says it buys in the sandbox, the distributor may
        // still overrule it; see markStoreSandboxLocked. Asked at once, so the
        // answer is in before the first purchase is sent, and waited for no
        // longer than distributorWait: on the iOS 18.3 simulator AppDistributor
        // gave no answer in 20 s, and every purchase would have waited with it.
        if !distributorKnown, #available(iOS 17.4, *) {
            Task { [weak self] in
                let veto = await Roasit.distributorRulesOutSandbox()
                self?.distributorAnswered(veto: veto)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + Roasit.distributorWait) { [weak self] in
                self?.distributorAnswered(veto: false)
            }
            return
        }
        #endif
        distributorKnown = true
    }

    /// SDK version, reported with every batch.
    public static let version = "1.12.1"

    private var endpoint = ""
    /// The app token, which every request carries in X-App-Token; see appTokenValue.
    private var appToken = ""
    private var debug = false
    /// The id every event is keyed by. Empty until `init` has run - and, on a
    /// launch before the device's first unlock since a reboot, until that
    /// unlock. An app with a user id of its own passes that to
    /// `setCustomerUserId`, and AppLovin MAX and Adapty keep the ids the app
    /// gives them.
    public private(set) var userId = ""
    /// Apple Search Ads attribution token and when it was minted. Opaque: only
    /// Apple can resolve it, the server does that, and it dies after 24 hours.
    /// Needs no ATT consent, so it keeps working for users who decline tracking.
    private var baseURL = ""
    private var attributionToken = ""
    private var attributionTokenTS: Int64 = 0
    private var advertisingId = ""
    // When the app was first installed on this device and last installed or
    // updated, unix milliseconds, 0 when unknown; see installTimes. Under the
    // lock.
    private var firstInstallTS: Int64 = 0
    private var lastUpdateTS: Int64 = 0
    // Whether the App Store installed this build; see storeInstall. Read at
    // start. Under the lock.
    private var storeInstalled = false
    // Whether AppDistributor has answered, when it had to be asked, and whether
    // it named a distributor that cannot sell through the App Store's sandbox;
    // and the purchases tracked before it answered, by event id. See
    // markStoreSandboxLocked. Under the lock.
    private var distributorKnown = !Roasit.storeSandboxBuild
    private var distributorVeto = false
    private var sandboxAwaiting = Set<String>()
    // The consent the app passed to setConsent in this process; the one it
    // passed before is read from the defaults. Under the lock.
    private var consent: [String: Bool]?
    private static let consentKey = "roasit_consent"
    // The app's own user id as setCustomerUserId was given it in this
    // process, "" for none; nil before a call, when the one kept in the
    // defaults is sent. Under the lock.
    private var customerUserId: String?
    private static let customerUserIdKey = "roasit_customer_user_id"
    /// The longest id setCustomerUserId takes, in Unicode scalars (code points) after trimming.
    static let customerUserIdMax = 128
    // The IDFV, UIDevice.identifierForVendor, once iOS has given one; see
    // vendorId. Under the lock.
    private var idfv = ""
    private var queue: [[String: Any]] = []
    // Events tracked before initialize; see enqueue.
    private var early: [[String: Any]] = []
    private let maxEarly = 200
    private let lock = NSLock()
    private var flushing = false
    private var backoff: TimeInterval = 0
    private var pausedAt: Date?
    // Whether this process has counted a session. Main thread only.
    private var sessionStarted = false
    // start is waiting for the stored identity and queue to become readable,
    // and the observers that will run it. Set and cleared on the main thread.
    private var waitingForUnlock = false
    private var unlockObservers: [NSObjectProtocol] = []
    // Whether the queue file has been read into memory, or found missing.
    // Until it has, saveQueue writes nothing. Under the lock.
    private var queueLoaded = false
    // Redirects are refused, not followed. On a 301 or 302 URLSession re-sent
    // the POST as a GET with no body; whatever answered that GET with a 200 -
    // the dashboard did - read as a delivered batch, and it was deleted. A
    // refused redirect completes with the 3xx itself, which the flush treats
    // like a 5xx: keep the batch, back off, try again.
    private let session = URLSession(configuration: .default, delegate: RefuseRedirects(), delegateQueue: nil)
    private let work = DispatchQueue(label: "com.roasit.sdk")
    // Where a purchase is written to disk the moment it is tracked. Not work:
    // flushNow blocks work for as long as a send takes, up to 30 s, and the
    // loop sleeps its backoff there. See enqueue.
    private let saveWork = DispatchQueue(label: "com.roasit.sdk.save")
    // Held from the snapshot to the end of the write, so two saves land in the
    // order their snapshots were taken and an older queue never replaces a newer one.
    private let saveLock = NSLock()

    private let flushInterval: TimeInterval = 15
    private let flushBatch = 40
    private let maxQueue = 5000

    /// Make room in a full queue: the install and every revenue event stay,
    /// the oldest ordinary event goes instead.
    ///
    /// All five SDKs used to drop index 0, which is the install, then the first
    /// session_start, then the earliest ad_revenue and iap. Every one of them takes
    /// care to get the install onto disk before it sets the first-launch flag, and
    /// then it was the first thing evicted. With no install event in the batch the
    /// server derives the install instant from the earliest SURVIVING event - hours
    /// or days late - and install_ts is written once and never updated, so that user
    /// is filed under the wrong cohort day for ever: the campaign day that paid for
    /// the install shows one install fewer, a later day shows a phantom one, and
    /// day-0 ROAS for the paying campaign is understated. An evicted iap is simply
    /// money never reported.
    ///
    /// A queue this full means a long outage on an event-heavy app. Losing a
    /// session_start or a custom event to that is the point of having a cap; losing
    /// the install and the purchases is not.
    private func dropOne() {
        if let i = queue.firstIndex(where: { e in
            let t = e["type"] as? String ?? ""
            return t != "install" && t != "iap" && t != "ad_revenue"
        }) {
            queue.remove(at: i)
            return
        }
        queue.removeFirst()
    }
    private let sessionTimeout: TimeInterval = 30
    private var environment: Environment = .production
    /// Conversion values StoreKit refused this launch, so they are not re-sent on every batch.
    private var refusedSkan = Set<String>()
    /// How long the batch that creates this user on the server waits for the
    /// IDFA of an app that asks for tracking, and how long once the user has
    /// allowed it and the app's completion handler has yet to pass it.
    private let idfaWait: TimeInterval = 60
    private let idfaGrace: TimeInterval = 5
    // Until when flushNow holds that batch for the IDFA; nil when it does not.
    // Under the lock.
    private var idfaWaitUntil: Date?
    // Whether the server has answered a batch of this process, and the consent
    // the last one it answered carried; see flushNow. On work.
    private var answeredOnce = false
    private var answeredConsent: [String: Bool]?

    // MARK: public API


    /// Which environment this build reports as.
    ///
    /// The server short-circuits a batch carrying `environment: "sandbox"`: it
    /// answers 200 and stores nothing, so no user, no revenue and no postback.
    /// Unity, Flutter and Godot all send it; this SDK and the Android one did
    /// not, and the dashboard's own integration guide tells EVERY platform to
    /// "run the app once in sandbox mode" before going live. An iOS integrator
    /// following that found only `debug: true` and ran the test build against
    /// production - so a day of QA installs became real users, and a StoreKit
    /// sandbox purchase at its real price became real revenue in the cohort
    /// report, in day-0 ROAS, and in a Purchase forwarded to Meta, TikTok and
    /// Google.
    public enum Environment: String {
        case production
        case sandbox
    }

    /// Call once at launch.
    ///
    /// `appToken` is the app token, the 12 characters (0-9, a-f) the dashboard
    /// shows at the top of the app's page: the app's one identity on Roasit,
    /// sent with every batch. Not a secret: it ships inside the app and sits in
    /// its tracking links. Anything else - an SDK key (ro_...), which 1.8.0
    /// took, included - is refused with a log line and the SDK does not start,
    /// as the server would refuse every batch it sent.
    public static func initialize(endpoint: String, appToken: String, environment: Environment = .production, debug: Bool = false) {
        guard let token = appTokenValue(appToken) else {
            print("[Roasit] initialize skipped: appToken is not an app token, the 12 characters (0-9, a-f) the dashboard shows at the top of the app's page; an SDK key (ro_...) is not one")
            return
        }
        shared.start(endpoint: endpoint, appToken: token, environment: environment, debug: debug)
    }

    /// `token` as initialize takes it: the app token, which every request
    /// carries in the X-App-Token header. Trimmed of ASCII white space
    /// (U+0009-U+000D, U+0020), which a paste or a text file leaves around it
    /// and a header cannot carry; nil, refused, for anything that is not then
    /// 12 characters of 0-9 and a-f - an SDK key (ro_...) included - as the
    /// server would refuse every batch sent under it. Foundation's
    /// whitespacesAndNewlines takes a no-break space off too, and
    /// Character.isHexDigit a full-width digit. tools/app-token-cases.json is
    /// the rule.
    static func appTokenValue(_ token: String?) -> String? {
        func space(_ c: Unicode.Scalar) -> Bool { (0x09...0x0D).contains(c.value) || c.value == 0x20 }
        let all = Array((token ?? "").unicodeScalars)
        var from = 0, to = all.count
        while from < to && space(all[from]) { from += 1 }
        while to > from && space(all[to - 1]) { to -= 1 }
        let kept = all[from..<to]
        guard kept.count == 12, kept.allSatisfy({ (0x30...0x39).contains($0.value) || (0x61...0x66).contains($0.value) }) else { return nil }
        var v = String.UnicodeScalarView()
        v.append(contentsOf: kept)
        return String(v)
    }

    /// Mediation sources, for trackAdRevenue's source parameter.
    public static let sourceAppLovinMax = "applovin_max_sdk"
    public static let sourceAdMob = "admob_sdk"
    public static let sourceIronSource = "ironsource_sdk"
    public static let sourceUnityAds = "unity_sdk"

    /// Ad revenue in USD (e.g. from MAAdRevenueDelegate).
    ///
    /// The mediation source the impression came from - which SDK filled it, not
    /// which demand partner won it. `network` is the latter and they are
    /// different questions: a MAX impression's network may be "facebook", while
    /// its source is still AppLovin MAX.
    ///
    /// It matters because the server splits a cohort's ad revenue by source, and
    /// because AppLovin's daily user-level report restates the MAX share and
    /// nothing else. An impression reported with no source at all is treated as
    /// MAX, which is the safe default - it is what the documented integration
    /// sends - but it makes an AdMob impression read as MAX revenue. Pass the
    /// source and the report says what actually happened.
    public static func trackAdRevenue(_ revenueUsd: Double, network: String?, adUnitId: String?, format: String?, placement: String? = nil, source: String = Roasit.sourceAppLovinMax) {
        guard revenueUsd > 0 else { return }
        var props: [String: Any] = ["network": network ?? "", "ad_unit": adUnitId ?? "", "format": format ?? ""]
        if !source.isEmpty { props["source"] = source }
        if let p = placement, !p.isEmpty { props["placement"] = p }
        shared.enqueue("ad_revenue", props: props, revenue: revenueUsd, currency: "USD")
    }

    /// Purchase with the store's local price and ISO currency; the server converts to USD.
    ///
    /// Pass transactionId - the store's own transaction id - whenever you have it.
    /// It is the only value this SDK and a server-side source (an Adapty webhook, a
    /// store receipt import) can both derive for the same purchase, so it is what the
    /// backend matches them on. Without it the two reports cannot be told apart and
    /// the sale is stored twice: cohort IAP revenue and every ROAS built on it come
    /// out double.
    ///
    /// `store` names the store that sold it, for a purchase not made through
    /// the build's own store: `"stripe"`, or another name for a store with no
    /// App Store fee (`"paddle"`). Left out, an iPhone or iPad purchase is the
    /// App Store's, and a Mac build in the App Sandbox names its own (macStore):
    /// `"app_store"` with a Mac App Store receipt, `"direct"` without. Net takes
    /// the app's store commission off the App Store's purchases, and off no
    /// purchase that names another store.
    public static func trackIap(productId: String, price: Double, currency: String, transactionId: String? = nil, store: String? = nil) {
        var props: [String: Any] = ["product_id": productId]
        if let t = transactionId, !t.isEmpty {
            props["transaction_id"] = t
        } else if !warnedNoTxnId {
            // Once per process, not per purchase: a paying app would flood the log.
            warnedNoTxnId = true
            print("[Roasit] trackIap without transactionId: a purchase also reported server-side (Adapty, store receipts) cannot be deduplicated and is counted twice")
        }
        if let s = store?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            props["store"] = s
        } else if let s = Roasit.macStore {
            // Said by the build, not left to the server's default for a Mac
            // purchase that names no store; see macStore.
            props["store"] = s
        }
        shared.enqueue("iap", props: props, revenue: price, currency: currency)
    }

    private static var warnedNoTxnId = false

    /// Custom event. Name: lowercase letters, digits, underscore. Sent as
    /// given; the server names it ("Level Complete" is stored as level_complete).
    public static func trackEvent(_ name: String, props: [String: Any]? = nil) {
        // Not lowercased here: the server's naming is the only one. Swift's
        // lowercased() applies Unicode's full mapping, which makes a capital
        // dotted I (U+0130) an "i" plus a combining dot that the server turns
        // into "_", so a Turkish name starting with that letter was stored as
        // i_lk_... from this SDK and as ilk_... from Flutter, Unity and Godot.
        // One event under two names: a callback or a partner mapping set up
        // for it missed the apps on the other SDKs.
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        shared.enqueue(n, props: props, revenue: nil, currency: nil)
    }

    /// iOS: called on the main thread when the SDK applies a SKAdNetwork value (fine 0..63, coarse
    /// low/medium/high): one the server sent that differs from the last one applied, and the same one
    /// again in each of SKAdNetwork 4's later conversion windows (days 3-7 and 8-35), since Apple sends
    /// a window's postback only when the app updated the value during it. With
    /// manageSkanConversionValues false the SDK applies nothing and calls it with the value on the
    /// same occasions.
    public static var onSkanUpdated: ((Int, String) -> Void)?
    /// iOS: let the SDK set SKAdNetwork conversion values from the server's schema (default true).
    public static var manageSkanConversionValues = true

    /// Set the SKAdNetwork conversion value yourself; normally the SDK applies the server-computed value.
    /// It does nothing on a Mac.
    public static func updateSkanConversionValue(_ fine: Int, coarse: String = "low", lockWindow: Bool = false) {
        #if os(macOS) || targetEnvironment(macCatalyst)
        // SKAdNetwork has no effect on a Mac (Apple: none on Mac Catalyst
        // either), and the server attaches no value to a Mac's batch.
        if shared.debug { print("[Roasit] updateSkanConversionValue does nothing on macOS: SKAdNetwork is iOS only") }
        #else
        shared.applySkan(fine: fine, coarse: coarse, lock: lockWindow, window: shared.appliedSkanWindow(), remember: true)
        #endif
    }

    /// Optional: IDFA if you request ATT yourself.
    ///
    /// Call it in the ATT prompt's completion handler. An app that declares
    /// NSUserTrackingUsageDescription has its first batch - the one the server
    /// attributes the install on - held until the prompt is answered and this
    /// is called, for up to a minute, so an IDFA passed after the prompt still
    /// reaches the click match.
    ///
    /// The zeroed IDFA iOS returns without consent is not an id, and is
    /// ignored here as the server ignores it. Taken as one, an app that passed
    /// advertisingIdentifier at launch, before the prompt, ended that wait
    /// with nothing and sent the first batch without the IDFA it then got.
    ///
    /// Ignored on a Mac, which has no IDFA.
    public static func setAdvertisingId(_ id: String) {
        #if os(macOS) || targetEnvironment(macCatalyst)
        // Apple: advertisingIdentifier is all zeros on macOS, and ATT's status
        // always notDetermined, whatever the user allowed. Nothing to send.
        if shared.debug { print("[Roasit] setAdvertisingId ignored: a Mac has no IDFA") }
        #else
        guard id.contains(where: { $0 != "0" && $0 != "-" }) else { return }
        shared.lock.lock(); shared.advertisingId = id; shared.lock.unlock()
        #endif
    }

    /// The user's answers for Google's EU user consent policy, which Google's
    /// rules under the EU Digital Markets Act ask of every app conversion sent
    /// to Google Ads: whether European rules apply to the user (`eea`), and
    /// whether they agreed to their data being sent to Google for ads
    /// (`adUserData`) and to personalised ads (`adPersonalization`).
    ///
    /// Call it whenever the app's consent tool has the answers, before
    /// `initialize` or after, and again when they change. They are kept on the
    /// device and sent with every batch, and the server passes them to Google
    /// with each install and purchase it reports there.
    ///
    /// Without this call the SDK reads the IAB TCF v2 keys a consent tool that
    /// follows the framework keeps in the standard user defaults (Google's UMP
    /// SDK does); see tcfConsent. Nothing told Google: no SDK could take
    /// consent, and every conversion went without it.
    public static func setConsent(eea: Bool, adUserData: Bool, adPersonalization: Bool) {
        let c = ["eea": eea, "ad_user_data": adUserData, "ad_personalization": adPersonalization]
        shared.lock.lock(); shared.consent = c; shared.lock.unlock()
        // Kept on consentWork, not here: UserDefaults tells its observers of a
        // write on the writing thread, before the write returns, even when the
        // value has not changed, and IAB TCF tells iOS apps to watch the
        // defaults for their consent tool's answers. This call once wrote with
        // the lock held, so an observer that called into the SDK from there -
        // trackEvent, setConsent - waited for that lock on the thread holding
        // it, and the app's main thread hung for good.
        shared.consentWork.async { shared.keepConsent() }
    }

    /// Where setConsent's answer is written to the user defaults, one write
    /// after the other; see setConsent. Not private: tools/ios-check drains it.
    let consentWork = DispatchQueue(label: "com.roasit.sdk.consent")

    /// Writes the newest answer setConsent was given to the user defaults, on
    /// consentWork, with no lock held. The newest, not the one the call that
    /// queued it gave: two calls on different threads can queue their writes
    /// in the other order from the one they gave their answers in, and the
    /// defaults would keep the older answer for the next launch. Nothing is
    /// written when the defaults hold it already: every write tells the
    /// defaults' observers again, and one that answers each change with
    /// setConsent would be called back for ever.
    private func keepConsent() {
        lock.lock(); let newest = consent; lock.unlock()
        let defaults = UserDefaults.standard
        guard let c = newest, defaults.dictionary(forKey: Roasit.consentKey) as? [String: Bool] != c else { return }
        defaults.set(c, forKey: Roasit.consentKey)
    }

    /// Your app's own user id - the one you give AppLovin MAX
    /// (`ALSdk.shared().settings.userIdentifier`) and Adapty
    /// (`Adapty.identify`) - so Roasit can join their revenue to this user
    /// while they keep your ids.
    ///
    /// Call it once you know the id, before `initialize` or after, from any
    /// thread; it creates no event. Every batch carries it from then on, the
    /// ones already queued included, and it is kept on the device, beside the
    /// user id, for the next launches. nil or an empty id stops the SDK
    /// sending it; the server keeps the last id it was given for this user.
    /// Surrounding white space is dropped; an id longer than 128 characters
    /// (Unicode code points) or with a control character is refused, with a
    /// log line, and changes nothing: the server ignores such an id.
    ///
    /// Roasit sets no id in MAX or Adapty. Adapty's webhooks name a user by
    /// the id the app gave Adapty, and the server joins them to the user by
    /// this one. MAX's User-Level Ad Revenue report names a user by the id the
    /// app gave MAX, and the server joins a row by this one or `userId`; a row
    /// that names no user by its id is joined by its IDFV
    /// (`UIDevice.identifierForVendor`), which every batch carries once iOS gives one.
    public static func setCustomerUserId(_ id: String?) {
        guard let v = customerUserIdValue(id) else {
            print("[Roasit] setCustomerUserId refused: an id is at most \(customerUserIdMax) characters, with no control character")
            return
        }
        shared.lock.lock(); shared.customerUserId = v; shared.lock.unlock()
        // Kept on consentWork, with no lock held, as setConsent's answer is:
        // the defaults tell their observers of a write on the writing thread.
        shared.consentWork.async { shared.keepCustomerUserId() }
    }

    /// `id` as setCustomerUserId keeps it, by the server's rule
    /// (customerUserIDOf): trimmed of Unicode white space, "" for nil; nil,
    /// refused, when it is longer than customerUserIdMax Unicode scalars (code
    /// points, not the Characters a reader sees) or has a control character,
    /// U+0000-U+001F or U+007F-U+009F. The server ignores such an id, which the
    /// SDK took, kept and sent with every batch for nothing; and Foundation's
    /// whitespacesAndNewlines took a zero-width space (U+200B) off an id, which
    /// the server keeps. tools/customer-user-id-cases.json is the rule.
    static func customerUserIdValue(_ id: String?) -> String? {
        // Unicode's White_Space, which the server's strings.TrimSpace trims.
        func space(_ c: Unicode.Scalar) -> Bool {
            switch c.value {
            case 0x09...0x0D, 0x20, 0x85, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000: return true
            default: return false
            }
        }
        let all = Array((id ?? "").unicodeScalars)
        var from = 0, to = all.count
        while from < to && space(all[from]) { from += 1 }
        while to > from && space(all[to - 1]) { to -= 1 }
        let kept = all[from..<to]
        if kept.count > customerUserIdMax { return nil }
        if kept.contains(where: { $0.value <= 0x1F || (0x7F...0x9F).contains($0.value) }) { return nil }
        var v = String.UnicodeScalarView()
        v.append(contentsOf: kept)
        return String(v)
    }

    /// Writes the newest id setCustomerUserId was given to the user defaults,
    /// on consentWork, when they do not hold it already; see keepConsent.
    private func keepCustomerUserId() {
        lock.lock(); let newest = customerUserId; lock.unlock()
        guard let v = newest else { return }
        let defaults = UserDefaults.standard
        if v.isEmpty {
            if defaults.object(forKey: Roasit.customerUserIdKey) != nil { defaults.removeObject(forKey: Roasit.customerUserIdKey) }
        } else if defaults.string(forKey: Roasit.customerUserIdKey).map({ Array($0.unicodeScalars) }) != Array(v.unicodeScalars) {
            // Scalar by scalar, as the server compares bytes: String's != is canonical equivalence, so an id
            // given as "e" + U+0301 over a kept U+00E9 was never written, and the next launch sent the old form.
            defaults.set(v, forKey: Roasit.customerUserIdKey)
        }
    }

    public static func flush() { shared.work.async { shared.flushNow() } }

    // MARK: internals

    /// Attests this install with Apple's App Attest, once.
    ///
    /// The point is that event ingest otherwise authenticates with a static API
    /// key compiled into the binary, so anyone who extracts it can post
    /// synthetic installs. App Attest proves the request comes from a genuine,
    /// unmodified copy of this app on real hardware.
    ///
    /// Once per install, not per request: an answered submit is recorded in
    /// UserDefaults, and Apple asks publishers to keep the number of keys per
    /// device low. A key is kept only for the retry Apple allows with it, after
    /// serverUnavailable. Silent on every failure - attestation is unavailable
    /// on the Simulator and on older devices, and an app must not break
    /// because of it.
    private func attestDevice() {
        #if os(macOS) || targetEnvironment(macCatalyst)
        // Apple: DCAppAttestService.isSupported is false on every Mac, a Mac
        // Catalyst app's too. Nothing to ask the server for, not even a
        // challenge.
        if debug { print("[Roasit] App Attest is not on a Mac: attestation skipped") }
        #elseif canImport(DeviceCheck) && canImport(CryptoKit)
        guard #available(iOS 14.0, *) else { return }
        let service = DCAppAttestService.shared
        guard service.isSupported else {
            if debug { print("[Roasit] App Attest unsupported (Simulator or unsupported device)") }
            return
        }
        let d = UserDefaults.standard
        // Already attested on this install: the server only needs it once.
        if d.bool(forKey: "roasit_attested") { return }

        work.async { [weak self] in
            guard let self = self, !self.baseURL.isEmpty else { return }
            self.fetchChallenge { challenge in
                guard let challenge = challenge else { return }
                let makeKey: (@escaping (String?) -> Void) -> Void = { done in
                    if let existing = d.string(forKey: "roasit_attest_key") {
                        done(existing)
                    } else {
                        service.generateKey { keyId, err in
                            if let keyId = keyId {
                                d.set(keyId, forKey: "roasit_attest_key")
                                done(keyId)
                            } else {
                                if self.debug { print("[Roasit] App Attest generateKey: \(String(describing: err))") }
                                done(nil)
                            }
                        }
                    }
                }
                makeKey { keyId in
                    guard let keyId = keyId, let chalData = challenge.data(using: .utf8) else { return }
                    // Apple binds the attestation to a hash of our client data;
                    // the server recomputes it from the same challenge string.
                    let hash = Data(SHA256.hash(data: chalData))
                    // A key goes to Apple once, so it is forgotten before it
                    // goes. Apple attests a key once and refuses it after
                    // that, and the stored key was reused by every retry: a
                    // submit that got no answer, an attestKey error, a process
                    // killed while either was in flight all left a key Apple
                    // had already attested (or already refused) in storage,
                    // and every later cold start asked Apple to attest it
                    // again, failed, and spent a challenge and an Apple
                    // request for nothing - the install was never attested.
                    // Forgotten here, the next attempt generates a fresh key
                    // whatever happened to this one, including a kill that no
                    // completion handler would ever see.
                    d.removeObject(forKey: "roasit_attest_key")
                    service.attestKey(keyId, clientDataHash: hash) { attestation, err in
                        guard let attestation = attestation else {
                            if self.debug { print("[Roasit] App Attest attestKey: \(String(describing: err))") }
                            // serverUnavailable is the one error Apple says to
                            // retry with the same key; after any other its docs
                            // say to discard the key and generate another.
                            if (err as? DCError)?.code == .serverUnavailable {
                                d.set(keyId, forKey: "roasit_attest_key")
                            }
                            return
                        }
                        // keyId comes back base64 already; the server decodes both.
                        self.submitAttestation(challenge: challenge, keyId: keyId, attestation: attestation.base64EncodedString()) { ok in
                            // On any ANSWER, positive or negative: a rejection
                            // is as final as an acceptance, and writing it only
                            // on success made every cold start mint another App
                            // Attest key. But a transport failure, a 503 from a
                            // restarting server and a challenge that expired
                            // while Apple was attesting are not answers - nil
                            // says so, and the install is left to try once more
                            // next launch rather than being marked done for ever
                            // on a dropped connection. It tries with a new key:
                            // Apple has attested this one, and it was forgotten
                            // before attestKey ran.
                            guard let ok = ok else {
                                if self.debug { print("[Roasit] App Attest submit got no answer; will try again next launch with a new key") }
                                return
                            }
                            d.set(true, forKey: "roasit_attested")
                            if self.debug { print("[Roasit] App Attest submitted, accepted=\(ok)") }
                        }
                    }
                }
            }
        }
        #endif
    }

    /// Asks the server for a one-time challenge to bind the attestation to.
    private func fetchChallenge(_ done: @escaping (String?) -> Void) {
        guard let url = URL(string: baseURL + "/v1/attest/challenge") else { done(nil); return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(appToken, forHTTPHeaderField: "X-App-Token")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["user_id": userId])
        session.dataTask(with: req) { data, resp, _ in
            guard let data = data, (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { done(nil); return }
            // Attestation off for this app - the default. Record it so this
            // install stops asking on every cold start, and so it never spends
            // an App Attest key to be told the same thing.
            if (obj["mode"] as? String) == "off" {
                UserDefaults.standard.set(true, forKey: "roasit_attested")
                if self.debug { print("[Roasit] attestation is off for this app") }
                done(nil)
                return
            }
            guard let c = obj["challenge"] as? String else { done(nil); return }
            done(c)
        }.resume()
    }

    private func submitAttestation(challenge: String, keyId: String, attestation: String, done: @escaping (Bool?) -> Void) {
        guard let url = URL(string: baseURL + "/v1/attest") else { done(false); return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(appToken, forHTTPHeaderField: "X-App-Token")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "user_id": userId, "platform": "ios", "challenge": challenge,
            "key_id": keyId, "attestation": attestation,
        ])
        // nil means NO ANSWER, false and true are answers.
        //
        // This collapsed a dropped connection, a 503 from a restarting server
        // and an expired challenge into the same `false` the server sends when
        // it has decided - and the caller wrote "attested" for all of them, so
        // one bad moment disabled attestation for that install for good.
        // Android and Flutter both distinguish the two; iOS did not.
        session.dataTask(with: req) { data, resp, _ in
            guard let data = data, (resp as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { done(nil); return }
            done(obj["attested"] as? Bool ?? false)
        }.resume()
    }

    /// Reads the Apple Search Ads attribution token.
    ///
    /// Requires iOS 14.3 and real hardware - on the Simulator the framework
    /// always throws `networkError`, which must not be mistaken for "this
    /// install was organic". It blocks, so it runs off the main thread. The
    /// token is kept in memory and sent with every batch until the server has
    /// resolved it; after 24 hours Apple stops answering for it anyway.
    private func loadAttributionToken() {
        #if os(macOS) || targetEnvironment(macCatalyst)
        // Apple Ads promotes iPhone and iPad apps only: no Mac install has a
        // campaign to be attributed to, and the token is not asked for.
        if debug { print("[Roasit] no Apple Ads token on a Mac: Apple Ads does not run Mac App Store campaigns") }
        #elseif canImport(AdServices)
        if #available(iOS 14.3, *) {
            work.async { [weak self] in
                guard let self = self else { return }
                do {
                    let tok = try AAAttribution.attributionToken()
                    guard !tok.isEmpty else { return }
                    self.lock.lock()
                    self.attributionToken = tok
                    self.attributionTokenTS = Int64(Date().timeIntervalSince1970)
                    self.lock.unlock()
                    if self.debug { print("[Roasit] AdServices token acquired") }
                } catch {
                    // networkError on the Simulator, or no connectivity yet.
                    if self.debug { print("[Roasit] AdServices token: \(error)") }
                }
            }
        }
        #endif
    }

    private func start(endpoint: String, appToken: String, environment: Environment, debug: Bool) {
        guard self.endpoint.isEmpty, !waitingForUnlock else { return }
        // Nothing stored is read before it can be.
        //
        // iOS launches an app into the background before the user has unlocked
        // the device for the first time since a reboot - a silent push, a
        // background fetch, a location wake, a prewarm - and until that unlock
        // neither the UserDefaults plist nor Application Support can be read.
        // The uid came back nil, so this minted a new id and enqueued an
        // install: the server, which counts installs by user id, recorded a
        // phantom install for a device it already knew, attributed it, fired an
        // install postback at the ad network, and split the device's history
        // across two ids. The queue file failed to load the same way, and the
        // next save overwrote it with the in-memory queue, deleting every
        // unsent event on it.
        //
        // So the endpoint stays empty - enqueue parks events as it does before
        // initialize, and a second initialize is ignored - and start runs again
        // once the data can be read. Protected data alone does not decide it:
        // it is also "unavailable" on every locked background launch AFTER the
        // first unlock, when the file and the defaults read fine, and waiting
        // then would hold that launch's events in memory until the user next
        // unlocked. The flag belongs to the main thread; off it, a readable
        // queue file answers the question and anything else asks the main
        // thread.
        var stored: Data? = nil
        #if canImport(UIKit)
        let onMain = Thread.isMainThread
        if !onMain || Roasit.sharedApplication()?.isProtectedDataAvailable == false {
            stored = readableQueue()
            // A first launch has no queue file to read. Off the main thread
            // that alone sent initialize to the main queue, so on an unlocked
            // device's very first launch userId was still empty when it
            // returned - the launch whose ad revenue most needs joining. An
            // empty queue file that can be created and read back answers the
            // same question; before the first unlock it can be neither. Never
            // over an existing one: a file that merely looked missing keeps
            // its events.
            if stored == nil && !FileManager.default.fileExists(atPath: queueURL.path) {
                try? Data("[]".utf8).write(to: queueURL, options: .withoutOverwriting)
                stored = readableQueue()
            }
            if stored == nil && !onMain {
                DispatchQueue.main.async { [weak self] in self?.start(endpoint: endpoint, appToken: appToken, environment: environment, debug: debug) }
                return
            }
            if stored == nil {
                waitingForUnlock = true
                if debug { print("[Roasit] stored data unreadable until the device is unlocked; starting then") }
                // Once, on whichever comes first. didBecomeActive covers an
                // unlock that happened while this process was suspended.
                let resume: (Notification) -> Void = { [weak self] _ in
                    guard let s = self, s.waitingForUnlock else { return }
                    s.unlockObservers.forEach { NotificationCenter.default.removeObserver($0) }
                    s.unlockObservers.removeAll()
                    s.waitingForUnlock = false
                    s.start(endpoint: endpoint, appToken: appToken, environment: environment, debug: debug)
                }
                let nc = NotificationCenter.default
                unlockObservers = [
                    nc.addObserver(forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main, using: resume),
                    nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main, using: resume),
                ]
                return
            }
        }
        #endif
        // Every trailing slash, and surrounding whitespace. One slash came off,
        // once: "https://host//" became "https://host//v1/events", the server's
        // mux redirected it, URLSession re-issued the POST as a GET, the 405
        // that came back is a client error - and a client error drops the
        // batch. Every event from every device on that build was deleted on
        // the device. A stray space made URL(string:) nil and the SDK silently
        // sent nothing. The other four SDKs already normalise both.
        var base = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        self.baseURL = base
        // Under the lock enqueue reads it with, so an event cannot be parked
        // as "before initialize" after the early events were already queued.
        lock.lock(); self.endpoint = base + "/v1/events"; lock.unlock()
        // Trimmed already by initialize's appTokenValue: a token read from a
        // file or remote config often ends in a newline, and a header value
        // cannot carry one.
        self.appToken = appToken
        self.environment = environment
        self.debug = debug
        if environment == .sandbox { print("[Roasit] SANDBOX mode: events are accepted but excluded from reports") }
        let d = UserDefaults.standard
        if let u = d.string(forKey: "roasit_uid") { userId = u } else {
            userId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            d.set(userId, forKey: "roasit_uid")
        }
        loadQueue(stored)
        // Read before the queue goes live: the batch that creates this user
        // on the server is the one that has to carry them.
        let installed = Roasit.installTimes()
        let fromStore = Roasit.storeInstall()
        lock.lock()
        firstInstallTS = installed.first
        lastUpdateTS = installed.last
        storeInstalled = fromStore
        #if os(macOS) || targetEnvironment(macCatalyst)
        // AppTransaction may have answered already: its word, not the guess.
        if distributorKnown { storeInstalled = macStoreInstallLocked() }
        #endif
        // A purchase tracked before initialize reaches the disk now, with the
        // queue it joins; see enqueue.
        let earlyPurchase = early.contains { ($0["type"] as? String) == "iap" }
        queue.append(contentsOf: early)
        early.removeAll()
        // The server attributes an install once, on the batch that creates
        // the user, and never looks at an advertising id that arrives later.
        // The documented order - initialize at launch, setAdvertisingId once
        // the ATT prompt is answered - sent that batch a second after launch,
        // before the user could answer, so the IDFA never reached the click
        // match: an install whose click carried the IDFA fell back to the IP
        // window, and landed as organic for good when the IPs differed, and a
        // reinstall by a user who allowed tracking counted as a new install.
        // An app that declares the usage description is going to ask, so its
        // first batch waits for the answer and the IDFA, up to a minute.
        let installPending = !d.bool(forKey: "roasit_installed") || queue.contains { ($0["type"] as? String) == "install" }
        if installPending && advertisingId.isEmpty && Roasit.asksForTracking() {
            idfaWaitUntil = Date().addingTimeInterval(idfaWait)
        }
        let holding = idfaWaitUntil != nil
        lock.unlock()
        if earlyPurchase { saveWork.async { [weak self] in self?.saveQueue() } }
        if holding && debug { print("[Roasit] first batch waits for the ATT answer and setAdvertisingId, up to \(Int(idfaWait)) s") }
        loadAttributionToken()
        attestDevice()
        if !d.bool(forKey: "roasit_installed") {
            enqueue("install", props: nil, revenue: nil, currency: nil)
            // The install event has to be ON DISK before the flag is set. A kill
            // in between leaves a device that believes it has already reported an
            // install it never sent, and the flag is true from then on, so it is
            // never re-created. Killed the other way round, the next launch
            // enqueues a second install under the same user id, which the server
            // counts once.
            saveQueue()
            d.set(true, forKey: "roasit_installed")
            #if !os(macOS) && !targetEnvironment(macCatalyst)
            // Register for SKAdNetwork on first launch so Apple starts the conversion window.
            // Not on a Mac, where it has no effect.
            if Roasit.manageSkanConversionValues { applySkan(fine: 0, coarse: "low", lock: false, window: 0, remember: true) }
            #endif
        }
        // Not unconditionally. An app with a background mode - silent push,
        // background fetch - is launched into the background with no user in
        // front of it, and counting that as a session made a dormant user
        // retained on every day a push woke the app; the real open later in the
        // same process then found a session already counted and added none.
        #if canImport(UIKit)
        DispatchQueue.main.async { [weak self] in
            guard let s = self, !s.sessionStarted else { return }
            if Roasit.sharedApplication()?.applicationState == .background { return }
            s.sessionStarted = true
            s.enqueue("session_start", props: nil, revenue: nil, currency: nil)
        }
        #elseif os(macOS)
        DispatchQueue.main.async { [weak self] in
            guard let s = self, !s.sessionStarted else { return }
            // An app launched hidden - a login item - has no user in front of
            // it: its first session is its first time in front (observeMac).
            if NSApp?.isHidden == true { return }
            s.sessionStarted = true
            s.enqueue("session_start", props: nil, revenue: nil, currency: nil)
        }
        #else
        enqueue("session_start", props: nil, revenue: nil, currency: nil)
        #endif
        #if targetEnvironment(macCatalyst)
        observeMac(leaving: UIApplication.willResignActiveNotification, back: UIApplication.didBecomeActiveNotification,
                   quitting: UIApplication.willTerminateNotification)
        #elseif os(macOS)
        observeMac(leaving: NSApplication.didResignActiveNotification, back: NSApplication.didBecomeActiveNotification,
                   quitting: NSApplication.willTerminateNotification)
        #elseif canImport(UIKit)
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let s = self else { return }
            s.pausedAt = Date()
            // Ask iOS for a few extra seconds so the last batch actually leaves the device before suspension.
            let app = Roasit.sharedApplication()
            var task = UIBackgroundTaskIdentifier.invalid
            task = app?.beginBackgroundTask { if task != .invalid { app?.endBackgroundTask(task) }; task = .invalid } ?? .invalid
            s.work.async {
                // Leaving the app ends the wait for the IDFA: the batch goes
                // now, in the background time asked for above, rather than
                // at a next launch that may be days away and on another network.
                s.lock.lock(); s.idfaWaitUntil = nil; s.lock.unlock()
                s.saveQueue(); s.flushNow()
                DispatchQueue.main.async { if task != .invalid { app?.endBackgroundTask(task) }; task = .invalid }
            }
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let s = self else { return }
            // The first time a background-launched process comes to the front is
            // the user opening the app.
            if !s.sessionStarted {
                s.sessionStarted = true
                s.enqueue("session_start", props: nil, revenue: nil, currency: nil)
                return
            }
            guard let p = s.pausedAt, Date().timeIntervalSince(p) > s.sessionTimeout else { return }
            s.enqueue("session_start", props: nil, revenue: nil, currency: nil)
        }
        #endif
        work.asyncAfter(deadline: .now() + 1) { [weak self] in self?.loop() }
    }

    private func loop() {
        flushNow()
        saveQueue()
        // Every second while the first batch waits for the IDFA, so it leaves
        // as soon as the answer is in rather than on the next 15 s tick.
        lock.lock(); let waiting = idfaWaitUntil != nil; lock.unlock()
        work.asyncAfter(deadline: .now() + (waiting ? 1 : (backoff > 0 ? backoff : flushInterval))) { [weak self] in self?.loop() }
    }

    /// Whether flushNow still holds the first batch for the IDFA. Ends, for
    /// the rest of the process, once an id is set, the user has refused or
    /// cannot be asked, or the wait runs out.
    private func holdingForIdfa() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let until = idfaWaitUntil else { return false }
        if advertisingId.isEmpty && Date() < until {
            switch Roasit.trackingStatus() {
            case 0?:
                return true // not answered yet
            case 3?:
                // Allowed: the prompt's completion handler is about to pass
                // the IDFA. A few seconds for that, not the whole minute, for
                // an app that asks for tracking but never passes it.
                let grace = Date().addingTimeInterval(idfaGrace)
                if grace < until { idfaWaitUntil = grace }
                return true
            default:
                break // restricted, denied, or no ATT in this process
            }
        }
        idfaWaitUntil = nil
        return false
    }

    /// Whether the app declares NSUserTrackingUsageDescription, without which
    /// it cannot show the ATT prompt at all. Never on a Mac, an iPhone app
    /// running on one included.
    private static func asksForTracking() -> Bool {
        #if os(macOS) || targetEnvironment(macCatalyst)
        // Apple: on macOS ATT's status is always notDetermined and the IDFA
        // all zeros. A first batch held for an answer that never comes would
        // wait its whole minute on every Mac install.
        return false
        #else
        // The same for an iPhone or iPad app running on a Mac with Apple
        // silicon: it is the iOS build, but ATT asks nothing there either.
        if #available(iOS 14.0, *), ProcessInfo.processInfo.isiOSAppOnMac { return false }
        return Bundle.main.object(forInfoDictionaryKey: "NSUserTrackingUsageDescription") != nil
        #endif
    }

    /// ATT's answer - 0 not determined, 1 restricted, 2 denied, 3 authorized -
    /// or nil when AppTrackingTransparency is not there (iOS before 14) or
    /// could not be loaded. Read through the runtime rather than by linking
    /// the framework: the SDK itself needs no ATT, and linking it would add it
    /// to every app, including those that never ask for tracking.
    ///
    /// It is not always loaded when the SDK first asks, though. This read
    /// assumed an app that shows the prompt had loaded it, which holds only
    /// for an app that links AppTrackingTransparency itself, the way
    /// ios/README.md has the integrator do it. An app that leaves the prompt
    /// to a consent or mediation SDK gets the framework dlopen()ed on first
    /// use instead, well after initialize - Unity's own iOS Support package
    /// loads it exactly that way. Read as "not loaded" at the first flush, one
    /// second after initialize, that ended the IDFA wait and sent the install
    /// batch without the IDFA, the very defect the wait exists for: the server
    /// matches a click by advertising id only on the batch that creates the
    /// user, so the install fell back to the IP window and stayed organic for
    /// good when the click's address and the install's differed. So an app
    /// that declares the usage description - it is going to ask - has the
    /// framework loaded here, the way those SDKs load it. On iOS 13 there is
    /// nothing to load, the dlopen fails, and nil still releases the wait at
    /// the first flush rather than holding every install for the whole bound.
    private static func trackingStatus() -> UInt? {
        if NSClassFromString("ATTrackingManager") == nil && asksForTracking() {
            _ = dlopen("/System/Library/Frameworks/AppTrackingTransparency.framework/AppTrackingTransparency", RTLD_LAZY)
        }
        guard let cls = NSClassFromString("ATTrackingManager") else { return nil }
        let sel = NSSelectorFromString("trackingAuthorizationStatus")
        guard let m = class_getClassMethod(cls, sel) else { return nil }
        typealias Getter = @convention(c) (AnyClass, Selector) -> UInt
        return unsafeBitCast(method_getImplementation(m), to: Getter.self)(cls, sel)
    }

    private func enqueue(_ type: String, props: [String: Any]?, revenue: Double?, currency: String?) {
        if let r = revenue, r.isNaN || r.isInfinite { return }
        var e: [String: Any] = ["id": UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(), "type": type, "ts": Int64(Date().timeIntervalSince1970 * 1000)]
        if let r = revenue { e["revenue"] = r; e["currency"] = currency ?? "USD" }
        if let p = props, !p.isEmpty {
            var safe: [String: Any] = [:]
            for (k, v) in p.prefix(50) { safe[k] = Roasit.jsonSafe(v) }
            e["props"] = safe
        }
        lock.lock()
        if type == "iap" { markStoreSandboxLocked(&e) }
        // Before initialize, held rather than dropped. A StoreKit
        // Transaction.updates replay at launch - a purchase finished while the
        // app was not running - arrives before an app that initializes after a
        // consent prompt has called initialize, and "guard !endpoint.isEmpty
        // else { return }" discarded it: never in cohort revenue, ROAS, the
        // SKAN value or any partner postback. Flutter always kept them. They
        // are queued, with the time they were tracked, when the SDK starts.
        if endpoint.isEmpty {
            if early.count < maxEarly { early.append(e) }
            lock.unlock()
            return
        }
        if queue.count >= maxQueue { dropOne() }
        queue.append(e)
        let count = queue.count
        lock.unlock()
        // A purchase goes to disk now, not at the loop's next save. That save
        // comes after the tick's send - up to 15 s later, and up to five
        // minutes plus the send while a Roasit outage has the SDK backing off -
        // and a crash or a kill in the foreground before it lost the sale for
        // good: the app has already finished the transaction, so StoreKit never
        // delivers it again. Leaving the app was always safe; this is the rest.
        if type == "iap" { saveWork.async { [weak self] in self?.saveQueue() } }
        if debug { print("[Roasit] \(type)") }
        // Enough events piled up: send now instead of waiting for the timer (unless we are backing off).
        if count >= flushBatch { work.async { [weak self] in if let s = self, s.backoff <= 0 { s.flushNow() } } }
    }

    /// A props value as JSON can carry it: a string, a number - null for a NaN
    /// or an infinity, which JSON has no way to write - and anything else as
    /// its description.
    ///
    /// The number is judged by its value. This tested the static types Double
    /// and Float, and a CGFloat or a Decimal is neither: boxed in Any, each is
    /// an NSNumber, so a CGFloat 0/0 - a ratio of two UIKit
    /// lengths that are both zero, say - was queued as NaN. The next queue
    /// save raised NSInvalidArgumentException in JSONSerialization, which try?
    /// cannot catch, and the host app crashed; or, with no save before it, the
    /// next send found the batch unserializable and deleted up to 200 events,
    /// the first launch's install among them.
    private static func jsonSafe(_ v: Any) -> Any {
        switch v {
        case is String:
            return v
        case let n as NSNumber:
            let d = n.doubleValue
            return d.isNaN || d.isInfinite ? NSNull() : n
        default:
            return String(describing: v)
        }
    }

    /// A batch bounded by BYTES as well as by event count.
    ///
    /// The server refuses a body over 1 MB with a 413, and a 413 is a 4xx,
    /// which this SDK drops rather than retries - correctly, because resending
    /// the same body cannot work. So a count-only limit meant an app with rich
    /// props deleted its own events: two hundred events at 5 KB each is already
    /// past the limit, and every one of them was lost with no way to notice.
    ///
    /// An event whose own encoding exceeds the budget can never be sent by any
    /// batch, so it is dropped here rather than carried in the queue for ever,
    /// blocking everything behind it. Caller holds the lock.
    private static let maxBatchBytes = 512 * 1024
    /// The largest single event the server will take, with room for the envelope.
    private static let maxEventBytes = 900 * 1024

    private func takeBatchLocked() -> [[String: Any]] {
        var out: [[String: Any]] = []
        var bytes = 0
        while out.count < flushBatch * 5 && out.count < queue.count {
            // An event JSON cannot write is dropped alone. It went into the
            // batch, the batch failed the same test in flushNow, and every event
            // in it was deleted with it - up to 200, an install and purchases
            // among them.
            guard JSONSerialization.isValidJSONObject(queue[out.count]),
                  let data = try? JSONSerialization.data(withJSONObject: queue[out.count]) else {
                print("[Roasit] dropped one event JSON cannot write: \(queue[out.count]["type"] as? String ?? "?")")
                queue.remove(at: out.count)
                continue
            }
            var e = queue[out.count]
            var size = data.count + 1
            // Strip props BEFORE the drop test, not after it.
            // Only props can make an event this big: id, type, ts, revenue and
            // currency together are under 200 bytes. A stripped event always fits,
            // so the drop below becomes a backstop rather than the normal path -
            // which is what it was when this ran in the other order, destroying on
            // the device exactly the revenue events the strip exists to deliver.
            // Nothing is lost that would have survived anyway: the server replaces
            // props larger than 4096 bytes with an empty object, so the identifying
            // keys kept here are more than it would have stored.
            // The strip is written back to the queue, so it survives a failed send
            // and the restart after it.
            if size > Roasit.maxBatchBytes {
                var keep: [String: Any] = [:]
                if let props = e["props"] as? [String: Any] {
                    for k in ["transaction_id", "product_id", "source", "store"] {
                        if let v = props[k] as? String, !v.isEmpty, v.count <= 200 { keep[k] = v }
                    }
                    // What store the purchase was made in; see enqueue.
                    if let s = props["sandbox"] as? Bool { keep["sandbox"] = s }
                }
                e["props"] = keep
                if let d = try? JSONSerialization.data(withJSONObject: e) { size = d.count + 1 }
                queue[out.count] = e
                print("[Roasit] stripped props from one oversized event so it can be batched")
            }
            // A backstop: an event this big with no props at all cannot be
            // made to fit, and holding it blocks every event behind it.
            if size > Roasit.maxEventBytes {
                print("[Roasit] dropped one oversized event (\(size / 1024) KB); it cannot fit in any request")
                queue.remove(at: out.count)
                continue
            }
            if bytes + size > Roasit.maxBatchBytes && !out.isEmpty { break }
            bytes += size
            out.append(e)
        }
        return out
    }

    private func flushNow() {
        if flushing { return }
        if holdingForIdfa() { return }
        #if os(macOS) || targetEnvironment(macCatalyst)
        // On a Mac every batch waits for AppTransaction's answer, which comes
        // within distributorWait of the launch: store_install is part of it.
        lock.lock(); let storeKnown = distributorKnown; lock.unlock()
        if !storeKnown { return }
        #endif
        lock.lock()
        // A purchase whose mark waits for AppDistributor holds the batch, for
        // distributorWait at most. On the iOS 18.3 simulator the first batch
        // left before it, and the purchases of the launch - a StoreKit replay
        // of one finished while the app was closed, say - went as sales.
        if !sandboxAwaiting.isEmpty { lock.unlock(); return }
        let batch = takeBatchLocked()
        lock.unlock()
        // What Google's EU consent rules ask of every conversion sent there; see
        // setConsent. Read at every send: a consent tool's answer comes while
        // the app runs.
        lock.lock(); let given = consent; lock.unlock()
        let defaults = UserDefaults.standard
        let answer = given ?? defaults.dictionary(forKey: Roasit.consentKey) as? [String: Bool] ?? Roasit.tcfConsent(defaults)
        // With nothing queued, a batch of no events goes when the answer has
        // changed since the last batch the server answered, so it reaches the
        // install it was given for. It went only with the next event: the
        // install's batch leaves at launch, before a consent tool has shown its
        // form, and the answer then waited for whatever the player did next -
        // past the moment the server sent the install to Google without it.
        // Not before this process has had a batch answered: that batch carries
        // the answer of its moment.
        if batch.isEmpty && (!answeredOnce || answer == nil || answer == answeredConsent) { return }
        flushing = true
        var payload: [String: Any] = [
            "user_id": userId, "platform": Roasit.platform,
            "country": Locale.current.regionCode ?? "",
            "app_version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
            "device_model": deviceModel(),
            "os_version": osVersion(),
            // ios/ from a Mac too: the SDK, not the device.
            "sdk": "ios/" + Roasit.version,
            "events": batch,
        ]
        if environment == .sandbox { payload["environment"] = "sandbox" }
        lock.lock(); let adid = advertisingId; let firstInstall = firstInstallTS; let lastUpdate = lastUpdateTS; let fromStore = storeInstalled; lock.unlock()
        if !adid.isEmpty { payload["advertising_id"] = adid }
        // When the app was first installed on this device, which an update
        // keeps, and when it was last installed or updated. With neither, every
        // player of an app that adds Roasit in an update was a new install on
        // the day they opened it - counted in installs, retention and ARPU, and
        // posted to Meta, Google and TikTok as an install. The server tells
        // those players apart by these. Absent, never 0, when unknown.
        if firstInstall > 0 { payload["first_install_ts"] = firstInstall }
        if lastUpdate > 0 { payload["last_update_ts"] = lastUpdate }
        // Whether the App Store put the app here. The server takes a device
        // whose app was installed more than a day before its first batch, and
        // updated since, for a player it already had - until a store install
        // has shown the store hands out a build with the SDK. A build from
        // Xcode, TestFlight or App Review says false, so a release check
        // before the release is not taken for the store's first install.
        payload["store_install"] = fromStore
        if !attributionToken.isEmpty {
            payload["attribution_token"] = attributionToken
            payload["attribution_token_ts"] = attributionTokenTS
        }
        if let c = answer { payload["consent"] = c }
        // The app's own user id, as it is now, and the IDFV: the ids MAX's
        // user-level report and Adapty's webhooks can name this user by when
        // the app gave them its own. See setCustomerUserId.
        lock.lock(); let givenCustomer = customerUserId; lock.unlock()
        let customer = givenCustomer ?? defaults.string(forKey: Roasit.customerUserIdKey) ?? ""
        if !customer.isEmpty { payload["customer_user_id"] = customer }
        let vendor = vendorId()
        if !vendor.isEmpty { payload["idfv"] = vendor }
        guard let url = URL(string: endpoint) else { flushing = false; return }
        guard JSONSerialization.isValidJSONObject(payload), let body = try? JSONSerialization.data(withJSONObject: payload) else {
            // unserializable batch would block the queue forever: drop it
            let ids = Set(batch.compactMap { $0["id"] as? String })
            lock.lock(); queue.removeAll { ids.contains($0["id"] as? String ?? "") }; lock.unlock()
            if debug { print("[Roasit] dropped batch: not serializable") }
            flushing = false; return
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(appToken, forHTTPHeaderField: "X-App-Token")
        req.httpBody = body
        let sem = DispatchSemaphore(value: 0)
        var code = 0
        var text = ""
        var fromServer = false
        let task = session.dataTask(with: req) { data, resp, _ in
            code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            fromServer = Roasit.fromServer(resp)
            if let d = data { text = String(data: d, encoding: .utf8) ?? "" }
            sem.signal()
        }
        task.resume()
        // A request that outlives the wait is cancelled, not abandoned.
        //
        // timeoutInterval is URLSession's IDLE timeout, and the session's
        // resource timeout is seven days - so an upload trickling over a
        // starved link kept going after this gave up at 25 s. flushing was
        // then cleared, the next tick started a second POST of the same
        // batch, then a third: about 3 MB of duplicate body over five minutes
        // of the player's cellular data, none of it delivering the batch any
        // sooner. The completion handler still runs after cancel(), so this
        // waits for it before code and text are read.
        if sem.wait(timeout: .now() + 25) == .timedOut {
            task.cancel()
            _ = sem.wait(timeout: .now() + 5)
        }
        // Delivered, or refused for good - a bad key, a bad event, which no
        // resend changes - only on the Roasit server's own word: it marks every
        // answer with the X-Roasit header. Any 4xx but 408 and 429 used to be
        // taken for its refusal, whoever sent it, so a CDN's challenge in front
        // of the server - Cloudflare's 403 page under 'I'm Under Attack' mode
        // or a WAF rule - deleted the install, the sessions and the purchases
        // of every device it met, where the same page with a 503 was kept. And
        // any 2xx was taken for a delivery: a hotel's or an airline's sign-in
        // page, or a CDN's cached page, answered 200 deleted the batch the same
        // way. An answer without the mark is somebody else's, and is retried
        // like a 5xx.
        let ok = fromServer && (200...299).contains(code)
        let refused = fromServer && (400...499).contains(code) && code != 429 && code != 408
        if ok || refused {
            if !ok { print("[Roasit] dropped batch: \(code) \(text)") }
            let ids = Set(batch.compactMap { $0["id"] as? String })
            lock.lock(); queue.removeAll { ids.contains($0["id"] as? String ?? "") }; lock.unlock()
            backoff = 0
            answeredOnce = true
            answeredConsent = answer
            if ok && debug { print("[Roasit] \(text)") }
            if ok && text.contains("\"skan\"") { handleSkan(text) }
        } else {
            backoff = backoff <= 0 ? 10 : min(backoff * 2, 300)
            if debug { print("[Roasit] flush failed (\(code)\(code > 0 && !fromServer ? ", not from the Roasit server" : "")), retry in \(Int(backoff))s") }
        }
        flushing = false
    }

    /// Whether an answer carries the Roasit server's mark: the X-Roasit header,
    /// in any case - HTTP/2 has header names in lower case. See flushNow.
    static func fromServer(_ resp: URLResponse?) -> Bool {
        guard let http = resp as? HTTPURLResponse else { return false }
        return http.allHeaderFields.keys.contains { ($0 as? String)?.caseInsensitiveCompare("X-Roasit") == .orderedSame }
    }

    private func handleSkan(_ text: String) {
        guard let data = text.data(using: .utf8), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sk = root["skan"] as? [String: Any] else { return }
        let fine = (sk["fine"] as? NSNumber)?.intValue ?? 0
        let coarse = sk["coarse"] as? String ?? "low"
        let lock = (sk["lock"] as? Bool) ?? false
        // Keyed on the conversion window as well. Apple sends the postback of
        // SKAdNetwork 4's second window (days 3-7) and third (days 8-35) only
        // when the app updated the value during that window, and a value
        // applied once was never asked for again while fine|coarse stayed the
        // same: a non-payer, a payer who bought nothing more, a value locked in
        // the first window. Those installs reached the networks with one
        // postback of three.
        let window = (sk["window"] as? NSNumber)?.intValue ?? 0
        let key = "\(window)|\(fine)|\(coarse)"
        if UserDefaults.standard.string(forKey: "roasit_skan_applied") == key { return }
        // A value StoreKit has already refused this launch is not asked for
        // again every fifteen seconds.
        //
        // The dedupe above is written only on success - correctly, so a refused
        // value is retried rather than recorded as delivered - but the server
        // attaches the same skan object to EVERY batch response, so a value
        // Apple will not take (the window has closed, it is not higher than the
        // last one) was re-sent on every flush for the rest of the session and
        // every session after it.
        if refusedSkan.contains(key) { return }
        if Roasit.manageSkanConversionValues {
            applySkan(fine: fine, coarse: coarse, lock: lock, window: window, remember: true) { [weak self] ok in
                guard ok else {
                    self?.lock.lock(); self?.refusedSkan.insert(key); self?.lock.unlock()
                    return
                }
                DispatchQueue.main.async { Roasit.onSkanUpdated?(fine, coarse) }
            }
            return
        }
        // Not managing the value: recording it IS applying it, as far as this
        // SDK is concerned, so the callback is honest straight away.
        UserDefaults.standard.set(key, forKey: "roasit_skan_applied")
        DispatchQueue.main.async { Roasit.onSkanUpdated?(fine, coarse) }
    }

    /// done is called with whether Apple ACCEPTED the value.
    ///
    /// onSkanUpdated is documented as called when the SDK applies a
    /// SKAdNetwork value, and it used to be raised the moment the value was
    /// asked for - before StoreKit answered, and regardless of what it
    /// answered. So an app forwarding that callback to its own analytics
    /// shipped one event every fifteen seconds, for ever, describing a value
    /// that was never applied.
    private func applySkan(fine: Int, coarse: String, lock: Bool, window: Int, remember: Bool, done: ((Bool) -> Void)? = nil) {
        let f = max(0, min(63, fine))
        // The value is remembered only once Apple has ACCEPTED it.
        //
        // updatePostbackConversionValue is asynchronous and reports failure in
        // its completion handler - the window closed, the value is not higher
        // than the last one, StoreKit is unavailable - and this wrote
        // roasit_skan_applied before any of that came back. The dedupe above
        // then matched on the next batch and the SDK never tried again, so a
        // conversion value Apple had refused was recorded as delivered and the
        // install was reported to the network at whatever value did land.
        let mark = {
            if remember { UserDefaults.standard.set("\(window)|\(f)|\(coarse)", forKey: "roasit_skan_applied") }
            done?(true)
        }
        let refuse = { done?(false) }
        #if canImport(StoreKit) && os(iOS)
        if #available(iOS 16.1, *) {
            let cv: SKAdNetwork.CoarseConversionValue = coarse == "high" ? .high : (coarse == "medium" ? .medium : .low)
            SKAdNetwork.updatePostbackConversionValue(f, coarseValue: cv, lockWindow: lock) { err in
                if let e = err { print("[Roasit] SKAN update failed: \(e.localizedDescription)"); refuse() } else { mark() }
            }
        } else if #available(iOS 15.4, *) {
            SKAdNetwork.updatePostbackConversionValue(f) { err in
                if let e = err { print("[Roasit] SKAN update failed: \(e.localizedDescription)"); refuse() } else { mark() }
            }
        } else if #available(iOS 14.0, *) {
            // No completion handler on the deprecated call, so there is nothing
            // to wait for.
            SKAdNetwork.updateConversionValue(f)
            mark()
        } else {
            // Below iOS 14 there is no conversion value to set. Refusing rather
            // than marking keeps the record honest, and the caller remembers it
            // for the session so it is not asked for again on every batch.
            refuse()
        }
        #else
        mark()
        #endif
        if debug { print("[Roasit] SKAN value \(f) / \(coarse)\(lock ? " (locked)" : "")") }
    }

    /// When the app was first installed on this device and when it was last
    /// installed or updated, in unix milliseconds; 0 for one that cannot be
    /// read.
    ///
    /// iOS keeps no install record an app can read, so both come from the file
    /// system. The first is the creation date of the app's Library directory,
    /// which iOS makes with the app's data container when the app is
    /// installed: an update keeps it and deleting the app removes it. The
    /// second is the creation date of the app bundle. On the iOS 18.3 and 26.3
    /// simulators an update wrote the bundle anew, dated the update, and a first
    /// install kept the date the build was made, older than the Library
    /// directory; an App Store install on a device has not been checked. So a
    /// bundle not a full day newer than the Library directory is taken to have
    /// come with the install itself and is reported as the first install time,
    /// as Android reports an app never updated since it was installed.
    ///
    /// On a Mac, only in the App Sandbox: there the Library directory is the
    /// app's container's, which macOS makes when the app first runs and keeps
    /// through updates (and after the app is dragged to the Trash, so a
    /// reinstall keeps it too, with the SDK's user id). Outside the sandbox it
    /// is the Mac user's own, as old as the account, and would make every
    /// install one from before the SDK: none is sent. What a Mac App Store
    /// install and update do to the bundle's date has not been checked.
    static func installTimes() -> (first: Int64, last: Int64) {
        #if os(macOS) || targetEnvironment(macCatalyst)
        guard appSandboxed else { return (0, 0) }
        #endif
        func created(_ url: URL?) -> Date? {
            guard let path = url?.path, let d = (try? FileManager.default.attributesOfItem(atPath: path))?[.creationDate] as? Date,
                  d.timeIntervalSince1970 > 0 else { return nil }
            return d
        }
        guard let library = created(FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first) else { return (0, 0) }
        let first = Int64(library.timeIntervalSince1970 * 1000)
        guard let bundle = created(Bundle.main.bundleURL) else { return (first, 0) }
        if bundle.timeIntervalSince(library) < 24 * 60 * 60 { return (first, first) }
        return (first, Int64(bundle.timeIntervalSince1970 * 1000))
    }

    /// Whether the App Store installed this build: the app's receipt is the
    /// App Store's (`appStoreReceiptURL`'s last path component is `receipt`;
    /// TestFlight, App Review and Xcode builds have `sandboxReceipt`) and the
    /// bundle carries no `embedded.mobileprovision`, which development, ad hoc
    /// and enterprise builds do and the App Store strips. Always false on the
    /// simulator. The receipt URL is deprecated from iOS 18 in favour of
    /// StoreKit 2's AppTransaction, which answers asynchronously; the batch
    /// that creates the user must not wait for it, and the URL still answers.
    ///
    /// On a Mac the App Store's receipt and TestFlight's have the same name,
    /// and neither build carries its provisioning profile (TestFlight installs
    /// a Mac app without it, as the App Store does): only the sandbox answer
    /// tells them apart (macStoreInstallLocked). This is the answer the build
    /// gives at once; where AppTransaction is asked, every batch waits for its
    /// answer, which replaces it.
    static func storeInstall() -> Bool {
        #if os(macOS) || targetEnvironment(macCatalyst)
        return macReceipt && !storeSandboxBuild
        #else
        #if targetEnvironment(simulator)
        return false
        #else
        guard Bundle.main.appStoreReceiptURL?.lastPathComponent == "receipt" else { return false }
        return Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") == nil
        #endif
        #endif
    }

    /// Whether this build buys in the App Store's sandbox, as the build itself
    /// says it: on the simulator, or with an App Store receipt named
    /// `sandboxReceipt`, which TestFlight, App Review and Xcode builds get and
    /// the App Store's own build does not (its is `receipt`). The name is there
    /// before the receipt file is. Read once per process: a purchase tracked
    /// before initialize is marked too, and the build does not change while it
    /// runs.
    ///
    /// Not `!storeInstall()`. A build the App Store did not install is not
    /// therefore buying in its sandbox: an enterprise build, an app installed
    /// from an EU alternative app marketplace or the developer's website - which
    /// sells through its own payment provider, Apple's In-App Purchase not being
    /// there - and an iOS app on a Mac can all sell for real money, and the
    /// server keeps a purchase marked sandbox out of every revenue figure,
    /// postback and callback, with nothing to say so.
    ///
    /// On a Mac every receipt is named `receipt`: a build Xcode signed to run
    /// on the Mac it was built on (developmentBuild), and, on macOS 13 or
    /// later, a build with a receipt whose AppTransaction is not the
    /// production App Store's - TestFlight's, App Review's - asked at launch
    /// in AppDistributor's place (init). A build with no receipt that Xcode
    /// did not sign to run here - Developer ID - sells for real money. On
    /// macOS 12 a build with a receipt is taken for the App Store's: no
    /// TestFlight build runs there (the TestFlight app needs macOS 13), and
    /// the receipt's environment is not a field Apple documents.
    static let storeSandboxBuild: Bool = {
        #if os(macOS) || targetEnvironment(macCatalyst)
        if developmentBuild { return true }
        guard macReceipt else { return false }
        if #available(iOS 16.0, macOS 13.0, *) { return true }
        return false
        #else
        #if targetEnvironment(simulator)
        return true
        #else
        return Bundle.main.appStoreReceiptURL?.lastPathComponent == "sandboxReceipt"
        #endif
        #endif
    }()

    /// A purchase says, when it is tracked, whether it was made in the App
    /// Store's sandbox, where it costs nobody anything: TestFlight, App Review,
    /// an Xcode build. The server counted each one as a sale at full price -
    /// cohort revenue, ARPU, ROAS, Revenue by product - sent it to Meta, Google
    /// and TikTok as a Purchase and to the app's purchase callback. It reads
    /// `props.sandbox` true as the sandbox's and anything else as a sale, so
    /// true is sent only on the build's own word (storeSandboxBuild), and its
    /// own flag stays with the purchase: one queued under TestFlight and sent by
    /// the App Store build that replaced it is still TestFlight's.
    ///
    /// From iOS 17.4 AppDistributor names who installed the app, and one that
    /// is not the App Store, TestFlight or an enterprise program - an EU
    /// alternative app marketplace, the developer's website, a distributor iOS
    /// adds later - has no App Store sandbox to buy in, whatever the receipt is
    /// called. It answers asynchronously: a purchase tracked before it has
    /// waits for the answer, its batch held, and is marked sandbox when the
    /// answer allows it (distributorAnswered). With no answer within
    /// distributorWait the receipt's word stands; a veto that comes later holds
    /// for the purchases tracked after it. Caller holds the lock.
    ///
    /// The wait is written into the purchase itself (sandboxPendingKey), not
    /// only kept in memory. A purchase is on disk the moment it is tracked, and
    /// one tracked inside the wait went there as a sale: when the process died
    /// before the answer - a crash, a kill, a suspended app evicted - the next
    /// launch sent that free TestFlight, App Review or Xcode purchase as real
    /// revenue, with a Purchase to Meta, Google and TikTok. Read back from disk,
    /// a purchase still waiting waits for this launch's answer (loadQueue).
    private func markStoreSandboxLocked(_ e: inout [String: Any]) {
        var p = e["props"] as? [String: Any] ?? [:]
        p["sandbox"] = Roasit.storeSandboxBuild && distributorKnown && !distributorVeto
        e["props"] = p
        if !distributorKnown, let id = e["id"] as? String {
            sandboxAwaiting.insert(id)
            e[Roasit.sandboxPendingKey] = true
        }
    }

    /// Marks a purchase that was waiting for AppDistributor with its answer,
    /// and ends the wait. It waited only in a build that says it buys in the
    /// sandbox, so the receipt's word is sandbox; the answer can only rule the
    /// sandbox out. Caller holds the lock.
    private func settleSandboxLocked(_ e: inout [String: Any]) {
        var p = e["props"] as? [String: Any] ?? [:]
        p["sandbox"] = !distributorVeto
        e["props"] = p
        e.removeValue(forKey: Roasit.sandboxPendingKey)
    }

    /// The key a purchase carries while it waits for AppDistributor; never sent.
    private static let sandboxPendingKey = "sandbox_pending"

    /// Google's consent fields from the IAB TCF v2 keys a consent tool that
    /// follows the framework keeps in [defaults], as Google's consent mode
    /// reads them: eea from IABTCF_gdprApplies; once the user has answered
    /// (IABTCF_TCString), ad_user_data needs purposes 1 and 7 (7 by consent,
    /// or by the legitimate interest Google declares) and ad_personalization
    /// purposes 3 and 4, each with Google, vendor 755, agreed to. A field not
    /// known yet is left out: false would tell Google the user refused. nil
    /// when GDPR's application is not recorded.
    static func tcfConsent(_ defaults: UserDefaults) -> [String: Bool]? {
        let raw = defaults.object(forKey: "IABTCF_gdprApplies")
        let applies = (raw as? NSNumber)?.intValue ?? (raw as? String).flatMap { Int($0) }
        if applies == 0 { return ["eea": false] }
        guard applies == 1 else { return nil }
        guard let tc = defaults.string(forKey: "IABTCF_TCString"), !tc.isEmpty else { return ["eea": true] }
        func bit(_ key: String, _ n: Int) -> Bool {
            guard let s = defaults.string(forKey: key), s.count >= n else { return false }
            return s[s.index(s.startIndex, offsetBy: n - 1)] == "1"
        }
        let google = bit("IABTCF_VendorConsents", 755)
        let googleLi = bit("IABTCF_VendorLegitimateInterests", 755)
        return ["eea": true,
                "ad_user_data": google && bit("IABTCF_PurposeConsents", 1)
                    && (bit("IABTCF_PurposeConsents", 7) || (googleLi && bit("IABTCF_PurposeLegitimateInterests", 7))),
                "ad_personalization": google && bit("IABTCF_PurposeConsents", 3) && bit("IABTCF_PurposeConsents", 4)]
    }

    /// How long a purchase's mark waits for AppDistributor; see markStoreSandboxLocked.
    private static let distributorWait: TimeInterval = 2

    #if canImport(MarketplaceKit) && !os(macOS) && !targetEnvironment(macCatalyst)
    /// Whether AppDistributor names a distributor that cannot sell through the
    /// App Store's sandbox. Not when it cannot answer: the receipt's word stands.
    @available(iOS 17.4, *)
    private static func distributorRulesOutSandbox() async -> Bool {
        guard let d = try? await AppDistributor.current else { return false }
        switch d {
        case .appStore, .testFlight, .other: return false
        default: return true
        }
    }
    #endif

    /// AppDistributor's answer, or the wait for it running out (veto false),
    /// whichever comes first: the purchases tracked before it that are still on
    /// the device say sandbox after all, unless the sandbox was ruled out. A
    /// veto holds from whenever it comes.
    private func distributorAnswered(veto: Bool) {
        lock.lock()
        if veto { distributorVeto = true }
        guard !distributorKnown else { lock.unlock(); return }
        distributorKnown = true
        let held = !sandboxAwaiting.isEmpty
        #if os(macOS) || targetEnvironment(macCatalyst)
        // With the answer that marks the purchases, under the same lock:
        // flushNow sends no batch on a Mac before this, and none after it
        // without this.
        storeInstalled = macStoreInstallLocked()
        #endif
        var marked = false
        if !sandboxAwaiting.isEmpty {
            for i in queue.indices where sandboxAwaiting.contains(queue[i]["id"] as? String ?? "") {
                settleSandboxLocked(&queue[i])
                marked = true
            }
            for i in early.indices where sandboxAwaiting.contains(early[i]["id"] as? String ?? "") {
                settleSandboxLocked(&early[i])
            }
        }
        sandboxAwaiting.removeAll()
        lock.unlock()
        // The mark reaches the disk too, or a kill now sends the purchase as a
        // sale - and so does the end of the wait, or the next launch waits again.
        if marked { saveWork.async { [weak self] in self?.saveQueue() } }
        // And the batch flushNow held for it goes now, not on the next tick.
        if held { work.async { [weak self] in if let s = self, s.backoff <= 0 { s.flushNow() } } }
    }

    /// The conversion window of the value last applied, 0 before any.
    private func appliedSkanWindow() -> Int {
        Int(UserDefaults.standard.string(forKey: "roasit_skan_applied")?.split(separator: "|").first ?? "") ?? 0
    }

    private var queueURL: URL {
        var dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        #if os(macOS) || targetEnvironment(macCatalyst)
        // Outside the App Sandbox this is the Mac user's own Application
        // Support, which every app shares: two apps with Roasit would send
        // each other's events. The app's own folder in it, as Flutter's
        // path_provider keeps one; in the sandbox, the container's.
        dir.appendPathComponent(Bundle.main.bundleIdentifier ?? "Roasit", isDirectory: true)
        #endif
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("roasit_queue.json")
    }
    private func saveQueue() {
        saveLock.lock(); defer { saveLock.unlock() }
        // A queue file that exists but could not be read is not overwritten
        // until it has been. Written over unread, every unsent event in it -
        // an install, a purchase - was gone; read late, it joins the queue.
        lock.lock(); let loaded = queueLoaded; lock.unlock()
        if !loaded { loadQueue() }
        lock.lock()
        guard queueLoaded else { lock.unlock(); return }
        let all = queue
        lock.unlock()
        // Only what JSON can write. JSONSerialization raises an Objective-C
        // exception on anything else, which try? does not catch: one event with
        // a NaN in it crashed the host app here, on the loop's save, a
        // purchase's or the one on going to the background. Such an event is
        // left out of the file, and takeBatchLocked drops it. Checked after the
        // lock is let go: on a full queue the check takes tens of milliseconds,
        // and trackEvent and trackIap wait for that lock on the app's thread.
        let copy = all.filter { JSONSerialization.isValidJSONObject($0) }
        if let d = try? JSONSerialization.data(withJSONObject: copy) { try? d.write(to: queueURL, options: .atomic) }
    }
    /// The queue file's bytes when they can be read, which says the defaults
    /// beside it can be too. nil for a missing file, an unreadable one, and
    /// one with no data protection: that reads before the first unlock, when
    /// the defaults do not. Asked only where UIKit says whether protected
    /// data is available.
    #if canImport(UIKit)
    private func readableQueue() -> Data? {
        let url = queueURL
        if let p = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.protectionKey] as? FileProtectionType, p == .none { return nil }
        return try? Data(contentsOf: url)
    }
    #endif
    private func loadQueue(_ read: Data? = nil) {
        let url = queueURL
        guard let d = read ?? (try? Data(contentsOf: url)) else {
            // Missing is an empty queue. Present and unreadable - data
            // protection before the first unlock - is a queue not loaded yet.
            if !FileManager.default.fileExists(atPath: url.path) { lock.lock(); queueLoaded = true; lock.unlock() }
            return
        }
        var arr = (try? JSONSerialization.jsonObject(with: d) as? [[String: Any]]) ?? []
        lock.lock()
        var settled = false
        if !queueLoaded {
            // A purchase saved while it waited for AppDistributor - the process
            // died inside the wait - is marked with this launch's answer, or
            // waits for it, and holds the batch as it did; see
            // markStoreSandboxLocked.
            for i in arr.indices where arr[i][Roasit.sandboxPendingKey] != nil {
                if distributorKnown {
                    settleSandboxLocked(&arr[i])
                    settled = true
                } else if let id = arr[i]["id"] as? String {
                    sandboxAwaiting.insert(id)
                }
            }
            queue.append(contentsOf: arr)
            queueLoaded = true
        }
        lock.unlock()
        if settled { saveWork.async { [weak self] in self?.saveQueue() } }
    }
    #if canImport(UIKit)
    /// UIApplication.shared without a hard reference, so the SDK still compiles inside app extensions.
    private static func sharedApplication() -> UIApplication? {
        let sel = NSSelectorFromString("sharedApplication")
        guard UIApplication.responds(to: sel) else { return nil }
        return UIApplication.perform(sel)?.takeUnretainedValue() as? UIApplication
    }
    #endif
    /// The IDFV, UIDevice.identifierForVendor, as its uuidString writes it;
    /// "" while iOS gives none - Apple says it can be nil before the device's
    /// first unlock after a restart - and for the all-zero UUID, which names
    /// no device. Read until iOS gives one, then kept. None on a Mac, a Mac
    /// Catalyst app's included: a Mac's batches carry no IDFV, as the Flutter
    /// plugin's do not.
    private func vendorId() -> String {
        lock.lock(); let known = idfv; lock.unlock()
        if !known.isEmpty { return known }
        #if os(macOS) || targetEnvironment(macCatalyst)
        return ""
        #elseif canImport(UIKit)
        guard let v = UIDevice.current.identifierForVendor?.uuidString, v.contains(where: { $0 != "0" && $0 != "-" }) else { return "" }
        lock.lock(); idfv = v; lock.unlock()
        return v
        #else
        return ""
        #endif
    }
    /// The device's model identifier: uname's machine on an iPhone or iPad
    /// (iPhone15,2); on a Mac, where uname's machine is the CPU (arm64),
    /// sysctl's hw.model (Mac14,2).
    private func deviceModel() -> String {
        #if os(macOS) || targetEnvironment(macCatalyst)
        return Roasit.macModel()
        #else
        var sys = utsname(); uname(&sys)
        return withUnsafePointer(to: &sys.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) } }
        #endif
    }
    /// "iOS 17.5", or on a Mac "macOS 14.5" ("macOS 14.5.1" with a patch).
    private func osVersion() -> String {
        #if os(macOS) || targetEnvironment(macCatalyst)
        return Roasit.macOSVersion()
        #elseif canImport(UIKit)
        return "iOS " + UIDevice.current.systemVersion
        #else
        return "iOS " + ProcessInfo.processInfo.operatingSystemVersionString
        #endif
    }

    /// The platform every batch says: `ios` from an iPhone or iPad, and from
    /// an iPhone or iPad app running on a Mac; on a Mac - a macOS or a Mac
    /// Catalyst build - `macos` in the App Sandbox, which every Mac App Store
    /// build, and its TestFlight and Xcode builds, run in, and `other` outside
    /// it: a Developer ID build, sold from the developer's website or Steam,
    /// is no Mac App Store app, and Roasit files it as Unity's and Godot's
    /// desktop builds.
    static let platform: String = {
        #if os(macOS) || targetEnvironment(macCatalyst)
        return appSandboxed ? "macos" : "other"
        #else
        return "ios"
        #endif
    }()

    /// The store a purchase names on its own, the rule of every Roasit SDK on
    /// a Mac: from a build in the App Sandbox, `app_store` with the Mac App
    /// Store's receipt, which the App Store's and TestFlight's builds have, and
    /// `direct` without one - a build sold outside the Mac App Store, or one
    /// Xcode signed to run here, whose purchases are the sandbox's anyway - so
    /// Apple's fee comes off the App Store's alone. nil outside the sandbox (a
    /// Developer ID build says platform other, which takes no store fee) and
    /// on an iPhone or iPad, where a purchase that names no store is the App
    /// Store's already.
    static let macStore: String? = {
        #if os(macOS) || targetEnvironment(macCatalyst)
        guard appSandboxed else { return nil }
        return macReceipt ? "app_store" : "direct"
        #else
        return nil
        #endif
    }()

    #if os(macOS) || targetEnvironment(macCatalyst)
    // MARK: on a Mac

    /// Whether this process runs in the App Sandbox: macOS sets
    /// APP_SANDBOX_CONTAINER_ID in every sandboxed process, and the code
    /// signature carries the entitlement.
    static let appSandboxed: Bool =
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil || entitled("com.apple.security.app-sandbox")

    /// Whether the build has an App Store receipt
    /// (Contents/_MASReceipt/receipt): the Mac App Store's and TestFlight's
    /// builds do, an Xcode or a Developer ID build does not. The same name
    /// from both stores, so it says nothing of the sandbox.
    static let macReceipt: Bool = {
        guard let receipt = Bundle.main.appStoreReceiptURL else { return false }
        return FileManager.default.fileExists(atPath: receipt.path)
    }()

    /// Whether the build was signed to run on the Mac it was built on: Xcode
    /// adds get-task-allow (com.apple.security.get-task-allow under the
    /// hardened runtime) to every build it signs so, a release build too; an
    /// archive exported for the App Store or Developer ID goes without, and
    /// notarization refuses a build that has it. Its purchases are the
    /// sandbox's.
    static let developmentBuild: Bool = entitled("com.apple.security.get-task-allow") || entitled("get-task-allow")

    /// Whether this process's code signature grants entitlement [key] as true.
    static func entitled(_ key: String) -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return (SecTaskCopyValueForEntitlement(task, key as CFString, nil) as? Bool) == true
        #else
        // Mac Catalyst's SDK leaves SecTask out; Security has it on every Mac.
        // RTLD_DEFAULT, which Swift does not import for Mac Catalyst.
        typealias Create = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
        typealias Copy = @convention(c) (AnyObject, CFString, UnsafeMutableRawPointer?) -> Unmanaged<AnyObject>?
        let anywhere = UnsafeMutableRawPointer(bitPattern: -2)
        guard let create = dlsym(anywhere, "SecTaskCreateFromSelf"), let copy = dlsym(anywhere, "SecTaskCopyValueForEntitlement"),
              let task = unsafeBitCast(create, to: Create.self)(nil)?.takeRetainedValue() else { return false }
        return (unsafeBitCast(copy, to: Copy.self)(task, key as CFString, nil)?.takeRetainedValue() as? Bool) == true
        #endif
    }

    /// Whether this build buys in the App Store's sandbox, by StoreKit's
    /// AppTransaction: TestFlight's and App Review's builds do, the App
    /// Store's does not. Asked only of a build with a receipt (init): one with
    /// none has no app transaction to answer for, and asking could prompt the
    /// user to sign in to the App Store. With no answer within distributorWait
    /// the build is taken for the App Store's, as the Flutter plugin takes it:
    /// a production build's sales are not dropped while StoreKit is slow.
    /// [done] is called once, on any thread. AppTransaction's answer when it
    /// comes after the wait - it "may require network connectivity", Apple
    /// says, and App Review's Mac or a tester's on a slow network may take
    /// longer - is not thrown away: it goes to [late], once, on any thread.
    static func macStoreSandbox(_ done: @escaping (Bool) -> Void, late: @escaping (Bool) -> Void) {
        let answer = FirstAnswer(done, late: late)
        DispatchQueue.global().asyncAfter(deadline: .now() + distributorWait) { answer.give(false) }
        if #available(iOS 16.0, macOS 13.0, *) {
            Task { answer.transaction(await appTransactionSandbox()) }
        } else {
            answer.give(false)
        }
    }

    /// Passes on the first answer it is given, from whichever thread:
    /// AppTransaction and the wait's end race. AppTransaction's answer, when
    /// the wait's end came first, goes to [late]; nothing after that.
    private final class FirstAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var done: ((Bool) -> Void)?
        private var late: ((Bool) -> Void)?
        init(_ done: @escaping (Bool) -> Void, late: @escaping (Bool) -> Void) { self.done = done; self.late = late }
        /// The wait's end, or no AppTransaction to ask: the first answer only.
        func give(_ v: Bool) {
            lock.lock(); let d = done; done = nil; lock.unlock()
            d?(v)
        }
        /// AppTransaction's answer: the first, or the late one.
        func transaction(_ v: Bool) {
            lock.lock()
            let d = done
            let l = d == nil ? late : nil
            done = nil
            late = nil
            lock.unlock()
            if let d = d { d(v) } else { l?(v) }
        }
    }

    /// AppTransaction's answer after distributorWait, when the wait's end had
    /// taken the build for the App Store's: a TestFlight or App Review
    /// launch on a slow network. The purchases tracked from now on in this
    /// process say sandbox, and the batches from now on store_install false;
    /// what was tracked before it keeps its mark, as the batch that carried it
    /// may be on the server already. An answer that the build is the App
    /// Store's changes nothing: the wait's end took it for that.
    private func macLateAnswer(sandbox: Bool) {
        guard sandbox else { return }
        lock.lock()
        distributorVeto = false
        storeInstalled = macStoreInstallLocked()
        lock.unlock()
        if debug {
            print("[Roasit] AppTransaction answered after \(Int(Roasit.distributorWait)) s: a TestFlight or App Review build; purchases tracked from now on are the sandbox's")
        }
    }

    /// Whether StoreKit's AppTransaction names an environment other than the
    /// production App Store. Not when it cannot answer.
    @available(iOS 16.0, macOS 13.0, *)
    static func appTransactionSandbox() async -> Bool {
        guard let r = try? await AppTransaction.shared else { return false }
        switch r {
        case .verified(let t): return t.environment != .production
        case .unverified(let t, _): return t.environment != .production
        }
    }

    /// Whether the Mac App Store installed this build: it has the receipt and
    /// does not buy in the sandbox, by the answer the build has. Caller holds
    /// the lock.
    private func macStoreInstallLocked() -> Bool {
        Roasit.macReceipt && !(Roasit.storeSandboxBuild && !distributorVeto)
    }

    /// Sessions on a Mac. A Mac app runs on behind another app, which is
    /// what leaving it is (AppKit's resign active, UIKit's in Mac Catalyst,
    /// where the background comes only with every window closed or hidden):
    /// a return after more than sessionTimeout is a new session, as on iOS. A
    /// Mac app quits (Command-Q, its last window closed) with no trip to the
    /// background first: the queue is written then, and the events of its
    /// last seconds go at the next launch.
    private func observeMac(leaving: Notification.Name, back: Notification.Name, quitting: Notification.Name) {
        let nc = NotificationCenter.default
        nc.addObserver(forName: leaving, object: nil, queue: .main) { [weak self] _ in
            guard let s = self else { return }
            s.pausedAt = Date()
            s.work.async { s.saveQueue(); s.flushNow() }
        }
        nc.addObserver(forName: back, object: nil, queue: .main) { [weak self] _ in
            guard let s = self else { return }
            let away = s.pausedAt
            // Used once: a return with no leaving before it (the launch's own
            // activation) compares against nothing.
            s.pausedAt = nil
            if s.sessionStarted {
                guard let p = away, Date().timeIntervalSince(p) > s.sessionTimeout else { return }
            }
            // Or the first time in front of an app launched hidden.
            s.sessionStarted = true
            s.enqueue("session_start", props: nil, revenue: nil, currency: nil)
        }
        // On the posting thread (nil queue), so the write is done before
        // terminate returns to exit: not left on a queue the process leaves.
        nc.addObserver(forName: quitting, object: nil, queue: nil) { [weak self] _ in self?.saveQueue() }
    }

    /// The Mac's model identifier (Mac14,2, MacBookPro18,3); '' when it
    /// cannot be read, which the server takes for unknown.
    static func macModel() -> String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buf, &size, nil, 0) == 0 else { return "" }
        return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    }

    /// "macOS 14.5", "macOS 14.5.1": the patch only when there is one. The
    /// kernel's product version, which a Mac Catalyst app reads as a macOS
    /// app does; ProcessInfo's, if it cannot be read.
    static func macOSVersion() -> String {
        var size = 0
        if sysctlbyname("kern.osproductversion", nil, &size, nil, 0) == 0, size > 1 {
            var buf = [CChar](repeating: 0, count: size)
            if sysctlbyname("kern.osproductversion", &buf, &size, nil, 0) == 0 {
                let v = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                if !v.isEmpty { return "macOS " + v }
            }
        }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion)" + (v.patchVersion > 0 ? ".\(v.patchVersion)" : "")
    }
    #endif
}

/// Completes every redirect with the redirect response itself. See `session`.
private final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
