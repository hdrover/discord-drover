unit VoiceRelay;

interface

uses
  WinSock2, Options;

procedure ConfigureVoice(const setting: string);
function VoiceEnabled: boolean;
function RouteVoice(sock: TSocket; dest: PSockAddr; size: integer; discovery: boolean;
  out routed: TSockAddr): boolean;
procedure RestoreVoicePeer(sock: TSocket; source: PSockAddr);
procedure CloseVoice(sock: TSocket);

implementation

uses
  {$IFNDEF FPC}System.{$ENDIF}Classes, {$IFNDEF FPC}System.{$ENDIF}SysUtils, SyncObjs;

type
  TEndpoint = packed record
    family, port: Word;
    ip: Cardinal;
    padding: array[0..7] of Byte;
  end;
  THeader = packed record
    reserved: Word;
    fragment, kind: Byte;
    ip: Cardinal;
    port: Word;
  end;

  // Keep the application's buffers and overlapped I/O intact. Only the
  // destination changes. A worker owns the framing and the TCP association.
  TRelay = class(TThread)
    client, local, control, upstream: TSocket;
    target, listener: TEndpoint;
    next: TRelay;
    function Associate: boolean;
    procedure Pump;
    procedure Execute; override;
  end;

var
  lock: TCriticalSection;
  head: TRelay;
  proxyPort: Word;
  enabled: boolean;

threadvar
  inRelay: boolean;

// Winsock declarations differ between Delphi and FPC for sockaddr arguments.
function SockBind(s: TSocket; const addr: TEndpoint; len: integer): integer; stdcall; external 'ws2_32' name 'bind';
function SockConnect(s: TSocket; const addr: TEndpoint; len: integer): integer; stdcall; external 'ws2_32' name 'connect';
function SockName(s: TSocket; var addr: TEndpoint; var len: integer): integer; stdcall; external 'ws2_32' name 'getsockname';
function PeerName(s: TSocket; var addr: TEndpoint; var len: integer): integer; stdcall; external 'ws2_32' name 'getpeername';
function ReadFrom(s: TSocket; var buf; len, flags: integer; var addr: TEndpoint; var size: integer): integer;
  stdcall; external 'ws2_32' name 'recvfrom';
function WriteTo(s: TSocket; const buf; len, flags: integer; const addr: TEndpoint; size: integer): integer;
  stdcall; external 'ws2_32' name 'sendto';

procedure ConfigureVoice(const setting: string);
var
  proxy: TProxyValue;
begin
  enabled := (setting <> '') and not SameText(setting, 'system') and not SameText(setting, 'legacy');
  if not enabled then exit;
  lock := TCriticalSection.Create;
  proxy.ParseFromString(setting);
  if proxy.isSocks5 and not proxy.isAuth and (proxy.port > 0) and (proxy.port <= 65535)
    and ((proxy.host = '127.0.0.1') or SameText(proxy.host, 'localhost')) then
    proxyPort := proxy.port;
end;

function VoiceEnabled: boolean;
begin
  result := enabled and not inRelay;
end;

function Loopback(port: Word): TEndpoint;
begin
  result := Default(TEndpoint);
  result.family := AF_INET;
  result.ip := $0100007F;
  result.port := htons(port);
end;

function SamePeer(const a, b: TEndpoint): boolean;
begin
  result := (a.family = b.family) and (a.ip = b.ip) and (a.port = b.port);
end;

function ReadExact(s: TSocket; var buf; size: integer): boolean;
var
  n, offset: integer;
begin
  offset := 0;
  while offset < size do
  begin
    n := recv(s, PByte(@buf)[offset], size - offset, 0);
    if n <= 0 then exit(false);
    Inc(offset, n);
  end;
  result := true;
end;

function TRelay.Associate: boolean;
const
  greeting: array[0..2] of Byte = (5, 1, 0);
  request: array[0..9] of Byte = (5, 3, 0, 1, 0, 0, 0, 0, 0, 0);
var
  addr: TEndpoint;
  reply: array[0..9] of Byte;
  timeout: integer;
begin
  result := false;
  control := socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  if control = INVALID_SOCKET then exit;
  timeout := 3000;
  setsockopt(control, SOL_SOCKET, SO_RCVTIMEO, PAnsiChar(@timeout), SizeOf(timeout));
  addr := Loopback(proxyPort);
  if (SockConnect(control, addr, SizeOf(addr)) <> 0) or
    (send(control, greeting, 3, 0) <> 3) or not ReadExact(control, reply, 2) or
    (reply[0] <> 5) or (reply[1] <> 0) then exit;
  if (send(control, request, 10, 0) <> 10) or not ReadExact(control, reply, 10) or
    (reply[0] <> 5) or (reply[1] <> 0) or (reply[2] <> 0) or (reply[3] <> 1) then exit;
  Move(reply[4], addr.ip, 4);
  Move(reply[8], addr.port, 2);
  if addr.ip = 0 then addr.ip := $0100007F;
  if ((addr.ip and $FF) <> 127) or (addr.port = 0) then exit;
  upstream := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  result := (upstream <> INVALID_SOCKET) and (SockConnect(upstream, addr, SizeOf(addr)) = 0);
end;

procedure TRelay.Pump;
var
  packet: packed record
    header: THeader;
    payload: array[0..65506] of Byte;
  end;
  expected: THeader;
  peer, source: TEndpoint;
  ready: TFDSet;
  tv: TTimeVal;
  n, size, i, count: integer;
