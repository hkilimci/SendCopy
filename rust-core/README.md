# SendCopy shared Rust core

The single client implementation for Go backend communication: direct WebSocket Socket.IO with automatic reconnection, Ed25519 authentication, pairing, text clipboard, known devices, one-time codes and V2 file transfer, directly or over the relay.

## Build/test

```sh
cargo test --locked --all-targets
cargo build --locked --lib --bin sendcopy-peer
```

Use `SENDCOPY_TEST_BACKEND` for live Go integration tests. Native bridge and platform development details: [native apps](../docs/native-apps.md); wire contract: [V2 protocol](../docs/transfer-protocol.md).

The host uses C ABI version 3. Commands block and may overlap on one engine; call them off the UI thread. The core reconnects by itself, and events are hints. Responses are `{"ok":true,"value":...}` or `{"ok":false,"error":{"code":...,"message":...,"reason":...}}`. Release returned strings with `sc_string_free`.

`send_resumable_file` and `receive_resumable_file` take a UUID that the host saved before the call. Repeating a command with the same UUID continues or confirms the transfer. The [host contract](../docs/native-apps.md#host-contract) lists commands, events and error handling.

The apps are in the folder `native/` of the repository. They use this crate through the C ABI and the bridges in `rust-core/native/`.
