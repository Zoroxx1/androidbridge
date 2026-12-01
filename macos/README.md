# AndroidBridge for Mac

Menu bar app. No Dock icon, no main window, no accounts, no servers.

## Build

```bash
brew install xcodegen          # once
cd macos
xcodegen generate              # writes AndroidBridgeMac.xcodeproj from project.yml
xcodebuild -project AndroidBridgeMac.xcodeproj \
           -scheme AndroidBridgeMac \
           -configuration Release \
           build
```

The result is `AndroidBridgeMac.app`. Package it however you like; a plain
`hdiutil create` volume is enough for a `.dmg`:

```bash
hdiutil create -volname AndroidBridge -srcfolder build/Release/AndroidBridgeMac.app \
               -ov -format UDZO AndroidBridgeMac.dmg
```

`Info.plist` sets `LSUIElement = YES`, so the app appears only in the menu bar.
It registers itself as a Login Item through `SMAppService.mainApp` on first launch.
`Resources/` is included in the target sources, so anything added there is copied
into the app bundle.

## Dependencies (exactly two)

| Component        | Package                                            |
|------------------|----------------------------------------------------|
| WebSocket client | Starscream 4.0.6 — https://github.com/daltoniam/Starscream |
| WebRTC           | WebRTC XCFramework — https://github.com/stasel/WebRTC |

`stasel/WebRTC` ships a prebuilt `WebRTC.xcframework` through SwiftPM. The
`webrtc-sdk/Webrtc` repository is a C++ source fork and cannot be consumed as a
package, so it is deliberately not used.

Everything else is a system framework: `NetServiceBrowser` for mDNS,
`UNUserNotificationCenter` for notifications, `CoreMedia` + `AVFoundation` for
video, `Security.framework` for the Keychain, `SMAppService` for the login item,
`CryptoKit` for fingerprinting.

## TLS

The phone generates its own certificate on first run; nothing is bundled here.
`ConnectionTrust.swift` computes SHA-256 of the certificate the phone presents:

- **first pairing** — accepted once, then cross-checked against the `cert_sha256`
  field inside the `pair_ok` frame before it is pinned;
- **every later connection** — must hash exactly to the fingerprint stored in the
  Keychain (`peer_cert_fingerprint`), or the handshake fails and the retry ladder
  runs.

There is no `TrustError.anchorMissing` case any more: there is no bundled
`.cer` to go missing, and no static private key anywhere in the repository.

## Pairing

1. The phone's settings screen shows a six-digit code (regenerable while it is
   on screen).
2. Type it into the menu bar popover once.
3. The phone mints a 256-bit token; the Mac stores it in the Keychain
   (`paired_mac_token`) and pins the certificate fingerprint beside it. Every
   future launch reconnects silently.

## Runtime switches

The six toggles in the popover write `@AppStorage` keys that `FeatureRouter`
reads directly (`FeatureToggle`), so a switch in the menu bar is exactly the
switch that gates the handler. The Mac needs no permissions of its own; all six
default to on except Screen Mirror, which also requires the Android accessibility
grant.
