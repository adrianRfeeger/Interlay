# Interlay

Interlay connects your Mac to Android phones and tablets. You can extend your desktop onto a tablet, mirror your phone, move the pointer between screens and browse photos in Finder.

Interlay uses the [KDE Connect](https://github.com/KDE/kdeconnect-kde) protocol and is maintained independently of KDE.

## Getting started

[Build the Mac app](#build-from-source) and install the [patched Android companion](NearoDisplayAndroid/README.md) for display sharing and recent call history. Standard KDE Connect also works for basic pairing, messages and file sharing.

Put both devices on the same Wi-Fi network. Request pairing from either device, compare the verification codes and accept. Select the device in Interlay. Click the connection label below the workspace tabs to choose Auto, Wi-Fi, USB or Bluetooth. See [connection setup and limits](NearoDisplayAndroid/README.md#choose-a-connection).

## What you can do

| On your Mac | With your phone |
| --- | --- |
| **Messages and contacts** | Pick up an SMS thread or start one from a contact. Choose the sending SIM on supported dual-SIM phones. |
| **Notifications and calls** | Reply from a supported banner, copy a verification code, silence an incoming call, or review call history. Sync recent calls over Wi-Fi with the [patched companion](NearoDisplayAndroid/README.md#sync-recent-calls-over-wi-fi) or manually over Bluetooth with standard KDE Connect. |
| **Files and photos** | Transfer files between Mac and Android over Wi-Fi or USB. Browse phone storage in Finder, right-click files to send them (turn on **Settings → Permissions → Finder menu**), use the Share menu, or save photos from the gallery. Received shares default to `~/Downloads`. Choose a folder for each phone in **Settings → Devices**. |
| **Remote Input** | Open **Overview → Remote Input** to move, click, scroll and send text to Android. Press **Option‑X** to unlock the pointer. You can also use the phone as a trackpad, keyboard or presentation remote for the Mac. |
| **Displays** | Extend your Mac onto an Android device or mirror Android in a Mac window. Overview has both shortcuts. Set the mirror codec, resolution, frame rate and control mode in **Settings → Mirroring**. USB and Wi-Fi display sessions use [Interlay Connector](NearoDisplayAndroid/README.md). |
| **Media and clipboard** | Control playback and volume, share text between devices, or ring a misplaced phone. |
| **Widgets and controls** | Pin a device to a desktop widget or follow the selected phone. Add Interlay’s actions in Control Center on macOS 26. |
| **Browser workspace** | In **Settings → General → Web access**, open the private workspace in a browser on the same Mac. |

## Connections and permissions

Interlay connects directly to paired devices over a reachable network. Use Wi-Fi, connect by address, or enable discovery across your Tailscale network. Bluetooth transport is available as a beta option. Pairing pins the peer certificate. Update checks contact GitHub.

Grant Android permissions for the features you use. On the Mac, Notifications enables banners and Accessibility lets your phone operate the Mac pointer and keyboard. Browser access is optional and off by default. Commands run under your Mac account and are configured in the Commands pane.

## Build from source

Open `Nearo.xcodeproj` in Xcode 26 or later, or run these commands from the checkout on a Mac:

```sh
scripts/dev.sh --build-only
scripts/dev.sh
```

The first command builds and verifies the Debug bundle. The second launches the app. Use `scripts/dev.sh -NearoDemoData` for a sample-data session.

To make local disk images from this checkout, run `scripts/release.sh`. The Apple Silicon and Intel images appear in `dist/`.

## Credits

Thanks to the [KDE Connect desktop team](https://github.com/KDE/kdeconnect-kde) for their work on device connectivity and to the [KDE Connect Android contributors](https://github.com/KDE/kdeconnect-android) for the companion app that Interlay extends.

Interlay’s macOS code began as a fork of [Nearo](https://github.com/anwarulislam/nearo). The Xcode project and storage paths retain that name for compatibility.

See the [project license](LICENSE) and [MediaRemoteAdapter license](Vendor/MediaRemoteAdapter/LICENSE).

### Read paired device status

Interlay includes a local, read-only helper for scripts and widgets. Run it as the logged-in Mac user. It reads the latest snapshot without opening Interlay or enabling Web Access.

```sh
/Applications/Interlay.app/Contents/Helpers/nearo widget-status --json
```

The version 1 response contains `version`, an optional `primaryDeviceId`, and a `devices` array. Each device has a stable `id`, its display `name`, `connected`, `charging`, and an optional `batteryPercent` (0–100). Missing readings are omitted. If Interlay has quit, previously known devices appear offline. If no snapshot exists, the array is empty.
