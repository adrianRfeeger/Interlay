# Android display companion

The KDE Connect patch adds Wi-Fi display extension and Android screen mirroring to the paired-device app. Mirroring and remote control require this build of KDE Connect. The standalone receiver in this directory is for USB display extension.

## Build the patched KDE Connect APK

From the Interlay checkout, run these commands with the Android SDK installed and `ANDROID_HOME` set.

```sh
git clone https://github.com/KDE/kdeconnect-android.git
git -C kdeconnect-android checkout 5bcaa7dd615cfb37140f4013155997b22c1835ed
git -C kdeconnect-android apply ../NearoDisplayAndroid/kdeconnect.patch
git -C kdeconnect-android apply ../NearoDisplayAndroid/edge.patch
git -C kdeconnect-android apply ../NearoDisplayAndroid/keyboard.patch
git -C kdeconnect-android apply ../NearoDisplayAndroid/calls.patch
git -C kdeconnect-android apply ../NearoDisplayAndroid/interlay.patch
git -C kdeconnect-android apply ../NearoDisplayAndroid/workspace.patch
git -C kdeconnect-android apply ../NearoDisplayAndroid/connector.patch
(cd kdeconnect-android && ./gradlew assembleDebug)
```

The APK is at `kdeconnect-android/build/outputs/apk/debug/kdeconnect-android-debug.apk`. Install it on Android and pair **Interlay Connector** with Interlay. Each installed copy of KDE Connect has its own pairing identity, so two active copies can show up as two devices on the Mac.

## Sync recent calls over Wi-Fi

On Android, open the paired Mac’s **Comms** tab, select **Calls** and enable **Share recent calls with Interlay**. Allow phone and call log access. On the Mac, open Calls and choose **Sync calls**.

Sharing starts off. The switch applies to all paired devices with Calls enabled. They can request the numbers, times and directions of incoming, outgoing and missed calls from the latest 50 call log entries. The companion skips numbers on the plugin’s blocked list. Turning sharing off stops future requests and leaves the existing history on the Mac.

Standard KDE Connect users can choose **Sync via Bluetooth** on the Mac. Live alerts work over the paired connection independently of history sync.

## Build the standalone USB receiver

Open `NearoDisplayAndroid` in Android Studio and build the debug APK, or run `gradle assembleDebug` in this directory. The APK is at `app/build/outputs/apk/debug/app-debug.apk`. USB display extension uses Android platform-tools and requires the tablet to authorize USB debugging.

## Pointer handoff

The optional `edge.patch` adds automatic return to the Mac. It also applies independently to the pinned KDE Connect revision. Enable the Android mouse receiver and its accessibility service. After reconnecting, open Remote Input on the Mac and enable Pointer handoff.

The receiver advertises `nearo.pointer.return`. Interlay sends a session identifier, entry side and relative height in a mousepad request. The receiver checks its own cursor coordinates after movement and replies only when movement reaches the entry edge without dragging. An empty mousepad request ends the session.

During handoff, the Mac sends a session heartbeat every 10 seconds. The Android receiver wakes the display on entry and holds a screen wake lock for up to 35 seconds after the last heartbeat. It releases the lock on return, manual exit or plugin shutdown. Heartbeats do not wake a screen that the user has put back to sleep. Android still controls device unlocking.

## Keyboard handoff

Apply `keyboard.patch` after `edge.patch`. On Android 14 and later, the receiver advertises `nearo.pointer.keyboard`. Enable **Use Mac keyboard during handoff** for the paired device in Remote Input. The receiver accepts keyboard packets only for the matching keyboard-enabled session. It sends text to Android’s current input connection and sends key events for navigation and editing. It never reads back the field or replaces its contents. The tablet must be awake and unlocked.

Devices without this capability use KDE Connect’s standard keyboard receiver. Its behaviour depends on the input method and the target app.

## Waking the display

The updated receiver advertises `nearo.pointer.ready`. When the Mac requests display confirmation, Android waits for the display and mouse service to become available. After waking, it waits for 200 ms of stable rotation before positioning the pointer and acknowledging the session. Interlay forwards the accumulated movement only after the matching acknowledgement. If no response arrives within five seconds, control returns to the Mac. Older receivers keep the original immediate handoff.
