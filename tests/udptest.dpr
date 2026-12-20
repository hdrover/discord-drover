program udptest;

// End-to-end harness: installs drover's Winsock hooks that the UDP proxy mode needs on itself and
// drives TUdpProxy against a local SOCKS5 server with a UDP echo service (socks5_test_server.py).
// How drover.dpr installs its hooks and reads drover.ini is checked on the real DLL (dllhost.dpr).
//
// Usage: udptest <scenario> <proxyHost> <proxyPort> <echoPort>
// The scenarios are listed at the end of this file and in run-regression.sh.

{$APPTYPE CONSOLE}

uses
  System.SysUtils,
  System.StrUtils,
  System.Math,
  System.SyncObjs,
  Winapi.Windows,
  Winapi.Winsock2,
  DDetours,
  ProxyTranslator,
  Socks5,
  UdpProxy;

const
  AI_NUMERICHOST = 4; // not declared by the RTL

type
  // The proxy with its state readable, and with local destinations proxied, so that a scenario can
  // use a local echo service.
  TTestUdpProxy = class(TUdpProxy)
  protected
    function IsDirectDestination(const dst: TSockAddrIn): boolean; override;
    function StateOf(sock: TSocket): TUdpProxyEntry;
  public
    proxyLocalDestinations: boolean;
    function IsAssociated(sock: TSocket): boolean;
    function IsAssociating(sock: TSocket): boolean; // its first sender is in the handshake
    function Serial(sock: TSocket): cardinal; // differs for every association, 0 without one
    function ControlSocket(sock: TSocket): TSocket;
    function Relay(sock: TSocket): TSockAddrIn;
    function EntryCount: integer;
    function HandleCount: integer;
    function PendingDuplicateCount: integer;
    function SendHeaderCount: integer;
  end;

function TTestUdpProxy.IsDirectDestination(const dst: TSockAddrIn): boolean;
begin
  if proxyLocalDestinations then
    result := (dst.sin_addr.S_un_b.s_b1 and $F0) = $E0 // multicast
  else
    result := inherited;
end;

function TTestUdpProxy.StateOf(sock: TSocket): TUdpProxyEntry;
var
  id: cardinal;
begin
  result := Default (TUdpProxyEntry);
  result.ctrlSock := INVALID_SOCKET;
  cs.Enter;
  try
    if handleIds.TryGetValue(sock, id) then
      result := entries[id];
  finally
    cs.Leave;
  end;
end;

function TTestUdpProxy.IsAssociated(sock: TSocket): boolean;
begin
  result := StateOf(sock).ctrlSock <> INVALID_SOCKET;
end;

function TTestUdpProxy.IsAssociating(sock: TSocket): boolean;
var
  state: TUdpProxyEntry;
begin
  state := StateOf(sock);
  result := state.requested and not state.tried;
end;

function TTestUdpProxy.Serial(sock: TSocket): cardinal;
var
  state: TUdpProxyEntry;
begin
  state := StateOf(sock);
  if state.ctrlSock = INVALID_SOCKET then
    exit(0);
  result := (state.id shl 24) or (cardinal(state.associatedTick) and $FFFFFF);
end;

function TTestUdpProxy.ControlSocket(sock: TSocket): TSocket;
begin
  result := StateOf(sock).ctrlSock;
end;

function TTestUdpProxy.Relay(sock: TSocket): TSockAddrIn;
begin
  result := StateOf(sock).Relay;
end;

function TTestUdpProxy.EntryCount: integer;
begin
  result := entries.Count;
end;

function TTestUdpProxy.HandleCount: integer;
begin
  result := handleIds.Count;
end;

function TTestUdpProxy.PendingDuplicateCount: integer;
begin
  result := pendingDups.Count;
end;

function TTestUdpProxy.SendHeaderCount: integer;
begin
  result := sendHeaders.Count;
end;

var
  RealSocket: function(af, type_, protocol: integer): TSocket; stdcall;
  RealWSASocketW: function(af, type_, protocol: integer; lpProtocolInfo: LPWSAPROTOCOL_INFOW; g: GROUP; dwFlags: DWORD)
    : TSocket; stdcall;
  RealWSADuplicateSocketW: function(s: TSocket; dwProcessId: DWORD; var lpProtocolInfo: WSAPROTOCOL_INFOW)
    : integer; stdcall;
  RealWSASendTo: function(s: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: PDWORD;
    dwFlags: DWORD; const lpTo: TSockAddr; iTolen: integer; lpOverlapped: LPWSAOVERLAPPED;
    lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
  RealSendTo: function(s: TSocket; buf: pointer; len, flags: integer; toaddr: PSockAddr; tolen: integer)
    : integer; stdcall;
  RealRecvFrom: TRecvFromFunc;
  RealWSARecvFrom: TWSARecvFromFunc;
  RealCloseSocket: TCloseSocketFunc;
  RealWSASendMsg: function(s: TSocket; lpMsg: LPWSAMSG; dwFlags: DWORD; lpNumberOfBytesSent: PDWORD;
    lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
  RealWSAIoctl: TWSAIoctlFunc;
  RealWSARecvMsg: TWSARecvMsgFunc;
  UdpProxy: TTestUdpProxy;
  realSendToCalls: integer = 0; // how often the real sendto was reached (pass-through proof)
  realSendMsgCalls: integer = 0; // how often the real WSASendMsg was reached (pass-through proof)
  failures: integer = 0;
  echoAddr: TSockAddrIn;

function MySocket(af, type_, protocol: integer): TSocket; stdcall;
begin
  result := RealSocket(af, type_, protocol);
  if UdpProxy <> nil then
    UdpProxy.OnSocketCreated(result);
end;

function MyWSASocketW(af, type_, protocol: integer; lpProtocolInfo: LPWSAPROTOCOL_INFOW; g: GROUP; dwFlags: DWORD)
  : TSocket; stdcall;
begin
  result := RealWSASocketW(af, type_, protocol, lpProtocolInfo, g, dwFlags);
  if UdpProxy <> nil then
    UdpProxy.OnSocketCreated(result, lpProtocolInfo);
end;

function MyWSADuplicateSocketW(s: TSocket; dwProcessId: DWORD; var lpProtocolInfo: WSAPROTOCOL_INFOW): integer; stdcall;
begin
  result := RealWSADuplicateSocketW(s, dwProcessId, lpProtocolInfo);
  if (result = 0) and (UdpProxy <> nil) then
    UdpProxy.OnSocketDuplicated(s, dwProcessId, lpProtocolInfo);
end;

function MyWSASendTo(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: PDWORD;
  dwFlags: DWORD; const lpTo: TSockAddr; iTolen: integer; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
begin
  if (UdpProxy <> nil) and UdpProxy.HandleWSASendTo(sock, lpBuffers, dwBufferCount, lpNumberOfBytesSent, dwFlags, @lpTo,
    iTolen, lpOverlapped, lpCompletionRoutine, result) then
    exit;
  result := RealWSASendTo(sock, lpBuffers, dwBufferCount, lpNumberOfBytesSent, dwFlags, lpTo, iTolen, lpOverlapped,
    lpCompletionRoutine);
end;

function MyCloseSocket(s: TSocket): integer; stdcall;
begin
  if UdpProxy <> nil then
    UdpProxy.OnCloseSocket(s);
  result := RealCloseSocket(s);
end;

function MySendTo(s: TSocket; buf: pointer; len, flags: integer; toaddr: PSockAddr; tolen: integer): integer; stdcall;
begin
  if (UdpProxy <> nil) and UdpProxy.HandleSendTo(s, buf, len, flags, toaddr, tolen, result) then
    exit;
  Inc(realSendToCalls);
  result := RealSendTo(s, buf, len, flags, toaddr, tolen);
end;

function MyRecvFrom(s: TSocket; buf: pointer; len, flags: integer; from: PSockAddr; fromlen: PInteger)
  : integer; stdcall;
begin
  if (UdpProxy <> nil) and UdpProxy.HandleRecvFrom(s, buf, len, flags, from, fromlen, result) then
    exit;
  result := RealRecvFrom(s, buf, len, flags, from, fromlen);
end;

function MyWSARecvFrom(s: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesRecvd: PDWORD;
  lpFlags: PDWORD; lpFrom: PSockAddr; lpFromlen: PInteger; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
begin
  if (UdpProxy <> nil) and UdpProxy.HandleWSARecvFrom(s, lpBuffers, dwBufferCount, lpNumberOfBytesRecvd, lpFlags,
    lpFrom, lpFromlen, lpOverlapped, result) then
    exit;
  result := RealWSARecvFrom(s, lpBuffers, dwBufferCount, lpNumberOfBytesRecvd, lpFlags, lpFrom, lpFromlen, lpOverlapped,
    lpCompletionRoutine);
end;

// WSASendMsg, WSARecvMsg and WSAIoctl the way drover.dpr glues them (without the
// discovery manipulation, which the dll stage checks on the real DLL).
function MyWSASendMsg(s: TSocket; lpMsg: LPWSAMSG; dwFlags: DWORD; lpNumberOfBytesSent: PDWORD;
  lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
begin
  if (UdpProxy <> nil) and UdpProxy.HandleWSASendMsg(s, lpMsg, dwFlags, lpNumberOfBytesSent, lpOverlapped,
    lpCompletionRoutine, result) then
    exit;
  Inc(realSendMsgCalls);
  result := RealWSASendMsg(s, lpMsg, dwFlags, lpNumberOfBytesSent, lpOverlapped, lpCompletionRoutine);
end;

function MyWSARecvMsg(s: TSocket; lpMsg: LPWSAMSG; lpdwNumberOfBytesRecvd: PDWORD; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
begin
  if (UdpProxy <> nil) and UdpProxy.HandleWSARecvMsg(s, lpMsg, lpdwNumberOfBytesRecvd, lpOverlapped, RealWSARecvMsg,
    result) then
    exit;
  result := RealWSARecvMsg(s, lpMsg, lpdwNumberOfBytesRecvd, lpOverlapped, lpCompletionRoutine);
end;

function MyWSAIoctl(s: TSocket; dwIoControlCode: DWORD; lpvInBuffer: pointer; cbInBuffer: DWORD; lpvOutBuffer: pointer;
  cbOutBuffer: DWORD; lpcbBytesReturned: PDWORD; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
var
  guid: TGUID;
begin
  guid := TGUID.Empty;
  if (dwIoControlCode = SIO_GET_EXTENSION_FUNCTION_POINTER) and (lpvInBuffer <> nil) then
    guid := PGUID(lpvInBuffer)^;
  result := RealWSAIoctl(s, dwIoControlCode, lpvInBuffer, cbInBuffer, lpvOutBuffer, cbOutBuffer, lpcbBytesReturned,
    lpOverlapped, lpCompletionRoutine);
  if (result = 0) and (guid = WSAID_WSASENDMSG) then
    PPointer(lpvOutBuffer)^ := @MyWSASendMsg;
  if (result = 0) and (guid = WSAID_WSARECVMSG) then
  begin
    RealWSARecvMsg := PPointer(lpvOutBuffer)^;
    PPointer(lpvOutBuffer)^ := @MyWSARecvMsg;
  end;
end;

var
  realPendingSends: integer = 0; // interlocked: overlapped sends the real Winsock reported as pending
  realWSASendToCalls: integer = 0; // interlocked: every call the proxy made to the real WSASendTo
  overlappedSends: integer = 0; // interlocked: those that carried an OVERLAPPED
  wrappedSizes: array [0 .. 63] of integer; // of the latest calls, header included, by call number
  overlappedOnStack: integer = 0; // interlocked: ... and handed the kernel a header on the caller's stack

function CurrentTeb: pointer;
asm
  mov rax, gs:[$30]
end;

// Whether p lies in the calling thread's stack (NT_TIB StackLimit .. StackBase).
function OnThisStack(p: pointer): boolean;
var
  teb: PByte;
  base, limit: NativeUInt;
begin
  teb := CurrentTeb;
  base := PNativeUInt(teb + 8)^;
  limit := PNativeUInt(teb + 16)^;
  result := (NativeUInt(p) >= limit) and (NativeUInt(p) < base);
end;

// The trampoline the proxy calls for its own wrapped sends, counted. It also checks what the proxy
// hands the kernel for an overlapped send: the header may be read after the call returns, so it must
// not live on the sending thread's stack. The size of each datagram is kept for golive.
function CountingWSASendTo(s: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: PDWORD;
  dwFlags: DWORD; const lpTo: TSockAddr; iTolen: integer; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
var
  err: integer;
begin
  wrappedSizes[(InterlockedIncrement(realWSASendToCalls) - 1) and 63] :=
    CalculateWSABufsTotalLen(lpBuffers, dwBufferCount);
  if lpOverlapped <> nil then
  begin
    InterlockedIncrement(overlappedSends);
    if OnThisStack(lpBuffers^.buf) then
      InterlockedIncrement(overlappedOnStack);
  end;
  result := RealWSASendTo(s, lpBuffers, dwBufferCount, lpNumberOfBytesSent, dwFlags, lpTo, iTolen, lpOverlapped,
    lpCompletionRoutine);
  if result = SOCKET_ERROR then
  begin
    err := WSAGetLastError;
    if err = WSA_IO_PENDING then
      InterlockedIncrement(realPendingSends);
    WSASetLastError(err);
  end;
end;

procedure Check(cond: boolean; const name: string; const detail: string = '');
begin
  if cond then
    Writeln('PASS ', name)
  else
  begin
    Inc(failures);
    Writeln('FAIL ', name, '  ', detail);
  end;
end;

function MakeAddr(const ip: AnsiString; port: word): TSockAddrIn;
begin
  FillChar(result, SizeOf(result), 0);
  result.sin_family := AF_INET;
  result.sin_addr.S_addr := inet_addr(PAnsiChar(ip));
  result.sin_port := htons(port);
end;

function NewUdpSocket(recvTimeoutMs: integer): TSocket;
var
  local: TSockAddrIn;
begin
  result := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  local := MakeAddr('127.0.0.1', 0);
  bind(result, PSockAddr(@local)^, SizeOf(local));
  setsockopt(result, SOL_SOCKET, SO_RCVTIMEO, PAnsiChar(@recvTimeoutMs), SizeOf(recvTimeoutMs));
end;

function Pattern(len: integer; seed: byte): TBytes;
var
  i: integer;
begin
  SetLength(result, len);
  for i := 0 to len - 1 do
    result[i] := byte(seed + i);
end;

function SameBytes(const a: TBytes; p: PByte; len: integer): boolean;
begin
  result := (Length(a) = len) and ((len = 0) or CompareMem(@a[0], p, len));
end;

function localAddrOf(s: TSocket): TSockAddrIn;
var
  len: integer;
begin
  FillChar(result, SizeOf(result), 0);
  len := SizeOf(result);
  getsockname(s, PSockAddr(@result)^, len);
end;

// A socket bound to 0.0.0.0 and set non-blocking, the way Discord's voice socket is.
function NewVoiceSocket: TSocket;
var
  local: TSockAddrIn;
  mode: u_long;
begin
  result := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  FillChar(local, SizeOf(local), 0);
  local.sin_family := AF_INET;
  local.sin_addr.S_addr := htonl(INADDR_ANY);
  bind(result, PSockAddr(@local)^, SizeOf(local));
  mode := 1;
  ioctlsocket(result, Longint(FIONBIO), mode);
end;

// One overlapped send, as Electron sends voice. Returns 0 if it was accepted, and how long the call took.
function VoiceSend(s: TSocket; const data: TBytes; out took: cardinal): integer;
var
  ov: TWSAOverlapped;
  wb: WSABUF;
  sent, flags: DWORD;
  t: cardinal;
begin
  FillChar(ov, SizeOf(ov), 0);
  wb.len := Length(data);
  wb.buf := @data[0];
  sent := 0;
  t := GetTickCount;
  result := WSASendTo(s, @wb, 1, @sent, 0, PSockAddr(@echoAddr)^, SizeOf(echoAddr), @ov, nil);
  took := GetTickCount - t;
  // The kernel writes to ov until the send completes.
  if (result <> 0) and (WSAGetLastError = WSA_IO_PENDING) and WSAGetOverlappedResult(s, @ov, sent, true, flags) then
    result := 0;
end;

// Counts what arrives on a non-blocking socket: datagrams equal to data, and
// port-unreachable reports (WSAECONNRESET).
procedure DrainVoice(s: TSocket; const data: TBytes; var echoes, resets: integer);
var
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
  fromlen, n: integer;
begin
  repeat
    fromlen := SizeOf(from);
    n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
    if (n = Length(data)) and SameBytes(data, @buf[0], n) then
      Inc(echoes)
    else if (n = SOCKET_ERROR) and (WSAGetLastError = WSAECONNRESET) then
    begin
      Inc(resets);
      n := 1; // keep draining: more may be queued behind it
    end;
  until n <= 0;
end;

procedure TestBasic;
var
  s, other: TSocket;
  localAddr: TSockAddrIn;
  localLen: integer;
  data, big: TBytes;
  buf: array [0 .. 70000] of byte;
  from: TSockAddrIn;
  fromlen, n, err, i: integer;
  wb: array [0 .. 1] of WSABUF;
  sent, recvd, flags: DWORD;
  mode: u_long;
  fds: TFDSet;
  tv: TTimeVal;
  t0: cardinal;
begin
  s := NewUdpSocket(3000);

  // T1: sendto / recvfrom round trip
  data := Pattern(74, 1);
  n := sendto(s, data[0], Length(data), 0, @echoAddr, SizeOf(echoAddr));
  Check(n = 74, 'T1 sendto returns payload length', 'got ' + IntToStr(n) + ' err ' + IntToStr(WSAGetLastError));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check(n = 74, 'T1 recvfrom returns payload length', 'got ' + IntToStr(n) + ' err ' + IntToStr(WSAGetLastError));
  Check(SameBytes(data, @buf[0], n), 'T1 payload intact');
  Check((fromlen = SizeOf(from)) and SockAddrInEquals(from, echoAddr), 'T1 from = echo server',
    SockAddrInToString(from));

  // T2: WSASendTo with 2 gather buffers, WSARecvFrom with 2 scatter buffers
  data := Pattern(300, 7);
  wb[0].len := 100;
  wb[0].buf := @data[0];
  wb[1].len := 200;
  wb[1].buf := @data[100];
  sent := 0;
  n := WSASendTo(s, @wb[0], 2, @sent, 0, PSockAddr(@echoAddr)^, SizeOf(echoAddr), nil, nil);
  Check((n = 0) and (sent = 300), 'T2 WSASendTo gather', Format('ret %d sent %d err %d', [n, sent, WSAGetLastError]));
  FillChar(buf, SizeOf(buf), 0);
  wb[0].len := 120;
  wb[0].buf := @buf[0];
  wb[1].len := 1000;
  wb[1].buf := @buf[120];
  flags := 0;
  fromlen := SizeOf(from);
  recvd := 0;
  n := WSARecvFrom(s, @wb[0], 2, @recvd, flags, PSockAddr(@from), @fromlen, nil, nil);
  Check((n = 0) and (recvd = 300), 'T2 WSARecvFrom scatter', Format('ret %d recvd %d err %d',
    [n, recvd, WSAGetLastError]));
  Check(SameBytes(data, @buf[0], 300), 'T2 payload intact across buffers');
  Check(SockAddrInEquals(from, echoAddr), 'T2 from = echo server');

  // T3: non-blocking socket: WSAEWOULDBLOCK when idle, data after select
  mode := 1;
  ioctlsocket(s, Longint(FIONBIO), mode);
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAEWOULDBLOCK), 'T3 idle non-blocking recvfrom -> WSAEWOULDBLOCK',
    Format('ret %d err %d', [n, err]));
  data := Pattern(1200, 33);
  n := sendto(s, data[0], Length(data), 0, @echoAddr, SizeOf(echoAddr));
  Check(n = 1200, 'T3 non-blocking sendto');
  FD_ZERO(fds);
  _FD_SET(s, fds);
  tv.tv_sec := 3;
  tv.tv_usec := 0;
  Check(select(0, @fds, nil, nil, @tv) = 1, 'T3 socket readable');
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 1200) and SameBytes(data, @buf[0], 1200), 'T3 non-blocking recvfrom got data',
    Format('ret %d err %d', [n, WSAGetLastError]));
  mode := 0;
  ioctlsocket(s, Longint(FIONBIO), mode);

  // T4: application buffer smaller than the payload -> WSAEMSGSIZE with truncated data
  data := Pattern(100, 50);
  sendto(s, data[0], 100, 0, @echoAddr, SizeOf(echoAddr));
  FillChar(buf, SizeOf(buf), 0);
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, 50, 0, PSockAddr(@from)^, fromlen);
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAEMSGSIZE), 'T4 truncated datagram -> WSAEMSGSIZE',
    Format('ret %d err %d', [n, err]));
  Check(CompareMem(@data[0], @buf[0], 50) and (buf[50] = 0), 'T4 first 50 bytes delivered');
  Check(SockAddrInEquals(from, echoAddr), 'T4 from set on truncation');

  // T5: MSG_PEEK then normal receive
  data := Pattern(64, 90);
  sendto(s, data[0], 64, 0, @echoAddr, SizeOf(echoAddr));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), MSG_PEEK, PSockAddr(@from)^, fromlen);
  Check((n = 64) and SameBytes(data, @buf[0], 64), 'T5 MSG_PEEK returns payload',
    Format('ret %d err %d', [n, WSAGetLastError]));
  FillChar(buf, SizeOf(buf), 0);
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 64) and SameBytes(data, @buf[0], 64), 'T5 datagram still queued after peek');

  // T6: large datagram
  big := Pattern(65000, 3);
  n := sendto(s, big[0], Length(big), 0, @echoAddr, SizeOf(echoAddr));
  Check(n = 65000, 'T6 large sendto', Format('ret %d err %d', [n, WSAGetLastError]));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 65000) and SameBytes(big, @buf[0], n), 'T6 large recvfrom', Format('ret %d err %d', [n, WSAGetLastError]));

  // T7: zero-length datagram
  n := sendto(s, buf, 0, 0, @echoAddr, SizeOf(echoAddr));
  Check(n = 0, 'T7 zero-length sendto', Format('ret %d err %d', [n, WSAGetLastError]));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 0) and SockAddrInEquals(from, echoAddr), 'T7 zero-length recvfrom',
    Format('ret %d err %d', [n, WSAGetLastError]));

  // T8: recvfrom without a from buffer
  data := Pattern(10, 5);
  sendto(s, data[0], 10, 0, @echoAddr, SizeOf(echoAddr));
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(nil)^, PInteger(nil)^);
  Check((n = 10) and SameBytes(data, @buf[0], 10), 'T8 recvfrom with from=nil',
    Format('ret %d err %d', [n, WSAGetLastError]));

  // T9: throughput / many packets on one association (liveness checks in between)
  t0 := GetTickCount;
  for i := 1 to 200 do
  begin
    data := Pattern(160, byte(i));
    n := sendto(s, data[0], 160, 0, @echoAddr, SizeOf(echoAddr));
    if n <> 160 then
    begin
      Check(false, 'T9 sendto #' + IntToStr(i), 'err ' + IntToStr(WSAGetLastError));
      break;
    end;
    fromlen := SizeOf(from);
    n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
    if (n <> 160) or not SameBytes(data, @buf[0], 160) then
    begin
      Check(false, 'T9 recvfrom #' + IntToStr(i), 'ret ' + IntToStr(n) + ' err ' + IntToStr(WSAGetLastError));
      break;
    end;
    if i mod 50 = 0 then
      Sleep(600); // let the liveness check run
  end;
  Check(true, 'T9 200 round trips in ' + IntToStr(GetTickCount - t0) + ' ms');

  // T11: while associated, a DIRECT datagram from the proxy host but another port must
  // reach the application untouched. The proxy runs on 127.0.0.1, so this is exactly the
  // false-positive case: source IP matches the proxy, yet it is not a relayed packet.
  other := NewUdpSocket(2000);
  localLen := SizeOf(localAddr);
  getsockname(s, PSockAddr(@localAddr)^, localLen);
  data := Pattern(37, 200);
  // Sent through the trampoline so the harness's own proxying does not transform it:
  // this is a genuinely direct datagram from the proxy host on a non-relay port.
  n := RealSendTo(other, @data[0], 37, 0, @localAddr, SizeOf(localAddr));
  Check(n = 37, 'T11 direct sender posted a datagram', Format('ret %d err %d', [n, WSAGetLastError]));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 37) and SameBytes(data, @buf[0], 37), 'T11 direct datagram from the proxy host is delivered intact',
    Format('ret %d err %d', [n, WSAGetLastError]));
  Check(from.sin_port = localAddrOf(other).sin_port, 'T11 source address is the real sender, not the relay',
    'from=' + SockAddrInToString(from) + ' expected=' + SockAddrInToString(localAddrOf(other)) + ' fromLen=' +
    IntToStr(fromlen));
  // T11b: the same, but the direct datagram starts like a SOCKS5 UDP header (RSV, FRAG and
  // ATYP=1). Only the relay endpoint itself may be unwrapped: the proxy host's IP on another
  // port proves nothing.
  data := Pattern(37, 201);
  data[0] := 0;
  data[1] := 0;
  data[2] := 0;
  data[3] := 1;
  n := RealSendTo(other, @data[0], 37, 0, @localAddr, SizeOf(localAddr));
  Check(n = 37, 'T11b direct sender posted a header-like datagram', Format('ret %d err %d', [n, WSAGetLastError]));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 37) and SameBytes(data, @buf[0], 37), 'T11b a header-like direct datagram is delivered intact',
    Format('ret %d err %d', [n, WSAGetLastError]));
  Check(from.sin_port = localAddrOf(other).sin_port, 'T11b its source address is the real sender',
    'from=' + SockAddrInToString(from) + ' expected=' + SockAddrInToString(localAddrOf(other)));
  closesocket(other);

  // T10: a second socket gets its own association
  closesocket(s);
  s := NewUdpSocket(3000);
  data := Pattern(20, 77);
  n := sendto(s, data[0], 20, 0, @echoAddr, SizeOf(echoAddr));
  Check(n = 20, 'T10 send on a new socket after closesocket', Format('ret %d err %d', [n, WSAGetLastError]));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 20) and SameBytes(data, @buf[0], 20), 'T10 round trip on the new socket');
  closesocket(s);
