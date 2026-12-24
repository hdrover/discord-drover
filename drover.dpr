library drover;

{$IFDEF FPC}{$ASMMODE INTEL}{$ENDIF}

uses
  // The host creates and retires threads outside the Pascal runtime.
  // Use the CRT heap for allocations shared with the voice worker.
  {$IFDEF FPC}cmem,{$ENDIF}
  {$IFNDEF FPC}System.{$ENDIF}SysUtils,
  {$IFNDEF FPC}Winapi.{$ENDIF}Windows,
  DDetours,
  WinSock2,
  SocketManager,
  Options,
  {$IFDEF FPC}Classes{$ELSE}System.IOUtils{$ENDIF},
  DiscordFolders,
  {$IFNDEF FPC}Winapi.{$ENDIF}WinHTTP,
  Injector,
  VoiceRelay,
  ProxyTranslator;

{$IFDEF FPC}
type
  TWinHttpCurrentUserIEProxyConfig = WINHTTP_CURRENT_USER_IE_PROXY_CONFIG;
{$ENDIF}

const
  INTERNET_SETTINGS_KEY = '\Software\Microsoft\Windows\CurrentVersion\Internet Settings';
  KEY_NAME_INFORMATION_CLASS = 3;

function NtQueryKey(KeyHandle: THandle; KeyInformationClass: integer; KeyInformation: pointer; Length: ULONG;
  var ResultLength: ULONG): LongInt; stdcall; external 'ntdll.dll';

var
  RealGetFileVersionInfoA: pointer;
  RealGetFileVersionInfoByHandle: pointer;
  RealGetFileVersionInfoExA: pointer;
  RealGetFileVersionInfoExW: pointer;
  RealGetFileVersionInfoSizeA: pointer;
  RealGetFileVersionInfoSizeExA: pointer;
  RealGetFileVersionInfoSizeExW: pointer;
  RealGetFileVersionInfoSizeW: pointer;
  RealGetFileVersionInfoW: pointer;
  RealVerFindFileA: pointer;
  RealVerFindFileW: pointer;
  RealVerInstallFileA: pointer;
  RealVerInstallFileW: pointer;
  RealVerLanguageNameA: pointer;
  RealVerLanguageNameW: pointer;
  RealVerQueryValueA: pointer;
  RealVerQueryValueW: pointer;

  RealGetEnvironmentVariableW: function(lpName: LPCWSTR; lpBuffer: LPWSTR; nSize: DWORD): DWORD; stdcall;
  RealRegQueryValueExW: function(key: HKEY; lpValueName: LPCWSTR; lpReserved: pointer; lpType: PDWORD; lpData: PByte;
    lpcbData: PDWORD): LongInt; stdcall;
  RealCreateProcessW: function(lpApplicationName: LPCWSTR; lpCommandLine: LPWSTR;
    lpProcessAttributes, lpThreadAttributes: PSecurityAttributes; bInheritHandles: bool; dwCreationFlags: DWORD;
    lpEnvironment: pointer; lpCurrentDirectory: LPCWSTR; const lpStartupInfo: TStartupInfoW;
    var lpProcessInformation: TProcessInformation): bool; stdcall;
  RealMoveFileExW: function(lpExistingFileName, lpNewFileName: LPCWSTR; dwFlags: DWORD): bool; stdcall;
  RealGetCommandLineW: function: LPWSTR; stdcall;

  RealSocket: function(af, type_, protocol: integer): TSocket; stdcall;
  RealWSASocketA: function(af, type_, protocol: integer; lpProtocolInfo: LPWSAPROTOCOL_INFOA; g: GROUP; dwFlags: DWORD)
    : TSocket; stdcall;
  RealWSASocket: function(af, type_, protocol: integer; lpProtocolInfo: LPWSAPROTOCOL_INFOW; g: GROUP; dwFlags: DWORD)
    : TSocket; stdcall;
  RealWSASend: function(s: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: PDWORD;
    dwFlags: DWORD; lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE)
    : integer; stdcall;
  RealWSARecv: function(s: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesRecvd: PDWORD;
    lpFlags: PDWORD; lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE)
    : integer; stdcall;
  RealWSASendTo: function(s: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: LPDWORD;
    dwFlags: DWORD; const lpTo: TSockAddr; iTolen: integer; lpOverlapped: LPWSAOVERLAPPED;
    lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
  RealWSASendMsg: function(s: TSocket; lpMsg: LPWSAMSG; dwFlags: DWORD; lpNumberOfBytesSent: PDWORD;
    lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
  RealWSARecvFrom: function(s: TSocket; buffers: LPWSABUF; count: DWORD; received, flags: PDWORD;
    addr: PSockAddr; size: PInteger; overlapped: LPWSAOVERLAPPED;
    completion: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
  RealRecvFrom: function(s: TSocket; var buf; len, flags: integer; addr: PSockAddr; size: PInteger): integer; stdcall;
  RealSendTo: function(s: TSocket; const buf; len, flags: integer; toAddr: PSockAddr; tolen: integer): integer; stdcall;
  RealSend: function(s: TSocket; const buf; len, flags: integer): integer; stdcall;
  RealRecv: function(s: TSocket; var buf; len, flags: integer): integer; stdcall;
  RealCloseSocket: function(s: TSocket): integer; stdcall;

  dllFullPath: string;
  dllDir: string;
  discordRootDir: string;
  currentProcessDir: string;
  sockManager: TSocketManager;
  droverOptions: TDroverOptions;
  proxyValue: TProxyValue;
  commandLineCache: string;
  guardMutex: THandle;

procedure MyGetFileVersionInfoA; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealGetFileVersionInfoA]
end;

procedure MyGetFileVersionInfoByHandle; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealGetFileVersionInfoByHandle]
end;

procedure MyGetFileVersionInfoExA; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealGetFileVersionInfoExA]
end;

