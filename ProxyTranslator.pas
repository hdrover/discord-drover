unit ProxyTranslator;

interface

uses
  {$IFNDEF FPC}System.{$ENDIF}SysUtils,
  {$IFNDEF FPC}Winapi.{$ENDIF}Windows,
  WinSock2,
  Options,
  SocketManager;

type
  TRealSendFn = function(s: TSocket; const buf; len, flags: integer): integer; stdcall;
  TRealRecvFn = function(s: TSocket; var buf; len, flags: integer): integer; stdcall;

  TProxySendResult = (psrPassThrough, psrHandled, psrError);

function NeedsTcpProxyFirstSendInterception(const proxyValue: TProxyValue): boolean;
function CalculateWSABufsTotalLen(lpBuffers: LPWSABUF; dwBufferCount: DWORD): integer;
function GatherWSABufs(lpBuffers: LPWSABUF; dwBufferCount: DWORD): RawByteString;

function HandleFirstTcpSend(const proxyValue: TProxyValue; sockManager: TSocketManager; sock: TSocket;
  realSend: TRealSendFn; realRecv: TRealRecvFn; const buf; len, flags: integer): TProxySendResult;
procedure AddHttpProxyAuthorizationHeaderInPlace(const proxyValue: TProxyValue; lpBuffers: LPWSABUF;
  dwBufferCount: DWORD);

function TryRecvProxyReply(sockManager: TSocketManager; sock: TSocket; realRecv: TRealRecvFn; var buf;
  len, flags: integer; out res: integer): boolean;

implementation

uses
  {$IFDEF FPC}Base64,{$ELSE}System.NetEncoding,{$ENDIF}
  {$IFDEF FPC}RegExpr;{$ELSE}System.RegularExpressions;{$ENDIF}

type
  TWSABufArray = array [0 .. 65535] of WSABUF;
  PWSABufArray = ^TWSABufArray;

const
  CONNECT_PREFIX: RawByteString = 'CONNECT ';
  HTTP_ESTABLISHED_RESP: RawByteString = 'HTTP/1.1 200 Connection Established' + #13#10 + #13#10;
  HTTP_BAD_GATEWAY_RESP: RawByteString = 'HTTP/1.1 502 Bad Gateway' + #13#10 + #13#10;
  SYNC_TIMEOUT_MS = 10 * 1000;

function NeedsTcpProxyFirstSendInterception(const proxyValue: TProxyValue): boolean;
begin
  result := proxyValue.isSpecified and (proxyValue.isSocks5 or (proxyValue.isHttp and proxyValue.isAuth));
end;

function CalculateWSABufsTotalLen(lpBuffers: LPWSABUF; dwBufferCount: DWORD): integer;
var
  bufArr: PWSABufArray;
  i: integer;
begin
  result := 0;
  if (lpBuffers = nil) or (dwBufferCount = 0) then
    exit;

  bufArr := PWSABufArray(lpBuffers);
  for i := 0 to integer(dwBufferCount) - 1 do
    if (bufArr[i].buf <> nil) and (bufArr[i].len > 0) then
      Inc(result, integer(bufArr[i].len));
end;

function GatherWSABufs(lpBuffers: LPWSABUF; dwBufferCount: DWORD): RawByteString;
var
  bufArr: PWSABufArray;
  totalLen, offset, i: integer;
begin
  result := '';
  totalLen := CalculateWSABufsTotalLen(lpBuffers, dwBufferCount);
  if totalLen <= 0 then
    exit;

  SetLength(result, totalLen);
  bufArr := PWSABufArray(lpBuffers);
  offset := 1;
  for i := 0 to integer(dwBufferCount) - 1 do
    if (bufArr[i].buf <> nil) and (bufArr[i].len > 0) then
    begin
      Move(bufArr[i].buf^, result[offset], integer(bufArr[i].len));
      Inc(offset, integer(bufArr[i].len));
    end;
end;

