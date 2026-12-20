unit Socks5;

// SOCKS5 (RFC 1928) UDP ASSOCIATE client. Uses DDetours trampolines on the control socket
// to bypass drover's own send/recv hooks.

interface

uses
  System.SysUtils,
  Winapi.Windows,
  Winapi.Winsock2,
  ProxyTranslator;

const
  SOCKS5_UDP_HEADER_SIZE_IPV4 = 10;
  SOCKS5_UDP_HEADER_SIZE_IPV6 = 22;

procedure Socks5BuildUdpHeaderIPv4(const dst: TSockAddrIn; var dest: array of byte);

// Returns '' on success or an error reason. Rewrites 0.0.0.0 / :: (and loopback announced
// by a non-loopback proxy) to proxyAddr.
function Socks5UdpAssociate(ctrl: TSocket; realSend: TRealSendFn; realRecv: TRealRecvFn; const proxyAddr: TSockAddrIn;
  deadline: int64; out relay: TSockAddrIn): string;

// Only IPv4 and IPv4-mapped IPv6 sources are accepted; fragments are rejected.
function Socks5ParseUdpHeader(data: PByte; len: integer; out src: TSockAddrIn; out headerSize: integer): boolean;

function SockAddrInEquals(const a, b: TSockAddrIn): boolean;
function SockAddrInToString(const a: TSockAddrIn): string;
function IsIPv4Mapped(ip: PByte): boolean; // ip points to 16 bytes

implementation

function SockAddrInEquals(const a, b: TSockAddrIn): boolean;
begin
  result := (a.sin_family = b.sin_family) and (a.sin_addr.S_addr = b.sin_addr.S_addr) and (a.sin_port = b.sin_port);
end;

function SockAddrInToString(const a: TSockAddrIn): string;
begin
  result := Format('%d.%d.%d.%d:%d', [a.sin_addr.S_un_b.s_b1, a.sin_addr.S_un_b.s_b2, a.sin_addr.S_un_b.s_b3,
    a.sin_addr.S_un_b.s_b4, ntohs(a.sin_port)]);
end;

function IsIPv4Mapped(ip: PByte): boolean;
const
  PREFIX: array [0 .. 11] of byte = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, $FF, $FF);
begin
  result := CompareMem(ip, @PREFIX, SizeOf(PREFIX));
end;

function ConnectWithDeadline(s: TSocket; const addr: TSockAddrIn; deadline: int64): boolean;
var
  writable, failed: TFDSet;
  tv: TTimeVal;
  ms: int64;
  err, len, ready: integer;
begin
  if connect(s, PSockAddr(@addr)^, SizeOf(addr)) = 0 then
    exit(true);
  if WSAGetLastError <> WSAEWOULDBLOCK then
    exit(false);
  FD_ZERO(writable);
  _FD_SET(s, writable);
  FD_ZERO(failed);
  _FD_SET(s, failed);
  err := WSAETIMEDOUT;
  len := SizeOf(err);
  ms := deadline - int64(GetTickCount64);
  if ms > 0 then
  begin
    tv.tv_sec := ms div 1000;
    tv.tv_usec := (ms mod 1000) * 1000;
    ready := select(0, nil, @writable, @failed, @tv);
    if ready > 0 then
      getsockopt(s, SOL_SOCKET, SO_ERROR, PAnsiChar(@err), len)
    else if ready < 0 then
      err := WSAGetLastError;
  end;
  WSASetLastError(err);
  result := err = 0;
end;

function Socks5UdpAssociate(ctrl: TSocket; realSend: TRealSendFn; realRecv: TRealRecvFn; const proxyAddr: TSockAddrIn;
  deadline: int64; out relay: TSockAddrIn): string;
const
  GREETING: RawByteString = #$05#$01#$00;
  ASSOCIATE: RawByteString = #$05#$03#$00#$01#$00#$00#$00#$00#$00#$00;
var
  reply: array [0 .. 21] of byte;
begin
  FillChar(relay, SizeOf(relay), 0);
  relay.sin_family := AF_INET;

  if not ConnectWithDeadline(ctrl, proxyAddr, deadline) then
    exit('cannot connect to the proxy');
  if not SendWhole(ctrl, realSend, GREETING, 0) or not RecvExactSync(ctrl, realRecv, @reply[0], 2, deadline) then
    exit('no answer to the greeting');
  if (reply[0] <> 5) or (reply[1] <> 0) then
    exit(Format('the proxy does not accept a connection without a login (%d %d)', [reply[0], reply[1]]));
  if not SendWhole(ctrl, realSend, ASSOCIATE, 0) or not RecvExactSync(ctrl, realRecv, @reply[0], 4, deadline) then
    exit('no answer to UDP ASSOCIATE');
  if (reply[0] <> 5) or (reply[1] <> 0) or (reply[2] <> 0) then
    exit(Format('UDP ASSOCIATE refused (%d %d %d)', [reply[0], reply[1], reply[2]]));

  case reply[3] of
    1:
      begin
        if not RecvExactSync(ctrl, realRecv, @reply[4], 6, deadline) then
          exit('the answer to UDP ASSOCIATE is cut off');
        Move(reply[4], relay.sin_addr, 4);
        Move(reply[8], relay.sin_port, 2);
      end;
    4:
      begin
        if not RecvExactSync(ctrl, realRecv, @reply[4], 18, deadline) then
          exit('the answer to UDP ASSOCIATE is cut off');
        if IsIPv4Mapped(@reply[4]) then
          Move(reply[16], relay.sin_addr, 4)
        else if (PUInt64(@reply[4])^ <> 0) or (PUInt64(@reply[12])^ <> 0) then
          exit('the proxy announced an IPv6 relay address, only IPv4 is supported');
        Move(reply[20], relay.sin_port, 2);
      end;
  else
    exit(Format('the proxy announced a relay address of type %d, only IPv4 is supported', [reply[3]]));
  end;

  if (relay.sin_addr.S_addr = INADDR_ANY) or
    ((relay.sin_addr.S_un_b.s_b1 = 127) and (proxyAddr.sin_addr.S_un_b.s_b1 <> 127)) then
    relay.sin_addr := proxyAddr.sin_addr;
  if relay.sin_port = 0 then
    exit('the proxy announced relay port 0');
  result := '';
end;

procedure Socks5BuildUdpHeaderIPv4(const dst: TSockAddrIn; var dest: array of byte);
begin
  dest[0] := 0; // RSV
  dest[1] := 0;
  dest[2] := 0; // FRAG
  dest[3] := 1; // ATYP IPv4
  Move(dst.sin_addr, dest[4], 4);
  Move(dst.sin_port, dest[8], 2);
end;

function Socks5ParseUdpHeader(data: PByte; len: integer; out src: TSockAddrIn; out headerSize: integer): boolean;
begin
  FillChar(src, SizeOf(src), 0);
  src.sin_family := AF_INET;
  headerSize := 0;
  if (len < SOCKS5_UDP_HEADER_SIZE_IPV4) or (data[0] <> 0) or (data[1] <> 0) or (data[2] <> 0) then
    exit(false);
  if data[3] = 1 then
    headerSize := SOCKS5_UDP_HEADER_SIZE_IPV4
  else if (data[3] = 4) and (len >= SOCKS5_UDP_HEADER_SIZE_IPV6) and IsIPv4Mapped(@data[4]) then
    headerSize := SOCKS5_UDP_HEADER_SIZE_IPV6
  else
    exit(false);
  Move(data[headerSize - 6], src.sin_addr, 4);
  Move(data[headerSize - 2], src.sin_port, 2);
  result := true;
end;

end.
