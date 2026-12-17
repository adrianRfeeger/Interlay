# Interlay

Interlay connects your Mac to Android phones and tablets. You can extend your desktop onto a tablet, mirror your phone, move the pointer between screens and browse photos in Finder.

Interlay uses the [KDE Connect](https://github.com/KDE/kdeconnect-kde) protocol and is maintained independently of KDE.

## Getting started

[Build the Mac app](#build-from-source) and install [Interlay Connector](InterlayConnectorAndroid/README.md) (`com.adrianfeeger.interlay.connector`) on Android. Interlay Connector handles network, USB and experimental Bluetooth connections under a single pairing.

Put both devices on the same Wi-Fi network. Request pairing from either device, compare the verification codes and accept. Select the device in Interlay. Click the connection label below the workspace tabs to choose Auto, Wi-Fi, USB or Bluetooth. See [connection setup and limits](InterlayConnectorAndroid/README.md#choose-a-connection).

## What you can do

| On your Mac | With your phone |
| --- | --- |
| **Messages and contacts** | Pick up an SMS thread or start one from a contact. Choose the sending SIM on supported dual-SIM phones. |
| **Notifications and calls** | Reply from a supported banner, copy a verification code, silence an incoming call, or review call history. Sync recent calls over Wi-Fi or USB with [Interlay Connector](InterlayConnectorAndroid/README.md#sync-recent-calls-over-wi-fi). |
| **Files and photos** | Transfer files between Mac and Android over Wi-Fi or USB. Browse phone storage in Finder, right-click files to send them (turn on **Settings → Permissions → Finder menu**), use the Share menu, or save photos from the gallery. Received shares default to `~/Downloads`. Choose a folder for each phone in **Settings → Devices**. |
| **Remote Input** | Open **Overview → Remote Input** to move, click, scroll and send text to Android. Press **Option‑X** to unlock the pointer. You can also use the phone as a trackpad, keyboard or presentation remote for the Mac. |
| **Displays** | Extend your Mac onto an Android device or mirror Android in a Mac window. Overview has both shortcuts. Set the mirror codec, resolution, frame rate and control mode in **Settings → Mirroring**. USB and Wi-Fi display sessions use [Interlay Connector](InterlayConnectorAndroid/README.md). |
| **Media and clipboard** | Control playback and volume, share text between devices, or ring a misplaced phone. |
| **Widgets and controls** | Pin a device to a desktop widget or follow the selected phone. Add Interlay’s actions in Control Center on macOS 26. |
| **Browser workspace** | In **Settings → General → Web access**, open the private workspace in a browser on the same Mac. |

## Connections and permissions

Interlay connects directly to paired devices over a reachable network. Use Wi-Fi, connect by address, or enable discovery across your Tailscale network. Bluetooth transport is available as a beta option. Pairing pins the peer certificate. Update checks contact GitHub.

Grant Android permissions for the features you use. On the Mac, Notifications enables banners and Accessibility lets your phone operate the Mac pointer and keyboard. Browser access is optional and off by default. Commands run under your Mac account and are configured in the Commands pane.

## Build from source

Open `Interlay.xcodeproj` in Xcode 26 or later, or run these commands from the checkout on a Mac:

```sh
scripts/dev.sh --build-only
scripts/dev.sh
```

The first command builds and verifies the Debug bundle. The second launches the app. Use `scripts/dev.sh -InterlayDemoData` for a sample-data session.

To make local disk images from this checkout, run `scripts/release.sh`. The Apple Silicon and Intel images appear in `dist/`.

## Clean installation and re-pairing

Interlay uses dedicated permanent identifiers on both platforms with no legacy fallback:

- **macOS bundle identifier:** `com.adrianfeeger.Interlay` (extensions under `com.adrianfeeger.Interlay.*`)
- **macOS identity and logs:** `~/Library/Application Support/Interlay` and `~/Library/Logs/Interlay`
- **Android application ID:** `com.adrianfeeger.interlay.connector` (`com.adrianfeeger.interlay.connector.debug` for Debug builds)

If upgrading from an earlier build that used older bundle, storage or Android package identifiers:

1. Quit any earlier Mac build and install `Interlay.app` in `/Applications`.
2. Uninstall any previously installed preview companion or standalone display receiver APK on Android so duplicate pairing identities do not appear.
3. Install **Interlay Connector** (`com.adrianfeeger.interlay.connector`) and pair your device once in Interlay. Re-grant macOS Accessibility/Notifications and Android feature permissions as prompted.

## Credits

© 2026 Anwarul Islam, Adrian Feeger, and contributors · Licensed under GPL-2.0.

Thanks to the [KDE Connect desktop team](https://github.com/KDE/kdeconnect-kde) for their work on device connectivity and to the [KDE Connect Android contributors](https://github.com/KDE/kdeconnect-android) for the companion app that Interlay extends. Interlay’s macOS client builds on original macOS work by [Anwarul Islam](https://github.com/anwarulislam).

See the [project license](LICENSE) and [MediaRemoteAdapter license](Vendor/MediaRemoteAdapter/LICENSE).

### Read paired device status

Interlay includes a local, read-only helper for scripts and widgets. Run it as the logged-in Mac user. It reads the latest snapshot without opening Interlay or enabling Web Access.

```sh
/Applications/Interlay.app/Contents/Helpers/interlay widget-status --json
```

The version 1 response contains `version`, an optional `primaryDeviceId`, and a `devices` array. Each device has a stable `id`, its display `name`, `connected`, `charging`, and an optional `batteryPercent` (0–100). Missing readings are omitted. If Interlay has quit, previously known devices appear offline. If no snapshot exists, the array is empty.
