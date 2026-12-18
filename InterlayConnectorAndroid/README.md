# Interlay Connector for Android

One Android app (`com.adrianfeeger.interlay.connector`) handles network, USB and experimental Bluetooth connections. Use the same Interlay pairing for all three. The USB receiver lives inside the connector.

## Build the Interlay Connector APK

From the Interlay checkout, run these commands with Go 1.26 and the Android SDK installed and `ANDROID_HOME` set.

```sh
git clone https://github.com/KDE/kdeconnect-android.git
git -C kdeconnect-android checkout 5bcaa7dd615cfb37140f4013155997b22c1835ed
git -C kdeconnect-android apply ../InterlayConnectorAndroid/kdeconnect.patch
git -C kdeconnect-android apply ../InterlayConnectorAndroid/edge.patch
git -C kdeconnect-android apply ../InterlayConnectorAndroid/keyboard.patch
git -C kdeconnect-android apply ../InterlayConnectorAndroid/calls.patch
git -C kdeconnect-android apply ../InterlayConnectorAndroid/workspace.patch
git -C kdeconnect-android apply ../InterlayConnectorAndroid/connector.patch
git -C kdeconnect-android apply ../InterlayConnectorAndroid/transports.patch
git -C kdeconnect-android apply ../InterlayConnectorAndroid/dial.patch
git -C kdeconnect-android apply ../InterlayConnectorAndroid/camera.patch
git -C kdeconnect-android apply ../InterlayConnectorAndroid/smb.patch
git -C kdeconnect-android apply ../InterlayConnectorAndroid/pointer-compat.patch
(cd kdeconnect-android && ./gradlew assembleDebug)
```

The debug APK (`com.adrianfeeger.interlay.connector.debug`) is written to `kdeconnect-android/build/outputs/apk/debug/kdeconnect-android-debug.apk`.

For a signed release build (`com.adrianfeeger.interlay.connector`), pass your permanent release keystore through environment variables so credentials are never committed to source control:

```sh
INTERLAY_ANDROID_KEYSTORE=/path/to/interlay-release.jks \
INTERLAY_ANDROID_STORE_PASSWORD=... \
INTERLAY_ANDROID_KEY_ALIAS=interlay \
INTERLAY_ANDROID_KEY_PASSWORD=... \
  ./gradlew -p kdeconnect-android assembleRelease
```

Register `com.adrianfeeger.interlay.connector` and its permanent release signing certificate SHA-256 fingerprint in Google Play Console or Android Developer Console before distributing builds outside local development. Keep debug builds separate.

### Clean installation and re-pairing

Because **Interlay Connector** uses its own permanent Android application ID (`com.adrianfeeger.interlay.connector`), uninstall any earlier preview companion or standalone display receiver builds before pairing so old pairing records do not appear beside the new connector. Install **Interlay Connector** and pair once with Interlay (`com.adrianfeeger.Interlay`).

## Camera preview (development builds)

Use matching development builds on both devices. On the Mac, select the paired phone or tablet, then open **Screens & Input** and **Display & input**. Choose **View Android camera** or **Share Mac camera**. On Android, open the paired Mac’s menu, choose **Camera preview** and tap **Start preview** within 45 seconds. Allow camera access on the device sharing its camera. When sharing from Android, use **Switch camera** to change between available front and rear cameras.

Choose **Stop** on either device to end the preview. Leaving the Mac view or putting the Android preview in the background also ends the session. A dropped connection requires a fresh request.

This prototype uses the paired Wi-Fi or USB connection. It sends JPEG images up to 640 pixels on the longest side, at most five frames per second. It does not record audio, save photos or register a camera for other apps. Live streaming over both routes still needs device testing.

## Review a number on Android (development builds)

On the Mac, select the paired phone and open Comms, then Calls. Enter a number or use the phone button next to a number in Contacts. Check the device name before choosing Send to phone.

Tap the Android notification within one minute. Check the number in the dialler and choose a SIM if prompted. To cancel, dismiss the notification or close the dialler. Audio starts on the phone or its connected headset.

The connector needs notifications enabled and an app that can open phone numbers. You can leave call history sharing off. Use up to 15 digits and an optional leading +. Enter extensions separately on the phone. A new request from the same Mac replaces its previous prompt. If the Mac receives no reply, check the phone before resending. Reconnecting will not resend the request.

## Try Mac call audio (experimental)

Pair the phone with Interlay and in macOS Bluetooth settings. If Interlay connects over Wi-Fi or USB, make sure only one paired Bluetooth phone has the same name as the phone in Interlay. Select the built-in Mac speakers and microphone in Sound settings.

During one active call on the handset, open Comms, then Calls, and choose **Use Mac audio**. Anyone nearby may hear the conversation. A Bluetooth voice link indicates a connection. Check that both people can hear each other. Two-way audio has yet to be verified on a live call.

