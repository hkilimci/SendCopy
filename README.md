# SendCopy

SendCopy shares the clipboard and files between macOS, Windows, Android and iOS. Files go directly over the local network when both devices reach each other, and otherwise through a relay that you can run yourself. Everything is [encrypted end to end](docs/encryption-protocol.md), so the relay cannot read it.

Download the apps for macOS (Apple silicon, macOS 13 or later) and Android (Android 10 or later) from [Releases](https://github.com/hkilimci/SendCopy/releases/latest). Get the app for Windows (Windows 10 or later) from the [Microsoft Store](https://apps.microsoft.com/detail/9NVVDQKZT8ZD). Get the app for iPhone and iPad from the [App Store](https://apps.apple.com/app/id6853134266).

**Upgrading to 2.0.0** — Finish pending transfers first. Update the relay and every device, then pair your devices again. Version 1 and version 2 cannot share a group.

## Screenshots

### Mac

<p>
  <img src="screenshots/apple/macos/en-US/01_History.png" alt="Clipboard history on a Mac" width="49%">
  <img src="screenshots/apple/macos/en-US/02_Devices.png" alt="Devices and pairing on a Mac" width="49%">
</p>

### iPhone

Use [Shortcuts to send verification codes](docs/native-apps.md#verification-codes-with-shortcuts) from Messages to a Mac or Windows PC in your group.

<p>
  <img src="screenshots/apple/en-US/iPhone%2017%20Pro%20Max-01_History.png" alt="Clipboard history on an iPhone" width="32%">
  <img src="screenshots/apple/en-US/iPhone%2017%20Pro%20Max-02_Devices.png" alt="Devices on an iPhone" width="32%">
  <img src="screenshots/apple/en-US/iPhone%2017%20Pro%20Max-03_Transfers.png" alt="Transfers on an iPhone" width="32%">
</p>

## Architecture

- `backend/`: Go Socket.IO relay, SQLite, authenticated device identity and pairing.
- `rust-core/`: shared Rust client for connection, encryption, groups, clipboard messages, saved devices and file transfers. A transfer continues after an interruption, directly or over the relay.
- `rust-core/native/`: C ABI 4, Swift, Kotlin/JNI and .NET bindings for native apps.
- `native/macos/`: menu bar app and clipboard manager (Swift, AppKit and SwiftUI).
- `native/windows/`: Windows app (C#, WinUI 3). It is not signed yet.
- `native/android/`: Android app (Kotlin, Jetpack Compose).
- `native/ios/`: app for iPhone and iPad (Swift, SwiftUI).
- `native/mcp/`: MCP server bundled with the Windows apps and the standalone Mac app that lets AI agents send text and files to your devices (Rust). See [its README](native/mcp/README.md).
- `native/monitor/`: macOS app for the operator of a relay. It shows groups, devices and transfers. See [Monitor](docs/native-apps.md#monitor).
- `landing/`: the privacy policy, and a redirect to the website at [sendcopy.cc](https://sendcopy.cc/).
- [`docs/encryption-protocol.md`](docs/encryption-protocol.md): how devices get to know each other and how everything between them is encrypted.
- [`docs/transfer-protocol.md`](docs/transfer-protocol.md): the file protocol.
- [`docs/native-apps.md`](docs/native-apps.md): how the apps use the core, and how to build and test each of them.
- [`THREAT-MODEL.md`](THREAT-MODEL.md): what SendCopy protects, and against whom.

## Build an app

| App | Command | Needs |
|---|---|---|
| macOS | `bash native/macos/build.sh` | macOS 13, Xcode command-line tools, Rust |
| Windows | `pwsh native/windows/build.ps1` | Windows, .NET 10, Rust |
| Android | `native/android/build.sh` | JDK 17, Gradle, Android SDK with NDK, Rust |
| iOS | `native/ios/build-core.sh`, then open `native/ios/App/SendCopy.xcodeproj` | Mac with Xcode, Rust |

[Native apps](docs/native-apps.md) has the details.

## Send files from the desktop

Open SendCopy once, then right-click the files and select **SendCopy**. On macOS, look under **Services** in Finder. On Windows 11, look under **Show more options** in File Explorer. Choose a device in SendCopy to start the transfer. Before deleting the portable Windows app, run `SendCopy.exe --remove-explorer-menu` to remove its menu entry, and turn off **Start at sign-in** in its settings.

## Development

Run the relay with Go (see [backend README](backend/README.md)), then build the core:

```sh
cd rust-core
cargo test --locked --all-targets
cargo build --locked --lib --bin sendcopy-peer
```

Set `SENDCOPY_TEST_BACKEND` to an absolute path to the compiled Go relay for live integration tests. CI is started by hand (Actions > Run workflow). It builds and tests the Rust core and native bridge on macOS, Windows and Linux; Android JNI and Swift bridge smoke tests are not full platform application builds.

The `sendcopy-peer` CLI is a development harness. Native hosts must manage platform clipboard formats, secure identity storage, persistent transfer jobs, file access, background lifecycle and UI; all backend protocol logic belongs in Rust.

## Protocol

V2 is the only file protocol. A transfer keeps its ID, moves in chunks of 256 KiB, needs the yes of the receiver, and ends only after the SHA-256 of the whole file is correct. Groups, saved devices and one-time codes each have their own authorization. Everything is encrypted on the sending device. See the [protocol specification](docs/transfer-protocol.md).

## License

Copyright (C) 2025-2026 Hasan Harun Kilimci

SendCopy is free software. You can use, change and share it under the terms of version 3 of the [GNU Affero General Public License](LICENSE). It comes without any warranty. If you change SendCopy and share it, or let others use your changed relay over a network, you must offer them the source code of your version under the same license.

### Additional permission under section 7 of the GNU AGPL version 3

The apps for Android and Windows need libraries of Google and Microsoft that are not open source. This permission lets everybody build and share these apps:

> If you link or combine this Program, or any covered work, with Google ML Kit, Google Play services, the Windows App SDK, the Windows SDK or the Microsoft Visual C++ runtime, containing parts covered by the terms of those libraries, the copyright holder of this Program grants you additional permission to convey the resulting work. The Corresponding Source for the resulting work does not need to include the source code of those libraries.

The license stays the same for everything else.

### Other projects

Parts of other projects keep their own licenses, see [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