begin
  expected := Default(THeader);
  expected.kind := 1;
  expected.ip := target.ip;
  expected.port := target.port;
  peer := Loopback(0);
  while not Terminated do
  begin
    ready.fd_count := 3;
    ready.fd_array[0] := local;
    ready.fd_array[1] := upstream;
    ready.fd_array[2] := control;
    tv.tv_sec := 0;
    tv.tv_usec := 250000;
    count := select(0, @ready, nil, nil, @tv);
    if count < 0 then exit;
    for i := 0 to count - 1 do
    begin
      if ready.fd_array[i] = control then exit;
      if ready.fd_array[i] = local then
      begin
        size := SizeOf(source);
        n := ReadFrom(local, packet.payload, SizeOf(packet.payload), 0, source, size);
        if (n < 0) or (source.ip <> peer.ip) then continue;
        if peer.port = 0 then
        begin
          size := SizeOf(peer);
          if SockName(client, peer, size) <> 0 then exit;
          peer.ip := source.ip;
        end;
        if not SamePeer(peer, source) then continue;
        packet.header := expected;
        send(upstream, packet, n + SizeOf(expected), 0);
      end
      else
      begin
        n := recv(upstream, packet, SizeOf(packet), 0);
        if n < 0 then exit;
        if (peer.port <> 0) and (n >= SizeOf(expected)) and
          CompareMem(@packet.header, @expected, SizeOf(expected)) then
          WriteTo(local, packet.payload, n - SizeOf(expected), 0, peer, SizeOf(peer));
      end;
    end;
  end;
end;

procedure Unlink(relay: TRelay);
var
  link: ^TRelay;
begin
  link := @head;
  while link^ <> nil do
  begin
    if link^ = relay then
    begin
      link^ := relay.next;
      exit;
    end;
    link := @link^.next;
  end;
end;

procedure TRelay.Execute;
begin
  inRelay := true;
  try
    // Keep ownership of the route across proxy restarts. Never release an
    // active voice destination back to direct UDP on a control disconnect.
    while not Terminated do
    begin
      control := INVALID_SOCKET;
      upstream := INVALID_SOCKET;
      try
        if Associate then Pump;
      finally
        if upstream <> INVALID_SOCKET then closesocket(upstream);
        if control <> INVALID_SOCKET then closesocket(control);
      end;
      if not Terminated then Sleep(500);
    end;
  finally
    lock.Enter;
    try
      Unlink(self);
    finally
      lock.Leave;
    end;
    closesocket(local);
  end;
end;

function Find(sock: TSocket): TRelay;
begin
  result := head;
  while (result <> nil) and (result.client <> sock) do result := result.next;
end;

procedure CloseVoice(sock: TSocket);
var
  relay: TRelay;
begin
  if not VoiceEnabled then exit;
  lock.Enter;
  try
    relay := Find(sock);
    if relay <> nil then
    begin
      Unlink(relay);
      relay.Terminate;
    end;
  finally
    lock.Leave;
  end;
end;

procedure RestoreVoicePeer(sock: TSocket; source: PSockAddr);
var
  relay: TRelay;
begin
  if not VoiceEnabled or (source = nil) then exit;
  lock.Enter;
  try
    relay := Find(sock);
    if (relay <> nil) and SamePeer(TEndpoint(source^), relay.listener) then
      Move(relay.target, source^, SizeOf(TEndpoint));
  finally
    lock.Leave;
  end;
end;

function RouteVoice(sock: TSocket; dest: PSockAddr; size: integer; discovery: boolean;
  out routed: TSockAddr): boolean;
var
  relay: TRelay;
  target, addr: TEndpoint;
  local: TSocket;
  connected: boolean;
  kind, kindSize: integer;
begin
  result := true;
  if not VoiceEnabled then exit;
  connected := dest = nil;
  if connected then
  begin
    if not discovery then exit;
    kindSize := SizeOf(kind);
    if (getsockopt(sock, SOL_SOCKET, SO_TYPE, PAnsiChar(@kind), kindSize) <> 0) or (kind <> SOCK_DGRAM) then exit;
    size := SizeOf(target);
    if PeerName(sock, target, size) <> 0 then exit;
  end
  else
  begin
    if size <> SizeOf(target) then exit(not discovery);
    Move(dest^, target, SizeOf(target));
  end;
  if target.family <> AF_INET then exit(not discovery);
  lock.Enter;
  try
    relay := Find(sock);
    if (relay <> nil) and not SamePeer(relay.target, target) then
    begin
      if SamePeer(relay.listener, target) or not discovery then exit;
      CloseVoice(sock);
      relay := nil;
    end;
    if relay = nil then
    begin
      if not discovery then exit;
      if proxyPort = 0 then exit(false);
      addr := Loopback(0);
      local := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
      if local = INVALID_SOCKET then exit(false);
      size := SizeOf(addr);
      if (SockBind(local, addr, size) <> 0) or (SockName(local, addr, size) <> 0) or
        (connected and (SockConnect(sock, addr, size) <> 0)) then
      begin
        closesocket(local);
        exit(false);
      end;
      relay := TRelay.Create(true);
      relay.FreeOnTerminate := true;
      relay.client := sock;
      relay.target := target;
      relay.local := local;
      relay.listener := addr;
      relay.next := head;
      head := relay;
      relay.Start;
    end;
    if not connected then Move(relay.listener, routed, SizeOf(TEndpoint));
  finally
    lock.Leave;
  end;
end;

end.