end;

// Reproduces Discord's observed voice pattern: a socket bound to 0.0.0.0, set
// non-blocking, sending with an OVERLAPPED that completes immediately, and receiving
// synchronously.
const
  SUSTAIN_SENDS = 300;

procedure TestOverlapped;
var
  s: TSocket;
  local: TSockAddrIn;
  data: TBytes;
  buf: array [0 .. 4000] of byte;
  from: TSockAddrIn;
  fromlen, n, i, err, accepted, echoed, resets: integer;
  wb: WSABUF;
  ov: TWSAOverlapped;
  sent, flags, got, xfer: DWORD;
  mode: u_long;
  took: cardinal;
begin
  s := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  FillChar(local, SizeOf(local), 0);
  local.sin_family := AF_INET;
  local.sin_addr.S_addr := htonl(INADDR_ANY);
  bind(s, PSockAddr(@local)^, SizeOf(local));
  mode := 1;
  ioctlsocket(s, Longint(FIONBIO), mode);

  // O1: overlapped send, no event, like Discord
  data := Pattern(74, 5);
  FillChar(ov, SizeOf(ov), 0);
  wb.len := Length(data);
  wb.buf := @data[0];
  sent := 0;
  local := MakeAddr('127.0.0.1', 9); // another destination first: each needs a header of its own
  WSASendTo(s, @wb, 1, @sent, 0, PSockAddr(@local)^, SizeOf(local), @ov, nil);
  n := WSASendTo(s, @wb, 1, @sent, 0, PSockAddr(@echoAddr)^, SizeOf(echoAddr), @ov, nil);
  err := WSAGetLastError;
  Check((n = 0) and (sent = 74), 'O1 overlapped send completes immediately with the payload length',
    Format('ret %d sent %d err %d', [n, sent, err]));
  // Known gap, pinned so it cannot change unnoticed: only lpNumberOfBytesSent is corrected.
  // Whatever reads the OVERLAPPED itself - WSAGetOverlappedResult, a completion port, a
  // completion routine - sees the wrapped length, even for a send that completed inline.
  Check(ov.InternalHigh = 74 + 10, 'O1 documented gap: the OVERLAPPED reports the wrapped length even inline',
    'InternalHigh=' + IntToStr(ov.InternalHigh));

  // O2: the echo must come back and be unwrapped on a synchronous receive
  got := 0;
  for i := 1 to 60 do
  begin
    fromlen := SizeOf(from);
    n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
    if n > 0 then
    begin
      got := DWORD(n);
      break;
    end;
    Sleep(50);
  end;
  Check((got = 74) and SameBytes(data, @buf[0], 74), 'O2 echo returns through the relay, unwrapped',
    Format('got %d err %d', [got, WSAGetLastError]));
  Check(SockAddrInEquals(from, echoAddr), 'O2 source address is the echo server', SockAddrInToString(from));

  // O3: a stretch of voice through one header.
  accepted := 0;
  echoed := 0;
  resets := 0;
  data := Pattern(47, 9);
  for i := 1 to SUSTAIN_SENDS do
  begin
    if VoiceSend(s, data, took) = 0 then
      Inc(accepted);
    DrainVoice(s, data, echoed, resets);
    if i mod 50 = 0 then
      Sleep(5);
  end;
  Sleep(300); // also so that the receive below finds an empty queue and goes pending
  DrainVoice(s, data, echoed, resets);
  Check(accepted = SUSTAIN_SENDS, 'O3 every overlapped send is accepted',
    Format('%d of %d', [accepted, SUSTAIN_SENDS]));
  Check(echoed >= SUSTAIN_SENDS * 99 div 100, 'O3 their echoes come back through the relay',
    Format('%d of %d echoed', [echoed, SUSTAIN_SENDS]));
  Check(UdpProxy.SendHeaderCount = 2, 'O3 one header serves every send to one destination',
    Format('%d headers', [UdpProxy.SendHeaderCount]));

  // O4: WSARecvFrom overlapped must pass through untouched, not be mangled
  FillChar(ov, SizeOf(ov), 0);
  ov.hEvent := WSACreateEvent;
  wb.len := SizeOf(buf);
  wb.buf := @buf[0];
  flags := 0;
  fromlen := SizeOf(from);
  got := 0;
  n := WSARecvFrom(s, @wb, 1, @got, flags, PSockAddr(@from), @fromlen, @ov, nil);
  err := WSAGetLastError;
  Check((n = 0) or (err = WSA_IO_PENDING), 'O4 overlapped receive is accepted (passed through)',
    Format('ret %d err %d', [n, err]));
  Check((n = SOCKET_ERROR) and (err = WSA_IO_PENDING),
    'O4a with the queue drained the overlapped receive really goes pending',
    Format('ret %d err %d - a datagram still queued would complete it inline and leave O4b untested', [n, err]));
  // buf, from, fromLen and ov all live on THIS stack frame, and while the receive is
  // pending the kernel may still write into every one of them. closesocket only requests
  // the abort - it does not promise the operation is finished - so the frame must not be
  // left until the completion has actually been reported. The event the OVERLAPPED
  // carries is signalled for an abort just as for a normal completion, so wait on it.
  if (n = SOCKET_ERROR) and (err = WSA_IO_PENDING) then
  begin
    CancelIoEx(THandle(s), POverlapped(@ov));
    if WSAWaitForMultipleEvents(1, @ov.hEvent, true, 5000, false) <> WSA_WAIT_EVENT_0 then
    begin
      // Returning now would hand the kernel a dangling stack frame, so do not return:
      // say so and end the process, which keeps the frame alive until it is gone.
      Writeln('FAIL O4b the cancelled overlapped receive was still outstanding after 5 s; ' +
        'ending the process rather than freeing buffers the kernel may still write to');
      Flush(Output);
      Halt(3);
    end;
    xfer := 0;
    flags := 0;
    if WSAGetOverlappedResult(s, @ov, xfer, false, flags) then
      Check(false, 'O4b the cancelled receive reported completion, not an abort',
        Format('transferred %d bytes', [xfer]))
    else
      Check(WSAGetLastError = WSA_OPERATION_ABORTED,
        'O4b the pending receive finished (aborted) before its buffers went out of scope',
        'error ' + IntToStr(WSAGetLastError));
  end;
  closesocket(s);
  WSACloseEvent(ov.hEvent);
