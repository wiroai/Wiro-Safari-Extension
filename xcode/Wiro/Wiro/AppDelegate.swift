//
//  AppDelegate.swift
//  Wiro
//
//  Created by Emin BUDAK on 8.11.2026.
//

import Cocoa

@main
class AppDelegate: NSObject, NSApplicationDelegate {

    private var launched = false
    private var launchedForCredits = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before any open-URL event: transactions are heard from the start.
        CreditStore.shared.start()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        launched = true
        Attribution.start()
        if launchedForCredits {
            // Opened from the Wiro panel: the purchase window is all it asked for.
            NSApp.windows.first { $0.contentViewController is ViewController }?.close()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await CreditStore.shared.finishCredited() }
    }

    /// wiro-safari://credits, opened by the extension's store.open: show the purchase window.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard urls.contains(where: { $0.scheme == SharedPurchases.appLink.scheme }) else { return }
        if !launched { launchedForCredits = true }
        CreditsWindowController.shared.show()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return true
    }

}
