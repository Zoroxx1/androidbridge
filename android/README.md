# AndroidBridge — Android app

Kotlin only. No Java, no mixed source sets. Min SDK 26 (Android 8.0), target SDK 35.

## Build

```bash
cd android
./gradlew assembleDebug
# -> app/build/outputs/apk/debug/app-debug.apk
```

The Gradle wrapper (`gradlew`, `gradlew.bat`, `gradle/wrapper/`) is checked in, so
the project builds from a clean clone with nothing but a JDK. Android Studio works
too — open this directory directly.

## Source map

| Path | Responsibility |
|------|----------------|
| `service/BridgeService.kt` | Foreground service owning the socket, both discovery lanes and every handler |
| `service/ConnectionManager.kt` | TLS WebSocket server on 8765, 5-second pairing-token handshake, send/receive |
| `service/MdnsManager.kt` | `_androidbridge._tcp` registration via NsdManager |
| `service/WebRtcManager.kt` | WebRTC data channel over `stun.l.google.com:19302` |
| `service/BridgeAccessibilityService.kt` | Touch injection for screen mirror (no root) |
| `security/DeviceIdentity.kt` | Per-device RSA keypair + self-signed X.509, PKCS#12 wrapped by the Keystore |
| `security/KeystoreCipher.kt` | AES-256-GCM under an Android Keystore key — protects the pairing token |
| `features/*.kt` | SMS, calls, notifications, clipboard, files, screen mirror |
| `ui/MainActivity.kt` | The only screen: status, pairing code, six toggles, send file, disconnect |
| `receivers/BootReceiver.kt` | Restarts the service after a reboot |
| `shared/BridgePrefs.kt` | Encrypted pairing token + plain SharedPreferences toggles |
| `shared/Packet.kt` | JSON packet format, mirrored by the Mac's `PacketProtocol.swift` |

## Permissions

Declared in the manifest, requested at runtime **only** when the matching toggle is
switched on, each behind a plain-language explanation dialog:

| Toggle | Runtime permission |
|--------|--------------------|
| SMS | `READ_SMS`, `RECEIVE_SMS`, `SEND_SMS` |
| Calls | `READ_CALL_LOG`, `ANSWER_PHONE_CALLS`, `READ_PHONE_STATE`, `READ_CONTACTS` |
| Notifications | notification access (system settings screen) |
| Clipboard | none (images published through MediaStore) |
| Files | `READ/WRITE_EXTERNAL_STORAGE` on API ≤ 32; none on 33+ (MediaStore) |
| Screen Mirror | `RECORD_AUDIO`, `CAMERA`, plus the accessibility grant for touch |

All six toggles default to **off**: a switch never starts enabled while its
permission has never been granted.

Always-on: `INTERNET`, `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_CONNECTED_DEVICE`,
`FOREGROUND_SERVICE_MEDIA_PROJECTION`, `RECEIVE_BOOT_COMPLETED`, `POST_NOTIFICATIONS`.

## TLS

`security/DeviceIdentity.kt` generates the device's identity on first run — an
RSA-2048 keypair in the Android Keystore and a self-signed X.509 certificate built
at runtime from the platform's own `Signature` and `CertificateFactory` engines. The
PKCS#12 blob is stored in app-private space wrapped in AES-256-GCM by a Keystore key.

Nothing is shipped: no `.pem`, no `.cer`, no private key in the repo or the APK.
The certificate's SHA-256 fingerprint is what the Mac pins during pairing and
re-verifies on every later connection. If the identity cannot be built, the server
does not listen — there is no cleartext fallback.