end;

// Reproduces Chromium's DNS pattern seen in the Discord log: a UDP socket that is
// connect()-ed and then still uses WSASendTo with an explicit address. Such a socket
// must be left alone, because Windows would drop a reply coming from the relay.
procedure TestConnected;
var
  s: TSocket;
  data: TBytes;
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
  fromlen, n, i: integer;
  wb: WSABUF;
  ov: TWSAOverlapped;
  sent: DWORD;
  mode: u_long;
begin
  s := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  // Non-blocking, so that if the socket were wrongly proxied the poll below ends in a FAIL
  // after about 2 s instead of a receive that waits forever for a reply Windows dropped.
  mode := 1;
  ioctlsocket(s, Longint(FIONBIO), mode);
  n := connect(s, PSockAddr(@echoAddr)^, SizeOf(echoAddr));
  Check(n = 0, 'C1 connect on a UDP socket', 'err ' + IntToStr(WSAGetLastError));

  // overlapped WSASendTo with an explicit address, exactly like Chromium's DNS path
  data := Pattern(29, 3);
  FillChar(ov, SizeOf(ov), 0);
  ov.hEvent := WSACreateEvent;
  wb.len := Length(data);
  wb.buf := @data[0];
  sent := 0;
  n := WSASendTo(s, @wb, 1, @sent, 0, PSockAddr(@echoAddr)^, SizeOf(echoAddr), @ov, nil);
  Check((n = 0) and (sent = 29), 'C2 send on a connected socket succeeds',
    Format('ret %d sent %d err %d', [n, sent, WSAGetLastError]));

  // The reply must arrive: it came straight from the echo server, not through a relay.
  for i := 1 to 40 do
  begin
    fromlen := SizeOf(from);
    n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
    if n > 0 then
      break;
    Sleep(50);
  end;
  Check((n = 29) and SameBytes(data, @buf[0], 29), 'C3 reply arrives, so the socket was not proxied',
    Format('got %d err %d', [n, WSAGetLastError]));
  closesocket(s);
  WSACloseEvent(ov.hEvent);
end;

// A test thread that is still running would go on to use what the test and the end of the program free.
procedure Join(th: THandle);
begin
  if WaitForSingleObject(th, 20000) <> WAIT_OBJECT_0 then
  begin
    Writeln('FAIL a test thread did not end in 20 s');
    Flush(Output);
    Halt(3);
  end;
  CloseHandle(th);
end;

function WaitAssociated(s: TSocket; maxMs: integer; out tookMs: integer): boolean;
var
  t0: cardinal;
begin
  t0 := GetTickCount;
  repeat
    if UdpProxy.IsAssociated(s) then
    begin
      tookMs := GetTickCount - t0;
      exit(true);
    end;
    Sleep(50);
  until GetTickCount - t0 > cardinal(maxMs);
  tookMs := GetTickCount - t0;
  result := false;
end;

var
  waitingSock: TSocket;
  waitingGot: integer;

function WaitingRecvThread(param: pointer): DWORD; stdcall;
var
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
  fromlen: integer;
begin
  fromlen := SizeOf(from);
  waitingGot := recvfrom(waitingSock, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  result := 0;
end;

// The proxy is down when the first datagram is sent; the run script starts it a couple of seconds
// later. Nothing is sent in between: the worker alone must make the association. A receive that was
// already waiting then must not be handed the reply with its SOCKS5 header.
procedure TestRecover;
var
  s: TSocket;
  data: TBytes;
  n, err, took: integer;
  th: THandle;
  tid: DWORD;
begin
  s := NewUdpSocket(15000);
  data := Pattern(30, 2);
  n := sendto(s, data[0], 30, 0, @echoAddr, SizeOf(echoAddr));
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAENETUNREACH), 'R1 first send fails while the proxy is down',
    Format('ret %d err %d', [n, err]));
  waitingSock := s;
  waitingGot := -2;
  th := CreateThread(nil, 0, @WaitingRecvThread, nil, 0, tid);

  Check(WaitAssociated(s, 15000, took), 'R2 association appears with NO further sends',
    'waited ' + IntToStr(took) + ' ms');
  n := sendto(s, data[0], 30, 0, @echoAddr, SizeOf(echoAddr));
  Check(n = 30, 'R3 next send goes straight through the recovered association',
    Format('ret %d err %d', [n, WSAGetLastError]));
  Join(th);
  Check(waitingGot = 30, 'R4 the receive that was waiting all along gets the echo unwrapped',
    Format('ret %d', [waitingGot]));
  closesocket(s);
end;

// The control connection is dropped by the proxy while the application is idle. The
// worker must notice and rebuild the association before the next datagram.
procedure TestIdleRecover;
var
  s: TSocket;
  data: TBytes;
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
  fromlen, n, took: integer;
  t0: cardinal;
  serial0, serial1: cardinal;
  kill: AnsiString;
begin
  s := NewUdpSocket(3000);
  data := Pattern(40, 9);
  sendto(s, data[0], 40, 0, @echoAddr, SizeOf(echoAddr));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 40) and SameBytes(data, @buf[0], 40), 'D1 initial round trip');

  serial0 := UdpProxy.Serial(s);
  kill := 'KILLCTRL';
  sendto(s, kill[1], Length(kill), 0, @echoAddr, SizeOf(echoAddr));
  // Stay silent: the worker alone must notice the drop and build a NEW association,
  // observed by the serial advancing past the one captured before the kill.
  t0 := GetTickCount;
  serial1 := serial0;
  while GetTickCount - t0 < 12000 do
  begin
    serial1 := UdpProxy.Serial(s);
    // A serial of 0 means the socket holds no usable association at this instant: the
    // worker has torn the dead one down but has not finished building its replacement.
    // Waiting only for "different from serial0" would stop here, while there is nothing
    // to send through - which is exactly how this test used to fail intermittently.
    if (serial1 <> 0) and (serial1 <> serial0) then
      break;
    Sleep(50);
  end;
  took := GetTickCount - t0;
  Check((serial1 <> 0) and (serial1 <> serial0), 'D2 a NEW association is built while idle',
    Format('waited %d ms, serial went %d -> %d', [took, serial0, serial1]));
  Writeln('     (idle rebuild took ', took, ' ms with no application send)');
  // A rebuild is only real if a datagram then makes it through the NEW relay.
  data := Pattern(41, 11);
  n := sendto(s, data[0], 41, 0, @echoAddr, SizeOf(echoAddr));
  Check(n = 41, 'D3a the send through the rebuilt association is accepted',
    Format('ret %d err %d', [n, WSAGetLastError]));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 41) and SameBytes(data, @buf[0], 41), 'D3b round trip through the rebuilt association',
    Format('ret %d err %d', [n, WSAGetLastError]));
  closesocket(s);
end;

// The proxy is down at first, then comes up answering UDP ASSOCIATE slowly. While the
// worker is inside that slow handshake for socket A, the application closes A and
// opens B, which normally gets the same handle. The worker's late result must not be
// attached to B, and B must get an association of its own.
procedure TestCloseReuse;
var
  a, b: TSocket;
  data: TBytes;
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
  fromlen, n, err: integer;
begin
  a := NewUdpSocket(3000);
  data := Pattern(30, 4);
  n := sendto(a, data[0], 30, 0, @echoAddr, SizeOf(echoAddr));
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAENETUNREACH), 'X1 first send fails while the proxy is down',
    Format('ret %d err %d', [n, err]));

  // The worker retries once the backoff expires and then sits in the slow handshake.
  Sleep(4500);
  closesocket(a);
  b := NewUdpSocket(6000);
  Writeln('     (handle A=', a, ' B=', b, IfThen(a = b, ', reused', ', not reused'), ')');

  data := Pattern(31, 5);
  n := sendto(b, data[0], 31, 0, @echoAddr, SizeOf(echoAddr));
  Check(n = 31, 'X2 B sends through an association of its own', Format('ret %d err %d', [n, WSAGetLastError]));
  fromlen := SizeOf(from);
  n := recvfrom(b, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 31) and SameBytes(data, @buf[0], 31), 'X3 echo returns on B',
    Format('ret %d err %d', [n, WSAGetLastError]));
  // Let the worker's stale attempt for A finish and be discarded.
  Sleep(3500);
  Check(UdpProxy.IsAssociated(b) and (UdpProxy.StateOf(b).previousRelay.sin_port = 0),
    'X4 B holds its own association and never had the one made for A');
  data := Pattern(32, 6);
  sendto(b, data[0], 32, 0, @echoAddr, SizeOf(echoAddr));
  fromlen := SizeOf(from);
  n := recvfrom(b, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 32) and SameBytes(data, @buf[0], 32), 'X5 B still works afterwards',
    Format('ret %d err %d', [n, WSAGetLastError]));
  closesocket(b);
end;

function MakeAddr6(const text: string; port: word): TSockAddrIn6Lite;
var
  hints: addrinfo;
  res: Paddrinfo;
  host: AnsiString;
begin
  FillChar(result, SizeOf(result), 0);
  result.sin6_family := AF_INET6;
  result.sin6_port := htons(port);
  FillChar(hints, SizeOf(hints), 0);
  hints.ai_family := AF_INET6;
  hints.ai_flags := AI_NUMERICHOST;
  host := AnsiString(text);
  res := nil;
  if getaddrinfo(PAnsiChar(host), nil, hints, res) = 0 then
  begin
    Move(PSockAddrIn6Lite(res.ai_addr).sin6_addr, result.sin6_addr, 16);
    freeaddrinfo(res^);
  end;
end;

// IPv6 must fail immediately on the proxied path, on both send functions, and stay
// untouched when local. connect() is not intercepted at all, and a connected socket is
// outside the mode, so its sends go out as the application asked; Chromium's DNS sockets
// talking to an IPv6 resolver are like this.
procedure TestIPv6;
var
  s6: TSocket;
  a6, loop6: TSockAddrIn6Lite;
  local6: TSockAddrIn6Lite;
  data: TBytes;
  n, err, before: integer;
  t0: cardinal;
  wb: WSABUF;
  sent: DWORD;
begin
  data := Pattern(20, 1);
  a6 := MakeAddr6('2001:db8::1', 53); // a documentation address: I3 really sends there
  loop6 := MakeAddr6('::1', 9);
  FillChar(local6, SizeOf(local6), 0);
  local6.sin6_family := AF_INET6; // [::]:0

  s6 := socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP);
  bind(s6, PSockAddr(@local6)^, SizeOf(local6));

  t0 := GetTickCount;
  n := sendto(s6, data[0], 20, 0, @a6, SizeOf(a6));
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAENETUNREACH), 'I1 IPv6 sendto to a routable address is refused',
    Format('ret %d err %d', [n, err]));
  Check(GetTickCount - t0 < 100, 'I1 ... immediately (' + IntToStr(GetTickCount - t0) + ' ms)');

  wb.len := 20;
  wb.buf := @data[0];
  sent := 0;
  n := WSASendTo(s6, @wb, 1, @sent, 0, PSockAddr(@a6)^, SizeOf(a6), nil, nil);
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAENETUNREACH), 'I1b IPv6 WSASendTo to a routable address is refused',
    Format('ret %d err %d', [n, err]));

  before := realSendToCalls;
  n := sendto(s6, data[0], 20, 0, @loop6, SizeOf(loop6));
  Check((n = 20) and (realSendToCalls = before + 1), 'I2 IPv6 send to loopback passes through untouched',
    Format('ret %d err %d', [n, WSAGetLastError]));
  closesocket(s6);

  s6 := socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP);
  n := connect(s6, PSockAddr(@a6)^, SizeOf(a6));
  err := WSAGetLastError;
  if n <> 0 then
    // A machine without an IPv6 route cannot judge I3.
    Writeln('SKIPPED I3: this machine cannot connect a UDP socket to a routable IPv6 address, error ', err)
  else
  begin
    before := realSendToCalls;
    n := sendto(s6, data[0], 20, 0, @a6, SizeOf(a6));
    Check(realSendToCalls = before + 1, 'I3 a connected IPv6 UDP socket is not refused: its send reaches Winsock',
      Format('ret %d err %d', [n, WSAGetLastError]));
  end;
  closesocket(s6);
end;

// While one association attempt is in flight, no second one may start. The server delays
// its UDP ASSOCIATE reply ~2.5 s (under the 4 s handshake deadline, so the attempt
// succeeds). The worker must leave the socket alone meanwhile, so the server must receive exactly
// one UDP ASSOCIATE, which the run script checks, and the association must work.
procedure TestSlowAssoc;
var
  s: TSocket;
  data: TBytes;
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
  fromlen, n: integer;
  t0: cardinal;
begin
  s := NewUdpSocket(4000);
  data := Pattern(30, 7);
  t0 := GetTickCount;
  n := sendto(s, data[0], 30, 0, @echoAddr, SizeOf(echoAddr)); // blocks ~2.5 s on the slow handshake
  Check(n = 30, 'S1 the slow first attempt succeeds', Format('ret %d err %d took %d ms',
    [n, WSAGetLastError, GetTickCount - t0]));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 30) and SameBytes(data, @buf[0], 30), 'S1 round trip through the single association',
    Format('ret %d err %d', [n, WSAGetLastError]));
  // Confirm a further send reuses the same association with no new handshake.
  data := Pattern(31, 8);
  sendto(s, data[0], 31, 0, @echoAddr, SizeOf(echoAddr));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 31) and SameBytes(data, @buf[0], 31), 'S2 the association keeps working',
    Format('ret %d err %d', [n, WSAGetLastError]));
  closesocket(s);