function WaitSocketReady(sock: TSocket; deadline: Int64): boolean;
var
  fdSet: TFDSet;
  tv: TTimeVal;
  timeoutMs: Int64;
  rc: integer;
begin
  timeoutMs := deadline - Int64(GetTickCount64);
  if timeoutMs <= 0 then
  begin
    WSASetLastError(WSAETIMEDOUT);
    exit(false);
  end;

  FD_ZERO(fdSet);
  fdSet.fd_count := 1;
  fdSet.fd_array[0] := sock;
  tv.tv_sec := timeoutMs div 1000;
  tv.tv_usec := (timeoutMs mod 1000) * 1000;
  rc := select(0, @fdSet, nil, nil, @tv);
  if rc = 0 then
    WSASetLastError(WSAETIMEDOUT);
  result := rc > 0;
end;

// MSG_PEEK requires wantLen = 1
function RecvExactSync(sock: TSocket; realRecv: TRealRecvFn; pBuf: PByte; wantLen: integer; deadline: Int64;
  flags: integer = 0): boolean;
var
  got, rc: integer;
begin
  got := 0;
  while got < wantLen do
  begin
    if not WaitSocketReady(sock, deadline) then
      exit(false);

    rc := realRecv(sock, pBuf[got], wantLen - got, flags);
    if rc > 0 then
      Inc(got, rc)
    else if rc = 0 then
    begin
      WSASetLastError(WSAECONNRESET);
      exit(false);
    end
    else if WSAGetLastError <> WSAEWOULDBLOCK then
      exit(false);
  end;
  result := true;
end;

function SendWhole(sock: TSocket; realSend: TRealSendFn; const data: RawByteString; flags: integer): boolean;
var
  rc: integer;
begin
  rc := realSend(sock, data[1], Length(data), flags);
  result := rc = Length(data);
  // Report a fatal error instead of WSAEWOULDBLOCK: IsFirstSend is consumed, so a retry would bypass translation
  if (not result) and ((rc >= 0) or (WSAGetLastError = WSAEWOULDBLOCK)) then
    WSASetLastError(WSAECONNABORTED);
end;

function BuildProxyBasicAuthHeaderLine(const proxyValue: TProxyValue): RawByteString;
begin
  // Base64String does not wrap at 76 chars like TNetEncoding.Base64
  result := 'Proxy-Authorization: Basic ' +
    {$IFDEF FPC}
    EncodeStringBase64(UTF8Encode(proxyValue.login + ':' + proxyValue.password));
    {$ELSE}
    RawByteString(TNetEncoding.Base64String.EncodeBytesToString(TEncoding.UTF8.GetBytes(proxyValue.login + ':' +
    proxyValue.password)));
    {$ENDIF}
end;