procedure MyGetFileVersionInfoExW; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealGetFileVersionInfoExW]
end;

procedure MyGetFileVersionInfoSizeA; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealGetFileVersionInfoSizeA]
end;

procedure MyGetFileVersionInfoSizeExA; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealGetFileVersionInfoSizeExA]
end;

procedure MyGetFileVersionInfoSizeExW; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealGetFileVersionInfoSizeExW]
end;

procedure MyGetFileVersionInfoSizeW; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealGetFileVersionInfoSizeW]
end;

procedure MyGetFileVersionInfoW; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealGetFileVersionInfoW]
end;

procedure MyVerFindFileA; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealVerFindFileA]
end;

procedure MyVerFindFileW; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealVerFindFileW]
end;

procedure MyVerInstallFileA; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealVerInstallFileA]
end;

procedure MyVerInstallFileW; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealVerInstallFileW]
end;

procedure MyVerLanguageNameA; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealVerLanguageNameA]
end;

procedure MyVerLanguageNameW; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealVerLanguageNameW]
end;

procedure MyVerQueryValueA; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealVerQueryValueA]
end;

procedure MyVerQueryValueW; {$IFDEF FPC}assembler; nostackframe;{$ENDIF}
asm
  JMP [{$IFDEF FPC}RIP + {$ENDIF}RealVerQueryValueW]
end;

function ResolveConfigFilePath(const filename: string): string;
begin
  result := discordRootDir + filename;
  if not FileExists(result) then
    result := dllDir + filename;
end;

procedure EnsureShimPresentAfterRedirect(const rawTargetPath: string; redirectOk: boolean);
var
  savedErr: DWORD;
begin
  savedErr := GetLastError;
  try
    // If the redirected move failed, only restore the shim when the root launcher is missing
    RestoreShimFromBackup(rawTargetPath, redirectOk);
  finally
    SetLastError(savedErr);
  end;
end;

function IsProxyValueName(lpValueName: LPCWSTR): boolean;
begin
  result := (lpValueName <> nil) and ((lstrcmpiW(lpValueName, 'ProxyEnable') = 0) or
    (lstrcmpiW(lpValueName, 'ProxyServer') = 0) or (lstrcmpiW(lpValueName, 'ProxyOverride') = 0));
end;

function GetRegistryKeyPath(key: HKEY): string;
var
  buf: array [0 .. 1023] of byte;
  len: ULONG;
begin
  result := '';
  if NtQueryKey(THandle(key), KEY_NAME_INFORMATION_CLASS, @buf, SizeOf(buf), len) = 0 then
    SetString(result, PWideChar(@buf[SizeOf(ULONG)]), PULONG(@buf)^ div SizeOf(WideChar));
end;

function IsInternetSettingsKey(key: HKEY): boolean;
var
  path: string;
begin
  path := ExcludeTrailingPathDelimiter(GetRegistryKeyPath(key));
  result := (path <> '') and SameText(Copy(path, Length(path) - Length(INTERNET_SETTINGS_KEY) + 1, MaxInt), INTERNET_SETTINGS_KEY);
end;

function GetFakeInternetSettingsValue(lpValueName: LPCWSTR; lpType: PDWORD; lpData: pointer; lpcbData: PDWORD): LongInt;
const
  EMPTY_WIDE: WideChar = #0;