end;

// The worker probes control sockets while the application rapidly closes UDP
// sockets and Windows reuses their handles. If the probe were done on a stale handle it
// could block the whole worker or crash. This churns for several seconds and must simply
// keep round-tripping without hanging.
procedure TestChurn;
var
  s: TSocket;
  data: TBytes;
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
  fromlen, n, i, ok: integer;
  t0: cardinal;
begin
  ok := 0;
  t0 := GetTickCount;
  i := 0;
  while GetTickCount - t0 < 6000 do
  begin
    Inc(i);
    s := NewUdpSocket(2000);
    data := Pattern(20, byte(i));
    n := sendto(s, data[0], 20, 0, @echoAddr, SizeOf(echoAddr));
    if n = 20 then
    begin
      fromlen := SizeOf(from);
      n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
      if (n = 20) and SameBytes(data, @buf[0], 20) then
        Inc(ok);
    end;
    // Close immediately; the next NewUdpSocket usually gets this very handle back while
    // the worker may still be probing its control socket.
    closesocket(s);
  end;
  Check(ok > 20, 'C1 many close/reuse cycles keep round-tripping without a hang',
    Format('%d ok out of %d in 6 s', [ok, i]));
  Writeln('     (', ok, ' successful round trips across ', i, ' close/reuse cycles)');
end;

procedure TestDown;
var
  s: TSocket;
  data: TBytes;
  n, err: integer;
  t0: cardinal;
begin
  // The proxy's port is closed, or it refuses UDP ASSOCIATE: sends must fail fast with WSAENETUNREACH and back off
  s := NewUdpSocket(1000);
  data := Pattern(30, 1);
  t0 := GetTickCount;
  n := sendto(s, data[0], 30, 0, @echoAddr, SizeOf(echoAddr));
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAENETUNREACH), 'D1 send fails with WSAENETUNREACH when there is no relay',
    Format('ret %d err %d', [n, err]));
  // Windows retries the SYN even after a RST on loopback, so a refused connect takes ~2 s.
  Check(GetTickCount - t0 < 4500, 'D1 failure is bounded (' + IntToStr(GetTickCount - t0) + ' ms)');
  t0 := GetTickCount;
  n := sendto(s, data[0], 30, 0, @echoAddr, SizeOf(echoAddr));
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAENETUNREACH) and (GetTickCount - t0 < 100),
    'D2 second send fails immediately (backoff)', Format('ret %d err %d %d ms', [n, err, GetTickCount - t0]));
  closesocket(s);
  s := NewUdpSocket(1000);
  t0 := GetTickCount;
  n := sendto(s, data[0], 30, 0, @echoAddr, SizeOf(echoAddr));
  Check((n = SOCKET_ERROR) and (GetTickCount - t0 < 100), 'D3 so does the first send of another socket',
    Format('ret %d %d ms', [n, GetTickCount - t0]));
  closesocket(s);
end;

procedure TestKillCtrl;
var
  s: TSocket;
  relay0: TSockAddrIn;
  data, queued: TBytes;
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
  fromlen, n, err: integer;
  kill: AnsiString;
  t0, took: cardinal;
  serial0, serial1: cardinal;
begin
  s := NewUdpSocket(3000);
  data := Pattern(40, 9);
  sendto(s, data[0], 40, 0, @echoAddr, SizeOf(echoAddr));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 40) and SameBytes(data, @buf[0], 40), 'K1 initial round trip');
  serial0 := UdpProxy.Serial(s);
  relay0 := UdpProxy.Relay(s);
  // Its echo is left in the queue, to be read only after the association is rebuilt.
  queued := Pattern(74, 13);
  sendto(s, queued[0], 74, 0, @echoAddr, SizeOf(echoAddr));
  Sleep(200);

  kill := 'KILLCTRL';
  sendto(s, kill[1], Length(kill), 0, @echoAddr, SizeOf(echoAddr)); // server closes the control connection
  Sleep(800); // exceed the liveness check interval

  // The next send finds the control connection dead. Rebuilding is the worker's job, so the
  // send returns at once: it goes through only if the worker has already finished.
  data := Pattern(41, 11);
  t0 := GetTickCount;
  n := sendto(s, data[0], 41, 0, @echoAddr, SizeOf(echoAddr));
  err := WSAGetLastError;
  took := GetTickCount - t0;
  Check((took < 200) and ((n = 41) or (err = WSAENETUNREACH)),
    'K2 the send after control loss does not wait for a handshake', Format('ret %d err %d after %d ms',
    [n, err, took]));

  t0 := GetTickCount;
  serial1 := serial0;
  while GetTickCount - t0 < 5000 do
  begin
    serial1 := UdpProxy.Serial(s);
    if (serial1 <> 0) and (serial1 <> serial0) then
      break;
    Sleep(20);
  end;
  Check((serial1 <> 0) and (serial1 <> serial0), 'K3 the worker builds a new association on its own',
    Format('serial %d -> %d after %d ms', [serial0, serial1, GetTickCount - t0]));

  // Only conclusive if the new relay has another port than the old one.
  if SockAddrInEquals(relay0, UdpProxy.Relay(s)) then
    Writeln('     (the new relay got the old one''s port: K5 is not conclusive this run)');
  fromlen := SizeOf(from);
  FillChar(from, SizeOf(from), 0);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 74) and SameBytes(queued, @buf[0], 74) and SockAddrInEquals(from, echoAddr),
    'K5 a datagram the old relay sent before the rebuild is still unwrapped',
    Format('ret %d err %d from %s', [n, WSAGetLastError, SockAddrInToString(from)]));

  // Same payload as K2, so its echo counts too if K2 already went through.
  n := sendto(s, data[0], 41, 0, @echoAddr, SizeOf(echoAddr));
  Check(n = 41, 'K4 a send through the new association is accepted', Format('ret %d err %d', [n, WSAGetLastError]));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 41) and SameBytes(data, @buf[0], 41) and SockAddrInEquals(from, echoAddr),
    'K4 round trip through the new association', Format('ret %d err %d', [n, WSAGetLastError]));
  closesocket(s);
end;

// A proxy given by name: it is looked up when the association is made.
procedure TestHostname;
var
  s: TSocket;
  data: TBytes;
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
  fromlen, n: integer;
  t0, took: cardinal;
begin
  s := NewUdpSocket(3000);
  data := Pattern(60, 21);
  t0 := GetTickCount;
  n := sendto(s, data[0], 60, 0, @echoAddr, SizeOf(echoAddr));
  took := GetTickCount - t0;
  Check(n = 60, 'H1 the first send through a proxy given by name goes through',
    Format('ret %d err %d after %d ms', [n, WSAGetLastError, took]));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 60) and SameBytes(data, @buf[0], 60) and SockAddrInEquals(from, echoAddr),
    'H2 round trip through the resolved proxy', Format('ret %d err %d', [n, WSAGetLastError]));
  closesocket(s);
end;

// The proxy is down while the application keeps sending, as Discord's voice thread does
// every 20 ms. Only a socket's first send may run a handshake on the sending thread; every
// retry belongs to the worker, so no later send may block, and none may get out directly.
procedure TestStall;
var
  s: TSocket;
  data: TBytes;
  n, calls, slow, succeeded: integer;
  t0, took, firstTook, longest: cardinal;
begin
  s := NewVoiceSocket;
  data := Pattern(47, 1);
  calls := 0;
  slow := 0;
  succeeded := 0;
  firstTook := 0;
  longest := 0;
  t0 := GetTickCount;
  while GetTickCount - t0 < 12000 do
  begin
    n := VoiceSend(s, data, took);
    Inc(calls);
    if n = 0 then
      Inc(succeeded);
    if calls = 1 then
      firstTook := took
    else
    begin
      if took > longest then
        longest := took;
      if took > 500 then
        Inc(slow);
    end;
    Sleep(20);
  end;
  Check(firstTook < 4500, 'S1 the first send, the only one allowed a handshake, is bounded (' + IntToStr(firstTook)
    + ' ms)');
  Check(slow = 0, 'S2 no later send blocks while the proxy stays down',
    Format('%d of %d sends took over 500 ms, the longest %d ms', [slow, calls - 1, longest]));
  Check(succeeded = 0, 'S3 nothing was sent while the proxy was down', Format('%d sends succeeded', [succeeded]));
  closesocket(s);
end;

// Which destinations stay local, including the range edges, and which proxy ports are accepted.
procedure TestRules;
type
  TAddrCase = record
    addr: string;
    local: boolean;
  end;
const
  BAD_PORTS: array [0 .. 2] of integer = (0, 65536, 121955);
  V4: array [0 .. 25] of TAddrCase = ((addr: '0.0.0.0'; local: true), (addr: '255.255.255.255'; local: true),
    (addr: '9.255.255.255'; local: false), (addr: '10.0.0.0'; local: true), (addr: '10.255.255.255'; local: true),
    (addr: '11.0.0.0'; local: false), (addr: '172.15.255.255'; local: false), (addr: '172.16.0.0'; local: true),
    (addr: '172.31.255.255'; local: true), (addr: '172.32.0.0'; local: false), (addr: '192.167.255.255'; local: false),
    (addr: '192.168.0.0'; local: true), (addr: '192.168.255.255'; local: true), (addr: '192.169.0.0'; local: false),
    (addr: '169.253.255.255'; local: false), (addr: '169.254.0.1'; local: true), (addr: '169.255.0.0'; local: false),
    (addr: '126.255.255.255'; local: false), (addr: '127.0.0.1'; local: true), (addr: '127.255.255.254'; local: true),
    (addr: '128.0.0.0'; local: false), (addr: '223.255.255.255'; local: false), (addr: '224.0.0.251'; local: true),
    (addr: '239.255.255.250'; local: true), (addr: '162.159.130.234'; local: false), (addr: '100.64.0.1';
    local: false));
  V6: array [0 .. 8] of TAddrCase = ((addr: '::'; local: true), (addr: '::1'; local: true), (addr: 'fe80::1';
    local: true), (addr: 'ff02::1'; local: true), (addr: 'fd00::1'; local: true), (addr: 'fc00::1'; local: true),
    (addr: '2001:4860:4860::8888'; local: false), (addr: '::ffff:10.0.0.1'; local: true),
    (addr: '::ffff:162.159.130.234'; local: false));
var
  i: integer;
  raised: boolean;
  proxy: TUdpProxy;
begin
  proxy := TUdpProxy.Create;
  for i := 0 to High(BAD_PORTS) do
  begin
    raised := false;
    try
      proxy.Start(Default (TUdpProxyRealFuncs), '127.0.0.1', BAD_PORTS[i]);
    except
      raised := true;
    end;
    Check(raised, 'U1 proxy port ' + IntToStr(BAD_PORTS[i]) + ' is refused, not cut to 16 bits');
  end;
  proxy.Free;
  for i := 0 to High(V4) do
    Check(IsLocalOrSpecialIPv4(MakeAddr(AnsiString(V4[i].addr), 9)) = V4[i].local,
      'C4 ' + V4[i].addr + IfThen(V4[i].local, ' stays local', ' is routable'));
  for i := 0 to High(V6) do
    Check(IsLocalOrSpecialIPv6(MakeAddr6(V6[i].addr, 9)) = V6[i].local, 'C6 ' + V6[i].addr + IfThen(V6[i].local,
      ' stays local', ' is routable'));
end;

// With the production rule - no proxyLocalDestinations - datagrams to local destinations
// go out directly, and one to a routable destination goes through the proxy.
procedure TestDirect;
const
  LOCALS: array [0 .. 6] of string = ('127.0.0.1', '10.255.255.254', '172.16.255.254', '192.168.255.254',
    '169.254.255.254', '224.0.0.1', '255.255.255.255');
var
  s: TSocket;
  dst: TSockAddrIn;
  data: TBytes;
  i, n, before, echoes, resets: integer;
  Serial: cardinal;
begin
  echoes := 0;
  UdpProxy.proxyLocalDestinations := false;
  s := NewVoiceSocket;
  data := Pattern(8, 1);
  for i := 0 to High(LOCALS) do
  begin
    dst := MakeAddr(AnsiString(LOCALS[i]), 9);
    before := realSendToCalls;
    sendto(s, data[0], 8, 0, @dst, SizeOf(dst));
    Check((realSendToCalls = before + 1) and not UdpProxy.IsAssociated(s), 'E1 a datagram to ' + LOCALS[i] +
      ' goes out directly');
  end;
  // TEST-NET-2: routable as far as the rules go, and it reaches nobody.
  dst := MakeAddr('198.51.100.1', 9);
  before := realSendToCalls;
  n := sendto(s, data[0], 8, 0, @dst, SizeOf(dst));
  Check((n = 8) and (realSendToCalls = before) and UdpProxy.IsAssociated(s),
    'E2 a datagram to a routable address goes through the proxy', Format('ret %d err %d', [n, WSAGetLastError]));

  // Only a closed port of the relay ends the association, and only one that is at least 3 s old.
  Serial := UdpProxy.Serial(s);
  Sleep(3100);
  dst := MakeAddr('127.0.0.1', 9);
  sendto(s, data[0], 8, 0, @dst, SizeOf(dst));
  Sleep(100);
  resets := 0;
  DrainVoice(s, data, echoes, resets);
  Sleep(200);
  Check((resets > 0) and (UdpProxy.Serial(s) = Serial),
    'E3 a report of another closed port leaves the association alone', Format('%d reports, serial %d, %d before',
    [resets, UdpProxy.Serial(s), Serial]));
  closesocket(s);
  UdpProxy.proxyLocalDestinations := true;
end;

// The proxy answers every association and drops its control connection and relay right away
// (--close-after-associate). A new one may be made only every 3 s. The runner caps the associations
// the server saw.
procedure TestCtrlFlap;
var
  s: TSocket;
  data: TBytes;
  echoes, resets, Count: integer;
  t0, took, Serial, lastSerial: cardinal;
begin
  s := NewVoiceSocket;
  data := Pattern(47, 4);
  echoes := 0;
  resets := 0;
  Count := 0;
  lastSerial := 0;
  t0 := GetTickCount;
  while GetTickCount - t0 < 8000 do
  begin
    VoiceSend(s, data, took);
    Sleep(20);
    DrainVoice(s, data, echoes, resets);
    Serial := UdpProxy.Serial(s);
    if (Serial <> 0) and (Serial <> lastSerial) then
    begin
      Inc(Count);
      lastSerial := Serial;
    end;
  end;
  Check(echoes = 0, 'F0 nothing comes back through associations that are dropped at once',
    Format('%d echoes', [echoes]));
  Check((Count >= 2) and (Count <= 3), 'F1 they are rebuilt every 3 s', Format('%d associations in 8 s', [Count]));
  closesocket(s);
end;

// The handle WSADuplicateSocketW and WSASocketW open for the same process: what Rust's
// UdpSocket::try_clone does, and so Discord Phoenix for every voice socket.
function DuplicateInfo(s: TSocket; out info: WSAPROTOCOL_INFOW): boolean;
begin
  FillChar(info, SizeOf(info), 0);
  result := WSADuplicateSocketW(s, GetCurrentProcessId, info) = 0;
end;

