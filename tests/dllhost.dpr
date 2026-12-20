program dllhost;
{$APPTYPE CONSOLE}
// Loads a built version.dll with the drover.ini beside it and makes one check, named by the third
// argument. drover.dpr's own part of the UDP proxy mode is tested here: which functions it hooks and
// what it makes of drover.ini. drover does nothing in a process whose exe is not one of Discord's, so
// run-regression.sh copies this program in as Discord.exe.
//
// <ip> <port> [sendto]                sends one datagram with sendto and expects it back
// <ip> <port> wsa                     the same, sent with WSASendTo
// <ip> <port> wsarecv                 the same, read with WSARecvFrom
// <ip> <port> msg                     the same, with WSASendMsg and WSARecvMsg
// <ip> <port> msgext                  the same as msg, with a WSASendMsg looked up on a TCP socket
// <ip> <port> connected               the same as sendto, on a connect()-ed socket
// <ip> <port> connectedwsa            the same as wsa, on a connect()-ed socket
// <ip> <port> dup                     the same as sendto, on duplicated sockets (see below)
// <ip> <port> tcp                     an HTTP CONNECT to this proxy, which drover turns into SOCKS5, and an echo
// - - hooks on|off                    whether the functions that only proxy-udp needs are hooked
// - - seq manipulated|plain [sendto]  whether drover's manipulation precedes an IP discovery (see below)
// - - ip6 refused|untouched           sends to a routable IPv6 address
// - - spawn                           whether drover loads itself into the discord_media.exe that this process starts
// - - sockerr                         whether a failed socket() still reports its error
// - - env <value>                     whether drover shows the application this https_proxy, as Phoenix reads it
// - - exit                            ends the process while other threads are inside drover: it must not hang
//
// dup, as Phoenix does: sent on a duplicate, read on the original and, once that is closed, on another duplicate.
// seq: 74 bytes to a local receiver. The manipulation is drover-packet.bin, if there is one, then 0 and 1.
//
// Exit code: 0 as expected, 1 not, 3 the datagram was refused with WSAENETUNREACH, 4 it was sent but
// did not come back, 7 this machine has no route for IPv6, 2 the check could not be made.
//
// What drover writes for DebugView is printed too.
//
// "nodll" as the last argument: do the same without drover. DROVER_TEST_DLL_FROM_PARENT=1: load
// version.dll from the parent folder, as in a real installation.

uses
  System.SysUtils,
  System.Math,
  Winapi.Windows,
  Winapi.Winsock2;

const
  TEST_DATA: AnsiString = 'one datagram of 29 test bytes';
  WSAID_WSASENDMSG: TGUID = '{A441E712-754F-43CA-84A7-0DEE44CF606D}';
  WSAID_WSARECVMSG: TGUID = '{F689D7C8-6F1F-436B-8A53-E54FE351C322}';