var
  strVal: string;
  valueType, requiredSize, enableValue: DWORD;
  src: pointer;
begin
  if (lpData <> nil) and (lpcbData = nil) then
    exit(ERROR_INVALID_PARAMETER);

  enableValue := 1;
  if lstrcmpiW(lpValueName, 'ProxyEnable') = 0 then
  begin
    valueType := REG_DWORD;
    src := @enableValue;
    requiredSize := SizeOf(DWORD);
  end
  else if lstrcmpiW(lpValueName, 'ProxyOverride') = 0 then
  begin
    valueType := REG_SZ;
    src := @EMPTY_WIDE;
    requiredSize := SizeOf(WideChar);
  end
  else
  begin
    strVal := proxyValue.host + ':' + IntToStr(proxyValue.port);
    valueType := REG_SZ;
    src := PWideChar(strVal);
    requiredSize := DWORD(Length(strVal) + 1) * SizeOf(WideChar);
  end;

  if lpType <> nil then
    lpType^ := valueType;

  result := ERROR_SUCCESS;
  if (lpData <> nil) and (lpcbData^ < requiredSize) then
    result := ERROR_MORE_DATA
  else if lpData <> nil then
    Move(src^, lpData^, requiredSize);
  if lpcbData <> nil then
    lpcbData^ := requiredSize;
end;

function MyRegQueryValueExW(key: HKEY; lpValueName: LPCWSTR; lpReserved: pointer; lpType: PDWORD; lpData: PByte;
  lpcbData: PDWORD): LongInt; stdcall;
begin
  if IsProxyValueName(lpValueName) and IsInternetSettingsKey(key) then
    result := GetFakeInternetSettingsValue(lpValueName, lpType, lpData, lpcbData)
  else
    result := RealRegQueryValueExW(key, lpValueName, lpReserved, lpType, lpData, lpcbData);
end;

function MyWinHttpGetIEProxyConfigForCurrentUser(var pProxyConfig: TWinHttpCurrentUserIEProxyConfig): bool; stdcall;
var
  server: string;
  byteLen: SIZE_T;
  pStr: LPWSTR;
begin
  server := proxyValue.host + ':' + IntToStr(proxyValue.port);
  byteLen := SIZE_T(Length(server) + 1) * SizeOf(WideChar);
  pStr := LPWSTR(GlobalAlloc(GMEM_FIXED, byteLen));
  if pStr = nil then
    exit(false);

  Move(PWideChar(server)^, pStr^, byteLen);
  ZeroMemory(@pProxyConfig, SizeOf(pProxyConfig));
  pProxyConfig.lpszProxy := pStr;
  result := true;
end;

function MyGetEnvironmentVariableW(lpName: LPCWSTR; lpBuffer: LPWSTR; nSize: DWORD): DWORD; stdcall;
var
  s: string;
  newValue: string;
  requiredSize: DWORD;
begin
  if proxyValue.isSpecified then
  begin
    s := lpName;
    if SameText(s, 'http_proxy') or SameText(s, 'https_proxy') then
    begin
      newValue := proxyValue.FormatToHttpEnv;
      requiredSize := DWORD(Length(newValue)) + 1;
      if (lpBuffer = nil) or (nSize < requiredSize) then
        exit(requiredSize);
      StringToWideChar(newValue, lpBuffer, nSize);
      result := Length(newValue);
      exit;
    end;

    if SameText(s, 'no_proxy') then
    begin
      SetLastError(ERROR_ENVVAR_NOT_FOUND);
      exit(0);
    end;
  end;

  result := RealGetEnvironmentVariableW(lpName, lpBuffer, nSize);
end;

procedure CopyFilesToAllDiscordDirs;
var
  dir, srcPath: string;
  srcOptionsPath, srcDllPath, dstOptionsPath, dstDllPath: string;
begin
  srcOptionsPath := ResolveConfigFilePath(OPTIONS_FILENAME);
  srcDllPath := dllFullPath;

  if not FileExists(srcOptionsPath) or not FileExists(srcDllPath) then
    exit;

  for dir in GetAppHostDirs(discordRootDir) do
  begin
    dstOptionsPath := dir + OPTIONS_FILENAME;
    dstDllPath := dir + DLL_FILENAME;

    if not FileExists(dstOptionsPath) and not FileExists(dstDllPath) then
    begin
      CopyFileW(PChar(srcOptionsPath), PChar(dstOptionsPath), true);
      CopyFileW(PChar(srcDllPath), PChar(dstDllPath), true);

      srcPath := ResolveConfigFilePath(PACKET_FILENAME);
      if FileExists(srcPath) then
        CopyFileW(PChar(srcPath), PChar(dir + PACKET_FILENAME), true);
    end;
  end;