function OpenDuplicate(var info: WSAPROTOCOL_INFOW): TSocket;
const
  WSA_FLAG_NO_HANDLE_INHERIT = $80;
var
  tmo: integer;
begin
  result := WSASocketW(info.iAddressFamily, info.iSocketType, info.iProtocol, @info, 0, WSA_FLAG_OVERLAPPED or
    WSA_FLAG_NO_HANDLE_INHERIT);
  tmo := 3000;
  setsockopt(result, SOL_SOCKET, SO_RCVTIMEO, PAnsiChar(@tmo), SizeOf(tmo));
end;

function Duplicate(s: TSocket): TSocket;
var
  info: WSAPROTOCOL_INFOW;
begin
  if DuplicateInfo(s, info) then
    result := OpenDuplicate(info)
  else
    result := INVALID_SOCKET;
end;

// Sends on one handle and expects the echo, unwrapped, on the other.
function CrossEcho(sender, receiver: TSocket; len: integer; seed: byte; out detail: string): boolean;
var
  data: TBytes;
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
  fromlen, n: integer;
begin
  data := Pattern(len, seed);
  n := sendto(sender, data[0], len, 0, @echoAddr, SizeOf(echoAddr));
  if n <> len then
  begin
    detail := Format('sendto ret %d err %d', [n, WSAGetLastError]);
    exit(false);
  end;
  fromlen := SizeOf(from);
  FillChar(from, SizeOf(from), 0);
  n := recvfrom(receiver, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  detail := Format('recvfrom ret %d err %d from %s', [n, WSAGetLastError, SockAddrInToString(from)]);
  result := (n = len) and SameBytes(data, @buf[0], n) and SockAddrInEquals(from, echoAddr);
end;

// A UDP socket opened from the catalogue's protocol information (WSAEnumProtocolsW), which
// is not a duplicate of anything.
function OpenFromCatalogue: TSocket;
var
  buf: array of WSAPROTOCOL_INFOW;
  len: DWORD;
  i, n: integer;
begin
  result := INVALID_SOCKET;
  len := 0;
  WSAEnumProtocolsW(nil, nil, len);
  SetLength(buf, len div SizeOf(WSAPROTOCOL_INFOW) + 1);
  len := Length(buf) * SizeOf(WSAPROTOCOL_INFOW);
  n := WSAEnumProtocolsW(nil, @buf[0], len);
  for i := 0 to n - 1 do
    if (buf[i].iAddressFamily = AF_INET) and (buf[i].iSocketType = SOCK_DGRAM) and (buf[i].iProtocol = IPPROTO_UDP) then
      exit(WSASocketW(FROM_PROTOCOL_INFO, FROM_PROTOCOL_INFO, FROM_PROTOCOL_INFO, @buf[i], 0, WSA_FLAG_OVERLAPPED));
end;

// Waits up to maxMs for the socket's association to be replaced by a new one.
function WaitNewSerial(s: TSocket; old: cardinal; maxMs: cardinal): cardinal;
var
  t0: cardinal;
begin
  t0 := GetTickCount;
  repeat
    result := UdpProxy.Serial(s);
    if (result <> 0) and (result <> old) then
      exit;
    Sleep(20);
  until GetTickCount - t0 > maxMs;
end;

// Discord Phoenix duplicates each voice socket within the process, sends on the duplicate,
// reads on the original, and later moves the reading to a further duplicate and closes the
// original. All handles of the socket are one socket to the proxy: one association, whose
// replies are unwrapped on whichever handle reads them, kept until the last handle closes.
procedure TestDup;
const
  WSA_FLAG_NO_HANDLE_INHERIT = $80;
var
  a, b, c, d, e, f, g, x, y, dx, dy, z, w, w2, p, q, ctrl: TSocket;
  info, infoX, infoY, crafted: WSAPROTOCOL_INFOW;
  entries0, handles0, pending0, n, err, fromlen, i, before: integer;
  Serial, sx, sy, s1, hflags: cardinal;
  detail: string;
  data: TBytes;
  kill: AnsiString;
  buf: array [0 .. 2000] of byte;
  from, local: TSockAddrIn;
  mode: u_long;
  fds: TFDSet;
  tv: TTimeVal;
begin
  entries0 := UdpProxy.EntryCount;
  handles0 := UdpProxy.HandleCount;
  pending0 := UdpProxy.PendingDuplicateCount;
  a := NewUdpSocket(3000);
  b := Duplicate(a);
  Check(b <> INVALID_SOCKET, 'D1 the socket is duplicated within the process', Format('err %d', [WSAGetLastError]));
  Check(SockAddrInEquals(localAddrOf(a), localAddrOf(b)), 'D1 both handles have one local port',
    SockAddrInToString(localAddrOf(a)) + ' / ' + SockAddrInToString(localAddrOf(b)));

  Check(CrossEcho(b, a, 74, 41, detail),
    'D2 sent on the duplicate, the echo arrives unwrapped on the original', detail);
  Serial := UdpProxy.Serial(b);
  Check((Serial <> 0) and (UdpProxy.Serial(a) = Serial), 'D2 both handles hold one association',
    Format('%d / %d', [UdpProxy.Serial(a), Serial]));
  // A child process started with handle inheritance must not keep the association open.
  ctrl := UdpProxy.ControlSocket(b);
  hflags := $FFFFFFFF;
  Check((ctrl <> INVALID_SOCKET) and GetHandleInformation(THandle(ctrl), hflags) and
    (hflags and HANDLE_FLAG_INHERIT = 0), 'D2 the control connection is not inheritable',
    Format('handle %d flags %d', [ctrl, hflags]));
  Check(CrossEcho(a, b, 48, 42, detail), 'D3 the other way round too', detail);
  Check(UdpProxy.Serial(a) = Serial, 'D3 still the same association');

  // Made after the association, from the duplicate; then the original is closed.
  c := Duplicate(b);
  closesocket(a);
  Check((UdpProxy.Serial(b) = Serial) and (UdpProxy.Serial(c) = Serial),
    'D4 a later duplicate joins the association, which outlives the original',
    Format('%d / %d, want %d', [UdpProxy.Serial(b), UdpProxy.Serial(c), Serial]));
  Check(CrossEcho(b, c, 47, 43, detail), 'D4 the echo arrives unwrapped on the later duplicate', detail);

  // Duplicated, and the handle closed before the duplicate is opened: the socket lives on
  // in b, so the duplicate is still one of its handles.
  Check(DuplicateInfo(c, info), 'D5 c duplicated', Format('err %d', [WSAGetLastError]));
  closesocket(c);
  d := OpenDuplicate(info);
  Check(UdpProxy.Serial(d) = Serial, 'D5 opened after its source was closed, it still joins',
    Format('%d, want %d', [UdpProxy.Serial(d), Serial]));
  Check(CrossEcho(d, b, 52, 44, detail), 'D5 and its traffic is relayed and unwrapped', detail);

  closesocket(b);
  closesocket(d);
  Check((UdpProxy.EntryCount = entries0) and not GetHandleInformation(THandle(ctrl), hflags),
    'D6 the entry and its control connection go with the socket''s last handle',
    Format('%d entries, %d before', [UdpProxy.EntryCount, entries0]));

  // The only handle closed while a duplicate of it waits: the duplicate keeps the socket
  // alive (the provider holds a handle for it), so the entry stays and the duplicate joins it.
  e := NewUdpSocket(3000);
  Check(DuplicateInfo(e, info), 'D7 e duplicated', Format('err %d', [WSAGetLastError]));
  closesocket(e);
  Check((UdpProxy.PendingDuplicateCount = pending0 + 1) and (UdpProxy.EntryCount = entries0 + 1),
    'D7 a waiting duplicate keeps the entry after its source''s last handle is closed',
    Format('%d pending, %d before; %d entries, %d before', [UdpProxy.PendingDuplicateCount, pending0,
    UdpProxy.EntryCount, entries0]));
  f := OpenDuplicate(info);
  Check((UdpProxy.EntryCount = entries0 + 1) and (UdpProxy.HandleCount = handles0 + 1) and
    (UdpProxy.PendingDuplicateCount = pending0), 'D7 and the duplicate opened then joins it',
    Format('%d entries, %d handles, %d pending', [UdpProxy.EntryCount, UdpProxy.HandleCount,
    UdpProxy.PendingDuplicateCount]));
  Check(CrossEcho(f, f, 60, 45, detail), 'D7 its traffic is relayed and unwrapped', detail);
  closesocket(f);
  Check((UdpProxy.EntryCount = entries0) and (UdpProxy.HandleCount = handles0),
    'D7 no entry or handle mapping left behind', Format('%d entries, %d before; %d handles, %d before',
    [UdpProxy.EntryCount, entries0, UdpProxy.HandleCount, handles0]));

  // Two duplicates made, the source closed, then both opened: they are one socket, so what
  // is sent on one comes back unwrapped on the other.
  e := NewUdpSocket(3000);
  Check(DuplicateInfo(e, infoX) and DuplicateInfo(e, infoY), 'D7b e duplicated twice',
    Format('err %d', [WSAGetLastError]));
  closesocket(e);
  dx := OpenDuplicate(infoX);
  dy := OpenDuplicate(infoY);
  Check(CrossEcho(dx, dy, 74, 53, detail), 'D7b both duplicates opened after the source closed are one socket', detail);
  Check((UdpProxy.Serial(dx) <> 0) and (UdpProxy.Serial(dx) = UdpProxy.Serial(dy)), 'D7b with one association',
    Format('%d / %d', [UdpProxy.Serial(dx), UdpProxy.Serial(dy)]));
  closesocket(dx);
  closesocket(dy);
  Check((UdpProxy.EntryCount = entries0) and (UdpProxy.HandleCount = handles0) and
    (UdpProxy.PendingDuplicateCount = pending0), 'D7b nothing left behind', Format('%d entries, %d handles, %d pending',
    [UdpProxy.EntryCount, UdpProxy.HandleCount, UdpProxy.PendingDuplicateCount]));

  // Two duplicates waiting to be opened at once, opened in the reverse order: each joins
  // the socket it was made from.
  x := NewUdpSocket(3000);
  y := NewUdpSocket(3000);
  Check(CrossEcho(x, x, 30, 46, detail) and CrossEcho(y, y, 31, 47, detail), 'D8 two sockets associated', detail);
  sx := UdpProxy.Serial(x);
  sy := UdpProxy.Serial(y);
  Check(DuplicateInfo(x, infoX) and DuplicateInfo(y, infoY), 'D8 both duplicated', Format('err %d', [WSAGetLastError]));
  dy := OpenDuplicate(infoY);
  dx := OpenDuplicate(infoX);
  Check((sx <> sy) and (UdpProxy.Serial(dx) = sx) and (UdpProxy.Serial(dy) = sy),
    'D8 opened in the reverse order, each joins its own socket', Format('x %d -> %d, y %d -> %d',
    [sx, UdpProxy.Serial(dx), sy, UdpProxy.Serial(dy)]));

  // A socket opened from the catalogue between a duplicate and its opening is a socket of
  // its own and leaves the duplicate waiting.
  Check(DuplicateInfo(x, info), 'D9 x duplicated again', Format('err %d', [WSAGetLastError]));
  z := OpenFromCatalogue;
  Check((z <> INVALID_SOCKET) and (UdpProxy.Serial(z) = 0), 'D9 a socket opened from the catalogue joins nothing',
    Format('socket %d err %d serial %d', [z, WSAGetLastError, UdpProxy.Serial(z)]));
  // So does a WSASocketW call that fails: Rust retries the open without
  // WSA_FLAG_NO_HANDLE_INHERIT on a system that does not know the flag.
  UdpProxy.OnSocketCreated(INVALID_SOCKET, @info);
  c := OpenDuplicate(info);
  Check(UdpProxy.Serial(c) = sx, 'D9 the duplicate opened after them still joins x',
    Format('%d, want %d', [UdpProxy.Serial(c), sx]));
  closesocket(z);
  closesocket(c);

  // The provider's reference is unique only while its duplicate exists: a later duplicate
  // with the same one replaces a stale one that was never opened, and an opening takes it.
  FillChar(crafted, SizeOf(crafted), 0);
  crafted.dwProviderReserved := $7FFF0001;
  crafted.dwCatalogEntryId := $7FFF0002;
  UdpProxy.OnSocketDuplicated(x, GetCurrentProcessId, crafted);
  UdpProxy.OnSocketDuplicated(y, GetCurrentProcessId, crafted);
  w := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  UdpProxy.OnSocketCreated(w, @crafted);
  Check(UdpProxy.Serial(w) = sy, 'D10 the newest duplicate with a reused reference wins',
    Format('%d, want y''s %d (x''s %d)', [UdpProxy.Serial(w), sy, sx]));
  w2 := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  UdpProxy.OnSocketCreated(w2, @crafted);
  Check(UdpProxy.Serial(w2) = 0, 'D10 and the stale one is gone, not left to capture a later socket',
    Format('%d', [UdpProxy.Serial(w2)]));
  closesocket(w);
  closesocket(w2);
  closesocket(x);
  closesocket(y);
  closesocket(dx);
  closesocket(dy);

  // The control connection drops: the worker rebuilds the association of the duplicated
  // socket, and the replies through the new relay are unwrapped on the other handle.
  p := NewUdpSocket(3000);
  q := Duplicate(p);
  Check(CrossEcho(q, p, 40, 48, detail), 'D11 round trip before the control connection drops', detail);
  Serial := UdpProxy.Serial(p);
  kill := 'KILLCTRL';
  sendto(q, kill[1], Length(kill), 0, @echoAddr, SizeOf(echoAddr));
  s1 := WaitNewSerial(p, Serial, 5000);
  Check((s1 <> 0) and (s1 <> Serial) and (UdpProxy.Serial(q) = s1),
    'D11 the worker rebuilds the association for both handles',
    Format('%d -> %d / %d', [Serial, s1, UdpProxy.Serial(q)]));
  data := Pattern(41, 49);
  n := sendto(q, data[0], 41, 0, @echoAddr, SizeOf(echoAddr));
  fromlen := SizeOf(from);
  FillChar(from, SizeOf(from), 0);
  if n = 41 then
    n := recvfrom(p, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 41) and SameBytes(data, @buf[0], 41) and SockAddrInEquals(from, echoAddr),
    'D11 the reply through the new relay arrives unwrapped on the original',
    Format('ret %d err %d', [n, WSAGetLastError]));
  closesocket(p);
  closesocket(q);

  // Discord Phoenix's own shape: WSASocketW sockets bound to 0.0.0.0, non-blocking; a
  // 1-byte MSG_PEEK on the sending handle sees the datagram (WSAEMSGSIZE, first byte), and
  // the original then reads it whole.
  p := WSASocketW(AF_INET, SOCK_DGRAM, IPPROTO_UDP, nil, 0, WSA_FLAG_OVERLAPPED or WSA_FLAG_NO_HANDLE_INHERIT);
  FillChar(local, SizeOf(local), 0);
  local.sin_family := AF_INET;
  bind(p, PSockAddr(@local)^, SizeOf(local));
  mode := 1;
  ioctlsocket(p, Longint(FIONBIO), mode);
  q := Duplicate(p);
  mode := 1;
  ioctlsocket(q, Longint(FIONBIO), mode);
  data := Pattern(74, 50);
  n := sendto(q, data[0], 74, 0, @echoAddr, SizeOf(echoAddr));
  Check(n = 74, 'D12 sendto on the non-blocking duplicate', Format('ret %d err %d', [n, WSAGetLastError]));
  FD_ZERO(fds);
  _FD_SET(p, fds);
  tv.tv_sec := 3;
  tv.tv_usec := 0;
  Check(select(0, @fds, nil, nil, @tv) = 1, 'D12 the original becomes readable');
  FillChar(buf, SizeOf(buf), 0);
  fromlen := SizeOf(from);
  n := recvfrom(q, buf, 1, MSG_PEEK, PSockAddr(@from)^, fromlen);
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAEMSGSIZE) and (buf[0] = data[0]) and SockAddrInEquals(from, echoAddr),
    'D12 a 1-byte peek on the duplicate: WSAEMSGSIZE with the first payload byte, from the echo server',
    Format('ret %d err %d byte %d from %s', [n, err, buf[0], SockAddrInToString(from)]));
  fromlen := SizeOf(from);
  n := recvfrom(p, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 74) and SameBytes(data, @buf[0], 74) and SockAddrInEquals(from, echoAddr),
    'D12 the original then reads the whole datagram unwrapped', Format('ret %d err %d', [n, WSAGetLastError]));
  fromlen := SizeOf(from);
  n := recvfrom(p, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAEWOULDBLOCK), 'D12 and nothing more is queued',
    Format('ret %d err %d', [n, err]));

  closesocket(p);
  closesocket(q);

  // What is not remembered: a duplicate for another process, and one the provider gave no
  // reference; and at most MAX_PENDING_DUPLICATES (64) waiting duplicates, the oldest given
  // up first. Made-up protocol information, fed to the proxy directly; a link shows as one
  // more handle mapping. Then each remaining one is opened and closed.
  g := NewUdpSocket(3000);
  FillChar(crafted, SizeOf(crafted), 0);
  crafted.dwProviderReserved := $7FFE0001;
  crafted.dwCatalogEntryId := $7FFE0002;
  UdpProxy.OnSocketDuplicated(g, GetCurrentProcessId xor $10000, crafted);
  crafted.dwProviderReserved := 0;
  UdpProxy.OnSocketDuplicated(g, GetCurrentProcessId, crafted);
  Check(UdpProxy.PendingDuplicateCount = pending0,
    'D14 duplicates for another process or without a provider reference are not remembered',
    Format('%d pending, %d before', [UdpProxy.PendingDuplicateCount, pending0]));
  for i := 0 to 64 do
  begin
    crafted.dwProviderReserved := $7FFD0000 + cardinal(i);
    UdpProxy.OnSocketDuplicated(g, GetCurrentProcessId, crafted);
  end;
  Check(UdpProxy.PendingDuplicateCount = 64, 'D14 at most 64 duplicates wait',
    Format('%d pending', [UdpProxy.PendingDuplicateCount]));
  w := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  before := UdpProxy.HandleCount;
  crafted.dwProviderReserved := $7FFD0000;
  UdpProxy.OnSocketCreated(w, @crafted);
  Check(UdpProxy.HandleCount = before, 'D14 the oldest one was given up',
    Format('%d handles, %d before', [UdpProxy.HandleCount, before]));
  w2 := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  crafted.dwProviderReserved := $7FFD0000 + 64;
  UdpProxy.OnSocketCreated(w2, @crafted);
  Check(UdpProxy.HandleCount = before + 1, 'D14 the newest one is still there',
    Format('%d handles, %d before', [UdpProxy.HandleCount, before]));
  // The waiting duplicates keep the socket's entry after every handle closes, and it goes
  // with the last of them.
  closesocket(w);
  closesocket(w2);
  closesocket(g);
  Check(UdpProxy.EntryCount = entries0 + 1, 'D14 the entry lives on while duplicates of it wait',
    Format('%d entries, %d before', [UdpProxy.EntryCount, entries0]));
  for i := 1 to 63 do
  begin
    w := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    crafted.dwProviderReserved := $7FFD0000 + cardinal(i);
    UdpProxy.OnSocketCreated(w, @crafted);
    closesocket(w);
  end;

  Check((UdpProxy.EntryCount = entries0) and (UdpProxy.HandleCount = handles0) and
    (UdpProxy.PendingDuplicateCount = pending0), 'D15 nothing left behind at the end',
    Format('%d entries, %d handles, %d pending; %d, %d, %d before', [UdpProxy.EntryCount, UdpProxy.HandleCount,
    UdpProxy.PendingDuplicateCount, entries0, handles0, pending0]));
