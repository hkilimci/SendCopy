# Mac App Store

Generate the project with `xcodegen generate --spec native/macos/store/project.yml` from the repository root. The build phase requires Rust and Cargo.

The store build copies clipboard items without posting keyboard events to other apps. Users press Command-V in the destination app. The direct distribution build retains its existing paste behavior.

Select the Apple Developer team in Signing & Capabilities before archiving. The bundle ID is `com.azrapps.sendcopy`. The iOS app uses the same ID. Build and upload through ASCelerate after creating the App Store Connect record and configuring distribution signing.

The current build uses the host architecture. A universal build requires compiling the Rust static library for both architectures and combining them with `lipo`.
