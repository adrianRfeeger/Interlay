# Interlay Connector: Android Permissions, Developer Verification, and Play Protect Audit

This document records Interlay Connector's permanent Android package identity, merged manifest audit, Google Developer Verification checklist, and Google Play Protect warning capture/remediation procedure.

## 1. Permanent Package Identity and Signing Configuration

| Field | Release Deliverable | Debug Build |
| --- | --- | --- |
| **Application ID** | `com.adrianfeeger.interlay.connector` | `com.adrianfeeger.interlay.connector.debug` |
| **Publisher Domain** | `adrianfeeger.com` | Local development only |
| **Target / Compile SDK** | API 37 (`minSdk = 23`, `targetSdk = 37`, `compileSdk = 37`) | API 37 |
| **Signing Config** | Environment keystore (`INTERLAY_ANDROID_KEYSTORE`) | `debug.keystore` (never distributed) |

### Generate or inspect the permanent release signing key

Keep the production keystore outside the repository (backed up in encrypted offline storage) and record its SHA-256 certificate fingerprint before registering with Google:

```sh
# 1. Build a signed release APK
INTERLAY_ANDROID_KEYSTORE=/path/to/interlay-release.jks \
INTERLAY_ANDROID_STORE_PASSWORD=... \
INTERLAY_ANDROID_KEY_ALIAS=interlay \
INTERLAY_ANDROID_KEY_PASSWORD=... \
  ./kdeconnect-android/gradlew -p kdeconnect-android assembleRelease

# 2. Capture exact package, versionCode, and SHA-256 signing certificate fingerprint
"$ANDROID_HOME/build-tools/$(ls -1 "$ANDROID_HOME/build-tools" | tail -n 1)/apksigner" \
  verify --print-certs -v \
  kdeconnect-android/build/outputs/apk/release/kdeconnect-android-release.apk
```

---

## 2. Merged Release Manifest Permission Audit

### Unapproved / high-risk permissions removed from `AndroidManifest.xml`

To eliminate unapproved capabilities and Play Protect spyware/dropper heuristics, the following six upstream permissions were audited and removed:

| Removed Permission | Reason for Removal |
| --- | --- |
| `android.permission.REQUEST_INSTALL_PACKAGES` | Unused in Interlay Connector; triggers APK-dropper Play Protect warnings and Play Console rejection. |
| `android.permission.DOWNLOAD_WITHOUT_NOTIFICATION` | Unused; triggers silent-download heuristic flags. |
| `android.permission.READ_LOGS` | Removed along with background `logcat` clipboard scraping in `ClipboardListener.kt`; user-initiated clipboard send requires no log access. |
| `android.permission.SYSTEM_ALERT_WINDOW` | Unused after removing background clipboard overlay scraping. |
| `android.permission.ACCESS_BACKGROUND_LOCATION` | Unused; eliminates background location tracking and Play Location Policy rejection. |
| `android.permission.QUERY_ALL_PACKAGES` | Replaced with a targeted `<queries>` `ACTION_MAIN` / `CATEGORY_LAUNCHER` intent filter for per-app notification selection. |

Legacy storage declarations are also bounded to their applicable OS versions (`READ_EXTERNAL_STORAGE` `maxSdkVersion="32"`, `WRITE_EXTERNAL_STORAGE` `maxSdkVersion="29"`), and `READ_MEDIA_IMAGES` is declared for scoped photo browsing on Android 13+.

### Approved permissions and post-pairing user flow

Interlay Connector lets users **pair first** over Wi-Fi or USB without upfront optional permission dialogs. After pairing, `InterlayAccessChecklistCard` explains what already works and requests optional permissions only when the user enables a feature group:

