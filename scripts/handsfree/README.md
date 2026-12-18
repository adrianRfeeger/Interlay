# Bluetooth call audio experiment

Run from the Interlay checkout with Xcode installed. The probe uses the Mac’s Bluetooth pairing independently of the Android connector. It matches one distinct paired address by exact device name. Duplicate entries for the same address count once.

```sh
scripts/handsfree/run.sh self-test
scripts/handsfree/run.sh discover 'moto g56 5G'
scripts/handsfree/run.sh connect 'moto g56 5G'
```

Use an idle phone for discovery and connection. Discovery checks for the Hands-Free Audio Gateway service (0x111F). Connection tests the hands-free control channel and disconnects. A timeout leaves support unknown. Check that the phone is nearby with Bluetooth on and that macOS shows the correct pairing. A successful control connection alone tells us nothing about audibility.

## Two-way test

Use a consenting test partner. Select the built-in Mac microphone and speakers, disconnect other headsets and establish one ordinary test call on the phone. Keep the phone’s audio selector accessible. The following command requests a live audio transfer and may make the conversation audible in the room.

```sh
scripts/handsfree/run.sh audio 'moto g56 5G'
```

The probe checks call indicators before requesting transfer. It never dials, answers, records or ends a call. It requests a return to the phone after 30 seconds or on Ctrl-C. If the process crashes or the return fails, choose the handset in Android’s audio selector.

Verify that the other party is audible through the Mac speakers. Place the phone away from the Mac and have the other party confirm speech near the Mac microphone. Check for echo and delay. Verify both directions again on the handset after return. Record each result separately. A Bluetooth SCO link only confirms the voice transport. It cannot establish which microphone the other party heard.

## Local checks

On 18 December 2026, macOS 27.3 listed the paired moto g56 5G (Android 16) twice under one address. Early attempts timed out. The Mac log showed an RFCOMM request before CoreBluetooth reported that the radio was ready. The probe now waits for the powered-on callback and can use the gateway record on a connected device. A cached record by itself does not prove reachability.

Three consecutive idle control connections succeeded. Android’s HeadsetService confirmed connection and disconnection. The final state was disconnected with Bluetooth voice audio off. Live call audio and transfer back to the phone remain untested.

The probe compiled with warnings treated as errors and passed static analysis and transfer guard checks. The separately installed Interlay Connector 1.37.6-debug APK matched the local SHA-256 digest and returned a USB endpoint. Its device list was empty. The Bluetooth tests used the existing system pairing.