end;

procedure CopyFilesOnCreateProcessIfNeeded(lpApplicationName: LPCWSTR);
var
  appName: string;
begin
  if lpApplicationName = nil then
    exit;

  appName := ExtractFileName(lpApplicationName);

  if IsDiscordExecutable(appName) or SameText(appName, 'reg.exe') then
    CopyFilesToAllDiscordDirs;
end;

function MyMoveFileExW(lpExistingFileName, lpNewFileName: LPCWSTR; dwFlags: DWORD): bool; stdcall;
var
  redirected: string;
begin
  if TryRedirectRootLauncherTarget(discordRootDir, string(lpExistingFileName), string(lpNewFileName), redirected) then
  begin
    result := RealMoveFileExW(lpExistingFileName, PWideChar(redirected), dwFlags or MOVEFILE_REPLACE_EXISTING);
    EnsureShimPresentAfterRedirect(string(lpNewFileName), result);
    // Rust's std::fs::rename retries ERROR_ACCESS_DENIED by handle on the original target, past this redirect
    if (not result) and (GetLastError = ERROR_ACCESS_DENIED) then
      SetLastError(ERROR_SHARING_VIOLATION);
    exit;
  end;

  result := RealMoveFileExW(lpExistingFileName, lpNewFileName, dwFlags);

  if result and IsAppHostDir(string(lpNewFileName)) then
    CopyFilesToAllDiscordDirs;
end;

function MyCreateProcessW(lpApplicationName: LPCWSTR; lpCommandLine: LPWSTR;
  lpProcessAttributes, lpThreadAttributes: PSecurityAttributes; bInheritHandles: bool; dwCreationFlags: DWORD;
  lpEnvironment: pointer; lpCurrentDirectory: LPCWSTR; const lpStartupInfo: TStartupInfoW;
  var lpProcessInformation: TProcessInformation): bool; stdcall;
var
  targetExe, injectDllPath: string;
  needInject: boolean;
  createFlags: DWORD;
begin
  targetExe := NormalizeWinPath(ExtractExecutableFromCommandLine(lpApplicationName, lpCommandLine));

  CopyFilesOnCreateProcessIfNeeded(lpApplicationName);

  needInject := ShouldInjectTargetProcess(targetExe);
  createFlags := dwCreationFlags;
  if needInject then
    createFlags := createFlags or CREATE_SUSPENDED;

  result := RealCreateProcessW(lpApplicationName, lpCommandLine, lpProcessAttributes, lpThreadAttributes,
    bInheritHandles, createFlags, lpEnvironment, lpCurrentDirectory, lpStartupInfo, lpProcessInformation);
  if not(result and needInject) then
    exit;

  injectDllPath := discordRootDir + DLL_FILENAME;
  if not FileExists(injectDllPath) then
    injectDllPath := dllFullPath;

  InjectDllIntoProcess(lpProcessInformation.hProcess, injectDllPath);

  if (dwCreationFlags and CREATE_SUSPENDED) = 0 then
    ResumeThread(lpProcessInformation.hThread);
end;

function InsideQuotes(const s: string; pos: integer): boolean;
var
  i: integer;
begin
  result := false;
  for i := 1 to pos do
    if s[i] = '"' then result := not result;
end;

procedure BuildCommandLineCache;
var
  s, proxyFlag: string;
  p: integer;
begin
  if Assigned(RealGetCommandLineW) then
    s := RealGetCommandLineW
  else
    s := GetCommandLineW;
  if proxyValue.isSpecified then
  begin
    // --proxy-server is a Chromium flag (Electron app-* only)
    if IsDiscordExecutable(ExtractFileName(ParamStr(0))) and IsAppHostDir(currentProcessDir) then
    begin
      // Insert before any unquoted "--" so Chromium does not ignore the flag
      proxyFlag := ' --proxy-server=' + proxyValue.FormatToChromeProxy;
      p := Pos(' -- ', s + ' ');
      while (p > 0) and InsideQuotes(s, p) do
        p := Pos(' -- ', s + ' ', p + 1);
      if p > 0 then
        Insert(proxyFlag, s, p)
      else
        s := s + proxyFlag;
    end;
  end;
  commandLineCache := s;
end;

function MyGetCommandLineW: LPWSTR; stdcall;
begin
  result := PChar(commandLineCache);
end;

function MySocket(af, type_, protocol: integer): TSocket; stdcall;
begin
  result := RealSocket(af, type_, protocol);
  sockManager.Add(result, type_, protocol);