end;

var
  dupSlowSock: TSocket;
  dupSlowRet, dupSlowErr: integer;

function DupSlowSendThread(param: pointer): DWORD; stdcall;
var
  data: TBytes;
begin
  result := 0;
  data := Pattern(70, 52);
  dupSlowRet := sendto(dupSlowSock, data[0], 70, 0, @echoAddr, SizeOf(echoAddr)); // sits in the held handshake
  dupSlowErr := WSAGetLastError;
end;

// The original handle of a duplicated socket is closed while the socket's first handshake
// is in flight on a duplicate (the server holds it for 1.5 s). The socket lives on in its
// other handles, so the association that handshake makes is kept, the datagram goes out,
// and its echo is unwrapped on a third handle, made before the send.
procedure TestDupSlow;
var
  a, b, c: TSocket;
  th: THandle;
  tid, t0: DWORD;
  entries0, n, fromlen: integer;
  data: TBytes;
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
begin
  entries0 := UdpProxy.EntryCount;
  a := NewUdpSocket(3000);
  b := Duplicate(a);
  c := Duplicate(a);
  dupSlowSock := b;
  dupSlowRet := -2;
  th := CreateThread(nil, 0, @DupSlowSendThread, nil, 0, tid);
  t0 := GetTickCount;
  while not UdpProxy.IsAssociating(b) and (GetTickCount - t0 < 1000) do
    Sleep(5);
  Check(UdpProxy.IsAssociating(b) and (dupSlowRet = -2), 'S0 the original is closed while the handshake is held',
    Format('associating %s, send returned %d', [BoolToStr(UdpProxy.IsAssociating(b), true), dupSlowRet]));
  closesocket(a);
  Join(th);
  Check(dupSlowRet = 70, 'S1 the first send goes through although the original closed during its handshake',
    Format('ret %d err %d', [dupSlowRet, dupSlowErr]));
  Check((UdpProxy.Serial(b) <> 0) and (UdpProxy.Serial(b) = UdpProxy.Serial(c)),
    'S1 and both remaining handles hold the association', Format('%d / %d', [UdpProxy.Serial(b), UdpProxy.Serial(c)]));
  data := Pattern(70, 52);
  fromlen := SizeOf(from);
  FillChar(from, SizeOf(from), 0);
  n := recvfrom(c, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 70) and SameBytes(data, @buf[0], 70) and SockAddrInEquals(from, echoAddr),
    'S2 its echo arrives unwrapped on the third handle', Format('ret %d err %d', [n, WSAGetLastError]));
  closesocket(b);
  closesocket(c);
  Check(UdpProxy.EntryCount = entries0, 'S3 the entry goes with the last handle',
    Format('%d entries, %d before', [UdpProxy.EntryCount, entries0]));
end;

// The control data of a WSASendMsg: room for a few control messages, aligned as Winsock wants.
type
  TMsgControl = record
    data: array [0 .. 31] of UInt64;
    used: integer;
  end;

const
  CMSG_DATA_OFFSET = (SizeOf(WSACMSGHDR) + SizeOf(NativeUInt) - 1) and not(SizeOf(NativeUInt) - 1);
  IP_PKTINFO_OPT = 19;
  IP_ECN_OPT = 50;
  UDP_SEND_MSG_SIZE_OPT = 2;
  IPV6_V6ONLY_OPT = 27;
  MSG_TRUNC_FLAG = $0100;
  MSG_CTRUNC_FLAG = $0200;

procedure AddControl(var c: TMsgControl; level, kind: integer; const value; size: integer);
var
  p: PByte;
begin
  p := PByte(@c.data[0]) + c.used;
  PWSACMsgHdr(p).cmsg_len := CMSG_DATA_OFFSET + size;
  PWSACMsgHdr(p).cmsg_level := level;
  PWSACMsgHdr(p).cmsg_type := kind;
  Move(value, (p + CMSG_DATA_OFFSET)^, size);
  Inc(c.used, (CMSG_DATA_OFFSET + size + SizeOf(NativeUInt) - 1) and not(SizeOf(NativeUInt) - 1));
end;

// What quinn-udp puts on every send: the ECN codepoint and the source address.
procedure AddQuinnControl(var c: TMsgControl; s: TSocket);
var
  ecn: integer;
  pktinfo: array [0 .. 1] of cardinal; // IN_PKTINFO: address, interface index
begin
  ecn := 0;
  AddControl(c, IPPROTO_IP, IP_ECN_OPT, ecn, SizeOf(ecn));
  pktinfo[0] := localAddrOf(s).sin_addr.S_addr;
  pktinfo[1] := 0;
  AddControl(c, IPPROTO_IP, IP_PKTINFO_OPT, pktinfo, SizeOf(pktinfo));
end;

function MsgSend(fn: pointer; s: TSocket; bufs: LPWSABUF; Count: DWORD; c: pointer; cLen: integer; dst: PSockAddr;
  dstLen: integer; ov: LPWSAOVERLAPPED; out sent: DWORD): integer;
