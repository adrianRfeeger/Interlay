# Browse an Android folder in Finder

## USB with Interlay Connector

Use the development builds on both devices. The built-in server runs on ARM64 Android and shares one folder at a time. Files are read only.

1. Connect the paired Android device to Interlay over USB. The Mac needs ADB and the device must allow USB debugging.
2. In the Connector menu, choose **USB file sharing (SMB)**, then **Share a folder**. Select a folder in internal storage and confirm **Use this folder**. The storage root, Android system folders and hidden paths are unavailable.
3. On the Mac, open **Files** and expand **Connect to an Android SMB share**. Enter `PHONE` as the share name and `interlay` as the username. Copy the port and password shown on Android. Leave **Read only** selected and click **Mount**.
4. Keep the sharing screen open during transfers. Eject the share in Finder before tapping **Stop sharing**. Leaving the Android screen or reaching the 15-minute limit stops the server, even if a transfer is running. A new session gets a new password.

The server listens on Android loopback. ADB forwards a temporary Mac port to that listener. Android's system document provider handles reads through the selected tree URI. The Connector does not request all-files access for SMB or save a permanent folder grant. The helper caches directory metadata for up to ten seconds. File contents are read on demand.

## Other SMB servers

For Wi-Fi or writable shares, use a separate Android SMB 2 or 3 server on a trusted network. Disable guest access and guest fallback. Use a dedicated account restricted to the folder you want to share. In Files, enter the server's share name, port (445 or 1024 through 65535) and login. Clear **Read only** only if you intend to change files. Ejecting from the Mac leaves that server running.

Interlay uses the paired device's IPv4 address for network shares. SMB has its own login and does not inherit Interlay's transport encryption. The Mac requests a new session with guest login disabled and checks the negotiated dialect after mounting. SFTP remains available independently.

## Verification

On a Samsung SM-T835, the installed debug Connector shared a disposable folder selected through the system picker. A Mac NetFS test using the Interlay mount code and an ADB forward listed 710 files and verified a 1 MiB Unicode-named file byte for byte. A separate SMB client confirmed server-side write refusal. Wrong and previous passwords failed. Stop Sharing and leaving the activity closed the listener.

The Mac Files form was checked in demo mode. A paired session launched from that form, expiry after 15 minutes, interruption during a large transfer and comparison with SFTP remain unverified.
