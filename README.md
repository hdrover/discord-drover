# Discord Drover (Proxy Settings for Discord)

Discord Drover is a program that forces the Discord application for Windows to use a specified HTTP or SOCKS5 proxy, with optional UDP proxying for voice, video, and screen sharing. This may be necessary because the original Discord application lacks proxy settings, and the global system proxy is also not used.

Additionally, the program slightly modifies Discord's direct outgoing UDP traffic, which helps bypass some local restrictions on voice chats.

The program works locally at the specific process level (without drivers) and does not affect the operating system globally. This approach serves as an alternative to using a global VPN (such as TUN interfaces and others).

## Installation

The latest version of the program can be downloaded from the [latest release page](https://github.com/hdrover/discord-drover/releases/latest).

### Automatic Installation

For an easier setup, use the included installer `drover.exe`. Run the program and fill in the proxy settings, then click **Install** to automatically place the necessary files in the correct folder.

In regions like the UAE, where Discord works but voice chat is blocked, you can use **Direct mode** to bypass voice chat restrictions without a proxy.

To uninstall the program and remove all associated files, run `drover.exe` again and click **Uninstall**.

### Manual Installation

If you prefer manual installation:

1. Exit Discord completely.
2. Open `%LOCALAPPDATA%\Discord\`.
3. Rename `Discord.exe` to `Discord_orig.exe`.
4. Copy `version.dll`, `drover.ini`, and `drover-launcher.bin` into this folder.
5. Make a copy of `drover-launcher.bin` in the same folder and rename it to `Discord.exe` (keep `drover-launcher.bin` as a backup for updates).
6. If there are `app-*` subfolders, copy `version.dll` into each of them as well.

Proxy settings are configured in the `drover.ini` file.

### Example `drover.ini` Configuration:

```ini
[drover]
; Proxy can use http or socks5 protocols
proxy = http://127.0.0.1:1080
; Set to 1 to send voice and video through the proxy too (needs socks5 with UDP support)
proxy-udp = 0
```

- **proxy**: Defines the main proxy server to use for Discord (HTTP or SOCKS5). If left empty, no proxy will be used, but UDP manipulation will still occur to bypass voice chat restrictions (same as Direct mode in the installer).
- **proxy-udp**: Set to `1` to route voice, video, and screen sharing (UDP) through the proxy as well. Requires a `socks5://` proxy without authentication that supports `UDP ASSOCIATE`. When enabled, voice and video are never sent directly, so calls will not connect if the proxy is unreachable or lacks UDP support.

## Features

- Supports both native **Discord Phoenix** (`phoenix-*`) and classic Electron (`app-*`) clients, as well as the new Discord updater.
- Forces Discord to use a specified proxy for TCP connections.
- Optionally routes voice, video, and screen sharing (UDP) through a SOCKS5 proxy.
- Slight interference with direct UDP traffic for bypassing voice chat restrictions. In Direct mode, no proxy is used, only UDP manipulation is performed.
- Supports HTTP proxies with authentication (login and password).
- No drivers or system-level modifications are required.
- Works locally at the process level, offering an alternative to global VPN solutions.
- Supports Discord Canary and PTB versions in addition to the main version.

## Optional `drover-packet.bin`

If a `drover-packet.bin` file is present, its contents are sent at the start of each new outgoing UDP connection, before the built-in UDP manipulation. This can help bypass voice chat restrictions on networks where the built-in manipulation alone is not enough.

The file is re-read before every new connection, so its contents can be edited or replaced while Discord is running. There is no need to restart Discord to try a different packet; starting a new voice connection is enough.

The file is optional. For direct UDP traffic, the built-in manipulation is always performed, and `drover-packet.bin` only adds an extra payload before it.