type
  TSendMsg = function(s: TSocket; lpMsg: LPWSAMSG; dwFlags: DWORD; lpNumberOfBytesSent: PDWORD;
    lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
var
  msg: WSAMSG;
begin
  FillChar(msg, SizeOf(msg), 0);
  msg.name := LPSOCKADDR(dst);
  msg.namelen := dstLen;
  msg.lpBuffers := bufs;
  msg.dwBufferCount := Count;
  msg.Control.buf := c;
  msg.Control.len := cLen;
  sent := 0;
  result := TSendMsg(fn)(s, @msg, 0, @sent, ov, nil);
end;

function MsgRecv(fn: TWSARecvMsgFunc; s: TSocket; buf: PByte; len: integer; flagsIn: DWORD; out got: DWORD;
  out from: TSockAddrIn; out controlLen: ULONG; out flagsOut: DWORD; controlSize: integer = 256): integer;
var
  msg: WSAMSG;
  wb: WSABUF;
  c: TMsgControl;
begin
  FillChar(c, SizeOf(c), 0);
  FillChar(from, SizeOf(from), 0);
  wb.len := len;
  wb.buf := PAnsiChar(buf);
  FillChar(msg, SizeOf(msg), 0);
  msg.name := LPSOCKADDR(@from);
  msg.namelen := SizeOf(from);
  msg.lpBuffers := @wb;
  msg.dwBufferCount := 1;
  if controlSize > 0 then
    msg.Control.buf := @c.data[0];
  msg.Control.len := controlSize;
  msg.dwFlags := flagsIn;
  got := 9999;
  result := fn(s, @msg, @got, nil, nil);
  controlLen := msg.Control.len;
  flagsOut := msg.dwFlags;
end;

// WSASendMsg and WSARecvMsg, the calls a QUIC stack such as quinn-udp makes, both exported
// and through the pointers WSAIoctl hands out: the same path as sendto, the control data left
// behind, a UDP_SEND_MSG_SIZE carried out as one datagram per segment, and the ancillary data
// of a relayed datagram dropped while a direct one keeps it.
procedure TestMsg;
type
  TLookup = function(s: TSocket; dwIoControlCode: DWORD; lpvInBuffer: pointer; cbInBuffer: DWORD; lpvOutBuffer: pointer;
    cbOutBuffer: DWORD; var lpcbBytesReturned: DWORD; lpOverlapped: LPWSAOVERLAPPED;
    lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
var
  s, d, c6, conn: TSocket;
  sendExt: pointer;
  recvExt: TWSARecvMsgFunc;
  guid: TGUID;
  ret: DWORD;
  data, peer: TBytes;
  buf: array [0 .. 4095] of byte;
  wb: array [0 .. 1] of WSABUF;
  c: TMsgControl;
  seg: cardinal;
  sent, got, flags, xfer, oflags: DWORD;
  ctlLen: ULONG;
  from, local, mc: TSockAddrIn;
  a6: TSockAddrIn6Lite;
  calls0, msgCalls0, n, err, one, i, expected, fromlen: integer;
  ov: TWSAOverlapped;
  okAll: boolean;
  detail: string;
begin
  s := NewUdpSocket(3000);
  one := 1;
  // So that the kernel has ancillary data to hand out on every datagram.
  setsockopt(s, IPPROTO_IP, IP_PKTINFO_OPT, PAnsiChar(@one), SizeOf(one));

  // M0: the lookups hand out the wrappers for a UDP socket, and nothing else changes.
  guid := WSAID_WSASENDMSG;
  sendExt := nil;
  ret := 0;
  n := TLookup(@WSAIoctl)(s, SIO_GET_EXTENSION_FUNCTION_POINTER, @guid, SizeOf(guid), @sendExt, SizeOf(sendExt), ret,
    nil, nil);
  Check((n = 0) and (sendExt = @MyWSASendMsg) and (ret = SizeOf(pointer)),
    'M0 WSAIoctl hands out the WSASendMsg wrapper', Format('ret %d err %d', [n, WSAGetLastError]));
  guid := WSAID_WSARECVMSG;
  @recvExt := nil;
  n := TLookup(@WSAIoctl)(s, SIO_GET_EXTENSION_FUNCTION_POINTER, @guid, SizeOf(guid), @@recvExt, SizeOf(pointer), ret,
    nil, nil);
  Check((n = 0) and (@recvExt = @MyWSARecvMsg) and Assigned(RealWSARecvMsg),
    'M0 WSAIoctl hands out the WSARecvMsg wrapper and keeps the provider''s',
    Format('ret %d err %d', [n, WSAGetLastError]));
  // M1: the exported WSASendMsg, with the control data quinn-udp sends, in two buffers.
  data := Pattern(100, 11);
  wb[0].len := 40;
  wb[0].buf := @data[0];
  wb[1].len := 60;
  wb[1].buf := @data[40];
  FillChar(c, SizeOf(c), 0);
  AddQuinnControl(c, s);
  calls0 := realWSASendToCalls;
  msgCalls0 := realSendMsgCalls;
  n := MsgSend(@WSASendMsg, s, @wb[0], 2, @c.data[0], c.used, @echoAddr, SizeOf(echoAddr), nil, sent);
  err := WSAGetLastError;
  Check((n = 0) and (sent = 100), 'M1 WSASendMsg with ECN and PKTINFO is sent',
    Format('ret %d sent %d err %d', [n, sent, err]));
  Check((realWSASendToCalls - calls0 = 1) and (realSendMsgCalls = msgCalls0),
    'M1 ... through the proxy, as one datagram', Format('%d wrapped sends, %d direct', [realWSASendToCalls - calls0,
    realSendMsgCalls - msgCalls0]));
  n := MsgRecv(recvExt, s, @buf[0], SizeOf(buf), 0, got, from, ctlLen, flags);
  Check((n = 0) and (got = 100) and SameBytes(data, @buf[0], 100),
    'M1 the echo comes back through WSARecvMsg unwrapped', Format('ret %d got %d err %d', [n, got, WSAGetLastError]));
  Check(SockAddrInEquals(from, echoAddr), 'M1 ... from the echo server', SockAddrInToString(from));
  Check((ctlLen = 0) and (flags and (MSG_CTRUNC_FLAG or MSG_TRUNC_FLAG) = 0),
    'M1 ... without the ancillary data of its trip from the relay', Format('control %d flags 0x%x', [ctlLen, flags]));

  // M2: the WSASendMsg WSAIoctl handed out, read back with recvfrom.
  data := Pattern(77, 22);
  wb[0].len := 77;
  wb[0].buf := @data[0];
  calls0 := realWSASendToCalls;
  n := MsgSend(sendExt, s, @wb[0], 1, nil, 0, @echoAddr, SizeOf(echoAddr), nil, sent);
  Check((n = 0) and (sent = 77) and (realWSASendToCalls - calls0 = 1),
    'M2 the looked-up WSASendMsg goes through the proxy', Format('ret %d sent %d err %d', [n, sent, WSAGetLastError]));
  fromlen := SizeOf(from);
  n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
  Check((n = 77) and SameBytes(data, @buf[0], 77), 'M2 ... and recvfrom gets the echo unwrapped',
    Format('got %d err %d', [n, WSAGetLastError]));

  // M3: UDP_SEND_MSG_SIZE: 250 bytes in segments of 100, the second straddling the buffers.
  data := Pattern(250, 33);
  wb[0].len := 130;
  wb[0].buf := @data[0];
  wb[1].len := 120;
  wb[1].buf := @data[130];
  FillChar(c, SizeOf(c), 0);
  AddQuinnControl(c, s);
  seg := 100;
  AddControl(c, IPPROTO_UDP, UDP_SEND_MSG_SIZE_OPT, seg, SizeOf(seg));
  calls0 := realWSASendToCalls;
  n := MsgSend(sendExt, s, @wb[0], 2, @c.data[0], c.used, @echoAddr, SizeOf(echoAddr), nil, sent);
  Check((n = 0) and (sent = 250), 'M3 a segmented WSASendMsg is sent whole',
    Format('ret %d sent %d err %d', [n, sent, WSAGetLastError]));
  Check(realWSASendToCalls - calls0 = 3, 'M3 ... as three datagrams with a header each',
    Format('%d wrapped sends', [realWSASendToCalls - calls0]));
  okAll := true;
  detail := '';
  for i := 0 to 2 do
  begin
    n := MsgRecv(recvExt, s, @buf[0], SizeOf(buf), 0, got, from, ctlLen, flags);
    expected := 100;
    if i = 2 then
      expected := 50;
    if (n <> 0) or (integer(got) <> expected) or not CompareMem(@buf[0], @data[i * 100], got) then
    begin
      okAll := false;
      detail := detail + Format(' [%d: ret %d got %d err %d]', [i, n, got, WSAGetLastError]);
    end;
  end;
  Check(okAll, 'M3 ... whose echoes are the three segments in order', detail);

  // M4: a segment size no smaller than the data: one datagram.
  FillChar(c, SizeOf(c), 0);
  seg := 500;
  AddControl(c, IPPROTO_UDP, UDP_SEND_MSG_SIZE_OPT, seg, SizeOf(seg));
  calls0 := realWSASendToCalls;
  n := MsgSend(@WSASendMsg, s, @wb[0], 2, @c.data[0], c.used, @echoAddr, SizeOf(echoAddr), nil, sent);
  Check((n = 0) and (sent = 250) and (realWSASendToCalls - calls0 = 1),
    'M4 a segment size above the data: one datagram', Format('ret %d sent %d sends %d',
    [n, sent, realWSASendToCalls - calls0]));
  n := MsgRecv(recvExt, s, @buf[0], SizeOf(buf), 0, got, from, ctlLen, flags);
  Check((n = 0) and (got = 250) and SameBytes(data, @buf[0], 250), 'M4 ... echoed whole',
    Format('ret %d got %d', [n, got]));

  // M5: a control message whose length runs past the buffer is no segment size: one datagram.
  FillChar(c, SizeOf(c), 0);
  AddControl(c, IPPROTO_UDP, UDP_SEND_MSG_SIZE_OPT, seg, SizeOf(seg));
  seg := 100;
  Move(seg, (PByte(@c.data[0]) + CMSG_DATA_OFFSET)^, SizeOf(seg));
  PWSACMsgHdr(@c.data[0]).cmsg_len := c.used + 64;
  calls0 := realWSASendToCalls;
  n := MsgSend(@WSASendMsg, s, @wb[0], 2, @c.data[0], c.used, @echoAddr, SizeOf(echoAddr), nil, sent);
  Check((n = 0) and (sent = 250) and (realWSASendToCalls - calls0 = 1),
    'M5 a malformed control message is no segmenting', Format('ret %d sent %d sends %d',
    [n, sent, realWSASendToCalls - calls0]));
  n := MsgRecv(recvExt, s, @buf[0], SizeOf(buf), 0, got, from, ctlLen, flags);
  Check((n = 0) and (got = 250), 'M5 ... echoed whole', Format('ret %d got %d', [n, got]));

  // M6: a one-byte peek at a relayed datagram reports it truncated, and leaves it queued.
  data := Pattern(300, 44);
  Check(sendto(s, data[0], 300, 0, @echoAddr, SizeOf(echoAddr)) = 300, 'M6 sent');
  Sleep(200);
  n := MsgRecv(recvExt, s, @buf[0], 1, MSG_PEEK, got, from, ctlLen, flags);
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAEMSGSIZE) and (flags and MSG_TRUNC_FLAG <> 0),
    'M6 a 1-byte WSARecvMsg peek: WSAEMSGSIZE with MSG_TRUNC', Format('ret %d err %d flags 0x%x', [n, err, flags]));
  n := MsgRecv(recvExt, s, @buf[0], SizeOf(buf), 0, got, from, ctlLen, flags);
  Check((n = 0) and (got = 300) and SameBytes(data, @buf[0], 300) and (flags and MSG_TRUNC_FLAG = 0),
    'M6 ... and the datagram is still there, whole', Format('ret %d got %d flags 0x%x', [n, got, flags]));
  // A relayed datagram larger than the buffer: the payload part that fits, WSAEMSGSIZE, MSG_TRUNC.
  Check(sendto(s, data[0], 300, 0, @echoAddr, SizeOf(echoAddr)) = 300, 'M6 sent again');
  n := MsgRecv(recvExt, s, @buf[0], 295, 0, got, from, ctlLen, flags); // the header makes it 310 on the wire
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAEMSGSIZE) and (got = 295) and SameBytes(Copy(data, 0, 295), @buf[0], 295) and
    (flags and MSG_TRUNC_FLAG <> 0), 'M6 a relayed datagram too big for the buffer is cut where the payload is',
    Format('ret %d err %d got %d flags 0x%x', [n, err, got, flags]));
  // No or too little room for the ancillary data, which a relayed datagram loses anyway.
  for i := 0 to 1 do
  begin
    sendto(s, data[0], 300, 0, @echoAddr, SizeOf(echoAddr));
    FillChar(buf, SizeOf(buf), $EE);
    n := MsgRecv(recvExt, s, @buf[0], SizeOf(buf), 0, got, from, ctlLen, flags, i * 16);
    Check((n = 0) and (got = 300) and SameBytes(data, @buf[0], 300) and (buf[300] = $EE) and (ctlLen = 0) and
      (flags = 0), Format('M6 a relayed datagram is whole with %d bytes for the ancillary data', [i * 16]),
      Format('ret %d err %d got %d control %d flags 0x%x', [n, WSAGetLastError, got, ctlLen, flags]));
  end;

  // M7: a datagram that did not come through the relay keeps its ancillary data.
  d := NewUdpSocket(3000);
  peer := Pattern(33, 55);
  local := localAddrOf(s);
  Check(RealSendTo(d, @peer[0], 33, 0, @local, SizeOf(local)) = 33, 'M7 sent directly');
  n := MsgRecv(recvExt, s, @buf[0], SizeOf(buf), 0, got, from, ctlLen, flags);
  Check((n = 0) and (got = 33) and SameBytes(peer, @buf[0], 33) and SockAddrInEquals(from, localAddrOf(d)),
    'M7 a direct datagram arrives as it is', Format('ret %d got %d from %s', [n, got, SockAddrInToString(from)]));
  Check(ctlLen > 0, 'M7 ... with its ancillary data', Format('control %d', [ctlLen]));
  RealSendTo(d, @peer[0], 33, 0, @local, SizeOf(local));
  FillChar(buf, SizeOf(buf), $EE);
  n := MsgRecv(recvExt, s, @buf[0], SizeOf(buf), 0, got, from, ctlLen, flags, 16);
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAEMSGSIZE) and (got = 33) and SameBytes(peer, @buf[0], 33) and (buf[33] = $EE)
    and (flags = MSG_CTRUNC_FLAG), 'M7 ... and without room for it only that is reported as cut',
    Format('ret %d err %d got %d flags 0x%x', [n, err, got, flags]));
  closesocket(d);

  // M8: overlapped. A segmented one is refused before anything leaves; a plain one goes through.
  FillChar(c, SizeOf(c), 0);
  seg := 100;
  AddControl(c, IPPROTO_UDP, UDP_SEND_MSG_SIZE_OPT, seg, SizeOf(seg));
  data := Pattern(250, 66);
  wb[0].len := 250;
  wb[0].buf := @data[0];
  FillChar(ov, SizeOf(ov), 0);
  ov.hEvent := WSACreateEvent;
  calls0 := realWSASendToCalls;
  msgCalls0 := realSendMsgCalls;
  n := MsgSend(@WSASendMsg, s, @wb[0], 1, @c.data[0], c.used, @echoAddr, SizeOf(echoAddr), @ov, sent);
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAEOPNOTSUPP) and (realWSASendToCalls = calls0) and
    (realSendMsgCalls = msgCalls0), 'M8 an overlapped segmented WSASendMsg is refused, nothing sent',
    Format('ret %d err %d', [n, err]));
  n := MsgSend(@WSASendMsg, s, @wb[0], 1, nil, 0, @echoAddr, SizeOf(echoAddr), @ov, sent);
  err := WSAGetLastError;
  xfer := 0;
  oflags := 0;
  Check(((n = 0) or (err = WSA_IO_PENDING)) and WSAGetOverlappedResult(s, @ov, xfer, true, oflags),
    'M8 a plain overlapped WSASendMsg completes', Format('ret %d err %d', [n, err]));
  Check((realWSASendToCalls - calls0 = 1) and (realSendMsgCalls = msgCalls0), 'M8 ... as one wrapped datagram',
    Format('%d wrapped sends, %d direct', [realWSASendToCalls - calls0, realSendMsgCalls - msgCalls0]));
  n := MsgRecv(recvExt, s, @buf[0], SizeOf(buf), 0, got, from, ctlLen, flags);
  Check((n = 0) and (got = 250) and SameBytes(data, @buf[0], 250) and SockAddrInEquals(from, echoAddr) and (ctlLen = 0),
    'M8 ... whose echo comes back through the relay', Format('ret %d got %d control %d', [n, got, ctlLen]));
  WSACloseEvent(ov.hEvent);

  // M9: what is not the proxy's passes on untouched: multicast, and a connected socket that
  // gives no address at all.
  msgCalls0 := realSendMsgCalls;
  calls0 := realWSASendToCalls;
  mc := MakeAddr('239.255.42.99', 9);
  MsgSend(@WSASendMsg, s, @wb[0], 1, nil, 0, @mc, SizeOf(mc), nil, sent);
  conn := NewUdpSocket(3000);
  connect(conn, PSockAddr(@echoAddr)^, SizeOf(echoAddr));
  MsgSend(@WSASendMsg, conn, @wb[0], 1, nil, 0, nil, 0, nil, sent);
  Check((realSendMsgCalls - msgCalls0 = 2) and (realWSASendToCalls = calls0),
    'M9 multicast and a connected socket pass through', Format('%d direct, %d wrapped', [realSendMsgCalls - msgCalls0,
    realWSASendToCalls - calls0]));
  closesocket(conn);

  // M10: a routable IPv6 destination is refused, as on sendto.
  c6 := socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP);
  a6 := MakeAddr6('2001:db8::1', 9);
  msgCalls0 := realSendMsgCalls;
  n := MsgSend(@WSASendMsg, c6, @wb[0], 1, nil, 0, PSockAddr(@a6), SizeOf(a6), nil, sent);
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAENETUNREACH) and (realSendMsgCalls = msgCalls0),
    'M10 a routable IPv6 WSASendMsg is refused', Format('ret %d err %d', [n, err]));
  closesocket(c6);
  // An IPv4 address written as IPv6 on a dual-stack socket is refused as well, not sent directly.
  c6 := socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP);
  one := 0;
  setsockopt(c6, IPPROTO_IPV6, IPV6_V6ONLY_OPT, PAnsiChar(@one), SizeOf(one));
  a6 := MakeAddr6('::ffff:192.0.2.1', 9);
  msgCalls0 := realSendMsgCalls;
  n := MsgSend(@WSASendMsg, c6, @wb[0], 1, nil, 0, PSockAddr(@a6), SizeOf(a6), nil, sent);
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAENETUNREACH) and (realSendMsgCalls = msgCalls0),
    'M10 ... and so is an IPv4-mapped one from a dual-stack socket', Format('ret %d err %d', [n, err]));
  closesocket(c6);

  // M12: a datagram with no payload is one buffer of length 0, and goes through the proxy like
  // any other; with no buffers at all Windows itself refuses the call (WSAEINVAL) and nothing
  // leaves, which the mode leaves as it is.
  calls0 := realWSASendToCalls;
  msgCalls0 := realSendMsgCalls;
  wb[0].len := 0;
  wb[0].buf := @data[0];
  n := MsgSend(@WSASendMsg, s, @wb[0], 1, nil, 0, @echoAddr, SizeOf(echoAddr), nil, sent);
  err := WSAGetLastError;
  Check((n = 0) and (sent = 0) and (realWSASendToCalls - calls0 = 1) and (realSendMsgCalls = msgCalls0),
    'M12 an empty WSASendMsg datagram goes through the proxy', Format('ret %d err %d sends %d direct %d',
    [n, err, realWSASendToCalls - calls0, realSendMsgCalls - msgCalls0]));
  n := MsgRecv(recvExt, s, @buf[0], SizeOf(buf), 0, got, from, ctlLen, flags);
  Check((n = 0) and (got = 0) and SockAddrInEquals(from, echoAddr), 'M12 ... and its empty echo comes back',
    Format('ret %d got %d err %d from %s', [n, got, WSAGetLastError, SockAddrInToString(from)]));
  calls0 := realWSASendToCalls;
  n := MsgSend(@WSASendMsg, s, nil, 0, nil, 0, @echoAddr, SizeOf(echoAddr), nil, sent);
  err := WSAGetLastError;
  Check((n = SOCKET_ERROR) and (err = WSAEINVAL) and (realWSASendToCalls = calls0),
    'M12 a WSASendMsg without buffers fails as Windows fails it, nothing sent', Format('ret %d err %d', [n, err]));

  closesocket(s);
  Check(UdpProxy.EntryCount = 0, 'M11 nothing is left behind', Format('%d entries', [UdpProxy.EntryCount]));
end;

