# Interlay code review and connector plan

Review Interlay at `88cf59d` with KDE Connect Android `5bcaa7dd615cfb37140f4013155997b22c1835ed` and the eight patches in build order. The shared connector is in place. Recheck the capability matrix against each release build.

## Next work

### 1. Finish the Interlay rename and remove obsolete code

- Inventory the checkout directory, tracked paths, file contents, nested Android source and generated artifacts. At the baseline, 308 tracked paths and 190 tracked text files match the previous product name. Derive the search term from the baseline project filename so the final check does not reintroduce it. Include case variants, hidden CI files, archive contents and binary metadata.
- Rename the workspace and project, targets, schemes, modules, tests, symbols, scripts, documentation, screenshots, localisation, URLs, logs, storage paths, extensions and integration identifiers. Update Android patch paths and the coverage register together. Choose a unique Interlay application ID under our control before registering with Google. Check signing profiles, app groups, keychain access, updater feeds and device pairing. Document clean installation and re-pairing where IDs change. Keep one connector with no legacy fallback.
- In separate commits remove unused targets, duplicate implementations, stale patches, obsolete docs, generated files including `default.profraw` and unused dependencies after the reference checks below. Preserve required copyright and licence notices. Report any required attribution conflicts explicitly. Scope cleanup to the current tree and deliverables. Leave published history intact.
- From a fresh clone, replay all patches, build both apps and all extensions, test pairing and check shipped names in Finder, Dock, About, Android settings and Help. Require zero old branding matches across paths, contents and packages. Repeat the scan in CI.

### 2. Keep the Mac workspace in place during handoff

`EdgeSession.swift` brings the HUD forward and activates the app before capture. Record the frontmost app, key window, window order, Space and hidden state before, during and after crossing. Prototype a nonactivating HUD and test whether pointer capture still works. If foreground capture is necessary, evaluate a dedicated capture helper with the main windows untouched. Report any unavoidable focus change before adopting it.

Test pointer-only and keyboard handoff from a text editor, full-screen app and another Space, with Interlay visible, minimised and hidden. No window should jump forward or receive stray clicks or typing. Check return by edge, shortcut, disconnect and failed capture. Restore cursor position and release all held keys.

### 3. Simplify Android permissions and prepare Google verification

