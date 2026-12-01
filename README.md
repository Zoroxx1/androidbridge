# AndroidBridge

Free, open-source Android ↔ Mac companion. Two apps, one encrypted socket, no server.

- **`android/`** — AndroidBridge, Kotlin. Builds a debug `.apk`.
- **`macos/`** — AndroidBridge for Mac, Swift. Builds a `.app` (and a `.dmg`).

## Implemented features

| Feature | Android | Mac |
|---|---|---|
| SMS read + send | `SmsHandler.kt` | `SmsWindow.swift` — conversations, bubbles, new-message field, quick reply |
| SMS OTP | forwarded in the message body | 6-digit OTP detected, **Copy OTP** notification action |
| Notifications | `NotificationHandler.kt` (64×64 icon, action titles as a JSON array) | re-raised with the original app icon, Reply / Mark as read / Open, two-way dismissal |
| Answer / decline calls | `CallHandler.kt` (`TelecomManager`, number from the phone-state broadcast) | Accept / Decline banner — audio never leaves the phone |
| Clipboard (text + images) | `ClipboardHandler.kt`, 1 s echo debounce | `ClipboardSync.swift`, 500 ms poll, images through `content://` / `NSPasteboard` |
| File transfer | 64 KB chunks, `Downloads/AndroidBridge/` | `~/Downloads/AndroidBridge/`, background chunking, progress panel; share-sheet send on Android |
| Screen mirror | `MediaProjection` → H.264 baseline, 1080p long edge, 30 fps | Annex-B → AVCC, `AVSampleBufferDisplayLayer`, click → percentage `input` packet |
| Touch control | `BridgeAccessibilityService.kt` | clicks on the mirror window |
| Handoff | sends active URL on app switch | opens it in the default browser |
| Pairing | 6-digit code shown on the settings screen, once | typed into the menu bar popover, once |

**Not implemented:** phone-as-webcam (CoreMediaIO virtual camera). It is the last
item in the spec and is deliberately not claimed here.

## Connection

```
Mac app  ──┬── mDNS  (_androidbridge._tcp)  ──┐
           └── WebRTC (stun.l.google.com:19302) ┴──▶ first lane wins ──▶ TLS WebSocket :8765
```

Both lanes start at the same instant; whichever connects first is used. Every later
launch reconnects silently — 5 s retries for the first minute, then 30 s forever,
no dialogs, no error prompts.

## Trust model

There is no certificate and no private key anywhere in this repository.

On first run the phone generates its own RSA-2048 keypair and a self-signed X.509
certificate (built at runtime, stored as PKCS#12 wrapped in AES-256-GCM under an
Android Keystore key). During the one-time pairing the phone reports that
certificate's SHA-256 fingerprint inside the `pair_ok` frame; the Mac compares it
with the fingerprint it saw on the wire, pins the pair in the Keychain, and refuses
any future connection whose certificate does not hash to the same value.

The pairing token is minted per pairing, stored encrypted in the Android Keystore on
one side and in the macOS Keychain on the other. No IP address is hardcoded
anywhere: every endpoint comes from mDNS or STUN.

## Library budget

| Side | Allowed dependencies |
|------|----------------------|
| Android | `org.java-websocket:Java-WebSocket:1.5.4`, `com.google.code.gson:gson:2.10.1`, `org.jetbrains.kotlinx:kotlinx-coroutines-android:1.7.3`, `io.getstream:stream-webrtc-android:1.1.0` |
| Mac | Starscream 4.0.6 (`daltoniam/Starscream`), WebRTC (`stasel/WebRTC`, SwiftPM XCFramework) |

Everything else is a platform API: `NsdManager`, `MediaProjection`, `MediaCodec`,
`NotificationListenerService`, `NetServiceBrowser`, `UNUserNotificationCenter`,
`VideoToolbox`/`AVFoundation`, `Security.framework`, `SMAppService`. No API keys,
no accounts, no third-party services.

## Build

```bash
cd android && ./gradlew assembleDebug     # -> app/build/outputs/apk/debug/app-debug.apk
cd macos && xcodegen generate && xcodebuild -scheme AndroidBridgeMac build
```

`android/gradlew` and `macos/README.md` have the full instructions.