// Phoenix's Go Live: on a duplicated non-blocking socket, sendto and then one WSASendMsg with 39000
// bytes, an ECN mark and a segment size of 1200, which must leave as 32 datagrams of 1200 bytes and
// one of 600. Meanwhile the receiving handle is replaced by a new duplicate, as Phoenix does, and
// everything must come back on it unwrapped and in order.
procedure TestGoLive;
const
  TOTAL = 39000;
  seg = 1200;
var
  a, b, c: TSocket;
  data, voice: TBytes;
  buf: array [0 .. 2000] of byte;
  wb: array [0 .. 1] of WSABUF;
  ctl: TMsgControl;
  segSize: cardinal;
  one, size, n, got, calls0, i, fromlen, bad: integer;
  sent, t0: DWORD;
  from: TSockAddrIn;
begin
  a := NewVoiceSocket;
  size := 1048576;
  setsockopt(a, SOL_SOCKET, SO_RCVBUF, PAnsiChar(@size), SizeOf(size));
  b := Duplicate(a);
  voice := Pattern(74, 5);
  n := sendto(b, voice[0], 74, 0, @echoAddr, SizeOf(echoAddr));
  Check(n = 74, 'G1 sendto on the duplicate', Format('ret %d err %d', [n, WSAGetLastError]));
  data := Pattern(TOTAL, 9);
  wb[0].len := 5000; // a segment that spans two buffers
  wb[0].buf := @data[0];
  wb[1].len := TOTAL - 5000;
  wb[1].buf := @data[5000];
  FillChar(ctl, SizeOf(ctl), 0);
  one := 1;
  AddControl(ctl, IPPROTO_IP, IP_ECN_OPT, one, SizeOf(one));
  segSize := seg;
  AddControl(ctl, IPPROTO_UDP, UDP_SEND_MSG_SIZE_OPT, segSize, SizeOf(segSize));
  calls0 := realWSASendToCalls;
  n := MsgSend(@WSASendMsg, b, @wb[0], 2, @ctl.data, ctl.used, @echoAddr, SizeOf(echoAddr), nil, sent);
  Check((n = 0) and (sent = TOTAL), 'G2 one WSASendMsg of 39000 bytes',
    Format('ret %d err %d sent %d', [n, WSAGetLastError, sent]));
  bad := 0;
  for i := 0 to 32 do
    if wrappedSizes[(calls0 + i) and 63] <> Min(seg, TOTAL - i * seg) + SOCKS5_UDP_HEADER_SIZE_IPV4 then
      Inc(bad);
  Check((realWSASendToCalls - calls0 = 33) and (bad = 0), 'G3 leaves as 32 datagrams of 1200 bytes and one of 600',
    Format('%d datagrams, %d of a wrong size', [realWSASendToCalls - calls0, bad]));

  c := Duplicate(b);
  closesocket(a);
  got := -1; // the voice datagram comes first
  bad := 0;
  t0 := GetTickCount;
  while (got < TOTAL) and (GetTickCount - t0 < 3000) do
  begin
    fromlen := SizeOf(from);
    n := recvfrom(c, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
    if n < 0 then
      Sleep(1)
    else if got < 0 then
    begin
      if not SameBytes(voice, @buf[0], n) then
        Inc(bad);
      got := 0;
    end
    else
    begin
      if (got + n > TOTAL) or not CompareMem(@buf[0], @data[got], n) or not SockAddrInEquals(from, echoAddr) then
        Inc(bad);
      Inc(got, n);
    end;
  end;
  Check((got = TOTAL) and (bad = 0), 'G4 all of it arrives unwrapped and in order on the new duplicate',
    Format('%d bytes, %d bad', [got, bad]));
  closesocket(b);
  closesocket(c);
end;

// Phoenix's region test: one socket sends 8 bytes to each of 25 servers at once and never again. The
// proxy takes 600 ms to associate (--slow-associate), and none may be lost.
procedure TestRegions;
var
  s: TSocket;
  data: TBytes;
  buf: array [0 .. 100] of byte;
  region, from: TSockAddrIn;
  i, sent, echoes, n, fromlen: integer;
  answered: set of byte;
begin
  s := NewVoiceSocket;
  data := Pattern(8, 5);
  sent := 0;
  for i := 1 to 25 do
  begin
    data[0] := i;
    region := MakeAddr(AnsiString(Format('192.0.2.%d', [i])), 50000 + i);
    if sendto(s, data[0], 8, 0, @region, SizeOf(region)) = 8 then
      Inc(sent);
  end;
  Sleep(500);
  echoes := 0;
  answered := [];
  repeat
    fromlen := SizeOf(from);
    n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
    if n < 0 then
      break;
    Inc(echoes);
    region := MakeAddr(AnsiString(Format('192.0.2.%d', [buf[0]])), 50000 + buf[0]);
    if (n = 8) and SockAddrInEquals(from, region) then
      Include(answered, buf[0]);
  until false;
  Check((sent = 25) and (echoes = 25) and (answered = [1 .. 25]), 'Q1 every region is pinged and answers once',
    Format('%d sent, %d answers', [sent, echoes]));
  closesocket(s);
end;

// Overlapped sends the kernel really leaves pending (SO_SNDBUF = 0), counted at the trampoline: every
// datagram must arrive intact although the call that sent it has long returned.
procedure TestPending;
const
  Count = 200;
type
  TSlot = record
    ov: TWSAOverlapped;
    data: TBytes;
  end;
var
  s: TSocket;
  slots: array of TSlot;
  wb: WSABUF;
  i, zero, size, n, accepted, intact, fromlen: integer;
  sent, flags, t0: DWORD;
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
  seen: array [0 .. Count - 1] of boolean;
begin
  s := NewVoiceSocket;
  zero := 0;
  setsockopt(s, SOL_SOCKET, SO_SNDBUF, PAnsiChar(@zero), SizeOf(zero));
  size := 1048576;
  setsockopt(s, SOL_SOCKET, SO_RCVBUF, PAnsiChar(@size), SizeOf(size));
  SetLength(slots, Count);
  accepted := 0;
  for i := 0 to Count - 1 do
  begin
    slots[i].data := Pattern(1000, i);
    wb.len := 1000;
    wb.buf := @slots[i].data[0];
    n := WSASendTo(s, @wb, 1, @sent, 0, PSockAddr(@echoAddr)^, SizeOf(echoAddr), @slots[i].ov, nil);
    if (n = 0) or (WSAGetLastError = WSA_IO_PENDING) then
      Inc(accepted);
    if i mod 20 = 19 then
      Sleep(5); // the test server reads one datagram at a time
  end;
  for i := 0 to Count - 1 do
    WSAGetOverlappedResult(s, @slots[i].ov, sent, true, flags);
  Check(accepted = Count, 'P1 every send is accepted', Format('%d of %d', [accepted, Count]));
  Check(realPendingSends > 0, 'P2 the kernel really left sends pending', Format('%d', [realPendingSends]));
  FillChar(seen, SizeOf(seen), 0);
  intact := 0;
  t0 := GetTickCount;
  while (intact < Count) and (GetTickCount - t0 < 3000) do
  begin
    fromlen := SizeOf(from);
    n := recvfrom(s, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
    if n < 0 then
    begin
      Sleep(1);
      continue;
    end;
    i := buf[0];
    if (i < Count) and not seen[i] and SameBytes(slots[i].data, @buf[0], n) then
    begin
      seen[i] := true;
      Inc(intact);
    end;
  end;
  Check(intact = Count, 'P3 and every datagram arrives intact', Format('%d of %d', [intact, Count]));
  closesocket(s);
end;

// The relay's port closes while the control connection stays open (--kill-relay-after), as some proxies
// do. Electron's socket gets port-unreachable reports and must have a new association soon; the runner
// checks that the server saw exactly two.
procedure TestRelayDeath;
var
  s: TSocket;
  data: TBytes;
  took, t0, last, longest: cardinal;
  echoes, resets, before: integer;
begin
  s := NewVoiceSocket;
  data := Pattern(80, 3);
  echoes := 0;
  resets := 0;
  longest := 0;
  t0 := GetTickCount;
  last := t0;
  while GetTickCount - t0 < 9000 do
  begin
    VoiceSend(s, data, took);
    Sleep(20);
    before := echoes;
    DrainVoice(s, data, echoes, resets);
    if echoes > before then
      last := GetTickCount;
    if GetTickCount - last > longest then
      longest := GetTickCount - last;
  end;
  Check((resets > 0) and (longest < 3500), 'L1 voice comes back after the relay died',
    Format('%d echoes, %d resets, longest silence %d ms', [echoes, resets, longest]));
  closesocket(s);
end;

// A datagram from the relay whose SOCKS5 header cannot be read (--bad-frames) never reaches the
// application, and does not stop a reader that peeks first, as Phoenix does on the sending handle.
procedure TestBadFrames;
var
  a, b: TSocket;
  data: TBytes;
  buf: array [0 .. 2000] of byte;
  from: TSockAddrIn;
  i, n, err, fromlen, one: integer;
  recvExt: TWSARecvMsgFunc;
  guid: TGUID;
  got, flags: DWORD;
  ctlLen: ULONG;
begin
  a := NewVoiceSocket;
  one := 1;
  setsockopt(a, IPPROTO_IP, IP_PKTINFO_OPT, PAnsiChar(@one), SizeOf(one));
  guid := WSAID_WSARECVMSG;
  WSAIoctl(a, SIO_GET_EXTENSION_FUNCTION_POINTER, @guid, SizeOf(guid), @@recvExt, SizeOf(pointer), got, nil, nil);
  b := Duplicate(a);
  data := Pattern(50, 10);
  // The server spoils replies after the first good one: reply 2 has an unreadable datagram before it.
  for i := 1 to 2 do
  begin
    sendto(b, data[0], 50, 0, @echoAddr, SizeOf(echoAddr));
    Sleep(200);
    FillChar(buf, SizeOf(buf), $EE);
    FillChar(from, SizeOf(from), 0);
    fromlen := SizeOf(from);
    n := recvfrom(b, buf, 1, MSG_PEEK, PSockAddr(@from)^, fromlen);
    err := WSAGetLastError;
    Check((n = SOCKET_ERROR) and (err = WSAEMSGSIZE), 'B' + IntToStr(i) + ' a 1-byte peek says that something is there',
      Format('ret %d err %d', [n, err]));
    if i = 2 then
    begin
      Check((buf[0] = $EE) and (from.sin_port = 0), 'B2 and shows nothing of the unreadable datagram');
      n := MsgRecv(recvExt, b, @buf[0], 1, MSG_PEEK, got, from, ctlLen, flags);
      err := WSAGetLastError;
      Check((n = SOCKET_ERROR) and (err = WSAEMSGSIZE) and (got = 0) and (ctlLen = 0) and (buf[0] = $EE) and
        (from.sin_port = 0), 'B2 nor does a peek with WSARecvMsg', Format('ret %d err %d got %d control %d',
        [n, err, got, ctlLen]));
    end;
    fromlen := SizeOf(from);
    n := recvfrom(a, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromlen);
    Check((n = 50) and SameBytes(data, @buf[0], 50) and SockAddrInEquals(from, echoAddr),
      'B' + IntToStr(i) + ' the read on the other handle gives the good one',
      Format('ret %d err %d', [n, WSAGetLastError]));
  end;
  closesocket(a);
  closesocket(b);
end;

var
  wsa: TWSAData;
  realFuncs: TUdpProxyRealFuncs;
  scenario, proxyHost: string;
  proxyPort, echoPort: integer;

begin
  IsMultiThread := true; // CreateThread below does not set it
  WSAStartup($202, wsa);
  scenario := ParamStr(1);
  proxyHost := ParamStr(2);
  proxyPort := StrToIntDef(ParamStr(3), 1080);
  echoPort := StrToIntDef(ParamStr(4), 40100);
  echoAddr := MakeAddr('127.0.0.1', echoPort);

  RealSocket := InterceptCreate(@socket, @MySocket, nil);
  RealWSASocketW := InterceptCreate(@WSASocketW, @MyWSASocketW, nil);
  RealWSADuplicateSocketW := InterceptCreate(@WSADuplicateSocketW, @MyWSADuplicateSocketW, nil);
  RealWSASendTo := InterceptCreate(@WSASendTo, @MyWSASendTo, nil);
  RealSendTo := InterceptCreate(@sendto, @MySendTo, nil);
  RealRecvFrom := InterceptCreate(@recvfrom, @MyRecvFrom, nil);
  RealWSARecvFrom := InterceptCreate(@WSARecvFrom, @MyWSARecvFrom, nil);
  RealCloseSocket := InterceptCreate(@closesocket, @MyCloseSocket, nil);
  RealWSASendMsg := InterceptCreate(@WSASendMsg, @MyWSASendMsg, nil);
  RealWSAIoctl := InterceptCreate(@WSAIoctl, @MyWSAIoctl, nil);

  realFuncs.socket := RealSocket;
  realFuncs.closesocket := RealCloseSocket;
  realFuncs.send := @send; // send/recv are not hooked in this harness
  realFuncs.recv := @recv;
  realFuncs.WSASendTo := CountingWSASendTo;
  realFuncs.WSARecvFrom := RealWSARecvFrom;

  UdpProxy := TTestUdpProxy.Create;
  UdpProxy.Start(realFuncs, proxyHost, proxyPort);
  UdpProxy.proxyLocalDestinations := true;

  if scenario = 'basic' then
    TestBasic
  else if scenario = 'overlapped' then
    TestOverlapped
  else if scenario = 'connected' then
    TestConnected
  else if scenario = 'recover' then
    TestRecover
  else if scenario = 'idlerecover' then
    TestIdleRecover
  else if scenario = 'closereuse' then
    TestCloseReuse
  else if scenario = 'ipv6' then
    TestIPv6
  else if scenario = 'slowassoc' then
    TestSlowAssoc
  else if scenario = 'churn' then
    TestChurn
  else if scenario = 'down' then
    TestDown
  else if scenario = 'killctrl' then
    TestKillCtrl
  else if scenario = 'hostname' then
    TestHostname
  else if scenario = 'stall' then
    TestStall
  else if scenario = 'rules' then
    TestRules
  else if scenario = 'direct' then
    TestDirect
  else if scenario = 'ctrlflap' then
    TestCtrlFlap
  else if scenario = 'dup' then
    TestDup
  else if scenario = 'dupslow' then
    TestDupSlow
  else if scenario = 'msg' then
    TestMsg
  else if scenario = 'golive' then
    TestGoLive
  else if scenario = 'regions' then
    TestRegions
  else if scenario = 'pending' then
    TestPending
  else if scenario = 'relaydeath' then
    TestRelayDeath
  else if scenario = 'badframes' then
    TestBadFrames
  else
    // Must be a failure, not a note: a mistyped name would otherwise print ALL PASSED
    // and exit 0, which is the most convincing false green there is.
    Check(false, 'unknown scenario "' + scenario + '"');

  if overlappedSends > 0 then
    Check(overlappedOnStack = 0, 'no overlapped send handed the kernel a header on the sender''s stack',
      Format('%d of %d overlapped sends did', [overlappedOnStack, overlappedSends]));

  // The worker must stop and be joined: a missing line below means that it hangs.
  if Assigned(UdpProxy) then
  begin
    UdpProxy.Free;
    UdpProxy := nil;
    Writeln('teardown: proxy freed, worker joined cleanly');
  end;

  if failures = 0 then
    Writeln('ALL PASSED')
  else
    Writeln('FAILURES: ', failures);
  ExitCode := failures;

end.
