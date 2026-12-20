library drover;

uses
  System.SysUtils,
  Winapi.Windows,
  DDetours,
  WinSock2,
  SocketManager,
  Options,
  System.IOUtils,
  DiscordFolders,
  Winapi.WinHTTP,
  Injector,
  ProxyTranslator,
  UdpProxy;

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
  RealWSASocket: function(af, type_, protocol: integer; lpProtocolInfo: LPWSAPROTOCOL_INFO; g: GROUP; dwFlags: DWORD)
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
  RealSendTo: function(s: TSocket; const buf; len, flags: integer; toAddr: PSockAddr; tolen: integer): integer; stdcall;
  RealSend: function(s: TSocket; const buf; len, flags: integer): integer; stdcall;
  RealRecv: function(s: TSocket; var buf; len, flags: integer): integer; stdcall;
  RealCloseSocket: function(s: TSocket): integer; stdcall;
  RealRecvFrom: TRecvFromFunc;
  RealWSARecvFrom: TWSARecvFromFunc;
  RealWSADuplicateSocketW: function(s: TSocket; dwProcessId: DWORD; var lpProtocolInfo: WSAPROTOCOL_INFOW)
    : integer; stdcall;
  RealWSAIoctl: TWSAIoctlFunc;
  RealWSARecvMsg: TWSARecvMsgFunc;

  dllFullPath: string;
  dllDir: string;
  discordRootDir: string;
  currentProcessDir: string;
  sockManager: TSocketManager;
  droverOptions: TDroverOptions;
  proxyValue: TProxyValue;
  commandLineCache: string;
  guardMutex: THandle;
  udpRelay: TUdpProxy;
  previousDllProc: TDLLProcEx;

procedure MyGetFileVersionInfoA;
asm
  JMP [RealGetFileVersionInfoA]
end;

procedure MyGetFileVersionInfoByHandle;
asm
  JMP [RealGetFileVersionInfoByHandle]
end;

procedure MyGetFileVersionInfoExA;
asm
  JMP [RealGetFileVersionInfoExA]
end;

procedure MyGetFileVersionInfoExW;
asm
  JMP [RealGetFileVersionInfoExW]
end;

procedure MyGetFileVersionInfoSizeA;
asm
  JMP [RealGetFileVersionInfoSizeA]
end;

procedure MyGetFileVersionInfoSizeExA;
asm
  JMP [RealGetFileVersionInfoSizeExA]
end;

procedure MyGetFileVersionInfoSizeExW;
asm
  JMP [RealGetFileVersionInfoSizeExW]
end;

procedure MyGetFileVersionInfoSizeW;
asm
  JMP [RealGetFileVersionInfoSizeW]
end;

procedure MyGetFileVersionInfoW;
asm
  JMP [RealGetFileVersionInfoW]
end;

procedure MyVerFindFileA;
asm
  JMP [RealVerFindFileA]
end;

procedure MyVerFindFileW;
asm
  JMP [RealVerFindFileW]
end;

procedure MyVerInstallFileA;
asm
  JMP [RealVerInstallFileA]
end;

procedure MyVerInstallFileW;
asm
  JMP [RealVerInstallFileW]
end;

procedure MyVerLanguageNameA;
asm
  JMP [RealVerLanguageNameA]
end;

procedure MyVerLanguageNameW;
asm
  JMP [RealVerLanguageNameW]
end;

procedure MyVerQueryValueA;
asm
  JMP [RealVerQueryValueA]
end;

procedure MyVerQueryValueW;
asm
  JMP [RealVerQueryValueW]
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
  result := (path <> '') and path.EndsWith(INTERNET_SETTINGS_KEY, true);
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
      CopyFile(PChar(srcOptionsPath), PChar(dstOptionsPath), true);
      CopyFile(PChar(srcDllPath), PChar(dstDllPath), true);

      srcPath := ResolveConfigFilePath(PACKET_FILENAME);
      if FileExists(srcPath) then
        CopyFile(PChar(srcPath), PChar(dir + PACKET_FILENAME), true);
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
      while (p > 0) and Odd(Copy(s, 1, p).CountChar('"')) do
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
  if udpRelay <> nil then
    udpRelay.OnSocketCreated(result);
