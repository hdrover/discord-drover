# Discord Drover (Proxy Settings for Discord)

Discord Drover is a program that forces the Discord application for Windows to use a specified proxy server (HTTP or SOCKS5) for TCP connections (chat, updates). This may be necessary because the original Discord application lacks proxy settings, and the global system proxy is also not used.

Additionally, the program slightly modifies Discord's outgoing UDP traffic, which helps bypass some local restrictions on voice chats.

The program works locally at the specific process level (without drivers) and does not affect the operating system globally. This approach serves as an alternative to using a global VPN (such as TUN interfaces and others).

## Installation

The latest version of the program can be downloaded from the [latest release page](https://github.com/hdrover/discord-drover/releases/latest).

### Automatic Installation

For an easier setup, use the included installer `drover.exe`. Run the program and fill in the proxy settings, then click **Install** to automatically place the necessary files in the correct folder.

In regions like the UAE, where Discord works but voice chat is blocked, you can use **Direct mode** to bypass voice chat restrictions without a proxy.

To uninstall the program and remove all associated files, run `drover.exe` again and click **Uninstall**.

### Manual Installation

If you prefer manual installation, copy the `version.dll` and `drover.ini` files into the folder containing the `Discord.exe` file (not `Update.exe`). The proxy is specified in the `drover.ini` file under the `proxy` parameter.

### Discord Phoenix (native client)

The new native Discord client installs into versioned `phoenix-2.0.*` folders next to the old `app-1.0.*` ones, for example `%LOCALAPPDATA%\Discord\phoenix-2.0.101321\`. The installer finds these folders automatically. For a manual install, copy the files into the `phoenix-2.0.*` folder that contains `Discord.exe`. Do not use the `%LOCALAPPDATA%\Discord\phoenix\` folder: it only holds Phoenix's data, and the DLL is never loaded from there.

Phoenix runs its voice engine (`discord_media_core.dll`) inside `Discord.exe` and sends voice UDP with `sendto` and `WSASendMsg` rather than `WSASendTo`. Drover hooks all three. If Phoenix starts the engine as a separate `discord_media.exe` process instead, Drover loads itself into that process as well.

**Important:** Phoenix's `Discord.exe` is built with the PE `DependentLoadFlags` bit `LOAD_LIBRARY_SEARCH_SYSTEM32` (`0x0800`) set, which forces `version.dll` to load only from `System32`, so a proxy DLL next to `Discord.exe` is ignored. The installer clears that one bit automatically on **Install** (keeping a `Discord.exe.drover-bak` backup) and restores it on **Uninstall**. If you install manually, you must clear it yourself, or the DLL will never load.

> A Discord update replaces `Discord.exe` and reverts this patch. After an update, run the installer again.

### Example `drover.ini` Configuration:

```ini
[drover]
; Proxy can use http or socks5 protocols
proxy = http://127.0.0.1:1080
```

- **proxy**: Defines the main proxy server to use for Discord (HTTP or SOCKS5). If left empty, no proxy will be used, but UDP manipulation will still occur to bypass voice chat restrictions (same as Direct mode in the installer).

## Features

- Forces Discord to use a specified proxy for TCP connections.
- Slight interference with UDP traffic for bypassing voice chat restrictions. In Direct mode, no proxy is used, only UDP manipulation is performed.
- Supports HTTP proxies with authentication (login and password).
- No drivers or system-level modifications are required.
- Works locally at the process level, offering an alternative to global VPN solutions.
- Supports Discord Canary and PTB versions in addition to the main version.

## Optional `drover-packet.bin`

If a `drover-packet.bin` file is present, its contents are sent at the start of each new outgoing UDP connection, before the built-in UDP manipulation. This can help bypass voice chat restrictions on networks where the built-in manipulation alone is not enough.

The file is re-read before every new connection, so its contents can be edited or replaced while Discord is running. There is no need to restart Discord to try a different packet; starting a new voice connection is enough.

The file is optional. The built-in UDP manipulation is always performed. `drover-packet.bin` only adds an extra payload before it.