end;

function MyWSASocketA(af, type_, protocol: integer; lpProtocolInfo: LPWSAPROTOCOL_INFOA; g: GROUP; dwFlags: DWORD)
  : TSocket; stdcall;
begin
  result := RealWSASocketA(af, type_, protocol, lpProtocolInfo, g, dwFlags);
  sockManager.Add(result, type_, protocol);
end;

function MyWSASocket(af, type_, protocol: integer; lpProtocolInfo: LPWSAPROTOCOL_INFOW; g: GROUP; dwFlags: DWORD)
  : TSocket; stdcall;
begin
  result := RealWSASocket(af, type_, protocol, lpProtocolInfo, g, dwFlags);
  sockManager.Add(result, type_, protocol);
end;

function MyCloseSocket(sock: TSocket): integer; stdcall;
begin
  CloseVoice(sock);
  sockManager.Remove(sock);
  result := RealCloseSocket(sock);
end;

function IsDiscovery(buf: pointer; len: integer): boolean;
const
  header: array[0..3] of Byte = (0, 1, 0, 70);
begin
  result := (len = 74) and (buf <> nil) and CompareMem(buf, @header, 4);
end;

function PrepareVoice(sock: TSocket; dest: PSockAddr; size: integer; discovery: boolean;
  out routed: TSockAddr): boolean;
begin
  if (dest <> nil) and (size >= SizeOf(routed)) then routed := dest^;
  result := RouteVoice(sock, dest, size, discovery, routed);
  if not result then WSASetLastError(WSAEHOSTUNREACH);
end;

function PrepareBuffers(sock: TSocket; dest: PSockAddr; size: integer; buffers: LPWSABUF;
  count: DWORD; out routed: TSockAddr): boolean;
var
  data: RawByteString;
begin
  if CalculateWSABufsTotalLen(buffers, count) = 74 then data := GatherWSABufs(buffers, count);
  result := PrepareVoice(sock, dest, size, IsDiscovery(pointer(data), Length(data)), routed);
end;

function MyWSASend(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: PDWORD;
  dwFlags: DWORD; lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE)
  : integer; stdcall;
var
  sockManagerItem: TSocketManagerItem;
  combined: RawByteString;
  sendRes: TProxySendResult;
  routed: TSockAddr;
begin
  if VoiceEnabled and not PrepareBuffers(sock, nil, 0, lpBuffers, dwBufferCount, routed) then
    exit(SOCKET_ERROR);
  if NeedsTcpProxyFirstSendInterception(proxyValue) and (CalculateWSABufsTotalLen(lpBuffers, dwBufferCount) > 0) and
    sockManager.IsFirstSend(sock, sockManagerItem) and sockManagerItem.isTcp then
  begin
    if lpOverlapped = nil then
    begin
      combined := GatherWSABufs(lpBuffers, dwBufferCount);
      sendRes := HandleFirstTcpSend(proxyValue, sockManager, sock, RealSend, RealRecv, combined[1], Length(combined),
        integer(dwFlags));
      if sendRes = psrHandled then
      begin
        if lpNumberOfBytesSent <> nil then
          lpNumberOfBytesSent^ := DWORD(Length(combined));
        exit(0);
      end
      else if sendRes = psrError then
        exit(SOCKET_ERROR);
    end
    else
      AddHttpProxyAuthorizationHeaderInPlace(proxyValue, lpBuffers, dwBufferCount);
  end;

  result := RealWSASend(sock, lpBuffers, dwBufferCount, lpNumberOfBytesSent, dwFlags, lpOverlapped,
    lpCompletionRoutine);
end;

function MySend(sock: TSocket; const buf; len, flags: integer): integer; stdcall;
var
  sockManagerItem: TSocketManagerItem;
  sendRes: TProxySendResult;
  routed: TSockAddr;
begin
  if VoiceEnabled and IsDiscovery(@buf, len) and not PrepareVoice(sock, nil, 0, true, routed) then
    exit(SOCKET_ERROR);
  if NeedsTcpProxyFirstSendInterception(proxyValue) and (@buf <> nil) and (len > 0) and
    sockManager.IsFirstSend(sock, sockManagerItem) and sockManagerItem.isTcp then
  begin
    sendRes := HandleFirstTcpSend(proxyValue, sockManager, sock, RealSend, RealRecv, buf, len, flags);
    if sendRes = psrHandled then
      exit(len)
    else if sendRes = psrError then
      exit(SOCKET_ERROR);
  end;

  result := RealSend(sock, buf, len, flags);
end;