- Let users pair first. Show a feature checklist with what works now, why each optional permission is needed and a Skip action. Request access when someone enables a feature. Group related steps for notifications, files, photos, calls, Bluetooth, camera and remote input. Explain special access before opening the relevant Android settings page. Recheck on return and after revocation. Offer retry or settings without repeated prompts. Test partial grants, permanent denial, rotation, large text and TalkBack on phone and tablet.
- Capture the exact warning, install source, OS, package, version and signing certificate fingerprint. Distinguish an unknown-app scan, restricted setting, developer verification failure and harmful-app warning. Reproduce with a signed release build and Play Protect enabled.
- Follow [Android developer verification](https://developer.android.com/developer-verification/guides/faq). Verify the publisher and register the final package and signing key through Play Console for Play distribution or Android Developer Console for distribution solely outside Play. Confirm registration status. Keep debug builds separate.
- Audit the merged release manifest, target SDK, dependencies, accessibility service, disclosures, privacy policy and Data safety answers. For Play distribution, document eligibility and submit [SMS and call log declarations](https://support.google.com/googleplay/android-developer/answer/17225965) where needed. Remove permissions that lack an approved use. Test installs and updates through the intended channels.
- Verification cannot guarantee a warning-free install. Follow [Google’s warning guidance](https://developers.google.com/android/play-protect/warning-dev-guidance) for the observed message. Correct the cause and retest. Appeal an incorrect classification with the exact release artifact and evidence. Record the outcome separately from Play review.

### 4. Give users control over the Android display

- Add a per-device Mac option, “Keep Android screen awake”, off by default. Show when it is active or unavailable. Separate preventing timeout from waking a sleeping device. Test foreground and background limits. Respect manual lock, leave system timeout settings unchanged and expire the request on disconnect, crash, sleep or session end. Verify normal timeout resumes and measure battery cost.
- In `DisplayActivity.kt`, hide the persistent “Display controls” button once the first frame appears. Offer a discoverable edge gesture and an accessible alternative to reopen touch, reconnect and end controls. Show recovery controls on failure. Check full-screen content, rotation, TalkBack, touch forwarding and exit without a connected Mac over USB and Wi-Fi.

### 5. Add files, outgoing calls and camera sharing

| Feature | First usable version | Acceptance checks |
| --- | --- | --- |
| SMB file access | Start with Finder connecting to selected Android folders. Compare a Connector-hosted SMB server with Android as a client of a Mac share before choosing direction. Require authenticated SMB 2 or 3, scoped folders, no guest access and explicit sharing controls. Keep SFTP available. | Verify Finder port support over Wi-Fi and a USB tunnel. Test read-only and writable shares, large files, Unicode names, conflicts, interrupted writes, revocation and unmount. Compare throughput with SFTP. |
| Make a call from the Mac | Dial from a contact or keypad on the paired Android phone. Start with Android dialler confirmation. Evaluate direct calling separately. Show where audio will play and assess Mac microphone and speaker support independently of signalling. | Test cancellation, no SIM, dual SIM, unsupported tablets, denied access, Bluetooth off and loss of connection. Never redial on reconnect. Verify actual audio in both directions before claiming Mac audio support. |
| Use either device’s camera | Prototype Android camera preview on Mac and Mac camera preview on Android over Wi-Fi and USB. Require consent at the camera source, a visible live indicator and Stop on either end. Evaluate selection in third-party video apps separately on each OS. | Test front and rear switching, orientation, latency, competing camera use, permission denial, screen lock and disconnect. Confirm capture stops and the camera becomes available to other apps. Record platform limits separately for each direction. |

Deliver each feature independently. Start with Wi-Fi and USB for files and video. Test Bluetooth for call signalling separately. Update translated UI and Help with each change.

## Product goal

Install one Interlay Connector on Android. Pair a device once in Interlay and see one device tile on the Mac. Show the active connection and let the user choose Auto, USB, Wi-Fi or Bluetooth. Keep platform authorisations separate from Interlay pairing. A cable alone does not establish trust.

In Auto, prefer an authorised USB data connection for demanding work, then a reachable Wi-Fi connection. Use Bluetooth for features proven to work over it. Keep a working session on its current route unless the user switches or the link fails. Avoid repeated switches when a signal fluctuates. A manual choice stays on that connection until the user changes it. Show an explicit alternative when a feature needs a different connection, for example “Screen mirroring needs USB or Wi-Fi. Switch to Wi-Fi?”

### What to establish first

- Trace discovery, pairing, reconnect and disconnect from the Mac networking and device service layers through Android’s LAN, Bluetooth and loopback backends. Record which link carries control messages and which carries each payload. Include direct IP and Tailscale as network routes. Verify that a loopback test cannot be mistaken for a physical connection.
- Check USB display startup and teardown in Interlay Connector. The Mac launches UsbDisplayActivity through an authorised ADB reverse mapping. Confirm the control and display routes stay distinct.
- Review the beta Bluetooth link separately from Bluetooth call history, headset audio and Android system pairing. Test whether each path actually works with Wi-Fi off and the cable disconnected. Distinguish call alerts, history, answer or reject actions, and audio routing in both settings and results.
- Check whether Android can run the required USB paths reliably when the display is asleep, the app is backgrounded or debugging is unavailable. Retest the authorised ADB route first. Evaluate a USB accessory or USB networking approach separately for users without debugging. Record native support, prompts, distribution constraints and driver requirements before selecting a default. Never enable debugging automatically.

### Proposed capability matrix

These are test priorities, not promises. Split each entry into individual operations in the results. Record device, OS, app versions, permission state, observed route, outcome and reason for any limitation.

| Operation | Wi-Fi | USB | Bluetooth |
| --- | --- | --- | --- |
| Pairing, reconnect, battery, ping | Establish baseline | Prove authenticated data link | Validate beta link and identity |
| Notifications, replies, SMS, calls and contacts | Test each operation | Test each over the shared link | Start with small messages, test history and attachments separately |
| Clipboard, media, commands and input | Check latency and delivery | Check latency and delivery | Measure latency, cap payloads, test key release on loss |
| Photos, files and Finder mounts | Check browsing, transfer and cancellation | Compare wired throughput and storage access | Measure thumbnails and small transfers before enabling. Offer another route for large payloads |
| Mac display extension and Android mirroring | Test both directions and control | Retest extension and verify mirroring separately | Keep video unavailable pending evidence of usable performance |

### Transport validation and remaining implementation

1. Define one device record keyed by verified peer identity with a set of live links. Check how existing certificate pins, saved USB serials and Bluetooth names map to it. Require verification for ambiguous matches. Preserve pairings and preferences on subsequent updates under the final identifiers.
2. Define shared behaviour on Swift and Kotlin for link state, capability negotiation, route choice and failure reasons. Separate unsupported, disabled, permission required, disconnected and temporarily busy. Drive both interfaces from these states. Test both implementations with identical fixtures and current peers.
3. Start with a read-only end-to-end operation such as battery status. Connect all three links, unplug USB and drop Wi-Fi. Require one device, one event per change, no repeated prompts and an accurate connection indicator. Verify manual overrides, recovery after sleep and two devices with the same name.
4. Verify clean installation of the single connector and removal of the separate receiver build. Confirm that all display operations use the same pairing as the other features.
5. Expand one feature family at a time. Never replay an uncertain SMS, command or call action automatically. Resume file transfers only with verified offsets and integrity checks. Release held keys, pointer capture, wake locks, codecs and ADB mappings on cancellation or disconnect. For streams, explicitly reconnect or offer restart.
6. Test one link at a time, every pair and all three together. Cover Bluetooth-only start, charge-only cables, denied USB authorisation, no network, permission revocation, app restart, rapid flapping and route changes mid-transfer. Record which link actually carried bytes. Verify no duplicate delivery, cross-device routing or silent downgrade of trust.

## Full code review

Use [the coverage register](review-coverage.csv) for file-by-file accountability. The 722 rows include source, tests, XML, configuration, patches and integration artifacts. Paths beginning with `kdeconnect-android/` refer to the patched checkout. Review patches for reproducibility and the resulting code for behaviour. Count a defect once. Check compiled dependencies, icons, translations and other bundled assets as groups through their consuming targets. Record binary provenance and version where source is unavailable.

For every row, record a status of Pending, In review, Reviewed or Blocked. Add a test, trace, finding ID or specific reason for exclusion. Record behavioural verification separately. Reconcile added, deleted and renamed files against both checkouts at the end of every batch. Review generated files through their generator. Do not mark a whole folder reviewed because it compiled.

| Order | Review area | Specific checks and deliverable |
| --- | --- | --- |
| 1 | Build and baseline | Recreate the connector APK and all Mac targets from clean source. Pin the tools used. Compare patched Android source with the working tree. Inventory target ownership, flags, warnings, packages, licences and deployment minimums. Produce a reproducible build and test report. |
| 2 | Device identity and transport | Complete the connection analysis above. Trace Swift tasks, actors, delegates and Kotlin coroutines, listeners and service ownership. Diagram session creation, retries, cancellation, timeouts and cleanup. Test stale state after sleep and simultaneous links before refactoring. |
| 3 | Communication and sync | Follow photos, contacts, messages, calls, notifications and clipboard from Android providers to Mac storage and presentation and back. Check pagination, ordering, duplicates, cache invalidation, revoked permissions, offline data and recovery. Reproduce prior photo and call symptoms with controlled fixtures. |
| 4 | Files, displays and input | Inspect SFTP, SSH, NFS, ADB, share inbox, Finder integration, display capture, encoders, decoders, mirroring and handoff. Measure buffering, copies, backpressure, frame pacing, memory growth and resource release. Check partial files, collisions, cancellation and reconnect. |
| 5 | Other controls and integrations | Exercise media, volume, presentation, ring, lock, commands, battery and connectivity. Include CLI, widgets, controls, share extension, web interface, menu bar and updater. Trace settings and permissions to each entry point. Check state stays consistent across surfaces. |
| 6 | UI and accessibility | Inspect SwiftUI observation and main-thread work, Compose recomposition and Android activity recreation. Test compact and wide layouts, rotation, large text, keyboard navigation, screen readers, localisation, reduced motion and empty or offline states. Record task completion and interaction delays. |
| 7 | Maintainability and modernisation | Identify repeated implementations, overgrown types, unused branches, stale assets, obsolete flags and avoidable dependencies. Check Swift concurrency diagnostics, Android lint, SDK and Gradle compatibility, deprecated APIs and supported OS versions against official documentation at review time. Separate urgent compatibility work from optional upgrades. |
| 8 | Packaging and delivery | Review scripts, CI, signing configuration, manifests, extension entitlements, updater behaviour and release artifacts. Verify clean installs and upgrades preserve identity and settings. Propose CI checks for Mac tests, Android patch replay, the connector APK build, unit tests and lint alongside the existing Mac release build. |

### Evidence and acceptance

- Run Mac unit tests and UI tests separately. Run Android unit tests, lint and device tests. Record skipped tests and automation failures. A previous Mac UI run timed out enabling automation. If that recurs, keep the result blocked and document direct interactive checks separately.
- Use release-equivalent builds for performance comparisons. Record hardware, versions, connection, power mode and fixture sizes. Treat [older performance notes](performance.md) as historical. Collect five comparable runs per short scenario, report median and range, and repeat noisy cases. Use a 15-minute idle sample and a 30-minute stream or transfer soak. Compare against the same hardware and workload after each change.
- Measure cold launch, time to usable connection, reconnect delay, idle CPU and wakeups, peak and retained memory, Android battery use, network traffic, photo grid load time, file throughput, dropped frames and input latency. Use Instruments and Android Studio Profiler or Perfetto. Measure tail latency from repeated events within runs. Establish regression thresholds from baseline variability before approving optimisations.
- Use a handset and tablet, oldest supported and current OS versions where available, and both Mac architectures where supported. Record gaps explicitly. Use synthetic messages, call records, photos and files. Keep personal data and credentials out of reports.
- Before removing code, check call sites, target membership, runtime registration, manifests, reflection, resource lookup, scripts, compatibility paths and preferences. Require a passing build and focused behaviour check after each removal.

## Priorities and delivery

Log each finding with file and symbol, affected platforms, reproduction or measurement, user impact, confidence, proposed change, effort, regression risk, test and rollback. Label hypotheses separately. Prioritise data loss, incorrect device selection and crashes first, broken features and reproducible resource leaks next, then measured performance gains and low-risk simplification. Give cosmetic work and speculative rewrites the lowest priority.

Deliver the baseline, coverage report, capability matrix, ranked findings and a short list of decisions before broad changes. Keep fixes small and independently reversible. Add a regression test before fixing reproducible defects where practical. Report before-and-after results and any trade-offs. Finish when every file has a disposition, all blocked items have a documented next step, and every supported connection and feature claim has evidence. Keep unverified combinations out of advertised support.