end;

function MyWSASocket(af, type_, protocol: integer; lpProtocolInfo: LPWSAPROTOCOL_INFO; g: GROUP; dwFlags: DWORD)
  : TSocket; stdcall;
begin
  result := RealWSASocket(af, type_, protocol, lpProtocolInfo, g, dwFlags);
  sockManager.Add(result, type_, protocol);
  if udpRelay <> nil then
    udpRelay.OnSocketCreated(result, lpProtocolInfo);
end;

function MyWSADuplicateSocketW(s: TSocket; dwProcessId: DWORD; var lpProtocolInfo: WSAPROTOCOL_INFOW): integer; stdcall;
begin
  result := RealWSADuplicateSocketW(s, dwProcessId, lpProtocolInfo);
  if (result = 0) and (udpRelay <> nil) then
    udpRelay.OnSocketDuplicated(s, dwProcessId, lpProtocolInfo);
end;

function MyCloseSocket(sock: TSocket): integer; stdcall;
begin
  sockManager.Remove(sock);
  if udpRelay <> nil then
    udpRelay.OnCloseSocket(sock);
  result := RealCloseSocket(sock);
end;

function MyWSASend(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: PDWORD;
  dwFlags: DWORD; lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE)
  : integer; stdcall;
var
  sockManagerItem: TSocketManagerItem;
  combined: RawByteString;
  sendRes: TProxySendResult;