function MyRecv(sock: TSocket; var buf; len, flags: integer): integer; stdcall;
begin
  if not(proxyValue.isSocks5 and TryRecvProxyReply(sockManager, sock, RealRecv, buf, len, flags, result)) then
    result := RealRecv(sock, buf, len, flags);
end;

function MyWSARecv(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesRecvd: PDWORD;
  lpFlags: PDWORD; lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE)
  : integer; stdcall;
var
  first: LPWSABUF;
  count: DWORD;
  n: integer;
begin
  // Handles sync reads (libuv); tokio uses recv and Chromium handles SOCKS5 natively
  if (lpOverlapped = nil) and (lpBuffers <> nil) and (dwBufferCount > 0) and (lpNumberOfBytesRecvd <> nil) and
    (lpFlags <> nil) then
  begin
    first := lpBuffers;
    count := dwBufferCount;
    while (count > 1) and (first.len = 0) do
    begin
      Inc(first);
      Dec(count);
    end;
    if TryRecvProxyReply(sockManager, sock, RealRecv, first.buf^, integer(first.len), integer(lpFlags^), n) then
    begin
      if n = SOCKET_ERROR then
        exit(SOCKET_ERROR);
      lpNumberOfBytesRecvd^ := DWORD(n);
      lpFlags^ := 0;
      exit(0);
    end;
  end;

  result := RealWSARecv(sock, lpBuffers, dwBufferCount, lpNumberOfBytesRecvd, lpFlags, lpOverlapped,
    lpCompletionRoutine);
end;

procedure DoUdpDiscovery(sock: TSocket; const data: RawByteString; pDestAddr: PSockAddr; destLen: integer);
var
  payload: byte;
  packetData: TBytes;
  packetPath: string;