function HasProxyAuthorizationHeaderCI(const pck: RawByteString): boolean;
begin
  result := Pos(RawByteString(#13#10 + 'proxy-authorization:'), LowerCase(string(pck))) > 0;
end;

function ParseConnectTarget(const request: RawByteString; out host: AnsiString; out port: integer): boolean;
var
  {$IFDEF FPC}match: TRegExpr;{$ELSE}match: TMatch;{$ENDIF}
begin
  // Trailing space ensures the port was not split across sends
  {$IFDEF FPC}
  match := TRegExpr.Create('^CONNECT ([^\s:]{1,255}):(\d{1,5}) ');
  try
    result := match.Exec(string(request));
    if result then
    begin
      host := AnsiString(match.Match[1]);
      port := StrToInt(match.Match[2]);
      result := (port >= 1) and (port <= 65535);
    end;
  finally
    match.Free;
  end;
  {$ELSE}
  match := TRegEx.match(string(request), '\ACONNECT ([^\s:]{1,255}):(\d{1,5}) ');
  result := match.Success;
  if result then
  begin
    host := AnsiString(match.Groups[1].Value);
    port := StrToInt(match.Groups[2].Value);
    result := (port >= 1) and (port <= 65535);
  end;
  {$ENDIF}

end;

function ConvertHttpToSocks5(sockManager: TSocketManager; sock: TSocket; realSend: TRealSendFn; realRecv: TRealRecvFn;
  const request: RawByteString; flags: integer): TProxySendResult;
var
  greeting, packet: RawByteString;
  targetHost: AnsiString;
  targetPort: integer;
  reply: array [0 .. 1] of Byte;
begin
  result := psrPassThrough;
  if not ParseConnectTarget(request, targetHost, targetPort) then
    exit;
  packet := #$05#$01#$00#$03 + RawByteString(AnsiChar(Length(targetHost))) + RawByteString(targetHost) +
    RawByteString(AnsiChar(Hi(targetPort))) + RawByteString(AnsiChar(Lo(targetPort)));

  greeting := #$05#$01#$00;
  if (not SendWhole(sock, realSend, greeting, flags)) or
    (not RecvExactSync(sock, realRecv, @reply[0], 2, Int64(GetTickCount64) + SYNC_TIMEOUT_MS)) then
    exit(psrError);
  if (reply[0] <> $05) or (reply[1] <> $00) then
  begin
    WSASetLastError(WSAECONNREFUSED);
    exit(psrError);
  end;
  if not SendWhole(sock, realSend, packet, flags) then
    exit(psrError);

  sockManager.SetFakeHttpProxyFlag(sock);
  result := psrHandled;
end;

function SendConnectWithBasicAuthSync(const proxyValue: TProxyValue; sock: TSocket; realSend: TRealSendFn;
  const request: RawByteString; flags: integer): TProxySendResult;
var
  modified: RawByteString;
  firstCrlf: integer;
begin
  result := psrPassThrough;
  firstCrlf := Pos(RawByteString(#13#10), request);
  if (firstCrlf < 1) or HasProxyAuthorizationHeaderCI(request) then
    exit;

  modified := Copy(request, 1, firstCrlf + 1) + BuildProxyBasicAuthHeaderLine(proxyValue) + #13#10 +
    Copy(request, firstCrlf + 2, MaxInt);
  if SendWhole(sock, realSend, modified, flags) then
    result := psrHandled
  else
    result := psrError;
end;

function HandleFirstTcpSend(const proxyValue: TProxyValue; sockManager: TSocketManager; sock: TSocket;
  realSend: TRealSendFn; realRecv: TRealRecvFn; const buf; len, flags: integer): TProxySendResult;
var
  request: RawByteString;
begin
  result := psrPassThrough;
  if (len < 12) or not CompareMem(@buf, PAnsiChar(CONNECT_PREFIX), Length(CONNECT_PREFIX)) then
    exit;

  SetString(request, PAnsiChar(@buf), len);
  if proxyValue.isSocks5 then
    result := ConvertHttpToSocks5(sockManager, sock, realSend, realRecv, request, flags)
  else if proxyValue.isHttp and proxyValue.isAuth then
    result := SendConnectWithBasicAuthSync(proxyValue, sock, realSend, request, flags);
end;

// Overlapped buffers cannot be resized, so replace User-Agent in place and pad to the same length
procedure AddHttpProxyAuthorizationHeaderInPlace(const proxyValue: TProxyValue; lpBuffers: LPWSABUF;
  dwBufferCount: DWORD);
var
  pck, injectedData: RawByteString;
  uaStartPos, uaEndPos, uaLen, fillerLen: integer;
begin
  if (not proxyValue.isHttp) or (not proxyValue.isAuth) or (lpBuffers = nil) or (dwBufferCount <> 1) or
    (lpBuffers.len < DWORD(Length(CONNECT_PREFIX))) or
    (not CompareMem(lpBuffers.buf, PAnsiChar(CONNECT_PREFIX), Length(CONNECT_PREFIX))) then
    exit;

  SetString(pck, lpBuffers.buf, lpBuffers.len);
  if HasProxyAuthorizationHeaderCI(pck) then
    exit;

  uaStartPos := Pos(RawByteString('User-Agent:'), pck);
  if uaStartPos < 1 then
    exit;
  uaEndPos := Pos(RawByteString(#13#10), pck, uaStartPos);
  if uaEndPos < 1 then
    exit;
  uaLen := uaEndPos - uaStartPos;

  injectedData := BuildProxyBasicAuthHeaderLine(proxyValue);
  fillerLen := uaLen - Length(injectedData);
  if fillerLen < 6 then
    exit;
  injectedData := injectedData + #13#10 + 'X: ' + RawByteString(StringOfChar('X', fillerLen - 5));

  Move(injectedData[1], (PByte(lpBuffers.buf) + uaStartPos - 1)^, uaLen);
end;

function ReadSocks5Reply(sock: TSocket; realRecv: TRealRecvFn; out httpReply: RawByteString): boolean;
var
  work: array [0 .. 263] of Byte;
  haveLen, replyLen: integer;
  deadline: Int64;

  function EnsureBytes(wantLen: integer): boolean;
  begin
    result := (haveLen >= wantLen) or RecvExactSync(sock, realRecv, @work[haveLen], wantLen - haveLen, deadline);
    if result and (haveLen < wantLen) then
      haveLen := wantLen;
  end;

begin
  result := false;
  haveLen := 0;
  deadline := Int64(GetTickCount64) + SYNC_TIMEOUT_MS;
  if not EnsureBytes(4) then
    exit;

  case work[3] of
    $01:
      replyLen := 10; // IPv4: 4 + 4 + 2
    $04:
      replyLen := 22; // IPv6: 4 + 16 + 2
    $03:
      begin
        if not EnsureBytes(5) then
          exit;
        replyLen := 7 + integer(work[4]); // Domain: 4 + 1 + len + 2
      end;
  else
    begin
      WSASetLastError(WSAECONNRESET);
      exit;
    end;
  end;

  // Peek the last byte so it stays buffered and keeps the socket readable until the full HTTP reply is delivered
  if (not EnsureBytes(replyLen - 1)) or (not RecvExactSync(sock, realRecv, @work[replyLen - 1], 1, deadline, MSG_PEEK))
  then
    exit;

  if (work[1] = $00) and (work[2] = $00) then
    httpReply := HTTP_ESTABLISHED_RESP
  else
    httpReply := HTTP_BAD_GATEWAY_RESP;
  result := true;
end;

function TryRecvProxyReply(sockManager: TSocketManager; sock: TSocket; realRecv: TRealRecvFn; var buf;
  len, flags: integer; out res: integer): boolean;
var
  pending: RawByteString;
  b: Byte;
  ok: boolean;
  rc, err: integer;
begin
  result := (@buf <> nil) and (len > 0) and sockManager.GetProxyReply(sock, pending);
  if not result then
    exit;

  // Peek the queued byte on every call to preserve blocking/EOF semantics and re-arm WSAEventSelect FD_READ
  res := realRecv(sock, b, 1, MSG_PEEK);
  if res <= 0 then
    exit;

  ok := true;
  if pending = '' then
  begin
    if b <> $05 then
    begin
      sockManager.SetProxyReplyPending(sock, '');
      exit(false);
    end;
    ok := ReadSocks5Reply(sock, realRecv, pending);
  end;

  if ok then
  begin
    res := Length(pending);
    if res > len then
      res := len;
    Move(pending[1], buf, res);
    if (flags and MSG_PEEK) = 0 then
    begin
      Delete(pending, 1, res);
      if pending = '' then
      begin
        // Consume the last peeked SOCKS5 byte
        rc := realRecv(sock, b, 1, 0);
        if rc = 0 then
          WSASetLastError(WSAECONNRESET);
        ok := rc = 1;
      end;
    end;
  end;

  if ok then
    sockManager.SetProxyReplyPending(sock, pending)
  else
  begin
    err := WSAGetLastError;
    sockManager.SetProxyReplyPending(sock, '');
    WSASetLastError(err);
    res := SOCKET_ERROR;
  end;
end;

end.