| Feature Group | Android Permission / Special Access | User-Facing Purpose & Disclosure | Channel Eligibility Note |
| --- | --- | --- | --- |
| **Core pairing & transport** | `INTERNET`, `ACCESS_NETWORK_STATE`, `ACCESS_WIFI_STATE`, `CHANGE_WIFI_MULTICAST_STATE`, `ACCESS_LOCAL_NETWORK`, `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_CONNECTED_DEVICE` | Discover and maintain an encrypted TLS session with a user-paired Mac on the local network. | Standard connected-device foreground service (`connectedDevice`). |
| **Display & mirroring** | `FOREGROUND_SERVICE_MEDIA_PROJECTION`, `WAKE_LOCK` | Stream Android screen mirroring after per-session system MediaProjection consent, and hold bounded display wake locks during active sessions. | Per-session OS consent dialog required by Android. |
| **Notifications** | `POST_NOTIFICATIONS` + `BIND_NOTIFICATION_LISTENER_SERVICE` | Show connection status and mirror or reply to notifications on the paired Mac. Pre-settings dialog explains system Notification Access before opening Settings. | Allowed for companion device sync; never transmits data off the user's paired link. |
| **Files** | `MANAGE_EXTERNAL_STORAGE` (API 30+) / SAF DocumentTree / `READ_EXTERNAL_STORAGE` (API ≤32) | Let Finder and Interlay browse and transfer files over SFTP/SMB on Wi-Fi or USB. Pre-settings dialog explains All Files Access. | For Play distribution, submit File Access declaration or scope solely to SAF folders if Play rejects `MANAGE_EXTERNAL_STORAGE`. |
| **Photos** | `READ_MEDIA_IMAGES` (API 33+) | Index thumbnails and transfer user-selected photos to the paired Mac. | On-demand one-time/persistent access; no background cloud upload. |
| **Calls, contacts & SMS** | `READ_CONTACTS`, `READ_PHONE_STATE`, `READ_CALL_LOG`, `READ_SMS`, `SEND_SMS`, `RECEIVE_SMS`, `RECEIVE_MMS` | Match caller names, sync recent call history when enabled, and read/send SMS threads from the paired Mac. | For Play distribution, requires [Cross-device synchronization SMS & Call Log declaration](https://support.google.com/googleplay/android-developer/answer/17225965). Direct distribution outside Play uses Android Developer Console verification. |
| **Bluetooth** | `BLUETOOTH_CONNECT`, `BLUETOOTH_SCAN` (API 31+) | Maintain control-channel connectivity with a paired Mac when Wi-Fi and USB are unavailable. | Requested on demand when enabling Bluetooth. |
| **Camera & audio** | `CAMERA`, `RECORD_AUDIO` | Share live camera preview (with explicit on-device consent and live indicator), flash camera light for Find My Phone, or send voice input. | Requested only when starting camera sharing or voice input. |
| **Remote input** | `BIND_ACCESSIBILITY_SERVICE` (`KdeConnectAccessibilityService`, `MirrorControlService`) | Inject pointer clicks, scroll gestures and keystrokes from an authenticated paired Mac during active handoff or screen mirroring. | Prominent in-app disclosure shown in `InterlayAccessChecklistCard` and `MirrorConsentActivity` before opening Android Accessibility Settings; `isAccessibilityTool="false"` and never reads password text back. |

---

## 3. Warning Taxonomy and Capture Template

When testing a **signed release APK** (`com.adrianfeeger.interlay.connector`) with **Google Play Protect enabled**, record every observed prompt using the exact fields below and classify it accurately:

1. **Unknown-app Play Protect scan prompt** (*"Play Protect hasn't seen this app before. Scan app?"*):
   - Expected on initial release of a newly signed APK; tapping **Scan app** submits the binary cleanly without indicating a defect.
2. **Android 13+ Restricted Setting notice** (*"Restricted setting — For your security, this setting is currently unavailable"* when enabling Accessibility or Notification Access):
   - Triggered by Android OS when an APK is installed via file manager / browser (`ACTION_VIEW`) rather than a session-based app store installer (`PackageInstaller.SessionParams`).
   - User resolution (documented in Interlay Connector's pre-settings dialog): **Settings → Apps → Interlay Connector → menu (⋮) → Allow restricted settings**, then enable the toggle.
3. **Android Developer Verification warning** (unverified developer identity warning on supported Android versions):
   - Resolved by completing publisher identity verification and registering `com.adrianfeeger.interlay.connector` + release SHA-256 signing certificate fingerprint in **Google Play Console** (for Play distribution) or **Android Developer Console** (for off-Play distribution), per [Android developer verification FAQ](https://developer.android.com/developer-verification/guides/faq).
4. **Play Protect Harmful-App / Unsafe-App block** (explicit PHA classification):
   - Inspect exact warning text against [Google Play Protect developer warning guidance](https://developers.google.com/android/play-protect/warning-dev-guidance).
   - Remediate root cause first; if misclassified after verification and manifest cleanup, submit a Play Protect appeal attaching the exact signed release APK, its SHA-256 digest, signing certificate fingerprint, and open-source repository URL (`https://github.com/adrianRfeeger/Interlay`). Record Play Protect appeal outcomes separately from Google Play store review.

### Release install evidence template

- **Device & OS build:** `<model / Android version / security patch>`
- **Install source:** `<Play / GitHub Releases browser download / adb install>`
- **Package & version:** `com.adrianfeeger.interlay.connector` (`versionName` / `versionCode`)
- **APK SHA-256:** `<shasum -a 256>`
- **Signing cert SHA-256:** `<apksigner --print-certs SHA-256>`
- **Play Protect enabled:** `<Yes / last scan timestamp>`
- **Observed message (verbatim):** `<exact dialog title, body, and buttons>`
- **Classification:** `<None | Unknown-app scan | Restricted setting | Developer verification | Play Protect warning>`

---

## 4. Data Safety Summary (for Play Console & Privacy Disclosure)

- **Data collection / external servers:** **None.** Interlay Connector operates peer-to-peer between devices explicitly paired by the user over TLS with pinned SHA-256 certificate fingerprints. No analytics SDKs, advertising IDs, cloud relays, or third-party servers are bundled.
- **Encryption in transit:** **Yes** — TLS over LAN/USB-forwarded sockets and RFCOMM TLS framing pinned to paired device certificates.
- **Data deletion:** Unpairing a device on either end revokes trust immediately; uninstalling the app deletes its local keypair and preferences (`android:allowBackup="false"`).
