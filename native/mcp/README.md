# SendCopy for AI agents

`sendcopy-mcp` is the MCP server inside the SendCopy app for the Mac. With it, Claude and other AI agents can send text and files to your devices: "send this to my phone".

It has no connection to the relay and no key. It asks the running app, and the app sends. The Mac App Store version does not have it yet, and neither has Windows.

## Set up

1. Open Settings in SendCopy, go to "AI agents", and turn on "Let AI agents send to my devices".
2. Add the folders that agents may send files from. Without one they can send only text.
3. Choose "Connect" next to Claude, quit Claude, and open it again. For Claude Code and Codex, choose "Copy command" and run the command once in Terminal.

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

The app listens on `~/Library/Application Support/SendCopyNative/agents.sock` while the setting is on. Only the same user of the Mac can connect. Each question is one line of JSON on a connection of its own, and the answer is one line: `{"ok":true,"value":...}` or `{"ok":false,"message":"..."}`.

| Question | Answer |
|---|---|
| `{"op":"devices"}` | `[{id, name, platform, online}]` |
| `{"op":"send_text","text","device"?}` | `null`. Without `device` it goes to the whole group |
| `{"op":"create_code","text"}` | `{code, seconds}` |
| `{"op":"send_file","path","device"}` | A transfer. The app checks the folder |
| `{"op":"transfer","id"}` | `{id, title, device, state, percent, note}`. `state` is `running`, `done`, `stopped`, `failed` or `cancelled` |

## Build and test

`bash native/macos/build.sh` puts the program into `SendCopy.app/Contents/Helpers`. `bash native/macos/test.sh` tests it alone and together with the app's side.