Choose **Return to phone** before leaving Calls. Leaving the view also requests a return. If the connection drops, check the audio selector on the phone. Interlay does not automatically retry a transfer.

## Sync recent calls over Wi-Fi

On Android, open the paired Mac’s **Comms** tab, select **Calls** and enable **Share recent calls with Interlay**. Allow phone and call log access. On the Mac, open Calls and choose **Sync calls**.

Sharing starts off. The switch applies to all paired devices with Calls enabled. They can request the numbers, times and directions of incoming, outgoing and missed calls from the latest 50 call log entries. The companion skips numbers on the plugin’s blocked list. Turning sharing off stops future requests and leaves the existing history on the Mac. Live alerts work over the paired connection independently of history sync.

## Choose a connection

Pair over the local network first. On the Mac, click the connection label beneath the workspace tabs. The choice is saved for each paired device.

- **Auto** keeps an active connection. After a successful USB connection it can retry the cable when offline and prefer that cable for display extension. Network control and USB display can run together.
- **Wi-Fi** uses the network connection, including reachable wired LAN and Tailscale routes.
- **USB** requires a data cable. Enable USB debugging on Android and approve only a Mac you trust. ADB authorisation gives the Mac broad access beyond Interlay. Launch the connector, select USB on the Mac, then start display extension from Screens & Input. Starting USB display extension wakes the tablet without unlocking it. Storage and transfers use temporary port mappings. The connector verifies the paired Mac for display sessions. A separate display APK is unnecessary.
- **Bluetooth** is experimental. Pair the devices in system settings. Enable Bluetooth in Interlay Settings on the Mac and choose Bluetooth for the paired device. On Android, open the paired Mac’s menu, choose Connect via Bluetooth and select that Mac. Approve Nearby devices if prompted. Use USB or Wi-Fi for video, files and phone storage. Bluetooth call history is a separate feature.

Manual choices stay selected if a link drops. Switch to Auto to allow another route. Finish ongoing transfers before switching. The app does not promise seamless resumption.

## ADB on macOS

USB needs the adb executable from Android Platform Tools. The full SDK is only needed to build Android. Interlay looks in its signed Helpers folder first, then in the user’s Android SDK and Homebrew locations.

For a packaged build, provide an independently licensed executable in `INTERLAY_ADB_HELPER` and its notices in `INTERLAY_ADB_NOTICES`. The signing script embeds both and signs the executable with the app. Verify the helper’s licences, dependencies and architectures before distribution. The repository contains no adb binary.

## Pointer handoff

`edge.patch` adds automatic return to the Mac. Enable the Android mouse receiver and its accessibility service. After reconnecting, open Remote Input on the Mac and enable Pointer handoff.

The receiver advertises `interlay.pointer.return`. Interlay sends a session identifier, entry side and relative height in a mousepad request. The receiver checks its own cursor coordinates after movement and replies only when movement reaches the entry edge without dragging. An empty mousepad request ends the session.

During handoff, the Mac sends a session heartbeat every 10 seconds. The Android receiver wakes the display on entry and holds a screen wake lock for up to 35 seconds after the last heartbeat. It releases the lock on return, manual exit or plugin shutdown. Heartbeats do not wake a screen that the user has put back to sleep. Android still controls device unlocking.

## Keyboard handoff

`keyboard.patch` applies after `edge.patch`. On Android 14 and later, the receiver advertises `interlay.pointer.keyboard`. Enable **Use Mac keyboard during handoff** for the paired device in Remote Input. The receiver accepts keyboard packets only for the matching keyboard-enabled session. It sends text to Android’s current input connection and sends key events for navigation and editing. It never reads back the field or replaces its contents. The tablet must be awake and unlocked.

## Waking the display

The receiver advertises `interlay.pointer.ready`. When the Mac requests display confirmation, Android waits for the display and mouse service to become available. After waking, it waits for 200 ms of stable rotation before positioning the pointer and acknowledging the session. Interlay forwards the accumulated movement only after the matching acknowledgement. If no response arrives within five seconds, control returns to the Mac.

## USB file sharing

[Setup and verification](../docs/smb.md) cover the ARM64 read-only server. Gradle builds the helper from the adjacent `InterlayConnectorAndroid/smb` directory during preBuild. The build uses Bash, patch and Go 1.26. The first build downloads modules pinned by go.mod and go.sum. The Gradle offline flag does not control Go downloads.

The build stages the Go dependencies in a temporary directory. The Finder compatibility patch adjusts SMB negotiation, compound message offsets, credits and directory pagination. The helper uses the library’s NTLM authentication and communicates with the Android activity through private pipes. Only Android holds the selected tree URI. The APK includes the Go and library licences under assets/licenses.
