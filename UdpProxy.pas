unit UdpProxy;

// Relays outgoing IPv4 UDP through SOCKS5 (RFC 1928 UDP ASSOCIATE), one control TCP connection
// and relay endpoint per application socket.
//
// Client specifics observed in live traffic.
//
// Phoenix sends voice via sendto and video/Go Live via synchronous WSASendMsg with
// UDP_SEND_MSG_SIZE (one call segmented into many datagrams, each needing its own SOCKS5 header).
// Every media socket is duplicated in-process (WSADuplicateSocket) with sends on one handle,
// reads on another, and handle rotation mid-call, so proxy state is tracked per underlying socket.
// Its region probe sends 25 pings in one burst with no retries.
//
// Electron sends voice via overlapped WSASendTo; the 10-byte SOCKS5 header buffers are kept
// permanently because the kernel may read them after WSASendTo returns.
//
// Both receive synchronously via recvfrom / WSARecvFrom.
//
// Routing policy: local destinations and connect()-ed UDP sockets (such as Chromium's DNS sockets,
// where Windows would drop replies from a relay IP) pass through directly. All other UDP is either
// relayed or refused with WSAENETUNREACH (while unassociated, on init failure, or for IPv6).
//
// The first send on a socket runs the handshake inline so initial packets are not lost; a single
// worker thread monitors control connections and reconnects thereafter.

interface

uses
  System.SysUtils,
  System.Math,
  System.Generics.Collections,
  System.SyncObjs,
  Winapi.Windows,
  Winapi.Winsock2,
  ProxyTranslator,
  Socks5;

