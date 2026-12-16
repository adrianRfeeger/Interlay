# Android display companion

The KDE Connect patch adds Wi-Fi display extension and Android screen mirroring to the paired-device app. Mirroring and remote control require this build of KDE Connect. The standalone receiver in this directory is for USB display extension.

## Build the patched KDE Connect APK

From the Nearo checkout, run these commands with the Android SDK installed and `ANDROID_HOME` set.

```sh
git clone https://github.com/KDE/kdeconnect-android.git
git -C kdeconnect-android checkout 5bcaa7dd615cfb37140f4013155997b22c1835ed
git -C kdeconnect-android apply ../NearoDisplayAndroid/kdeconnect.patch
(cd kdeconnect-android && ./gradlew assembleDebug)
```

The APK is at `kdeconnect-android/build/outputs/apk/debug/kdeconnect-android-debug.apk`. Install it on Android and pair **Debug KDE Connect** with Nearo. Each installed copy of KDE Connect has its own pairing identity, so two active copies can show up as two devices on the Mac.

## Build the standalone USB receiver

Open `NearoDisplayAndroid` in Android Studio and build the debug APK, or run `gradle assembleDebug` in this directory. The APK is at `app/build/outputs/apk/debug/app-debug.apk`. USB display extension uses Android platform-tools and requires the tablet to authorize USB debugging.
