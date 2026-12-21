// Checks how the panel asks for website access in this Mac's own WebKit
// extension runtime, the one Safari uses: the built panel opens with different
// website permissions, and the Sign in button and the card on the panel's home
// have to match them. Nothing leaves the Mac: fetch never answers, no tab
// opens, the sign-in is made up and no data is kept.
//
// npm test      (macOS 15.4 or newer, with Xcode)
import AppKit
import WebKit

enum Card: String {
    case none = "no card"
    case button = "the Allow button"
    case settings = "the way to Safari Settings"
}

struct Case {
    let name: String
    var granted: [String] = []
    var denied: [String] = []
    /// What Safari asks about after a click on Sign in, and its answer.
    let signInAsks: [String]
    var allow = false
    let opened: Card
    /// After a click on the card's button, and when the panel opens again.
    var clicked: Card?
    var openedAgain: Card?
}

let cases = [
    Case(name: "every website", granted: ["*://*/*"], signInAsks: [], opened: .none),
    Case(name: "every website, as <all_urls>", granted: ["<all_urls>"], signInAsks: [], opened: .none),
    Case(name: "every website but one", granted: ["*://*/*"], denied: ["*://*.example.com/*"], signInAsks: [], opened: .none),
    Case(name: "one other website", granted: ["*://*.example.com/*"], signInAsks: ["https://wiro.ai/*"], allow: true, opened: .button, clicked: .settings, openedAgain: .button),
    Case(name: "nothing yet, answered yes", signInAsks: ["<all_urls>"], allow: true, opened: .button, clicked: Card.none, openedAgain: Card.none),
    Case(name: "nothing yet, answered no", signInAsks: ["<all_urls>"], opened: .button, clicked: .settings, openedAgain: .button),
]

struct Failure: Error { let message: String }

@MainActor
final class Safari: NSObject, WKWebExtensionControllerDelegate {
    private let test: Case
    private let controller: WKWebExtensionController
    private let context: WKWebExtensionContext
    private var panel = WKWebView()
    private var asked: [String] = []

    init(_ test: Case, panel: WKWebExtension) throws {
        self.test = test
        // For the panel and the background page.
        let configuration = WKWebExtensionController.Configuration.nonPersistent()
        configuration.webViewConfiguration.userContentController.addUserScript(
            WKUserScript(source: "window.fetch = () => new Promise(() => {});", injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page))
        controller = WKWebExtensionController(configuration: configuration)
        context = WKWebExtensionContext(for: panel)
        super.init()
        for permission in panel.requestedPermissions { context.setPermissionStatus(.grantedExplicitly, for: permission) }
        for site in test.granted { context.setPermissionStatus(.grantedExplicitly, for: try WKWebExtension.MatchPattern(string: site)) }
        for site in test.denied { context.setPermissionStatus(.deniedExplicitly, for: try WKWebExtension.MatchPattern(string: site)) }
        controller.delegate = self
        try controller.load(context)
    }

    func webExtensionController(_ controller: WKWebExtensionController, promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>, in tab: (any WKWebExtensionTab)?, for extensionContext: WKWebExtensionContext, completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void) {
        asked += matchPatterns.map(\.string)
        completionHandler(test.allow ? matchPatterns : [], nil)
    }

    private func run(_ script: String) async throws -> Any? {
        try await panel.callAsyncJavaScript(script, in: nil, contentWorld: .page)
    }

    private func wait(for condition: String) async throws {
        for _ in 0..<200 {
            if let met = try? await run("return Boolean(\(condition))") as? Bool, met { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw Failure(message: "timed out waiting for \(condition)")
    }

    private func openPanel() async throws {
        guard let configuration = context.webViewConfiguration else { throw Failure(message: "the extension did not load") }
        panel = WKWebView(frame: NSRect(x: 0, y: 0, width: 380, height: 540), configuration: configuration)
        panel.load(URLRequest(url: context.baseURL.appendingPathComponent("panel.html")))
        try await wait(for: "document.querySelector('.signin, .home-tip')")
    }

    private func card() async throws -> Card {
        // The panel sent its own check before this one, so its answer is already in.
        let text = try await run("""
          await browser.permissions.contains({ origins: ['*://*/*'] });
          await new Promise(done => setTimeout(done, 50));
          return document.body.innerText;
          """) as? String ?? ""
        return text.contains("Safari Settings") ? .settings : text.contains("Allow Wiro on every website") ? .button : .none
    }

    func checkSignIn() async throws {
        try await openPanel()
        _ = try await run("document.querySelector('.signin button').click()")
        // The sign-in goes on after Safari's answer, and stops at the tab it cannot open here.
        try await wait(for: "document.querySelector('.box.err') || document.body.innerText.includes('Finish signing in')")
        if asked != test.signInAsks { throw Failure(message: "after Sign in Safari asks about \(asked), not \(test.signInAsks)") }
    }

    func checkCard() async throws {
        func expect(_ expected: Card, _ when: String) async throws {
            let shown = try await card()
            if shown != expected { throw Failure(message: "\(when) the panel shows \(shown.rawValue), not \(expected.rawValue)") }
        }
        try await openPanel()
        _ = try await run("""
          await browser.storage.local.set({ 'wiro.oauth.tokens': {
            accessToken: 'test', refreshToken: 'test', expiresAt: Date.now() + 3600000, clientId: 'test', issuer: 'https://api.wiro.ai',
          } });
          """)
        try await wait(for: "document.querySelector('.home-tip')")
        try await expect(test.opened, "when it opens,")
        guard let clicked = test.clicked, let openedAgain = test.openedAgain else { return }
        _ = try await run("[...document.querySelectorAll('button')].find(b => b.innerText.includes('Allow Wiro on every website')).click()")
        try await wait(for: "!document.body.innerText.includes('Allow Wiro on every website')")
        try await expect(clicked, "after the click")
        try await openPanel()
        try await wait(for: "document.querySelector('.home-tip')")
        try await expect(openedAgain, "when it opens again,")
    }
}

/// Nil when the case passes.
@MainActor
func failure(_ test: Case, _ panel: WKWebExtension) async -> String? {
    do {
        try await Safari(test, panel: panel).checkSignIn()
        try await Safari(test, panel: panel).checkCard()
        return nil
    } catch {
        return (error as? Failure)?.message ?? "\(error)"
    }
}

NSApplication.shared.setActivationPolicy(.prohibited)
Task { @MainActor in
    guard let panel = try? await WKWebExtension(resourceBaseURL: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).absoluteURL) else {
        print("FAIL  \(CommandLine.arguments[1]) is not a built extension")
        exit(1)
    }
    let runs = cases.map { test in (test, Task { @MainActor in await failure(test, panel) }) }
    var failed = false
    for (test, run) in runs {
        let message = await run.value
        if message != nil { failed = true }
        print(message.map { "FAIL  \(test.name): \($0)" } ?? "ok    \(test.name)")
    }
    exit(failed ? 1 : 0)
}
NSApplication.shared.run()
