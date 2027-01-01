# Microsoft Store package

The Store package is an unsigned, x64, full-trust MSIX. Microsoft signs it during Store processing. The existing portable build and Inno Setup installer remain available.

## Build

Reserve SendCopy in Microsoft Partner Center. Under the app's product identity, copy the package identity name, publisher ID (`CN=...`), and publisher display name. They must match the reserved app exactly.

Run **Windows Store package** in GitHub Actions with those values and a four-part version such as `2.0.0.0`. Download `SendCopy-Store-x64` from the completed run. The version must increase for subsequent submissions; the fourth component must be zero.

On Windows, with PowerShell 7.4+, .NET 10 SDK, Rust MSVC tools and Windows SDK installed, the equivalent command is

```powershell
native/windows/build-store.ps1 -Identity 'PARTNER_CENTER_IDENTITY' -Publisher 'CN=PARTNER_CENTER_PUBLISHER' -PublisherDisplayName 'PARTNER_CENTER_DISPLAY_NAME' -Version '2.0.0.0'
```

The output is `native/windows/build/store/SendCopy_2.0.0.0_x64.msix`. The unsigned package cannot be installed directly on an ordinary Windows machine. Use a trusted test signature with a matching publisher for local installation, or install through a Store flight.

## What the package does differently

Windows keeps the registry writes of a package to itself. So the package lists a startup task for the switch **Start at sign-in**, and it does not add SendCopy to the right-click menu of File Explorer. The portable app and the installer still do both with registry entries.

## Tests

The installed package test also runs the bundled [MCP server](../../mcp/README.md) through the `sendcopy-mcp.exe` app execution alias. It checks that the server reaches SendCopy only while **Settings > AI agents** is on.

The workflow signs a copy of the package with a certificate that only the test machine trusts. It installs this copy, opens it, switches the start at sign-in on and off, and removes the package. Not covered: a real sign-in to Windows with the switch on, and an upgrade from an earlier version. Check these on a PC, for example with a Store flight.

The job `pictures` takes the pictures for the Store page. Download `store-listing` into `screenshots/windows/en-US/` and run `swift app-store-screenshots/render.swift windows` to add the texts around them.

## Submission

Submit the MSIX in Partner Center. The texts for the Store page, the reason for `runFullTrust` and the notes for certification are in [listing.md](listing.md). An upload alone does not submit the package or publish it.