begin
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
begin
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
  if (udpRelay <> nil) or (Copy(data, 1, 4) <> #$00#$01#$00#$46) or not sockManager.TryMarkUdpDiscovery(sock) then
    exit;

  packetPath := ResolveConfigFilePath(PACKET_FILENAME);
  if FileExists(packetPath) then
  begin
    try
      packetData := TFile.ReadAllBytes(packetPath);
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
begin
  if (udpRelay <> nil) and udpRelay.HandleWSASendTo(sock, lpBuffers, dwBufferCount, lpNumberOfBytesSent, dwFlags, @lpTo,
    iTolen, lpOverlapped, lpCompletionRoutine, result) then
    exit;

  if CalculateWSABufsTotalLen(lpBuffers, dwBufferCount) = 74 then
    DoUdpDiscovery(sock, GatherWSABufs(lpBuffers, dwBufferCount), @lpTo, iTolen);

  result := RealWSASendTo(sock, lpBuffers, dwBufferCount, lpNumberOfBytesSent, dwFlags, lpTo, iTolen, lpOverlapped,
    lpCompletionRoutine);
end;

function MySendTo(sock: TSocket; const buf; len, flags: integer; toAddr: PSockAddr; tolen: integer): integer; stdcall;
var
  header: RawByteString;
begin
  if (udpRelay <> nil) and udpRelay.HandleSendTo(sock, @buf, len, flags, toAddr, tolen, result) then
    exit;

  if (@buf <> nil) and (len = 74) then
  begin
    SetString(header, PAnsiChar(@buf), 4);
    DoUdpDiscovery(sock, header, toAddr, tolen);
  end;

  result := RealSendTo(sock, buf, len, flags, toAddr, tolen);
end;

function MyRecvFrom(sock: TSocket; buf: pointer; len, flags: integer; from: PSockAddr; fromlen: PInteger)
  : integer; stdcall;
begin
  if (udpRelay <> nil) and udpRelay.HandleRecvFrom(sock, buf, len, flags, from, fromlen, result) then
    exit;
  result := RealRecvFrom(sock, buf, len, flags, from, fromlen);
end;

function MyWSARecvFrom(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesRecvd: PDWORD;
  lpFlags: PDWORD; lpFrom: PSockAddr; lpFromlen: PInteger; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
begin
  if (udpRelay <> nil) and udpRelay.HandleWSARecvFrom(sock, lpBuffers, dwBufferCount, lpNumberOfBytesRecvd, lpFlags,
    lpFrom, lpFromlen, lpOverlapped, result) then
    exit;
  result := RealWSARecvFrom(sock, lpBuffers, dwBufferCount, lpNumberOfBytesRecvd, lpFlags, lpFrom, lpFromlen,
    lpOverlapped, lpCompletionRoutine);
end;

function MyWSASendMsg(sock: TSocket; lpMsg: LPWSAMSG; dwFlags: DWORD; lpNumberOfBytesSent: PDWORD;
  lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
begin
  if (udpRelay <> nil) and udpRelay.HandleWSASendMsg(sock, lpMsg, dwFlags, lpNumberOfBytesSent, lpOverlapped,
    lpCompletionRoutine, result) then
    exit;

  if (lpMsg <> nil) and (CalculateWSABufsTotalLen(lpMsg.lpBuffers, lpMsg.dwBufferCount) = 74) then
    DoUdpDiscovery(sock, GatherWSABufs(lpMsg.lpBuffers, lpMsg.dwBufferCount), PSockAddr(lpMsg.name), lpMsg.namelen);

  result := RealWSASendMsg(sock, lpMsg, dwFlags, lpNumberOfBytesSent, lpOverlapped, lpCompletionRoutine);
end;

function MyWSARecvMsg(s: TSocket; lpMsg: LPWSAMSG; lpdwNumberOfBytesRecvd: PDWORD; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
begin
  if (udpRelay <> nil) and udpRelay.HandleWSARecvMsg(s, lpMsg, lpdwNumberOfBytesRecvd, lpOverlapped, RealWSARecvMsg,
    result) then
    exit;
  result := RealWSARecvMsg(s, lpMsg, lpdwNumberOfBytesRecvd, lpOverlapped, lpCompletionRoutine);
end;

// Intercept extension pointers that would bypass export hooks. RealWSASendMsg (ws2_32) works across
// providers; WSARecvMsg is provider-specific and not exported, so wrap only the first provider seen.
function MyWSAIoctl(s: TSocket; dwIoControlCode: DWORD; lpvInBuffer: pointer; cbInBuffer: DWORD; lpvOutBuffer: pointer;
  cbOutBuffer: DWORD; lpcbBytesReturned: PDWORD; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
var
  guid: TGUID;
  found, kept: pointer;
begin
  guid := TGUID.Empty; // read before the call: in/out buffers may alias
  if (dwIoControlCode = SIO_GET_EXTENSION_FUNCTION_POINTER) and (lpvInBuffer <> nil) and (cbInBuffer >= SizeOf(guid))
  then
    guid := PGUID(lpvInBuffer)^;
  result := RealWSAIoctl(s, dwIoControlCode, lpvInBuffer, cbInBuffer, lpvOutBuffer, cbOutBuffer, lpcbBytesReturned,
    lpOverlapped, lpCompletionRoutine);
  if (result <> 0) or (lpvOutBuffer = nil) then
    exit;
  if guid = WSAID_WSASENDMSG then
    PPointer(lpvOutBuffer)^ := @MyWSASendMsg
  else if guid = WSAID_WSARECVMSG then
  begin
    found := PPointer(lpvOutBuffer)^;
    kept := InterlockedCompareExchangePointer(PPointer(@@RealWSARecvMsg)^, found, nil);
    if (found <> nil) and ((kept = nil) or (kept = found)) then
      PPointer(lpvOutBuffer)^ := @MyWSARecvMsg;
  end;
end;

function GetSystemFolder: string;
var
  s: string;
begin
  SetLength(s, MAX_PATH);
  GetSystemDirectory(PChar(s), MAX_PATH);
  result := IncludeTrailingPathDelimiter(PChar(s));
end;

procedure LoadOriginalVersionDll;
var
  hOriginal: THandle;
begin
  hOriginal := LoadLibrary(PChar(GetSystemFolder + 'version.dll'));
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

// Created in fail-closed state before hooking and validation so any failure blocks direct UDP.
procedure InitUdpProxyMode;
var
  realFuncs: TUdpProxyRealFuncs;
begin
  if not droverOptions.proxyUdp or (droverOptions.proxy = '') then
    exit;

  udpRelay := TUdpProxy.Create;
  try
    RealWSAIoctl := InterceptCreate(@WSAIoctl, @MyWSAIoctl, nil);
    if not proxyValue.isSocks5 or proxyValue.isAuth then
      raise Exception.Create('The proxy must be socks5://host:port, without a login.');
    RealRecvFrom := InterceptCreate(@recvfrom, @MyRecvFrom, nil);
    RealWSARecvFrom := InterceptCreate(@WSARecvFrom, @MyWSARecvFrom, nil);
    RealWSADuplicateSocketW := InterceptCreate(@WSADuplicateSocketW, @MyWSADuplicateSocketW, nil);

    realFuncs.socket := RealSocket;
    realFuncs.closesocket := RealCloseSocket;
    realFuncs.send := RealSend;
    realFuncs.recv := RealRecv;
    realFuncs.WSASendTo := RealWSASendTo;
    realFuncs.WSARecvFrom := RealWSARecvFrom;
    udpRelay.Start(realFuncs, proxyValue.host, proxyValue.port);
    UdpProxyTrace('Enabled.');
  except
    on e: Exception do
      UdpProxyTrace('Not started, UDP is refused. ' + e.Message);
  end;
end;

// On ExitProcess (reserved <> nil, unlike FreeLibrary), other threads were terminated forcefully
// and may have left the RTL heap spinlock held; skip locking during unit finalization.
procedure OnDllEvent(reason: integer; reserved: pointer);
begin
  if (reason = DLL_PROCESS_DETACH) and (reserved <> nil) then
    IsMultiThread := false;
  if Assigned(previousDllProc) then
    previousDllProc(reason, reserved);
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
  // Hooks run on foreign app threads without BeginThread, so enable RTL heap locking upfront
  IsMultiThread := true;
  previousDllProc := DllProcEx;
  DllProcEx := OnDllEvent;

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

  BuildCommandLineCache;

  RealGetEnvironmentVariableW := InterceptCreate(@GetEnvironmentVariableW, @MyGetEnvironmentVariableW, nil);
  if proxyValue.isSpecified then
  begin
    RealRegQueryValueExW := InterceptCreate(@RegQueryValueExW, @MyRegQueryValueExW, nil);
    InterceptCreate(@WinHttpGetIEProxyConfigForCurrentUser, @MyWinHttpGetIEProxyConfigForCurrentUser, nil);
  end;

  RealCreateProcessW := InterceptCreate(@CreateProcessW, @MyCreateProcessW, nil);
  RealMoveFileExW := InterceptCreate(@MoveFileExW, @MyMoveFileExW, nil);
  RealGetCommandLineW := InterceptCreate(@GetCommandLineW, @MyGetCommandLineW, nil);

  RealSocket := InterceptCreate(@socket, @MySocket, nil);
  RealWSASocket := InterceptCreate(@WSASocket, @MyWSASocket, nil);
  RealWSASend := InterceptCreate(@WSASend, @MyWSASend, nil);
  // UdpProxy also relies on this closesocket hook
  if proxyValue.isSocks5 then
  begin
    RealWSARecv := InterceptCreate(@WSARecv, @MyWSARecv, nil);
    RealCloseSocket := InterceptCreate(@closesocket, @MyCloseSocket, nil);
  end;
  RealWSASendTo := InterceptCreate(@WSASendTo, @MyWSASendTo, nil);
  RealSendTo := InterceptCreate(@sendto, @MySendTo, nil);
  RealWSASendMsg := InterceptCreate(@WSASendMsg, @MyWSASendMsg, nil);
  RealSend := InterceptCreate(@send, @MySend, nil);
  RealRecv := InterceptCreate(@recv, @MyRecv, nil);

  InitUdpProxyMode;

end.