begin
  if (Copy(data, 1, 4) <> #$00#$01#$00#$46) or not sockManager.TryMarkUdpDiscovery(sock) then
    exit;

  packetPath := ResolveConfigFilePath(PACKET_FILENAME);
  if FileExists(packetPath) then
  begin
    try
      {$IFDEF FPC}
      with TFileStream.Create(packetPath, fmOpenRead or fmShareDenyNone) do
      try
        SetLength(packetData, Size);
        if Size > 0 then ReadBuffer(packetData[0], Size);
      finally
        Free;
      end;
      {$ELSE}
      packetData := TFile.ReadAllBytes(packetPath);
      {$ENDIF}
      if Length(packetData) > 0 then
        RealSendTo(sock, packetData[0], Length(packetData), 0, pDestAddr, destLen);
    except
    end;
  end;

  payload := 0;
  RealSendTo(sock, payload, 1, 0, pDestAddr, destLen);
  payload := 1;
  RealSendTo(sock, payload, 1, 0, pDestAddr, destLen);

  Sleep(50);
end;

function MyWSASendTo(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: LPDWORD;
  dwFlags: DWORD; const lpTo: TSockAddr; iTolen: integer; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
var
  routed: TSockAddr;
begin
  if VoiceEnabled then
  begin
    if not PrepareBuffers(sock, @lpTo, iTolen, lpBuffers, dwBufferCount, routed) then exit(SOCKET_ERROR);
    if (@lpTo <> nil) and (iTolen = SizeOf(routed)) then
      exit(RealWSASendTo(sock, lpBuffers, dwBufferCount, lpNumberOfBytesSent, dwFlags, routed, iTolen,
        lpOverlapped, lpCompletionRoutine));
  end
  else if CalculateWSABufsTotalLen(lpBuffers, dwBufferCount) = 74 then
    DoUdpDiscovery(sock, GatherWSABufs(lpBuffers, dwBufferCount), @lpTo, iTolen);

  result := RealWSASendTo(sock, lpBuffers, dwBufferCount, lpNumberOfBytesSent, dwFlags, lpTo, iTolen, lpOverlapped,
    lpCompletionRoutine);
end;

function MyWSARecvFrom(sock: TSocket; buffers: LPWSABUF; count: DWORD; received, flags: PDWORD;
  addr: PSockAddr; size: PInteger; overlapped: LPWSAOVERLAPPED;
  completion: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
begin
  result := RealWSARecvFrom(sock, buffers, count, received, flags, addr, size, overlapped, completion);
  if (result = 0) and (overlapped = nil) and (size <> nil) and (size^ = SizeOf(TSockAddr)) then
    RestoreVoicePeer(sock, addr);
end;

function MyRecvFrom(sock: TSocket; var buf; len, flags: integer; addr: PSockAddr; size: PInteger): integer; stdcall;
begin
  result := RealRecvFrom(sock, buf, len, flags, addr, size);
  if (result >= 0) and (size <> nil) and (size^ = SizeOf(TSockAddr)) then RestoreVoicePeer(sock, addr);
end;

function MySendTo(sock: TSocket; const buf; len, flags: integer; toAddr: PSockAddr; tolen: integer): integer; stdcall;
var
  header: RawByteString;
  routed: TSockAddr;
begin
  if VoiceEnabled then
  begin
    if not PrepareVoice(sock, toAddr, tolen, IsDiscovery(@buf, len), routed) then exit(SOCKET_ERROR);
    if (toAddr <> nil) and (tolen = SizeOf(routed)) then toAddr := @routed;
  end
  else if (@buf <> nil) and (len = 74) then
  begin
    SetString(header, PAnsiChar(@buf), 4);
    DoUdpDiscovery(sock, header, toAddr, tolen);
  end;

  result := RealSendTo(sock, buf, len, flags, toAddr, tolen);
end;

function MyWSASendMsg(sock: TSocket; lpMsg: LPWSAMSG; dwFlags: DWORD; lpNumberOfBytesSent: PDWORD;
  lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
var
  routed: TSockAddr;
  msg: TWSAMSG;
begin
  if VoiceEnabled and (lpMsg <> nil) then
  begin
    msg := lpMsg^;
    if not PrepareBuffers(sock, PSockAddr(msg.name), msg.namelen, msg.lpBuffers, msg.dwBufferCount, routed) then
      exit(SOCKET_ERROR);
    if (msg.name <> nil) and (msg.namelen = SizeOf(routed)) then msg.name := @routed;
    lpMsg := @msg;
  end
  else if (lpMsg <> nil) and (CalculateWSABufsTotalLen(lpMsg.lpBuffers, lpMsg.dwBufferCount) = 74) then
    DoUdpDiscovery(sock, GatherWSABufs(lpMsg.lpBuffers, lpMsg.dwBufferCount), PSockAddr(lpMsg.name), lpMsg.namelen);

  result := RealWSASendMsg(sock, lpMsg, dwFlags, lpNumberOfBytesSent, lpOverlapped, lpCompletionRoutine);
end;

function GetSystemFolder: string;
var
  s: string;
begin
  SetLength(s, MAX_PATH);
  GetSystemDirectoryW(PChar(s), MAX_PATH);
  result := IncludeTrailingPathDelimiter(PChar(s));
end;

procedure LoadOriginalVersionDll;
var
  hOriginal: THandle;
begin
  hOriginal := LoadLibraryW(PChar(GetSystemFolder + 'version.dll'));
  if hOriginal = 0 then
    raise Exception.Create('Error.');

  RealGetFileVersionInfoA := GetProcAddress(hOriginal, 'GetFileVersionInfoA');
  RealGetFileVersionInfoByHandle := GetProcAddress(hOriginal, 'GetFileVersionInfoByHandle');
  RealGetFileVersionInfoExA := GetProcAddress(hOriginal, 'GetFileVersionInfoExA');
  RealGetFileVersionInfoExW := GetProcAddress(hOriginal, 'GetFileVersionInfoExW');
  RealGetFileVersionInfoSizeA := GetProcAddress(hOriginal, 'GetFileVersionInfoSizeA');
  RealGetFileVersionInfoSizeExA := GetProcAddress(hOriginal, 'GetFileVersionInfoSizeExA');
  RealGetFileVersionInfoSizeExW := GetProcAddress(hOriginal, 'GetFileVersionInfoSizeExW');
  RealGetFileVersionInfoSizeW := GetProcAddress(hOriginal, 'GetFileVersionInfoSizeW');
  RealGetFileVersionInfoW := GetProcAddress(hOriginal, 'GetFileVersionInfoW');
  RealVerFindFileA := GetProcAddress(hOriginal, 'VerFindFileA');
  RealVerFindFileW := GetProcAddress(hOriginal, 'VerFindFileW');
  RealVerInstallFileA := GetProcAddress(hOriginal, 'VerInstallFileA');
  RealVerInstallFileW := GetProcAddress(hOriginal, 'VerInstallFileW');
  RealVerLanguageNameA := GetProcAddress(hOriginal, 'VerLanguageNameA');
  RealVerLanguageNameW := GetProcAddress(hOriginal, 'VerLanguageNameW');
  RealVerQueryValueA := GetProcAddress(hOriginal, 'VerQueryValueA');
  RealVerQueryValueW := GetProcAddress(hOriginal, 'VerQueryValueW');
end;

exports
  MyGetFileVersionInfoA index 1 name 'GetFileVersionInfoA',
  MyGetFileVersionInfoByHandle index 2 name 'GetFileVersionInfoByHandle',
  MyGetFileVersionInfoExA index 3 name 'GetFileVersionInfoExA',
  MyGetFileVersionInfoExW index 4 name 'GetFileVersionInfoExW',
  MyGetFileVersionInfoSizeA index 5 name 'GetFileVersionInfoSizeA',
  MyGetFileVersionInfoSizeExA index 6 name 'GetFileVersionInfoSizeExA',
  MyGetFileVersionInfoSizeExW index 7 name 'GetFileVersionInfoSizeExW',
  MyGetFileVersionInfoSizeW index 8 name 'GetFileVersionInfoSizeW',
  MyGetFileVersionInfoW index 9 name 'GetFileVersionInfoW',
  MyVerFindFileA index 10 name 'VerFindFileA',
  MyVerFindFileW index 11 name 'VerFindFileW',
  MyVerInstallFileA index 12 name 'VerInstallFileA',
  MyVerInstallFileW index 13 name 'VerInstallFileW',
  MyVerLanguageNameA index 14 name 'VerLanguageNameA',
  MyVerLanguageNameW index 15 name 'VerLanguageNameW',
  MyVerQueryValueA index 16 name 'VerQueryValueA',
  MyVerQueryValueW index 17 name 'VerQueryValueW';

begin
  {$IFNDEF FPC}IsMultiThread := true;{$ENDIF}

  LoadOriginalVersionDll;

  dllFullPath := GetModuleName(HInstance);
  dllDir := ExtractFilePath(dllFullPath);
  currentProcessDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)));

  // Skip non-Discord processes (e.g. drover.exe loading version.dll from its own folder)
  if not IsAnyDiscordProcessExecutable(ExtractFileName(ParamStr(0))) then
    exit;

  discordRootDir := DiscordRootOf(dllDir);

  // Avoid double-hooking if loaded from both root (injected) and app-* (sideloaded)
  guardMutex := CreateMutexW(nil, false, PWideChar('Local\DroverHooksActive_PID_' + IntToStr(GetCurrentProcessId)));
  if (guardMutex <> 0) and (GetLastError = ERROR_ALREADY_EXISTS) then
  begin
    CloseHandle(guardMutex);
    exit;
  end;

  sockManager := TSocketManager.Create;

  droverOptions := LoadOptions(ResolveConfigFilePath(OPTIONS_FILENAME));
  proxyValue.ParseFromString(droverOptions.proxy);
  ConfigureVoice(droverOptions.voice);

  BuildCommandLineCache;

  RealGetEnvironmentVariableW := InterceptCreate(@GetEnvironmentVariableW, @MyGetEnvironmentVariableW);
  if proxyValue.isSpecified then
  begin
    RealRegQueryValueExW := InterceptCreate(@RegQueryValueExW, @MyRegQueryValueExW);
    InterceptCreate(@WinHttpGetIEProxyConfigForCurrentUser, @MyWinHttpGetIEProxyConfigForCurrentUser);
  end;

  RealCreateProcessW := InterceptCreate(@CreateProcessW, @MyCreateProcessW);
  RealMoveFileExW := InterceptCreate(@MoveFileExW, @MyMoveFileExW);
  RealGetCommandLineW := InterceptCreate(@GetCommandLineW, @MyGetCommandLineW);

  RealSocket := InterceptCreate(@socket, @MySocket);
  RealWSASocketA := InterceptCreate(@WSASocketA, @MyWSASocketA);
  RealWSASocket := InterceptCreate(@WSASocketW, @MyWSASocket);
  RealWSASend := InterceptCreate(@WSASend, @MyWSASend);
  RealCloseSocket := InterceptCreate(@closesocket, @MyCloseSocket);
  if proxyValue.isSocks5 then
    RealWSARecv := InterceptCreate(@WSARecv, @MyWSARecv);
  if not SameText(droverOptions.voice, 'system') then
  begin
    if VoiceEnabled then
    begin
      RealRecvFrom := InterceptCreate(@recvfrom, @MyRecvFrom);
      RealWSARecvFrom := InterceptCreate(@WSARecvFrom, @MyWSARecvFrom);
    end;
    RealWSASendTo := InterceptCreate(@WSASendTo, @MyWSASendTo);
    RealSendTo := InterceptCreate(@sendto, @MySendTo);
    RealWSASendMsg := InterceptCreate(@WSASendMsg, @MyWSASendMsg);
  end;
  RealSend := InterceptCreate(@send, @MySend);
  RealRecv := InterceptCreate(@recv, @MyRecv);

end.
