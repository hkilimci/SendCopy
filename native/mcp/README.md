# SendCopy for AI agents

`sendcopy-mcp` ships with the Windows installer, the Microsoft Store package and the standalone macOS app. Claude, Codex and other AI agents can send text and files to your devices. For example, ask your agent to send a report to your phone.

The running app handles encryption, the relay connection and transfers. The MCP server talks only to the local app. The Mac App Store build omits the server.

## Set up

1. Open Settings in SendCopy, go to "AI agents", and turn on "Let AI agents send to my devices".
2. Add the folders that agents may send files from. Without one they can send only text.
3. For Claude Code or Codex, select **Copy command**, choose the agent and run the command once in PowerShell on Windows or Terminal on macOS.
4. For Claude Desktop, choose **Connect** in SendCopy. In the Microsoft Store version, choose **Copy Claude Desktop config** and merge the `sendcopy` entry into `mcpServers` in Claude Desktop's configuration. Quit and reopen Claude Desktop.

The Microsoft Store version uses the alias `%LOCALAPPDATA%\Microsoft\WindowsApps\sendcopy-mcp.exe`. If Windows cannot find it, turn on `sendcopy-mcp.exe` under **App execution aliases** in Windows Settings.

SendCopy has to be open while an agent sends.

## Tools

| Tool | What it does |
|---|---|
| `list_devices` | Lists the other devices of your group and whether they are online |
| `send_text` | Sends a text to one device, or to all that are online |
| `create_one_time_code` | Makes a six-digit code for a text. It also works for people without a group |
| `send_file` | Sends a file from an allowed folder to a device that is online |
| `transfer_status` | Tells how far a long file transfer is |

Files of an agent are normal transfers: they are under Transfers in the app and count for the monthly quota of your group when they go over the relay. An agent cannot read your clipboard, your history or the words of your group.

## How it works

While the setting is on, the app accepts local requests from the same user. On macOS it listens on `~/Library/Application Support/SendCopyNative/agents.sock`. On Windows it creates a named pipe and writes its random identifier to `%LOCALAPPDATA%\SendCopy\agents.pipe`. If you use a custom `SENDCOPY_DATA` folder, start the Windows app and helper with the same setting.

Each connection carries one JSON request line and one reply line, either `{"ok":true,"value":...}` or `{"ok":false,"message":"..."}`.

| Question | Answer |
|---|---|
| `{"op":"devices"}` | `[{id, name, platform, online}]` |
| `{"op":"send_text","text","device"?}` | `{sent, problems}` with device names and delivery messages. Without `device` it goes to the whole group |
| `{"op":"create_code","text"}` | `{code, seconds}` |
| `{"op":"send_file","path","device"}` | A transfer. The app checks the folder |
| `{"op":"transfer","id"}` | `{id, title, device, state, percent, note}`. `state` is `running`, `done`, `stopped`, `failed` or `cancelled` |

## Build and test

`bash native/macos/build.sh` puts the program into `SendCopy.app/Contents/Helpers`. `bash native/macos/test.sh` tests it alone and together with the app's side.

`pwsh native/windows/build.ps1` puts `sendcopy-mcp.exe` beside `SendCopy.exe`. To run the Windows pipe test, set `SENDCOPY_MCP` to the full path of that helper and follow the [Windows test instructions](../../docs/native-apps.md#windows-client).
