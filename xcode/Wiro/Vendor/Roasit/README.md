# Roasit iOS SDK 1.12.1

Install and purchase attribution for the Mac App Store build, reported to Roasit (https://roasit.com).
`Roasit.swift` is `Roasit/Sources/Roasit/Roasit.swift` from Roasit's SDK download, https://roasit.com/sdk/ios.zip,
version 1.12.1, copied unedited (SHA-256 `79ca6ba6142fb75fffdb0641642e0f16bc7a2421b1b04ffbe3eb7f43e745c18e`). 1.12.1 reports a Mac
App Store app as platform `macos`, and handles Mac sessions, quitting and AppTransaction's late answer. Changelog:
https://roasit.com/#/changelog.

- Compiled into the Mac app (the `Wiro` target) only, never into the Safari web extension.
- The app's side is `Wiro/Attribution.swift`: app token `b6215f5c82a9` (Roasit's app "Wiro AI for Safari",
  `package_macos` `ai.wiro.safari`), production only when the Mac App Store installed the app and the build is not a
  Debug build, sandbox everywhere else. On macOS 13 and later `Roasit.storeInstall()` says no for every build with a
  receipt until StoreKit's AppTransaction names the store, so there the app asks AppTransaction itself, two seconds
  at most, as the SDK does.
- Customer id: the wallet's `accountToken` from the panel's offer (`Apps/Iap/Products`), exactly the string Wiro sent
  (lowercase; never a Swift `UUID` and back, whose `uuidString` is uppercase), as Wiro-Api reports each purchase under
  it; the extension's `store.signout` clears it. A purchase goes to `trackIap` only after Wiro credited it (`store.finish`), only a
  purchased, unrevoked one, and of a plan only its first period (Wiro-Api reports renewals), with the transaction's
  own price, currency and StoreKit 2 id.
- macOS setup from the SDK's README (On macOS): macOS 12.0 or later (the target's deployment target); the App Sandbox
  outgoing-connections entitlement `com.apple.security.network.client`, which the app target gets from
  `ENABLE_OUTGOING_NETWORK_CONNECTIONS`; `Roasit.initialize` from `applicationDidFinishLaunching(_:)`. A Mac has no
  IDFA and no SKAdNetwork: no `setAdvertisingId`, no ATT, and no postback keys in `Info.plist`.
- The SDK's `PrivacyInfo.xcprivacy` is merged into `Wiro/PrivacyInfo.xcprivacy`: file timestamps (C617.1),
  UserDefaults (CA92.1) and six data types, all linked, none tracking (device id, user id, purchase history, product
  interaction, advertising data, coarse location).
- To update: download https://roasit.com/sdk/ios.zip, copy its `Roasit/Sources/Roasit/Roasit.swift` over this file
  unedited, merge any change in its `PrivacyInfo.xcprivacy` and in its README's On macOS section, check that
  `Roasit.storeInstall()` still exists and what it means on a Mac, then change the version and SHA-256 here.
