# Discord Drover (Proxy Settings for Discord)

Discord Drover is a program that forces the Discord application for Windows to use a specified proxy server (HTTP or SOCKS5) for TCP connections (chat, updates). This may be necessary because the original Discord application lacks proxy settings, and the global system proxy is also not used.

For voice, Drover can relay Discord's IPv4 UDP traffic through a local SOCKS5 server. You can also leave UDP to a VPN or keep the original discovery workaround.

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

The proxy is specified in the `drover.ini` file under the `proxy` parameter.

### Example `drover.ini` Configuration:

```ini
[drover]
; Proxy can use http or socks5 protocols
proxy = http://127.0.0.1:1080
```

- **proxy**: Defines the main proxy server to use for Discord (HTTP or SOCKS5). If left empty, no proxy will be used, but UDP manipulation will still occur to bypass voice chat restrictions (same as Direct mode in the installer).

## Features

- Supports both native **Discord Phoenix** (`phoenix-*`) and classic Electron (`app-*`) clients, as well as the new Discord updater.
- Forces Discord to use a specified proxy for TCP connections.
- Slight interference with UDP traffic for bypassing voice chat restrictions. In Direct mode, no proxy is used, only UDP manipulation is performed.
- Supports HTTP proxies with authentication (login and password).
- No drivers or system-level modifications are required.
- Works locally at the process level, offering an alternative to global VPN solutions.
- Supports Discord Canary and PTB versions in addition to the main version.

## Proxying voice

HTTP CONNECT alone cannot carry the voice datagrams. If your local proxy has a mixed port, use HTTP for chat and SOCKS5 for voice on that port. For separate listeners, set the respective ports. Edit the root `drover.ini` and fully quit and restart Discord.

```ini
[drover]
proxy = http://127.0.0.1:1080
voice = socks5://127.0.0.1:1080
```

The voice listener must accept unauthenticated SOCKS5 UDP ASSOCIATE on 127.0.0.1 and return an IPv4 loopback or wildcard relay address. The outbound server must also carry UDP. Use this mode with TUN disabled for the first test. An invalid voice address blocks discovery.

Drover recognizes the 74-byte Discord discovery request and routes subsequent packets on that socket to the same IPv4 destination through the association. It retries the association after a control disconnect. Other UDP traffic is outside this feature. Asynchronous receive completions may expose the loopback sender to the client. Native IPv6 voice endpoints are unsupported.

Omit `voice` or set it to `legacy` to retain direct UDP with the original packet workaround. This is the default even when `proxy` uses SOCKS5.

## Optional `drover-packet.bin`

In legacy mode, if a `drover-packet.bin` file is present, its contents are sent at the start of each new outgoing UDP connection, before the built-in UDP manipulation. This can help bypass voice chat restrictions on networks where the built-in manipulation alone is not enough.

The file is re-read before every new connection, so its contents can be edited or replaced while Discord is running. There is no need to restart Discord to try a different packet; starting a new voice connection is enough.

The file is optional. Legacy mode always performs the built-in UDP manipulation. `drover-packet.bin` only adds an extra payload before it.

## VPN tunnel mode

If your VPN already routes UDP, set `voice = system` under `[drover]` in the root `drover.ini` and restart Discord. This leaves UDP to Windows and skips the extra discovery packets and delay, including `drover-packet.bin`. It also allows direct UDP if the VPN is off. Keep the existing `proxy` line for chat.

## Building the DLL

With Free Pascal 3.2.2 and its Win64 cross compiler installed, run `.\build-dll.ps1` from PowerShell. The output is `Win64\version.dll`. The Delphi installer and launcher are separate projects.

Run `python tests/voice.py` with 64-bit Python on Windows for a local SOCKS5 test including fragmentation rejection and a control disconnect. Pass a local mixed port as an argument to run a 16-second loopback echo test through that proxy instead. Neither test launches the installed Discord client.
