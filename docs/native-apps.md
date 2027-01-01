# Native client development

One Rust core talks to the relay for every platform, through C ABI 3 and a small native bridge. Clients contain no Socket.IO code and no protocol state machine.

| Target | Native UI | Platform responsibilities |
|---|---|---|
| macOS | Swift + AppKit/SwiftUI | Menu bar, hotkey, NSPasteboard, file permissions |
| iOS | SwiftUI | Paste button, share extension, background time, Files app |
| Android | Kotlin + Compose | Clipboard by button, share menu, notifications, foreground service |
| Windows | C# + WinUI 3 | Global hotkey, tray, clipboard formats, file picker |

Bridges: `rust-core/native/swift`, `rust-core/native/android`, `rust-core/native/dotnet`. CI runs the library and bridge smoke tests, but only when someone starts it: open a workflow under Actions and select "Run workflow". The macOS client is in `native/macos/`, and the [Windows client](#windows-client) is in `native/windows/`. The [Android client](#android-client) is in `native/android/`, and the [iOS client](#ios-client) is in `native/ios/`. Background clipboard limits on mobile come from the OS, not from the core.

## Host contract

This is ABI version 4. Everything that devices send each other is encrypted end to end in the core.

### Engine and threads

- Create one engine and one seed with `sc_seed_generate`. Keep the seed in Keychain, Android Keystore-backed storage or Windows DPAPI-protected storage, and never log it. It opens the state of the device.
- The configuration of `sc_engine_connect` names a folder, `stateDirectory`. The core alone writes there: its keys, the member log, the saved devices and the open transfers, all encrypted with the seed. Leave the folder out of backups. Only one engine can use it at a time; another one gets the reason `state_in_use`.
- The reason `state_damaged` means that the seed does not fit the folder or that the state cannot be read. Ask the user, and then connect with `reset: true`. The device is a new one after that and has to join its group again.
- `sc_engine_connect` once per session. After that the core reconnects and catches up with its group by itself; the host must not open a second connection. The reason `wrong_origin` means that the relay does not know its own address (`RELAY_ORIGINS`).
- `disconnect` does not stop a `sc_engine_connect` that is still running. The core finishes it and is connected afterwards. A host that lets the user end an attempt must check after the attempt whether the connection is still wanted, and otherwise call `disconnect` again.
- Commands block and may overlap on one engine. Use one thread for short commands, one for `next_event`, and one per running transfer. Never call from the UI thread.
- Transfers run on the calling thread. Give it a large stack (the Mac client uses 8 MB); debug builds overflow 512 KB.
- `sc_engine_progress` returns `{transferId: {direction, bytesProcessed, totalBytes, waitingFor?}}` for all running transfers. `waitingFor` is a sentence for the user: the relay does not carry the file, and the devices do not reach each other yet. Show it instead of the percentage. `sc_engine_cancel` stops one of them; its own command then returns the outcome.
- `sc_engine_close` ends the connection, so blocked commands return.
- Ignore `SIGPIPE` in a Unix process before you use the core. Another device can close a connection during a write. On Linux this ends a process that does not ignore the signal. Apple sockets of the core have a protection of their own, and the Apple clients ignore the signal in addition.

### Events are hints

`next_event` returns `{name, data}`. The error `timeout` means that nothing happened; call it again. Events can get lost, so state always comes from a command:

| Event | Do |
|---|---|
| `core-offline` | Show offline. Running transfers continue on their own after a short outage |
| `core-resync` | Connected again, or the event queue overflowed. Read everything again: `devices`, `meeting`, `join_requests`, `pending_offers` |
| `devices-changed` | Replace everything about devices with `devices` |
| `offers-changed` | Replace the whole offer list with `pending_offers`. An offer that is gone was withdrawn or has expired |
| `requests-changed` | Read `join_requests` |
| `meeting` | The user has to do something, or the meeting is over. See [Meetings](#meetings) |
| `member-added` | `{deviceId, deviceName, addedBy}`. Show it. Without `addedBy` this device added it, so offer `undo_join` |
| `removed-from-group` | `{by}`. The core has forgotten the group already |

These events carry content. The core keeps up to 64 of them; it refuses more, and then the sender hears that the text did not arrive:

| Event | Data |
|---|---|
| `text` | `{messageId, deviceId, deviceName, text}` |
| `text-waiting` | The same, but the user has to agree first: `answer_text`. The last 16 wait until the app ends |
| `text-answered` | `{messageId, deviceId, deviceName, accepted}` for a text of this device that was `waiting` |
| `code` | `{messageId, deviceId, deviceName, code, source, app}`: a verification code from a phone. See [Verification codes](#verification-codes) |

### Meetings

Two devices meet once, and then they know each other's key. `enter_code` takes whatever the user typed or scanned: the four words or the QR code of a group, or the six digits or the QR code for one file. `show_group_code` and `create_one_time_code` return `{qr, code, validitySeconds}` to show; call `hide_code` when the window closes. The core shows one code at a time, so a new one ends the last. A QR code works for one device and needs no further step.

After typed codes the event `meeting` (and the command of the same name) has `{stage, purpose, role}`, with `purpose` `join` or `transfer` and `role` `guest` or `host`. The host of a `transfer` also gets `code`, the one-time code that was used. Compare it with the one whose content you hold: a late event can be about an earlier code.

| Stage | Show |
|---|---|
| `waiting` | The other device has to act. A request to join waits for up to an hour while the app is open |
| `show-number` | Guest: `number`, six digits. The user types them on the other device |
| `enter-number` | Host: a field for the number and `deviceName`. Say that the number is on the screen of the new device, and never show one here. `enter_number` |
| `confirm` | Guest: ask whether the other device has accepted the number. `confirm_number` only after a yes of the user |
| `finishing` | A moment of patience |
| `done` | `{deviceId, deviceName, platform}`. After a `transfer` the host sends the content of this `code` now with `send_file` |
| `failed` | `{reason, message}` |

A member sees typed requests in `join_requests` without any name, because nothing is known about the device yet. `open_request` starts the meeting, `decline_request` ends it. `cancel_meeting` works in every stage but `finishing`, where the reason is `too_late` once both devices have agreed: `done` or `failed` follows in a moment, and `undo_join` takes it back. After three failures within ten minutes the core refuses new meetings with `retry_later`.

### Verification codes

A phone sends the code of a message to a computer of its group. The rest of the message stays on the phone.

- `find_code` (text) returns `{code}` or `{code: null}`. It works without a connection. Give it the text of the notification and never the title, because the number of a sender can look like a code.
- `send_code` (deviceId, code, optional source and app: names for people) works only between members of a group and answers like `send_text`. If the other device does not want codes from this one, the state is `unconfirmed` after 15 seconds.
- `allow_codes` (deviceId, allow) on the computer decides which phones may send codes. Each member in `devices` has `sendsCodes`. It is off until the user turns it on, and off again for a device that has left the group.
- On the event `code` the computer puts the code on the clipboard, marked as private and only for this computer, and shows the code and where it comes from. It keeps the code out of the history, and clears the clipboard after 60 seconds if nothing else was copied meanwhile.

### Transfers

- Save the transfer ID, path and target before `send_file`, and the ID and destination before `receive_file`. The core keeps the key of the file itself. Repeating the same command with the same ID continues where it stopped, also after an app restart.
- Let received content reach durable storage before deleting it. A clipboard bundle stays on disk until its content is in the saved history. Until then the same transfer returns the content again.
- "Receive all" covers the files of one sender until two minutes after the last transfer under it. A file that the user accepts alone does not extend it.
- One stopped transfer must not block others. Send files to one device one after another, and to different devices at the same time. Receiving never waits.
- `pending_offers` lists offers; `reject_transfer` declines one. `discard_transfer` (transferId, optional destination) ends a transfer for both devices and deletes its partial file. The local part also works offline, and with `localOnly` nothing else happens, for a transfer of another relay. Keep the ID with its relay until that relay has answered, and repeat the command after each connection to it.

### Errors

A failed command returns `{code, message, reason?, retryAfterMs?, transferId?}`. Decide by `code` and `reason`, show `message`.

| Result | Meaning for a transfer |
|---|---|
| `transport`, `disconnected`, `timeout`, `retry_later`, `busy` | Continue later with the same ID, without asking the user |
| `group_stopped` | The devices do not agree on the members of the group. Stop, show the message and offer to retry with the same ID |
| `delivery_unknown` | The other side may be finished. Keep the ID and repeat; never start a new transfer automatically |
| `cancelled` | Cancelled on this device |
| `declined`, `peer_cancelled`, `not_accepted`, `expired`, `unavailable`, `removed` | The ID is closed for good. `removed` means that one of the devices left the group or deleted the other one. Sending again needs a new ID and the user's decision. A one-time code is valid for one ID, so such a transfer ends and needs a new code |
| `conflict`, or `integrity` for a transfer that this device sends | The file has changed since the transfer started. Sending the new version needs a new ID |
| `destination_exists` | Repeat with the same ID and another destination |
| `too_large`, `quota_exceeded`, `relay_full` | The relay does not carry the file, and the devices did not reach each other for 10 minutes. Stop, show the message and offer to retry with the same ID |
| `no_space` | The receiver needs more free space. Stop, show the message and offer to retry with the same ID |
| Other `integrity`, `io`, `invalid_input`, other `rejected` | Show it and wait for the user |

If the received content is already saved on this device, an error never means that the transfer failed. Continue later after connection trouble, repeat after `delivery_unknown`, and end the transfer as saved after every other error.

`receive_file` returns `confirmation: "confirmed"`, or `"saved_unconfirmed"` if the file is saved but the sender does not know yet. Repeat the command later to confirm. `"saved_closed"` means that the file is saved and that the relay has closed the transfer, so there is nothing left to confirm: keep the content and end the transfer.

### Commands

- `devices` returns `{device, group, saved, contacts}`. `group` is null or `{pairingCode, isStopped, warning, members}`, and `saved` has `{rule, tag}` for each device. `warning` means that the devices know different versions of the group: name the device in it if there is one, and offer to leave the group. Names come from the devices themselves and are verified.
- Group: `create_group`, `leave_group`, `remove_device`, `undo_join` (takes back the addition of a device, with everybody that came in through it). If `leave_group` fails, offer `forget_group`: it always works and changes only this device. The words of the group change after each removal.
- The words of a group are four lowercase words joined by `-`. Do not show them on the page of the devices. A button opens a dialog with the QR code, the four words, and the buttons Copy and Done. Copied words stay out of the history and out of the group. Give each word its own box: a space or hyphen goes to the next box, and a pasted code fills all four.
- Saved devices: `save_device` (deviceId, rule `ask`, `allow` or `deny`, optional tag) for one of `contacts` or a member, `update_device`, `forget_device`. The rule is about what the other device sends here. To send in both directions, both users save the other device. `isConnected` is true if this device can send to it now.
- `rename` (deviceName, platform) also works without a group.
- Text: `send_text` (deviceId, text, optional `inGroup`: only if the device is in the group, not if it is only saved) and `send_text_to_group` return `{deviceId, state, messageId}` for each device. `state` is `received`, `waiting` (the other user has to agree), `offline`, or `unconfirmed`: no receipt came within 15 seconds, so say that the text may not have arrived. A text has at most 400,000 bytes.
- Files: `send_file` (transferId, deviceId, path, name, optional mediaType, content `file` or `clipboard`, disableLan, lanBind) takes the way that the devices have: group, saved device or one-time code. Optional `inGroup: true` requires the group route, including on retries. `receive_file` (transferId, destination, optional spareBytes: free space that the app needs besides the file, for example for a copy). `pending_offers` returns `{transferId, senderDeviceId, senderDeviceName, fileName, mediaType, content, fileSize, needsApproval, expiresAt}`; the file name is only a text for people and never a path. Also `transfer_status`, `reject_transfer`, `cancel_transfer`, `discard_transfer`.
- Relay traffic: `relay_usage` returns `{groupBytes, groupLimit?, resetsAt}`. Without `groupLimit` the relay does not limit groups, and the settings show nothing. The traffic of all groups is only in the Monitor. The days of the relay are in UTC. The event `relay-usage-warning` has the same fields; tell the user once.
- The apps have no size limit of their own. The core checks the free space of the receiver.
- One-time codes: text and images are sent by code as a clipboard bundle. Neither device needs a group. Three codes a minute can be entered per connection. After a meeting for a file the core refuses another one-time code (`busy`) until both devices have the file in their lists, at most for two minutes.
- Local: `pack_clipboard_bundle`, `unpack_clipboard_bundle`, `lan_addresses`, `disconnect`.

## Releases

All apps have the same version number. It is in `native/macos/Info.plist`, `native/macos/store/project.yml` (then run `xcodegen` there), `native/ios/App/SendCopy.xcodeproj`, `native/android/app/build.gradle.kts` and `native/windows/installer.iss`.

Copies from GitHub update themselves on macOS and Android. They ask GitHub for the newest release after the start and then once a day, and install it when the user agrees. Copies from an app store and copies that you build yourself do not. For a new release:

1. Raise the version number, and build with `native/macos/release.sh` and `native/android/release.sh`. Use the same certificate and the same key as before. Installed copies accept nothing else.
2. Create the release as a draft with the tag `v<version>`, such as `v1.2.0`. Add both files, and do not change their names.
3. Publish it as the latest release. Drafts and pre-releases are not offered, and a system without a file in the newest release gets no update.

The Mac app checks the SHA-256 that GitHub publishes, the signatures of the disk image and the app, and the version. Then it exchanges the two copies and starts the new one. If that fails, the old copy comes back. The Android app checks the SHA-256 and gives the APK to Android, which checks the key and the version. Android asks the user, but from Android 12 on usually only the first time.

## macOS client

Build with `bash native/macos/build.sh` (macOS 13+, Xcode command-line tools, Rust) and test with `bash native/macos/test.sh`. `bash native/macos/build-dmg.sh` also puts the app into `native/macos/build/SendCopy.dmg`. `bash native/macos/release.sh` signs and notarizes it for a release. To get it without building it, start the workflow "macOS native applications" by hand on GitHub and download `SendCopy-macos` from the finished run, which also has the Monitor. The apps are for Apple silicon then, and Apple has not checked them.

AI agents can send through the app while the user allows it in the settings (`Agents.swift`, `AgentsView.swift`). They run the program from [`native/mcp`](../native/mcp/README.md), which is in the app. The Mac App Store build leaves all of this out.

- History is limited by age, count and size, and stored as one encrypted file per item under a Keychain-backed key. Pinned items are exempt from all limits and from clearing. Items that cannot be read stay on disk until the user clears the history.
- Copied text goes to the group by itself only when the user turns that on. Images, files and content that is marked as private never do. Received clipboard content is put on the pasteboard, unless the user turns that off. Received text is never sent back.
- The relay of SendCopy is the standard, and the user can enter another one. The group and the saved devices belong to the device and not to the relay, so they stay after a change. The name of the device and the appearance are settings too.
- `native/apple/PictureText.swift`, which the iOS client shares, reads the text in pictures with Apple Vision, so that the search finds it. One picture after the other, in the background and only on the device. Vision misses normal text in large pictures, so it gets overlapping parts of 1280 pixels. The first call after a new build can take half a minute. The texts are in the encrypted index, because the file of an item is written only once.
- The quick paste panel opens with a configurable global shortcut (default: Control and the key that types `"`) and does not activate SendCopy. With Accessibility permission it sends Command-V to the app that was frontmost when it opened; otherwise it only copies. ⌦ or ⌘⌫ deletes the selected item, unless the search field has text to delete. With the "Compact panel" setting, the shortcut opens it with only search, filters and items; the menu bar icon still opens the full panel.
- "Open at login" uses `SMAppService.mainApp`, so macOS keeps the choice and lists SendCopy under Login Items. When the user switched it off there, only the user can allow it again, and the settings page says so. SendCopy starts in the menu bar; only its very first start opens the window.
- `Model.swift` runs the core. `Meeting.swift` says what the user has to do while two devices meet, and `MeetingView.swift` shows it in the main window and in the panel. A device joins with the QR code or the words from "Add a device…". The Mac shows QR codes and does not scan them.
- A verification code goes to the clipboard for 60 seconds with `org.nspasteboard.ConcealedType` and only for this Mac, so neither a history nor Universal Clipboard gets it. `CodeWindow.swift` shows it with its sender in the corner of the screen, because no window may be open. Android 15 and later show codes only to an app that is paired with a computer. For this the settings of the phone find the Mac over Bluetooth while the Bluetooth settings of macOS are open; the Mac app itself uses no Bluetooth.
- `Tests/Live.swift` runs two models of the app and a phone against a real relay. `test.sh` builds that relay if Go is there.
- Transfers are saved in one encrypted list. After a restart they wait for Retry or Discard.
- A transfer that is over moves to the recent transfers: sent, received, cancelled or failed, with a note when there is something to explain. All clients keep the newest 50 in an encrypted list of their own (`recent-transfers`), and the user can clear it. A stopped transfer is not over until the user discards it. Declined offers and unused codes are not listed.
- Received files carry the quarantine attribute (`LSFileQuarantineEnabled`), so Gatekeeper checks them.
- Ad-hoc signed builds change identity on every rebuild, so macOS may ask for Accessibility and Keychain access again.
- `Logo.swift` draws the logo for the menu bar and the panel, so it is sharp in every size. An orange dot means that something waits for an answer. The user can choose a monochrome template image, which takes the color of the menu bar.
- macOS keeps a privacy record for each signature. The record of a copy with another signature blocks direct paste although the list shows SendCopy, so `DirectPaste` resets the records of its own bundle ID before it asks again.

## Monitor

"SendCopy Monitor" is a separate macOS app for the operator of a relay. It shows which groups and devices exist, and when, how and how much they send. It only reads.

1. Set `ADMIN_TOKEN` on the relay and restart it, see [Statistics](../backend/README.md#statistics). The log starts at that moment, so earlier transfers are missing.
2. Build the app with `bash native/monitor/build.sh` (macOS 14+, Xcode 16+, no Rust).
3. Open it and enter the address of the relay and the token.

| Part | Content |
|---|---|
| `MonitorKit` | Reads the admin API, calculates the numbers and keeps the state of the window. No macOS APIs, so `bash native/monitor/test.sh` tests it on Linux too, with a live relay |
| `SendCopyMonitor` | SwiftUI views, Swift Charts and the Keychain |

- The relay sends sums per hour. The app makes days, weeks and months of the user's time zone from them.
- The app reads again every 15 seconds, or every 2 minutes for periods over 30 days, because the relay has only one database connection. It pauses while its window is not visible.
- The token is in the Keychain. The app sends it only over HTTPS, or to a relay on the same Mac, and follows no redirect.
- A group has a number and no name, because its pairing code is a secret that the admin API does not show.

## Windows client

The client is in `native/windows/` (C#, .NET 10, WinUI 3). A layer uses only the layers above it in this table:

| Layer | Content |
|---|---|
| `Domain` | Clips, history, pins, transfers, meetings, one-time and verification codes, the words of a group, saved devices, receive consent, file names and the QR code. No I/O, no clock and no Windows API |
| `Session` | Runs the core, saves history and transfers, applies the domain rules to events and results. No Windows API except the Mark of the Web |
| `Presentation` | What the windows show and what their buttons do: lists, texts, settings and the keys of the panel. No Windows API |
| `Platform` | The calls to Windows: clipboard, text recognition, hotkey, tray icon, DPAPI, paste into the active app, one running app for each user |
| `App` | WinUI 3 windows and views. They only show the state of `Presentation` |

Build it on Windows with `pwsh native/windows/build.ps1`. The result is one folder that needs no installation: .NET, the Windows App SDK and the C runtime of the core are in it. It is not signed yet, so SmartScreen warns. To get the app without building it, start the workflow "Windows native application" by hand on GitHub and download `SendCopy-windows-x64` from the finished run. It is kept for 7 days. It has `SendCopy-Setup.exe`, which `native/windows/installer.iss` makes with Inno Setup 6. The installer works for one user, needs no administrator, and removes the Explorer menu and the start at sign-in with the app. The data is in `%LOCALAPPDATA%\SendCopy`. The variable `SENDCOPY_DATA` selects another folder, for example to run two copies on one PC.

There are two test projects:

- `dotnet run --project native/windows/Tests` tests all layers except `App`, on any OS. The live tests need `SENDCOPY_TEST_BACKEND` (the compiled Go relay) and the core library on `PATH`, `LD_LIBRARY_PATH` or, on a Mac, `DYLD_LIBRARY_PATH`. Tests of Windows itself are skipped on other systems.
- `dotnet run --project native/windows/UiTests -- -parallel none` uses the real app as a user does, with Notepad as the other app. It needs a Windows desktop that nobody uses meanwhile, and `SENDCOPY_APP` (`SendCopy.exe`) in addition. CI runs it with the result of `build.ps1` and keeps pictures of each page. The app starts with the relay of SendCopy, so the tests choose "Own server" before they connect.

How the app uses `RelaySession`:

- Create it on the UI thread and make every call there. It has no locks: core commands run on their own threads, and all state changes and events come back to the UI thread.
- Pass a `CoreClient` and an `ISecretStore`. The secret store holds the seed of the device and the vault key, so it must use DPAPI. The core keeps its state in the folder `core` next to the history. With an `IPictureReader` the search also finds the text in pictures.
- `Events.ClipReceived` reports clipboard content of another device, which the app puts on the clipboard unless the user turned that off.
- Call `Tick` twice a second, and `DisposeAsync` before the app quits.
- State objects are immutable. After `Events.Changed`, compare references to see what is new.
- Commands throw `CoreFailure` or `SessionException`, and their message is for the user. `Events.Notice` reports what happens in the background.

The rules are those of the macOS client, with these differences:

- Names from other devices become safe Windows names: no reserved device names, no alternate data streams, no final dots or spaces, and no direction marks that hide the real extension.
- Search treats İ, I, ı and i as equal.
- Delete removes the selected item, in the panel only when there is no text behind the cursor of the search field.
- Received files get the Mark of the Web, so that SmartScreen checks them. FAT and exFAT cannot store it.
- Paste needs no permission. But Windows does not let a normal app type into an app that runs as administrator. SendCopy notices that, copies the item and asks for Ctrl+V.
- A panel that was opened with the tray icon pastes into the app that was active before the click.
- "Start at sign-in" writes `SendCopy` under `HKCU\Software\Microsoft\Windows\CurrentVersion\Run`, with `--at-sign-in`, which never opens a window. Task Manager can switch the entry off, and the settings show that. Each start corrects the path, because the user can move the folder.
- Text has LF line ends on its way between devices and CR LF in the history of the receiving PC. Text that was copied on the PC itself is never changed there.
- The preview shows the picture that Explorer has for a file, with size and date. It fits a picture into the window, and a double click zooms.
- The history ignores content with `ExcludeClipboardContentFromMonitorProcessing`, or with `CanIncludeInClipboardHistory` set to 0. Text with `CanUploadToCloudClipboard` set to 0 stays out of the group.
- Windows has no part that draws QR codes, so `QrCode` in `Domain` does it, up to version 20 with correction level M (666 bytes). The app does not scan codes.
- A verification code of a phone goes to the clipboard for 60 seconds, without a trace in the history of SendCopy or of Windows and without the cloud clipboard. The notification of Windows names only the sender, because Windows keeps notifications; the code itself is in the status line of the app.
- `PictureReader` uses `Windows.Media.Ocr`. An engine knows only the letters of its own language, so Turkish, the language of the user and English each read the picture, as far as they are installed. Without Turkish the settings show how to add it (`ms-settings:regionlanguage`). After a new language all pictures are read again at the next start.
- Both Windows packages include [the MCP server](../native/mcp/README.md). **Settings > AI agents** enables a named pipe for the current Windows user. Agents may send files from allowed local folders. Each transfer keeps a private copy until it finishes or the user discards it. The Microsoft Store package registers the `sendcopy-mcp.exe` app execution alias so clients can keep the same command across updates.

## Android client

The client is in `native/android/` (Kotlin, Jetpack Compose). It has the same layers as the Windows client. The lowest version is Android 10, because it is the first one that saves to `Downloads` without a storage permission.

`Domain`, `Session` and `Presentation` are plain Kotlin without Android APIs, so their tests need no SDK and no device. Gradle includes `Platform` and `App` only when `ANDROID_HOME` or `local.properties` names an Android SDK.

- `-Psendcopy.debugSuffix=.dev` gives the debug app an ID of its own, so it can stand next to the real one.
- `gradle -p native/android :presentation:test` (JDK 17+, Gradle 9.9) runs the tests of one layer, without the live ones.
- `bash native/android/test.sh` also builds the Rust core, the JNI bridge and the Go relay, and runs all tests of these three layers, on Linux or macOS.
- `native/android/build-core.sh` builds the Rust core for phones and emulators. Run it before you build an app, because Gradle does not do it.
- `native/android/platform-test.sh` tests `Platform` and `App` on a connected x86_64 emulator, with a live relay on the computer. CI runs it with Android 10 and 16.
- `native/android/build.sh` builds the core and the release APK `native/android/build/SendCopy.apk`. It also runs in an emulator. With `-Psendcopy.phoneOnly` it is smaller and only for phones.
- `native/android/build-bundle.sh` builds `native/android/build/SendCopy.aab` for Google Play. It needs the release key, because Play does not accept the debug key. Raise `versionName` in `app/build.gradle.kts` before each upload.
- `native/android/release.sh` builds the APK for a release on GitHub, for phones and with the release key. Only this one updates itself.
- `native/android/release-test.sh` checks on a connected emulator that the APK of `build.sh` opens. The other tests use the debug app, which R8 does not change.
- `native/android/update-test.sh` checks on a connected emulator that the app installs a newer version of itself.

To get the app without building it, start the workflow "Android native application" by hand on GitHub and download `SendCopy-android` from the finished run. It is kept for 7 days.

The release APK is signed with the key that `SENDCOPY_KEYSTORE` (a file), `SENDCOPY_KEYSTORE_PASSWORD` and `SENDCOPY_KEY_ALIAS` name. Without them it gets the debug key of the computer, which is only good for tests: Android replaces an app only with one that has the same key. The workflow reads the same values from the repository secrets `SENDCOPY_KEYSTORE_BASE64` (the file in Base64), `SENDCOPY_KEYSTORE_PASSWORD` and `SENDCOPY_KEY_ALIAS`. The key password must be the same as the keystore password. Without the secrets each run has another debug key, so remove the app from the phone before you install the next APK.

How the app uses `RelaySession`:

- Create one session for the process with `RelaySession.open`, and not one for each screen. Its scope runs on the main thread, and every call is made there. State is in `StateFlow`s.
- Suspending calls finish also when the screen that made them goes away.
- Give it a `SecretStore` (Android Keystore) and a `PhoneFiles` (files of other apps, `Downloads/SendCopy`, images).
- Call `setAppVisible` when the first screen appears and the last one disappears, and `tick` twice a second while the app is visible or its service runs. The foreground service runs while `need.isServiceNeeded` is true.
- Without a need the session disconnects after 30 seconds. It returns to its group when the user or a transfer needs it.

How the app uses `AppModel`, which wraps the session for the screens:

- Create one for the process, on the main thread. Screens collect its `StateFlow`s and call its actions. Actions return at once, and problems appear in `activity.message`.
- Bind text fields to their own flows (`serverInput`, `pairingInput`, `codeInput`, `numberInput`, `search`, `nameInput`, `tagInput`), so that the cursor does not jump.
- Call `setVisible` and `tick` of the model. It passes them on to the session.
- Give content from the share menu and the file picker to `send.begin`. It waits there until the user chooses a device or a one-time code.
- Call `history.noticeClipboard` when the window gets the focus. With the setting "Send copied text to my group" it sends new text of the clipboard.
- Show `notifications.alerts` and `notifications.service` as they are. The alerts are empty while the app is visible, and `service` is null when the foreground service must stop.

How the app uses `Platform`:

- Call `Host.get` in `onCreate` of the application. It opens the session, follows the visible activities, ticks, and starts and stops the service. `startup` tells the screens when the `AppModel` is ready, or why it is not.
- Give the intents of the share menu to `ShareMenu.read`, and the result to `send.begin`. Keep the activity open until the user has chosen a device, because Android then ends the permission to read the files.
- Ask for `PhoneNotifications.missingPermission` before the first transfer. Without it everything works, but a hidden app cannot ask the user anything.
- `CodeListener` gets the notifications of the messages app for [verification codes](#verification-codes), and nothing of other apps. `PhoneCodeAccess` tells the screens whether Android allows that and whether the phone is paired with a computer. Without the pairing Android 15 and later hide the codes. Android decides that when it connects the listener, so the app connects it again after the pairing.
- `AutoSend` in `Session` connects for a code, sends it and disconnects at once: in deep sleep Android stops an idle connection without a word. It tries for one minute.
- `allowBackup` is false. The data is in `noBackupFilesDir`, and its key cannot leave the phone.
- Keep the target at API 36 for now. From target 37 on, Android asks the user before an app reaches the local network, and direct transfers need that.

Rules of the screens in `App`:

- The look is quiet: large titles, white areas on grey, few sizes of text and one blue. Blue means "you can act here". A page has one main action, and explanations stand below an area and not inside it.
- History, Devices and Transfers are the sections. Settings has a small button on each page. The first start needs one tap, because the relay of SendCopy is the standard.
- A screen only shows the state of `AppModel` and calls its actions. `Phone` is what it needs from Android, so tests can replace it.
- Names and texts from people and other devices use `UserText`, which may end with dots. Every other text must fit completely.
- Messages have their own place below the page, because one that covers the page also covers its buttons.
- `ScreenTest` opens every page on seven displays, from a small phone with the largest text to a tablet. It fails when something is cut off, too small to touch, or covers something else. With the argument `pictures` it also saves pictures.
- Find elements by test tag. The tags are also resource IDs for tools outside of the app, but each window needs `withIds` for that.

What Android requires:

- The service has the type `connectedDevice`. `dataSync` ends after six hours a day since Android 15, so "Stay reachable" would stop.
- Android refuses to start a service from the background. So the service already starts while the app is visible, and again after a restart of the phone or an update of the app, when Android allows it.
- When Android ends the process, it starts the service again and lets it run. But it does not allow a second start from the background. So the restarted service must not stop before `Host` knows whether there is work. If Android refuses anyway, a notification tells the user.
- Another app can share an address that points into SendCopy itself. `SharedStorage` refuses such addresses, because SendCopy would send its own private files.
- "Accept" in a notification needs an unlocked phone from Android 12 on.
- `ScanDialog` finds QR codes in the pictures of CameraX with ZXing. Android asks for the camera at the first scan. After a refusal the app explains it and opens its page in the settings. The user can always enter the four words instead.
- Google ML Kit reads the text in pictures for the search, on the phone itself. Google Play services hold the model and load it when it is missing. Until then, and on a phone without them, pictures are found only by their origin and kind. The app tries again each time that the user opens it. Pictures and texts stay on the phone, but ML Kit itself sends statistics about its use to Google.
- Android ignores a request to open an APK silently when an app does not declare `REQUEST_INSTALL_PACKAGES`. With it, Android asks the user once to allow SendCopy as a source.
- A call to Android can hold only about one megabyte. So long texts are copied as a file that the other app reads.

The rules are those of the other clients, with these differences:

- Android does not let an app read the clipboard in the background. So the user adds its content with a button, and copied text goes to the group only when the user opens SendCopy. Received content can reach the clipboard at any time. There is no global shortcut and no automatic paste.
- The app is connected while it is visible, and in the background only while there is work: a transfer, an offer that waits for an answer, or a one-time code. The setting "Stay reachable" keeps a device of a group connected all the time. `ConnectionNeed` decides this, and the foreground service follows it.
- Files from the share menu have a temporary address. They are copied to a private folder before they are sent. Shared text and images also enter the history; other files do not.
- A received file is downloaded to a private folder of its transfer, and is copied to `Downloads/SendCopy` when it is complete. The core writes its hidden partial file next to the destination, and the shared storage is not made for that. The private copy stays until the sender knows that the file arrived.
- Pinned items have no numbers. They stay on top in the order of pinning. Together they are limited to 9 items and 32 MiB, because the history is in memory.
- Names from other devices are limited to 240 bytes and never start with a dot. Android would hide such a file, and a file named `.nomedia` would hide the whole folder from the gallery.
- A transfer that was interrupted because Android ended the app continues by itself if it was started or retried within the last hour. An older one waits for Retry or Discard.

## iOS client

The client is in `native/ios/` (Swift 6, SwiftUI). It needs iOS 17, because the state of the screens uses `Observable`. It has the layers of the Android client, as targets of one Swift package:

| Layer | Content |
|---|---|
| `Domain`, `Session`, `Presentation` | Like the other clients. They have no iOS APIs, so Linux and a Mac can test them without a simulator |
| `Handover` | The inbox between the share extension and the app, and the folder that the user sees in the Files app. No iOS APIs |
| `Sharing` | Reads what another app offers. The share extension uses only this and `Handover` |
| `Platform` | The calls to iOS: Keychain, clipboard, images, notifications, background time, and `Host`, which connects them to the session |
| `Screens` | SwiftUI views. They only show the state of `Presentation` and call its actions |

`native/ios/App/SendCopy.xcodeproj` adds the app itself, the share extension and the tests that need iOS.

- `bash native/ios/test.sh` tests the layers without iOS APIs, with the real core and a live relay. It needs Linux or a Mac, Swift, Rust and Go. With `SENDCOPY_TEST_BACKEND` in the environment, which the script sets, the package uses the library of that computer instead of the XCFramework.
- `native/ios/build-core.sh` builds the Rust core as an XCFramework. Run it on the Mac before you open the project, and after each change of the core.
- `native/ios/simulator-test.sh` builds the app, and tests it on a small and on a large iPhone and on an iPad mini in the simulator, with a live relay on the Mac. `PHONES=small`, `PHONES=large` or `PHONES=tablet` tests only one of them. Each takes about 20 minutes, because each page is checked on the whole. The simulator has no camera, so scanning needs a real iPhone.

To run the app on an iPhone, choose your team for the targets `SendCopy` and `ShareExtension` under "Signing & Capabilities". Both need the same app group. If Apple says that a name is taken, change `SENDCOPY_ID` in `App/Config/Project.xcconfig`.

How the parts work together:

- `Host` is created once, at the start of the app. It opens the session, follows the visibility of the app, ticks, asks for background time and shows the notifications.
- `AppModel` has the state and the actions of all screens. State is computed from the session, so a screen that reads it is drawn again when it changes.
- Content of other apps, of the paste button and of the pickers is copied to a private folder first. That folder is deleted when the content is sent and its text and images are in the saved history, or when the user cancels.
- The share extension transfers nothing. It writes to the inbox in the app group, and the app asks for the device when it becomes active. iOS does not let an extension open its app, so a notification leads there.

What iOS requires:

- **A hidden app is not reachable.** iOS stops it after about 30 seconds, and only push notifications could wake it. They need a server and an Apple developer account. So there is no setting "Stay reachable", and the settings say that SendCopy must be open to receive.
- `Host` uses the short time for open work, and closes the connection before the time ends. The user then reads that the transfer is paused. It continues when the app opens again, if it was started or retried within the last hour.
- From iOS 26 on, `BackgroundTime` asks for a `BGContinuedProcessingTask` while a transfer moves. iOS then lets the transfer finish and shows its progress. The simulator does not support this, so it is not tested yet.
- While a transfer moves, the visible app keeps the screen on, because the lock would hide the app.
- iOS moves the folder of the app with each update. So the history and the transfers save relative paths only.
- The Keychain survives when the user deletes the app, but the data does not. When the folder of the data is missing, `Vault` deletes all secrets and the phone starts as a new device.
- Secrets are `AfterFirstUnlockThisDeviceOnly`: they are not in backups. The encrypted data is excluded from backups too, because it is useless without its key.
- An app sees only "iPhone" as the name of the phone. So the user can choose the name in the settings.
- The app also runs natively on an iPad (`TARGETED_DEVICE_FAMILY = "1,2"`). There the content of a page is at most 704 points wide (`readable()` in `Components.swift`), and the texts say "this device" and not "this phone".
- iOS asks the user before the app reaches the local network. This happens with the first large file. Without the permission, files use the relay.
- The paste button reads the clipboard without a question of iOS. iOS turns it off when there is nothing to paste.
- With "Send Copied Text to My Group" the app also reads new text when it becomes active, because iOS gives the clipboard to no hidden app. iOS asks each time, unless the user sets "Paste from Other Apps" to Allow. Without the setting the app never reads by itself.
- What SendCopy copies has the type `com.sendcopy.copied`, so it is not sent again. Copied words of a group also have `org.nspasteboard.ConcealedType`, and the app refuses to paste such content.
- Received content that arrives while the app is hidden goes to the clipboard when the app opens, unless the user copied something newer.
- Meetings need the visible app. When iOS stops it, the meeting is over, also a request to join. The screen stays on while the user has something to do in one.
- The state of the core is in the folder `core` of the app and not in the app group, because iOS ends a hidden app that holds a file lock in a shared folder. The share extension does not use the core.
- iPhone and iPad can send [verification codes through Shortcuts](#verification-codes-with-shortcuts). The receivers are Macs and Windows PCs.
- The camera needs `NSCameraUsageDescription`. After a refusal the scanner shows a button to the settings.
- iOS stops a hidden app, so text in pictures is read while the app is visible.

### Verification codes with Shortcuts

1. Join the same SendCopy group on the iPhone or iPad and the computer. In **Devices** on the computer, allow verification codes from this device.
2. On the phone, open **Settings → Send Verification Codes**, select each trusted computer and tap **Send a Test Code**. Check the result for each computer and look for the **Test code** label on its screen.
3. In Apple Shortcuts, create a personal automation with the [Message trigger](https://support.apple.com/en-mz/guide/shortcuts/apdd711f9dff/ios). Choose a sender or a phrase such as `kodunuz`, and select **Run Immediately**.
4. Add SendCopy’s **Send Verification Code** action. For **Message**, choose the message content of **Shortcut Input**. Save the automation. Repeat for additional senders or phrases.

The action shares the app's session. It runs `find_code` locally and ignores unrelated messages. Shortcuts supplies text without a verified sender, so the computer shows **Shortcuts** as the source. Only the extracted code goes through `send_code` to selected online computers in the group.

Each computer receives codes in order. Different computers can receive them in parallel. If delivery fails or cannot be confirmed, the action reports the result for each computer. The message and code stay out of the report and history. Pending codes stay in memory and are discarded when the app pauses, the user disconnects or permission is revoked.

Choose **Stop Sending Codes** in SendCopy to stop forwarding. Delete the automation in Shortcuts to stop passing messages to the app.

### Screen rules

- Use the native parts: large titles, grouped lists, sheets and SF Symbols. The blue has two shades, `Accent` for text and `Fill` for buttons.
- Settings, the scanner, the code of the group, a saved device and the question for the device are sheets. Only one is open at a time, and shared content comes first.
- Messages have their own place above the tabs, because one that lies on the page would cover its buttons.
- Text of people and of other devices uses `UserText`, which may end with dots. Every other text must fit completely.
- `ScreenHost` is an app for tests: the real screens with a fake core. `ScreenTests` opens every page of it with the usual and the largest text, in the light and in the dark, and turned. It fails when something is cut off with the largest text, too small to touch, or always covered. With the usual text iOS also reports complete texts, so look at the pictures there. CI keeps the pictures.
- Find elements by accessibility identifier, not by text.
- The app starts with the relay of SendCopy, so a test must choose its own relay first.
- Tests inside the app have a second copy of `Session`, so compare errors by their text and not by their type.

The rules are those of the Android client, with these differences:

- Received files are in the Files app under "On My iPhone", in the folder `SendCopy`. A colon in a name becomes `_`, because the Files app shows it as a slash.
- Notifications have no buttons. iOS may already have closed the connection, so the answer is given in the app. Open requests to join show as a badge on the tab.
- The user can also send photos and videos from the photo library. SendCopy needs no permission for that, and gets the originals.