type
  TSendMsg = function(s: TSocket; lpMsg: LPWSAMSG; flags: DWORD; sent: PDWORD; ov: LPWSAOVERLAPPED;
    cr: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
  TRecvMsg = function(s: TSocket; lpMsg: LPWSAMSG; recvd: PDWORD; ov: LPWSAOVERLAPPED;
    cr: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;

procedure Finish(code: integer; const text: string);
begin
  Writeln(text);
  Halt(code);
end;

procedure Expect(cond: boolean; const text: string);
begin
  if cond then
    Finish(0, text)
  else
    Finish(1, text + ' - not as expected');
end;

// For a call that has to work for the check to be possible.
procedure Need(cond: boolean; const what: string);
var
  err: integer;
begin
  err := WSAGetLastError;
  if not cond then
    Finish(2, what + ' failed, error ' + IntToStr(err));
end;

function AddVectoredExceptionHandler(first: ULONG; handler: pointer): pointer; stdcall; external kernel32;

// OutputDebugStringW raises this exception first.
function PrintTrace(info: PExceptionPointers): Longint; stdcall;
const
  DBG_PRINTEXCEPTION_WIDE_C = $4001000A;
var
  text: UTF8String;
  written: DWORD;
begin
  if info.ExceptionRecord.ExceptionCode = DBG_PRINTEXCEPTION_WIDE_C then
  begin
    text := UTF8String(string(PWideChar(info.ExceptionRecord.ExceptionInformation[1])) + #10);
    WriteFile(GetStdHandle(STD_OUTPUT_HANDLE), text[1], Length(text), written, nil);
  end;
  result := 0; // EXCEPTION_CONTINUE_SEARCH
end;

function OwnFolder: string;
begin
  result := ExtractFilePath(ParamStr(0));
end;

function VersionDllPath: string;
begin
  result := OwnFolder;
  if GetEnvironmentVariable('DROVER_TEST_DLL_FROM_PARENT') = '1' then
    result := ExtractFilePath(ExcludeTrailingPathDelimiter(result));
  result := result + 'version.dll';
end;

function MakeAddr(const ip: string; port: integer): TSockAddrIn;
begin
  FillChar(result, SizeOf(result), 0);
  result.sin_family := AF_INET;
  result.sin_addr.S_addr := inet_addr(PAnsiChar(AnsiString(ip)));
  result.sin_port := htons(port);
end;

procedure SetReceiveTimeout(s: TSocket; ms: integer);
begin
  setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, PAnsiChar(@ms), SizeOf(ms));
end;

// A UDP socket bound to ip and a free port.
function NewBoundSocket(const ip: string): TSocket;
var
  addr: TSockAddrIn;
begin
  result := socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
  addr := MakeAddr(ip, 0);
  Need(bind(result, PSockAddr(@addr)^, SizeOf(addr)) = 0, 'bind');
  SetReceiveTimeout(result, 1000);
end;

// Another handle to the same socket, made the way Rust's UdpSocket::try_clone does.
function DuplicateSocket(s: TSocket): TSocket;
var
  info: WSAPROTOCOL_INFOW;
begin
  Need(WSADuplicateSocketW(s, GetCurrentProcessId, info) = 0, 'WSADuplicateSocketW');
  result := WSASocketW(info.iAddressFamily, info.iSocketType, info.iProtocol, @info, 0, WSA_FLAG_OVERLAPPED or
    $80 { WSA_FLAG_NO_HANDLE_INHERIT } );
  Need(result <> INVALID_SOCKET, 'WSASocketW');
end;

function LookUp(s: TSocket; const guid: TGUID): pointer;
var
  size: DWORD;
begin
  Need(WSAIoctl(s, SIO_GET_EXTENSION_FUNCTION_POINTER, @guid, SizeOf(guid), @result, SizeOf(result), size, nil, nil)
    = 0, 'WSAIoctl');
end;

procedure CheckEcho(const how: string);
var
  dst: TSockAddrIn;

  procedure RoundTrip(sender, receiver: TSocket);
  var
    buf: array [0 .. 1499] of AnsiChar;
    control: array [0 .. 127] of byte;
    from: TSockAddrIn;
    fromLen, n, err: integer;
    wb: WSABUF;
    msg: WSAMSG;
    sent, got, flags: DWORD;
    useMsg, ok: boolean;
    text: AnsiString;
  begin
    useMsg := how.StartsWith('msg');
    wb.len := Length(TEST_DATA);
    wb.buf := PAnsiChar(TEST_DATA);
    sent := 0;
    FillChar(msg, SizeOf(msg), 0);
    msg.name := LPSOCKADDR(@dst);
    msg.namelen := SizeOf(dst);
    msg.lpBuffers := @wb;
    msg.dwBufferCount := 1;
    if how = 'msgext' then
      ok := TSendMsg(LookUp(socket(AF_INET, SOCK_STREAM, IPPROTO_TCP), WSAID_WSASENDMSG))
        (sender, @msg, 0, @sent, nil, nil) = 0
    else if useMsg then
      ok := WSASendMsg(sender, @msg, 0, sent, nil, nil) = 0
    else if (how = 'wsa') or (how = 'connectedwsa') then
      ok := WSASendTo(sender, @wb, 1, @sent, 0, PSockAddr(@dst)^, SizeOf(dst), nil, nil) = 0
    else
    begin
      n := sendto(sender, wb.buf^, wb.len, 0, @dst, SizeOf(dst));
      ok := n >= 0;
      sent := n;
    end;
    err := WSAGetLastError;
    if not ok and (err = WSAENETUNREACH) then
      Finish(3, 'refused');
    if not ok or (sent <> DWORD(Length(TEST_DATA))) then
      Finish(2, Format('the send failed: %d bytes, error %d', [integer(sent), err]));

    wb.len := SizeOf(buf);
    wb.buf := @buf[0];
    FillChar(from, SizeOf(from), 0);
    fromLen := SizeOf(from);
    got := 0;
    if useMsg then
    begin
      msg.name := LPSOCKADDR(@from);
      msg.control.len := SizeOf(control);
      msg.control.buf := @control[0];
      ok := TRecvMsg(LookUp(receiver, WSAID_WSARECVMSG))(receiver, @msg, @got, nil, nil) = 0;
    end
    else if how = 'wsarecv' then
    begin
      flags := 0;
      ok := WSARecvFrom(receiver, @wb, 1, @got, flags, PSockAddr(@from), @fromLen, nil, nil) = 0;
    end
    else
    begin
      n := recvfrom(receiver, buf, SizeOf(buf), 0, PSockAddr(@from)^, fromLen);
      ok := n >= 0;
      got := n;
    end;
    if not ok then
      Finish(4, Format('sent, but nothing came back, error %d', [WSAGetLastError]));
    SetString(text, buf, got);
    if (text <> TEST_DATA) or not CompareMem(@from, @dst, 8) then
      Finish(1, Format('%d other bytes came back, from %s', [got, string(inet_ntoa(from.sin_addr))]));
  end;

var
  s, duplicate, later: TSocket;
begin
  dst := MakeAddr(ParamStr(1), StrToInt(ParamStr(2)));
  s := NewBoundSocket('0.0.0.0');
  if how = 'dup' then
  begin
    duplicate := DuplicateSocket(s);
    RoundTrip(duplicate, s);
    later := DuplicateSocket(duplicate);
    closesocket(s);
    RoundTrip(duplicate, later);
  end
  else
  begin
    if how.StartsWith('connected') then
      Need(connect(s, PSockAddr(@dst)^, SizeOf(dst)) = 0, 'connect');
    RoundTrip(s, s);
  end;
  Finish(0, 'the datagram came back');
end;

procedure CheckTcp;
const
  REQUEST: AnsiString = 'CONNECT example.com:443 HTTP/1.1'#13#10'Host: example.com:443'#13#10#13#10;
var
  s: TSocket;
  proxy: TSockAddrIn;
  buf: array [0 .. 199] of AnsiChar;
  reply, echo: AnsiString;
begin
  s := socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
  SetReceiveTimeout(s, 3000);
  proxy := MakeAddr(ParamStr(1), StrToInt(ParamStr(2)));
  Need(connect(s, PSockAddr(@proxy)^, SizeOf(proxy)) = 0, 'connect');
  Need(send(s, REQUEST[1], Length(REQUEST), 0) = Length(REQUEST), 'send');
  SetString(reply, buf, recv(s, buf, SizeOf(buf), 0));
  Need(send(s, TEST_DATA[1], Length(TEST_DATA), 0) = Length(TEST_DATA), 'send');
  SetString(echo, buf, recv(s, buf, SizeOf(buf), 0));
  Expect((Pos(AnsiString('HTTP/1.1 200 '), reply) = 1) and (echo = TEST_DATA),
    Format('the proxy answered "%s", then "%s"', [Trim(string(reply)), string(echo)]));
end;

// The first bytes of each function, before and after version.dll is loaded.
procedure CheckHooks;
const
  NAMES: array [0 .. 3] of PAnsiChar = ('recvfrom', 'WSARecvFrom', 'WSADuplicateSocketW', 'WSAIoctl');
var
  code: array [0 .. High(NAMES)] of PUInt64;
  before: array [0 .. High(NAMES)] of UInt64;
  i, hooked: integer;
begin
  for i := 0 to High(NAMES) do
  begin
    code[i] := GetProcAddress(GetModuleHandle('ws2_32.dll'), NAMES[i]);
    before[i] := code[i]^;
  end;
  Need(LoadLibraryW(PChar(VersionDllPath)) <> 0, 'LoadLibrary');
  hooked := 0;
  for i := 0 to High(NAMES) do
    if code[i]^ <> before[i] then
      Inc(hooked);
  Expect(hooked = IfThen(SameText(ParamStr(4), 'on'), Length(NAMES), 0),
    Format('%d of %d are hooked', [hooked, Length(NAMES)]));
end;

procedure CheckSequence;
const
  DISCOVERY: AnsiString = #$00#$01#$00#$46;
var
  receiver, sender: TSocket;
  dst: TSockAddrIn;
  data: array [0 .. 73] of byte;
  buf: array [0 .. 1499] of byte;
  packet: TBytes;
  len, n: integer;
  got, want: string;

  procedure send(size: integer);
  var
    wb: WSABUF;
    ov: TWSAOverlapped;
    sent: DWORD;
  begin
    if SameText(ParamStr(5), 'sendto') then
      sendto(sender, data, size, 0, @dst, SizeOf(dst))
    else
    begin
      FillChar(ov, SizeOf(ov), 0); // as Electron sends; to loopback it completes at once
      wb.len := size;
      wb.buf := @data[0];
      WSASendTo(sender, @wb, 1, @sent, 0, PSockAddr(@dst)^, SizeOf(dst), @ov, nil);
    end;
  end;

begin
  receiver := NewBoundSocket('127.0.0.1');
  len := SizeOf(dst);
  getsockname(receiver, PSockAddr(@dst)^, len);
  sender := NewBoundSocket('0.0.0.0');
  FillChar(data, SizeOf(data), $AA);
  Move(DISCOVERY[1], data, Length(DISCOVERY));
  send(74);
  data[0] := $BB;
  send(47);

  got := '';
  repeat
    n := recvfrom(receiver, buf, SizeOf(buf), 0, PSockAddr(nil)^, PInteger(nil)^);
    if n > 0 then
      got := got + Format(' %d:%.2x', [n, buf[0]]);
  until n <= 0;

  want := ' 74:00 47:BB';
  if SameText(ParamStr(4), 'manipulated') then
  begin
    want := ' 1:00 1:01' + want;
    if FileExists(OwnFolder + 'drover-packet.bin') then
    begin
      packet := TEncoding.ANSI.GetBytes('packet');
      want := Format(' %d:%.2x', [Length(packet), packet[0]]) + want;
    end;
  end;
  Expect(got = want, 'the receiver got' + got + ', expected' + want);
end;

// 2001:db8::1, a documentation address. connect() is never refused.
procedure CheckIPv6;
var
  addr: array [0 .. 27] of byte;
  s: TSocket;
  wb: WSABUF;
  sent: DWORD;
  refused: integer;
begin
  FillChar(addr, SizeOf(addr), 0);
  PWord(@addr)^ := AF_INET6;
  addr[3] := 9; // the port
  addr[8] := $20;
  addr[9] := $01;
  addr[10] := $0D;
  addr[11] := $B8;
  addr[23] := 1;
  s := socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP);
  refused := 0;
  if (sendto(s, TEST_DATA[1], 20, 0, @addr, SizeOf(addr)) < 0) and (WSAGetLastError = WSAENETUNREACH) then
    Inc(refused);
  wb.len := 20;
  wb.buf := PAnsiChar(TEST_DATA);
  if (WSASendTo(s, @wb, 1, @sent, 0, PSockAddr(@addr)^, SizeOf(addr), nil, nil) <> 0) and
    (WSAGetLastError = WSAENETUNREACH) then
    Inc(refused);
  if (connect(s, PSockAddr(@addr)^, SizeOf(addr)) <> 0) and (WSAGetLastError = WSAENETUNREACH) then
    Finish(7, 'this machine has no route for IPv6');
  Expect(refused = IfThen(SameText(ParamStr(4), 'refused'), 2, 0), Format('%d of 2 sends were refused', [refused]));
end;

procedure CheckSpawn;
var
  cmd: string;
  si: TStartupInfoW;
  pi: TProcessInformation;
  code: DWORD;
begin
  cmd := '"' + OwnFolder + 'discord_media.exe" - - injected';
  UniqueString(cmd);
  FillChar(si, SizeOf(si), 0);
  si.cb := SizeOf(si);
  if not CreateProcessW(nil, PChar(cmd), nil, nil, false, 0, nil, nil, si, pi) then
    Finish(2, 'CreateProcessW failed, error ' + IntToStr(GetLastError));
  WaitForSingleObject(pi.hProcess, 30000);
  GetExitCodeProcess(pi.hProcess, code);
  Finish(code, Format('the started process ended with %d', [code]));
end;

procedure BusyThread(param: pointer); stdcall;
var
  value: array [0 .. 511] of WideChar;
begin
  while true do
    GetEnvironmentVariableW('https_proxy', value, Length(value));
end;

// One of the threads is likely to be killed inside drover's memory manager.
procedure CheckExit;
var
  i: integer;
  tid: DWORD;
begin
  for i := 1 to 4 do
    Need(CreateThread(nil, 0, @BusyThread, nil, 0, tid) <> 0, 'CreateThread');
  Sleep(30);
  ExitProcess(0);
end;

procedure CheckSocketError;
begin
  WSASetLastError(0);
  Expect((socket(12345, SOCK_DGRAM, 0) = INVALID_SOCKET) and (WSAGetLastError <> 0),
    'socket() with an unknown address family fails with an error');
end;

var
  how: string;
  wsa: TWSAData;

begin
  AddVectoredExceptionHandler(1, @PrintTrace);
  how := LowerCase(ParamStr(3));
  if how = 'hooks' then
    CheckHooks;
  if how = 'injected' then // what CheckSpawn starts: it does not load version.dll itself
    Expect(GetModuleHandle(PChar(VersionDllPath)) <> 0, 'drover is in the started process');
  if not SameText(ParamStr(ParamCount), 'nodll') then
    Need(LoadLibraryW(PChar(VersionDllPath)) <> 0, 'LoadLibrary');
  WSAStartup($202, wsa);
  if how = 'tcp' then
    CheckTcp
  else if how = 'seq' then
    CheckSequence
  else if how = 'ip6' then
    CheckIPv6
  else if how = 'spawn' then
    CheckSpawn
  else if how = 'sockerr' then
    CheckSocketError
  else if how = 'env' then
    Expect(GetEnvironmentVariable('https_proxy') = ParamStr(4),
      'https_proxy is ' + GetEnvironmentVariable('https_proxy'))
  else if how = 'exit' then
    CheckExit
  else
    CheckEcho(how);

end.