type
  TSocketFunc = function(af, type_, protocol: integer): TSocket; stdcall;
  TCloseSocketFunc = function(s: TSocket): integer; stdcall;
  TRecvFromFunc = function(s: TSocket; buf: pointer; len, flags: integer; from: PSockAddr; fromlen: PInteger)
    : integer; stdcall;
  TWSASendToFunc = function(s: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: PDWORD;
    dwFlags: DWORD; const lpTo: TSockAddr; iTolen: integer; lpOverlapped: LPWSAOVERLAPPED;
    lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
  TWSARecvFromFunc = function(s: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesRecvd: PDWORD;
    lpFlags: PDWORD; lpFrom: PSockAddr; lpFromlen: PInteger; lpOverlapped: LPWSAOVERLAPPED;
    lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;

  TWSARecvMsgFunc = function(s: TSocket; lpMsg: LPWSAMSG; lpdwNumberOfBytesRecvd: PDWORD; lpOverlapped: LPWSAOVERLAPPED;
    lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
  TWSAIoctlFunc = function(s: TSocket; dwIoControlCode: DWORD; lpvInBuffer: pointer; cbInBuffer: DWORD;
    lpvOutBuffer: pointer; cbOutBuffer: DWORD; lpcbBytesReturned: PDWORD; lpOverlapped: LPWSAOVERLAPPED;
    lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;

  // Winapi.Winsock2 lacks sockaddr_in6
  PSockAddrIn6Lite = ^TSockAddrIn6Lite;

  TSockAddrIn6Lite = packed record
    sin6_family: word;
    sin6_port: word;
    sin6_flowinfo: cardinal;
    sin6_addr: array [0 .. 15] of byte;
    sin6_scope_id: cardinal;
  end;

  TUdpProxyRealFuncs = record
    socket: TSocketFunc;
    closesocket: TCloseSocketFunc;
    send: TRealSendFn;
    recv: TRealRecvFn;
    WSASendTo: TWSASendToFunc;
    WSARecvFrom: TWSARecvFromFunc;
  end;

  // Keyed by a monotonic id (never reused) so a late handshake cannot attach to a recycled TSocket.
  TUdpProxyEntry = record
    id: cardinal;
    sock: TSocket; // initial handle, for trace messages only
    requested: boolean;
    tried: boolean; // true once initial handshake finishes and worker takes over
    ctrlSock: TSocket;
    relay: TSockAddrIn;
    previousRelay: TSockAddrIn; // kept to unwrap packets still queued after a reconnect
    associatedTick: int64;
  end;

  // Same-process WSADuplicateSocket awaiting WSASocket; holds the entry alive until opened.
  TPendingDuplicate = record
    id: cardinal;
    catalogId: DWORD;
    reserved: DWORD;
  end;

  PSendHeader = ^TSendHeader;
  TSendHeader = array [0 .. SOCKS5_UDP_HEADER_SIZE_IPV4 - 1] of byte;

  TUdpSendRoute = (usrPass, usrRefused, usrProxy);

  // Handlers return True if serviced (setting res and WSAGetLastError), False to pass through.
  TUdpProxy = class
  protected
    cs: TCriticalSection;
    entries: TDictionary<cardinal, TUdpProxyEntry>;
    handleIds: TDictionary<TSocket, cardinal>;
    pendingDups: TList<TPendingDuplicate>;
    sendHeaders: TDictionary<UInt64, PSendHeader>;
    idCounter: cardinal;
    real: TUdpProxyRealFuncs;
    proxyHost: AnsiString;
    proxyPort: word;
    started: boolean;
    lastFailureTick: int64;
    wakeEvent, stopEvent, workerHandle: THandle;

    function IsDirectDestination(const dst: TSockAddrIn): boolean; virtual;
    function EntryOf(sock: TSocket): TUdpProxyEntry;
    procedure DropIfUnused(id: cardinal);
    procedure Forget(sock: TSocket);
    function TakePending(const info: WSAPROTOCOL_INFOW; out id: cardinal): boolean;
    function IsRequested(sock: TSocket; out id: cardinal): boolean;
    function IsRelayOf(id: cardinal; const addr: TSockAddrIn): boolean;
    procedure DropRelay(id: cardinal);
    function RequestRelay(sock: TSocket; out relay: TSockAddrIn): boolean;
    function TriedIds: TArray<cardinal>;
    function Associate(out ctrl: TSocket; out relay: TSockAddrIn): string;
    procedure Visit(id: cardinal);
    procedure WorkerLoop;
    function KeptHeader(const dst: TSockAddrIn): PAnsiChar;
    function RouteSend(sock: TSocket; lpTo: PSockAddr; iTolen: integer; out dst, relay: TSockAddrIn): TUdpSendRoute;
    function SendWrapped(sock: TSocket; const msg: WSAMSG; offset, len, dwFlags: DWORD; const dst, relay: TSockAddrIn;
      lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer;
  public
    // Refuses routable UDP until Start succeeds.
    constructor Create;
    destructor Destroy; override; // used by tests only; never called on DLL unload
    procedure Start(const realFuncs: TUdpProxyRealFuncs; const host: string; port: integer);

    function HandleWSASendMsg(sock: TSocket; lpMsg: LPWSAMSG; dwFlags: DWORD; lpNumberOfBytesSent: PDWORD;
      lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE; out res: integer)
      : boolean;
    function HandleWSASendTo(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: PDWORD;
      dwFlags: DWORD; lpTo: PSockAddr; iTolen: integer; lpOverlapped: LPWSAOVERLAPPED;
      lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE; out res: integer): boolean;
    function HandleSendTo(sock: TSocket; buf: pointer; len, flags: integer; toaddr: PSockAddr; tolen: integer;
      out res: integer): boolean;
    function HandleWSARecvFrom(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesRecvd: PDWORD;
      lpFlags: PDWORD; lpFrom: PSockAddr; lpFromlen: PInteger; lpOverlapped: LPWSAOVERLAPPED; out res: integer)
      : boolean;
    function HandleWSARecvMsg(sock: TSocket; lpMsg: LPWSAMSG; lpNumberOfBytesRecvd: PDWORD;
      lpOverlapped: LPWSAOVERLAPPED; recvMsg: TWSARecvMsgFunc; out res: integer): boolean;
    function HandleRecvFrom(sock: TSocket; buf: pointer; len, flags: integer; from: PSockAddr; fromlen: PInteger;
      out res: integer): boolean;

    procedure OnSocketCreated(sock: TSocket; info: LPWSAPROTOCOL_INFOW = nil);
    procedure OnSocketDuplicated(sock: TSocket; processId: DWORD; const info: WSAPROTOCOL_INFOW);
    procedure OnCloseSocket(sock: TSocket);
  end;

procedure UdpProxyTrace(const msg: string);

function IsLocalOrSpecialIPv4(const dst: TSockAddrIn): boolean;
function IsLocalOrSpecialIPv6(const dst: TSockAddrIn6Lite): boolean;

const
  WSAID_WSASENDMSG: TGUID = '{A441E712-754F-43CA-84A7-0DEE44CF606D}';
  WSAID_WSARECVMSG: TGUID = '{F689D7C8-6F1F-436B-8A53-E54FE351C322}';

implementation

const
  ASSOCIATE_TIMEOUT_MS = 4000;
  RETRY_INTERVAL_MS = 3000; // cooldown per socket and globally after any handshake failure
  VISIT_INTERVAL_MS = 500;
  MAX_PENDING_DUPLICATES = 64;
  // ws2def.h / ws2ipdef.h constants missing in Delphi RTL
  MSG_TRUNC = $0100;
  MSG_CTRUNC = $0200;
  UDP_SEND_MSG_SIZE = 2;
  UDP_RECV_MAX_COALESCED_SIZE = 3;

procedure UdpProxyTrace(const msg: string);
begin
  OutputDebugStringW(PChar('[drover] UDP proxy: ' + msg));
end;

function IsLocalOrSpecialIPv4(const dst: TSockAddrIn): boolean;
var
  ip: cardinal;
begin
  ip := ntohl(dst.sin_addr.S_addr);
  result := (ip = 0) or (ip = $FFFFFFFF) or ((ip and $F0000000) = $E0000000) or // 224/4
    ((ip and $FF000000) = $7F000000) or // 127/8
    ((ip and $FF000000) = $0A000000) or // 10/8
    ((ip and $FFF00000) = $AC100000) or // 172.16/12
    ((ip and $FFFF0000) = $C0A80000) or // 192.168/16
    ((ip and $FFFF0000) = $A9FE0000); // 169.254/16
end;

function IsLocalOrSpecialIPv6(const dst: TSockAddrIn6Lite): boolean;
const
  LOOPBACK_LOW = UInt64($0100000000000000); // ::1 low 64 bits in network byte order
var
  high, low: UInt64;
  v4: TSockAddrIn;
begin
  if IsIPv4Mapped(@dst.sin6_addr) then
  begin
    Move(dst.sin6_addr[12], v4.sin_addr, 4);
    exit(IsLocalOrSpecialIPv4(v4));
  end;
  high := PUInt64(@dst.sin6_addr[0])^;
  low := PUInt64(@dst.sin6_addr[8])^;
  result := ((high = 0) and ((low = 0) or (low = LOOPBACK_LOW))) or (dst.sin6_addr[0] = $FF) or // ff00::/8
    ((dst.sin6_addr[0] = $FE) and ((dst.sin6_addr[1] and $C0) = $80)) or // fe80::/10
    ((dst.sin6_addr[0] and $FE) = $FC); // fc00::/7
end;

function IsUdpSocketHandle(sock: TSocket): boolean;
var
  sockType, len: integer;
begin
  len := SizeOf(sockType);
  result := (getsockopt(sock, SOL_SOCKET, SO_TYPE, PAnsiChar(@sockType), len) = 0) and (sockType = SOCK_DGRAM);
end;

function IsConnected(sock: TSocket): boolean;
var
  peer: array [0 .. 127] of byte;
  len: integer;
begin
  len := SizeOf(peer);
  result := getpeername(sock, PSockAddr(@peer[0])^, len) = 0;
end;

function SendSegmentSize(const msg: WSAMSG): DWORD;
const
  ALIGN = SizeOf(NativeUInt);
  DATA_OFFSET = (SizeOf(WSACMSGHDR) + ALIGN - 1) and not(ALIGN - 1);
var
  p: PByte;
  left, step: NativeUInt;
  h: PWSACMsgHdr;
begin
  result := 0;
  p := PByte(msg.Control.buf);
  left := msg.Control.len;
  while (p <> nil) and (left >= SizeOf(WSACMSGHDR)) do
  begin
    h := PWSACMsgHdr(p);
    if (h.cmsg_len < SizeOf(WSACMSGHDR)) or (h.cmsg_len > left) then
      exit;
    if (h.cmsg_level = IPPROTO_UDP) and (h.cmsg_type = UDP_SEND_MSG_SIZE) and (h.cmsg_len >= DATA_OFFSET + SizeOf(DWORD))
    then
      exit(PDWORD(p + DATA_OFFSET)^);
    step := (h.cmsg_len + ALIGN - 1) and not NativeUInt(ALIGN - 1);
    if step >= left then
      exit;
    Inc(p, step);
    Dec(left, step);
  end;
end;

constructor TUdpProxy.Create;
begin
  cs := TCriticalSection.Create;
  entries := TDictionary<cardinal, TUdpProxyEntry>.Create;
  handleIds := TDictionary<TSocket, cardinal>.Create;
  pendingDups := TList<TPendingDuplicate>.Create;
  sendHeaders := TDictionary<UInt64, PSendHeader>.Create;
  wakeEvent := CreateEvent(nil, false, false, nil);
  stopEvent := CreateEvent(nil, true, false, nil);
  lastFailureTick := -RETRY_INTERVAL_MS;
end;

destructor TUdpProxy.Destroy;
begin
  if workerHandle <> 0 then
  begin
    SetEvent(stopEvent);
    WaitForSingleObject(workerHandle, INFINITE);
    CloseHandle(workerHandle);
  end;
  CloseHandle(stopEvent);
  CloseHandle(wakeEvent);
  sendHeaders.Free; // header blocks stay allocated: an overlapped send may still reference them in kernel
  pendingDups.Free;
  handleIds.Free;
  entries.Free;
  cs.Free;
  inherited;
end;

procedure TUdpProxy.Start(const realFuncs: TUdpProxyRealFuncs; const host: string; port: integer);
begin
  if (port < 1) or (port > 65535) then
    raise Exception.Create('Invalid proxy port.');
  real := realFuncs;
  proxyHost := AnsiString(host);
  proxyPort := port;
  started := true;
end;

function TUdpProxy.IsDirectDestination(const dst: TSockAddrIn): boolean;
begin
  result := IsLocalOrSpecialIPv4(dst);
end;

// EntryOf, DropIfUnused, Forget, and TakePending require cs to be held.

function TUdpProxy.EntryOf(sock: TSocket): TUdpProxyEntry;
var
  id: cardinal;
begin
  if handleIds.TryGetValue(sock, id) then
    exit(entries[id]);
  Inc(idCounter);
  result := Default (TUdpProxyEntry);
  result.id := idCounter;
  result.sock := sock;
  result.ctrlSock := INVALID_SOCKET;
  result.associatedTick := -RETRY_INTERVAL_MS;
  entries.Add(result.id, result);
  handleIds.Add(sock, result.id);
end;

procedure TUdpProxy.DropIfUnused(id: cardinal);
var
  dup: TPendingDuplicate;
begin
  if handleIds.ContainsValue(id) then
    exit;
  for dup in pendingDups do
    if dup.id = id then
      exit;
  if entries[id].ctrlSock <> INVALID_SOCKET then
    real.closesocket(entries[id].ctrlSock);
  entries.Remove(id);
end;

procedure TUdpProxy.Forget(sock: TSocket);
var
  id: cardinal;
begin
  if not handleIds.TryGetValue(sock, id) then
    exit;
  handleIds.Remove(sock);
  DropIfUnused(id);
end;

function TUdpProxy.TakePending(const info: WSAPROTOCOL_INFOW; out id: cardinal): boolean;
var
  i: integer;
begin
  for i := 0 to pendingDups.Count - 1 do
    if (pendingDups[i].catalogId = info.dwCatalogEntryId) and (pendingDups[i].reserved = info.dwProviderReserved) then
    begin
      id := pendingDups[i].id;
      pendingDups.Delete(i);
      exit(true);
    end;
  result := false;
end;

procedure TUdpProxy.OnSocketCreated(sock: TSocket; info: LPWSAPROTOCOL_INFOW);
var
  id: cardinal;
begin
  if not started or (sock = INVALID_SOCKET) then
    exit;
  cs.Enter;
  try
    Forget(sock); // evict stale mapping if OS reused the handle
    if (info <> nil) and TakePending(info^, id) then
      handleIds.Add(sock, id);
  finally
    cs.Leave;
  end;
end;

// dwProviderReserved = 0 cannot be distinguished from a plain catalogue WSAPROTOCOL_INFOW.
procedure TUdpProxy.OnSocketDuplicated(sock: TSocket; processId: DWORD; const info: WSAPROTOCOL_INFOW);
var
  dup: TPendingDuplicate;
  id: cardinal;
begin
  if not started or (processId <> GetCurrentProcessId) or (info.dwProviderReserved = 0) or not IsUdpSocketHandle(sock)
  then
    exit;
  cs.Enter;
  try
    dup.id := EntryOf(sock).id;
    dup.catalogId := info.dwCatalogEntryId;
    dup.reserved := info.dwProviderReserved;
    if TakePending(info, id) then
      DropIfUnused(id); // replace an unconsumed duplicate with the same provider token
    if pendingDups.Count >= MAX_PENDING_DUPLICATES then
    begin
      id := pendingDups[0].id;
      pendingDups.Delete(0);
      DropIfUnused(id);
    end;
    pendingDups.Add(dup);
  finally
    cs.Leave;
  end;
end;

procedure TUdpProxy.OnCloseSocket(sock: TSocket);
begin
  if not started then
    exit;
  cs.Enter;
  try
    Forget(sock);
  finally
    cs.Leave;
  end;
end;

threadvar resolving: boolean;

function WorkerThread(param: pointer): integer;
begin
  TUdpProxy(param).WorkerLoop;
  result := 0;
end;

// First send runs the handshake inline so initial packets are not dropped; later or concurrent sends never block.
function TUdpProxy.RequestRelay(sock: TSocket; out relay: TSockAddrIn): boolean;
var
  entry: TUdpProxyEntry;
  off: DWORD;
  threadId: TThreadID;
begin
  cs.Enter;
  try
    entry := EntryOf(sock);
    relay := entry.relay;
    if entry.requested then
      exit(entry.ctrlSock <> INVALID_SOCKET);
    // Disable kernel USO/GRO so Winsock does not slice or coalesce SOCKS5-wrapped datagrams
    off := 0;
    setsockopt(sock, IPPROTO_UDP, UDP_SEND_MSG_SIZE, PAnsiChar(@off), SizeOf(off));
    setsockopt(sock, IPPROTO_UDP, UDP_RECV_MAX_COALESCED_SIZE, PAnsiChar(@off), SizeOf(off));
    entry.requested := true;
    entries[entry.id] := entry;
    if workerHandle = 0 then
      workerHandle := BeginThread(nil, 0, WorkerThread, self, 0, threadId);
  finally
    cs.Leave;
  end;
  try
    Visit(entry.id);
  finally // hand off to worker even if Visit raised
    cs.Enter;
    try
      result := entries.TryGetValue(entry.id, entry);
      if result then
      begin
        entry.tried := true;
        entries[entry.id] := entry;
        relay := entry.relay;
        result := entry.ctrlSock <> INVALID_SOCKET;
      end;
    finally
      cs.Leave;
    end;
    SetEvent(wakeEvent);
  end;
end;

function TUdpProxy.TriedIds: TArray<cardinal>;
var
  entry: TUdpProxyEntry;
begin
  result := nil;
  cs.Enter;
  try
    for entry in entries.Values do
      if entry.tried then
        result := result + [entry.id];
  finally
    cs.Leave;
  end;
end;

procedure TUdpProxy.WorkerLoop;
var
  ids: TArray<cardinal>;
  id, interval: cardinal;
  events: array [0 .. 1] of THandle;
begin
  events[0] := stopEvent;
  events[1] := wakeEvent;
  repeat
    ids := TriedIds;
    for id in ids do
      try
        Visit(id);
      except
      end;
    interval := VISIT_INTERVAL_MS;
    if ids = nil then
      interval := INFINITE;
  until WaitForMultipleObjects(2, @events, false, interval) = WAIT_OBJECT_0;
end;

// At most one thread visits a given id at a time (first sender before tried=true, worker after),
// allowing Associate to run outside cs.
procedure TUdpProxy.Visit(id: cardinal);
var
  entry: TUdpProxyEntry;
  ctrl: TSocket;
  relay: TSockAddrIn;
  b: byte;
  r: integer;
  error: string;
  t0: int64;
begin
  cs.Enter;
  try
    if not entries.TryGetValue(id, entry) then
      exit;
    if entry.ctrlSock <> INVALID_SOCKET then
    begin
      r := real.recv(entry.ctrlSock, b, 1, 0);
      if (r > 0) or ((r < 0) and (WSAGetLastError = WSAEWOULDBLOCK)) then
        exit;
      real.closesocket(entry.ctrlSock);
      entry.ctrlSock := INVALID_SOCKET;
      entries[id] := entry;
    end;
  finally
    cs.Leave;
  end;

  t0 := GetTickCount64;
  if (t0 - lastFailureTick < RETRY_INTERVAL_MS) or (t0 - entry.associatedTick < RETRY_INTERVAL_MS) then
    exit;
  error := Associate(ctrl, relay);
  if error <> '' then
  begin
    lastFailureTick := GetTickCount64;
    UdpProxyTrace(Format('Association of socket %d failed after %d ms: %s.', [entry.sock, lastFailureTick - t0,
      error]));
    exit;
  end;
  UdpProxyTrace(Format('Socket %d was associated in %d ms, the relay is %s.', [entry.sock, int64(GetTickCount64) - t0,
    SockAddrInToString(relay)]));

  cs.Enter;
  try
    if entries.TryGetValue(id, entry) then
    begin
      entry.ctrlSock := ctrl;
      entry.previousRelay := entry.relay;
      entry.relay := relay;
      entry.associatedTick := GetTickCount64;
      entries[id] := entry;
    end
    else
      real.closesocket(ctrl);
  finally
    cs.Leave;
  end;
end;

// Re-resolves proxyHost on each association so DNS changes are picked up automatically.
function TUdpProxy.Associate(out ctrl: TSocket; out relay: TSockAddrIn): string;
var
  hints: addrinfo;
  found: Paddrinfo;
  addr: TSockAddrIn;
  mode: u_long;
  err: integer;
begin
  FillChar(hints, SizeOf(hints), 0);
  hints.ai_family := AF_INET;
  hints.ai_socktype := SOCK_STREAM;
  resolving := true;
  try
    err := getaddrinfo(PAnsiChar(proxyHost), nil, hints, found);
  finally
    resolving := false;
  end;
  if err <> 0 then
    exit('cannot resolve the proxy''s host to an IPv4 address'); // omit host: a mistyped URL may hold a password
  addr := PSockAddrIn(found.ai_addr)^;
  addr.sin_port := htons(proxyPort);
  freeaddrinfo(found^);

  ctrl := real.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if ctrl = INVALID_SOCKET then
    exit('socket() failed');
  // Prevent child processes from inheriting ctrl and keeping the relay open
  SetHandleInformation(THandle(ctrl), HANDLE_FLAG_INHERIT, 0);
  mode := 1;
  if ioctlsocket(ctrl, Longint(FIONBIO), mode) <> 0 then
    result := 'ioctlsocket(FIONBIO) failed' // Visit polls ctrlSock under cs, so it must be non-blocking
  else
    result := Socks5UdpAssociate(ctrl, real.send, real.recv, addr, int64(GetTickCount64) + ASSOCIATE_TIMEOUT_MS, relay);
  if result <> '' then
  begin
    result := Format('%s, error %d', [result, WSAGetLastError]);
    real.closesocket(ctrl);
  end;
end;

function TUdpProxy.KeptHeader(const dst: TSockAddrIn): PAnsiChar;
var
  key: UInt64;
  header: PSendHeader;
begin
  key := (UInt64(dst.sin_addr.S_addr) shl 16) or dst.sin_port;
  cs.Enter;
  try
    if not sendHeaders.TryGetValue(key, header) then
    begin
      New(header);
      Socks5BuildUdpHeaderIPv4(dst, header^);
      sendHeaders.Add(key, header);
    end;
    result := PAnsiChar(header);
  finally
    cs.Leave;
  end;
end;

function TUdpProxy.RouteSend(sock: TSocket; lpTo: PSockAddr; iTolen: integer; out dst, relay: TSockAddrIn)
  : TUdpSendRoute;
begin
  result := usrPass;
  // Pass through in-process DNS queries triggered by our own getaddrinfo
  if (lpTo = nil) or resolving then
    exit;
  if lpTo.sa_family = AF_INET6 then
  begin
    if (iTolen < SizeOf(TSockAddrIn6Lite)) or IsLocalOrSpecialIPv6(PSockAddrIn6Lite(lpTo)^) then
      exit;
  end
  else if (lpTo.sa_family <> AF_INET) or (iTolen < SizeOf(TSockAddrIn)) or IsDirectDestination(PSockAddrIn(lpTo)^) then
    exit;
  if not IsUdpSocketHandle(sock) or IsConnected(sock) then
    exit;

  dst := PSockAddrIn(lpTo)^;
  if started and (lpTo.sa_family = AF_INET) and RequestRelay(sock, relay) then
    exit(usrProxy);
  WSASetLastError(WSAENETUNREACH);
  result := usrRefused;
end;

// Builds scatter-gather buffers without copying payload. Winsock captures the WSABUF array
// and lpTo synchronously, so only the 10-byte header buffer must outlive overlapped calls.
function TUdpProxy.SendWrapped(sock: TSocket; const msg: WSAMSG; offset, len, dwFlags: DWORD;
  const dst, relay: TSockAddrIn; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer;
var
  header: TSendHeader;
  bufs: TArray<WSABUF>;
  q: LPWSABUF;
  i, n, sent: DWORD;
  pSent: PDWORD;
begin
  SetLength(bufs, msg.dwBufferCount + 1);
  bufs[0].len := SizeOf(header);
  if lpOverlapped = nil then
  begin
    Socks5BuildUdpHeaderIPv4(dst, header);
    bufs[0].buf := @header[0];
    pSent := @sent;
  end
  else
  begin
    bufs[0].buf := KeptHeader(dst);
    pSent := nil;
  end;
  n := 1;
  q := msg.lpBuffers;
  for i := 1 to msg.dwBufferCount do
  begin
    if offset >= q.len then
      Dec(offset, q.len)
    else if len > 0 then
    begin
      bufs[n].buf := q.buf + offset;
      bufs[n].len := Min(q.len - offset, len);
      Dec(len, bufs[n].len);
      offset := 0;
      Inc(n);
    end;
    Inc(q);
  end;
  result := real.WSASendTo(sock, @bufs[0], n, pSent, dwFlags, PSockAddr(@relay)^, SizeOf(relay), lpOverlapped,
    lpCompletionRoutine);
end;

// Drops outbound cmsg (it applies only to the leg to the relay) after emulating UDP_SEND_MSG_SIZE.
function TUdpProxy.HandleWSASendMsg(sock: TSocket; lpMsg: LPWSAMSG; dwFlags: DWORD; lpNumberOfBytesSent: PDWORD;
  lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE; out res: integer): boolean;
var
  dst, relay: TSockAddrIn;
  seg, total, offset: DWORD;
begin
  result := false;
  res := SOCKET_ERROR;
  try
    if (lpMsg = nil) or (lpMsg.lpBuffers = nil) or (lpMsg.dwBufferCount = 0) then
      exit;
    total := CalculateWSABufsTotalLen(lpMsg.lpBuffers, lpMsg.dwBufferCount);
    case RouteSend(sock, PSockAddr(lpMsg.name), lpMsg.namelen, dst, relay) of
      usrPass:
        exit;
      usrRefused:
        exit(true);
    end;
    result := true;

    seg := SendSegmentSize(lpMsg^);
    if (seg = 0) or (seg > total) then
      seg := total
    else if (seg < total) and (lpOverlapped <> nil) then
    begin
      WSASetLastError(WSAEOPNOTSUPP); // multiple datagrams cannot share one OVERLAPPED
      exit;
    end;
    offset := 0;
    repeat
      res := SendWrapped(sock, lpMsg^, offset, Min(seg, total - offset), dwFlags, dst, relay, lpOverlapped,
        lpCompletionRoutine);
      if res <> 0 then
      begin
        if offset = 0 then
          exit;
        // Report success on partial burst failure so the caller does not retransmit sent segments
        UdpProxyTrace(Format('Socket %d lost %d of %d bytes of one send, error %d.', [sock, total - offset, total,
          WSAGetLastError]));
        res := 0;
        break;
      end;
      Inc(offset, seg);
    until offset >= total;
    if lpNumberOfBytesSent <> nil then
      lpNumberOfBytesSent^ := total;
  except
    res := SOCKET_ERROR;
    result := true;
  end;
  if res <> 0 then // set outside except: leaving an except block in a Delphi DLL resets LastError
    WSASetLastError(WSAENETUNREACH);
end;

function TUdpProxy.HandleWSASendTo(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD;
  lpNumberOfBytesSent: PDWORD; dwFlags: DWORD; lpTo: PSockAddr; iTolen: integer; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE; out res: integer): boolean;
var
  msg: WSAMSG;
begin
  FillChar(msg, SizeOf(msg), 0);
  msg.name := LPSOCKADDR(lpTo);
  msg.namelen := iTolen;
  msg.lpBuffers := lpBuffers;
  msg.dwBufferCount := dwBufferCount;
  result := HandleWSASendMsg(sock, @msg, dwFlags, lpNumberOfBytesSent, lpOverlapped, lpCompletionRoutine, res);
end;

function TUdpProxy.HandleSendTo(sock: TSocket; buf: pointer; len, flags: integer; toaddr: PSockAddr; tolen: integer;
  out res: integer): boolean;
var
  wb: WSABUF;
begin
  if (len < 0) or ((len > 0) and (buf = nil)) then
    exit(false);
  wb.len := len;
  wb.buf := buf;
  result := HandleWSASendTo(sock, @wb, 1, nil, flags, toaddr, tolen, nil, nil, res);
  if result and (res = 0) then
    res := len;
end;

function TUdpProxy.IsRequested(sock: TSocket; out id: cardinal): boolean;
begin
  cs.Enter;
  try
    result := handleIds.TryGetValue(sock, id) and entries[id].requested;
  finally
    cs.Leave;
  end;
end;

function TUdpProxy.IsRelayOf(id: cardinal; const addr: TSockAddrIn): boolean;
var
  entry: TUdpProxyEntry;
begin
  cs.Enter;
  try
    result := entries.TryGetValue(id, entry) and
      (SockAddrInEquals(addr, entry.relay) or SockAddrInEquals(addr, entry.previousRelay));
  finally
    cs.Leave;
  end;
end;

// Reconnect on ICMP port unreachable (needed for proxies like gost that close the UDP port
// without closing TCP; the cooldown ignores stale errors from the previous relay).
procedure TUdpProxy.DropRelay(id: cardinal);
var
  entry: TUdpProxyEntry;
begin
  cs.Enter;
  try
    if entries.TryGetValue(id, entry) and (entry.ctrlSock <> INVALID_SOCKET) and
      (int64(GetTickCount64) - entry.associatedTick >= RETRY_INTERVAL_MS) then
    begin
      real.closesocket(entry.ctrlSock);
      entry.ctrlSock := INVALID_SOCKET;
      entries[id] := entry;
      SetEvent(wakeEvent);
    end;
  finally
    cs.Leave;
  end;
end;

procedure ScatterBuffers(src: PByte; len: DWORD; lpBuffers: LPWSABUF; dwBufferCount: DWORD);
var
  i, chunk: DWORD;
begin
  for i := 1 to dwBufferCount do
  begin
    chunk := Min(len, lpBuffers.len);
    Move(src^, lpBuffers.buf^, chunk);
    Inc(src, chunk);
    Dec(len, chunk);
    Inc(lpBuffers);
  end;
end;

// Unwraps packets from the socket's relay (stripping relay-leg cmsg) and passes direct packets
// through with their cmsg intact. Corrupt relay frames are dropped on read; on MSG_PEEK they
// return WSAEMSGSIZE so readiness probes wake up without consuming or exposing the frame.
function TUdpProxy.HandleWSARecvMsg(sock: TSocket; lpMsg: LPWSAMSG; lpNumberOfBytesRecvd: PDWORD;
  lpOverlapped: LPWSAOVERLAPPED; recvMsg: TWSARecvMsgFunc; out res: integer): boolean;
var
  id, appSize, n: DWORD;
  tmp: TBytes;
  wb: WSABUF;
  native: WSAMSG;
  from, src: TSockAddrIn;
  headerSize, err: integer;
  fromRelay: boolean;
begin
  res := SOCKET_ERROR;
  if (lpMsg = nil) or (lpMsg.lpBuffers = nil) or (lpMsg.dwBufferCount = 0) or (lpOverlapped <> nil) or
    not IsRequested(sock, id) then
    exit(false);
  result := true;
  try
    appSize := CalculateWSABufsTotalLen(lpMsg.lpBuffers, lpMsg.dwBufferCount);
    SetLength(tmp, Min(appSize, 65535) + SOCKS5_UDP_HEADER_SIZE_IPV6);
    wb.len := Length(tmp);
    wb.buf := @tmp[0];
    while true do
    begin
      FillChar(from, SizeOf(from), 0);
      native := lpMsg^;
      native.name := LPSOCKADDR(@from);
      native.namelen := SizeOf(from);
      native.lpBuffers := @wb;
      native.dwBufferCount := 1;
      n := 0;
      if Assigned(recvMsg) then
        err := recvMsg(sock, @native, @n, nil, nil)
      else
        err := real.WSARecvFrom(sock, @wb, 1, @n, @native.dwFlags, PSockAddr(@from), @native.namelen, nil, nil);
      if err <> 0 then
      begin
        err := WSAGetLastError;
        if (err = WSAECONNRESET) and ((from.sin_port = 0) or IsRelayOf(id, from)) then
          DropRelay(id); // ignore resets from unrelated direct destinations
        WSASetLastError(err);
        if err <> WSAEMSGSIZE then
          exit;
        if not Assigned(recvMsg) or (native.dwFlags and MSG_TRUNC <> 0) then
          n := wb.len; // otherwise only cmsg was truncated
      end;

      src := from;
      headerSize := 0;
      fromRelay := IsRelayOf(id, from);
      if not fromRelay or Socks5ParseUdpHeader(@tmp[0], n, src, headerSize) then
        break;
      if lpMsg.dwFlags and MSG_PEEK <> 0 then
      begin
        lpMsg.Control.len := 0;
        if lpNumberOfBytesRecvd <> nil then
          lpNumberOfBytesRecvd^ := 0;
        WSASetLastError(WSAEMSGSIZE);
        exit;
      end;
    end;

    if fromRelay and Assigned(recvMsg) and (native.dwFlags and MSG_TRUNC = 0) then
      err := 0; // relay cmsg is discarded below
    Dec(n, headerSize);
    if n > appSize then
    begin
      n := appSize;
      err := WSAEMSGSIZE;
      if Assigned(recvMsg) then
        native.dwFlags := native.dwFlags or MSG_TRUNC;
    end;
    ScatterBuffers(@tmp[headerSize], n, lpMsg.lpBuffers, lpMsg.dwBufferCount);
    if lpNumberOfBytesRecvd <> nil then
      lpNumberOfBytesRecvd^ := n;
    if (lpMsg.name <> nil) and (lpMsg.namelen > 0) then
    begin
      Move(src, lpMsg.name^, Min(lpMsg.namelen, SizeOf(src)));
      lpMsg.namelen := SizeOf(src);
    end;
    if Assigned(recvMsg) then
    begin
      if fromRelay then
      begin
        native.Control.len := 0;
        native.dwFlags := native.dwFlags and not MSG_CTRUNC;
      end;
      lpMsg.Control.len := native.Control.len;
    end;
    lpMsg.dwFlags := native.dwFlags;
    if err = 0 then
      res := 0;
  except
    res := SOCKET_ERROR;
    err := WSAEWOULDBLOCK;
  end;
  WSASetLastError(err); // set outside except: leaving an except block in a Delphi DLL resets LastError
end;

function TUdpProxy.HandleWSARecvFrom(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD;
  lpNumberOfBytesRecvd: PDWORD; lpFlags: PDWORD; lpFrom: PSockAddr; lpFromlen: PInteger; lpOverlapped: LPWSAOVERLAPPED;
  out res: integer): boolean;
var
  msg: WSAMSG;
begin
  if lpFlags = nil then
    exit(false);
  FillChar(msg, SizeOf(msg), 0);
  if (lpFrom <> nil) and (lpFromlen <> nil) then
  begin
    msg.name := LPSOCKADDR(lpFrom);
    msg.namelen := lpFromlen^;
  end;
  msg.lpBuffers := lpBuffers;
  msg.dwBufferCount := dwBufferCount;
  msg.dwFlags := lpFlags^;
  result := HandleWSARecvMsg(sock, @msg, lpNumberOfBytesRecvd, lpOverlapped, nil, res);
  if not result then
    exit;
  lpFlags^ := msg.dwFlags;
  if msg.name <> nil then
    lpFromlen^ := msg.namelen;
end;

function TUdpProxy.HandleRecvFrom(sock: TSocket; buf: pointer; len, flags: integer; from: PSockAddr; fromlen: PInteger;
  out res: integer): boolean;
var
  wb: WSABUF;
  recvd, dwFlags: DWORD;
begin
  if (len < 0) or ((len > 0) and (buf = nil)) then
    exit(false);
  wb.len := len;
  wb.buf := buf;
  dwFlags := flags;
  result := HandleWSARecvFrom(sock, @wb, 1, @recvd, @dwFlags, from, fromlen, nil, res);
  if result and (res = 0) then
    res := recvd;
end;

end.
