# Tests of the UDP proxy mode

They check `proxy-udp` (`UdpProxy.pas`, `Socks5.pas` and its part of `drover.dpr`) on this computer, without Discord and without the internet. They do not replace a real call with voice, video and Go Live.

| File | What it is |
| --- | --- |
| `udptest.dpr` | Installs the hooks on itself and drives `TUdpProxy`, one scenario per run. `TTestUdpProxy` in it reads the state of the class. |
| `dllhost.dpr` | Loads a built `version.dll` with a `drover.ini` beside it and makes one check per run: what `drover.dpr` hooks and what it makes of the file. |
| `socks5_test_server.py` | A SOCKS5 server with a UDP echo service; its options produce the awkward cases. |
| `build.ps1` | Builds the two programs and `Win64\dll\version.dll`. |
| `run-regression.sh` | Runs everything, one line per check. |

## Running

Python 3 and Delphi are needed (Studio 37.0; set `BDS` to use another one).

```powershell
powershell -ExecutionPolicy Bypass -File tests\build.ps1
```

```bash
bash tests/run-regression.sh                                   # everything
bash tests/run-regression.sh basic dll                         # only these
DROVER_DLL=dist/version.dll bash tests/run-regression.sh dll   # the checks of the DLL, on the release one
```

The exit code is 0 when everything passed. What the server saw is in `tests/logs/`. Runs with different `PORT` and `ECHO_PORT` can go at the same time, if they have no scenario in common.

The checks of direct and refused datagrams need a default route, because without one Windows refuses them by itself; the same goes for IPv6. Without a route they are skipped, and the run does not count as passed unless `ALLOW_SKIPS=1`.

## Scenarios

| Scenario | What it checks |
| --- | --- |
| `basic` | Wrapping and unwrapping with `sendto`/`recvfrom` and `WSASendTo`/`WSARecvFrom`: sizes, truncation, peeking, source addresses. |
| `bndzero`, `bndv6any`, `atyp4` | The same with other forms of the relay address. |
| `hostname` | A proxy given by name. |
| `rules`, `direct` | Which destinations stay direct; a closed port at one of them does not end the association. |
| `connected` | A `connect()`-ed socket is left alone. |
| `ipv6` | IPv6 is refused, local IPv6 is not. |
| `overlapped` | Electron's voice: `WSASendTo` with an `OVERLAPPED`. |
| `pending` | Overlapped sends that Windows completes later. |
| `msg` | `WSASendMsg` and `WSARecvMsg`, exported and looked up with `WSAIoctl`. |
| `golive` | Phoenix's screen sharing: one `WSASendMsg` cut into 33 datagrams, on handles that are replaced meanwhile. |
| `regions` | Phoenix's region test: a datagram to each of 25 addresses at once through a slow proxy, none lost. |
| `dup`, `dupslow` | Duplicated sockets share one association, also when the first handle is closed early. |
| `slowassoc` | One handshake at a time for a socket. |
| `churn` | Sockets opened and closed quickly, with reused handles. |
| `badframes` | A datagram from the relay with an unreadable header never reaches the application. |
| `killctrl`, `idlerecover` | A new association after the control connection was lost. |
| `relaydeath` | The same after the relay's port was closed. |
| `ctrlflap` | A proxy that drops every association is not asked more often than every 3 s. |
| `down`, `stall`, `silent` | The proxy is down, or accepts the connection and never answers: datagrams are refused, and only the first send waits, for 4 s at most. |
| `refused` | The same with a proxy that answers UDP ASSOCIATE with a refusal, as an Xray inbound without `"udp": true` does. |
| `recover` | The proxy comes up later. |
| `closereuse` | A socket closed during its handshake does not pass its association to the next one with the same handle. |
| `dll` | The DLL: every way to turn the mode on and off, a proxy that cannot be used, a real installation's folders, helper processes, TCP through the proxy, the direct mode's manipulation, and the end of the process. |
