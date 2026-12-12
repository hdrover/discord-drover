library drover;

uses
  System.SysUtils,
  Winapi.Windows,
  DDetours,
  PsAPI,
  TlHelp32,
  WinSock,
  WinSock2,
  System.IniFiles,
  System.RegularExpressions,
  System.NetEncoding,
  SocketManager,
  Options,
  System.IOUtils,
  Classes,
  DiscordFolders;

const
  FROM_PROTOCOL_INFO = -1;

type
  TWinHttpCurrentUserIEProxyConfig = record
    fAutoDetect: BOOL;
    lpszAutoConfigUrl: LPWSTR;
    lpszProxy: LPWSTR;
    lpszProxyBypass: LPWSTR;
  end;
  PWinHttpCurrentUserIEProxyConfig = ^TWinHttpCurrentUserIEProxyConfig;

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

  RealCoreUICallComputeMaximumMessageSize, RealCoreUICallCreateConversationHost,
  RealCoreUICallCreateEndpointHost, RealCoreUICallCreateEndpointHostWithSendPriority,
  RealCoreUICallGetAddressOfParameterInBuffer, RealCoreUICallReceive, RealCoreUICallSend,
  RealCoreUICallSendVaList, RealCoreUIConfigureTestHost, RealCoreUIConfigureUserIntegration,
  RealCoreUICreate, RealCoreUICreateAnonymousStream, RealCoreUICreateEx,
  RealCoreUIInitializeTestService, RealCoreUIOpenExisting, RealCoreUIRouteToTestRegistrar,
  RealCoreUIUninitializeTestService, RealCreateDispatcherQueueController,
  RealCreateDispatcherQueueForCurrentThread, RealDllCanUnloadNow, RealDllGetActivationFactory,
  RealDllGetClassObject, RealGetDispatcherQueueForCurrentThread, RealMsgBlobCreateShared,
  RealMsgBlobCreateStack, RealMsgBufferShare, RealMsgRelease, RealMsgStringCreateShared,
  RealMsgStringCreateStack, RealServiceMain, RealSvchostPushServiceGlobals: pointer;

  RealGetEnvironmentVariableW: function(lpName: LPCWSTR; lpBuffer: LPWSTR; nSize: DWORD): DWORD; stdcall;
  RealCreateProcessW: function(lpApplicationName: LPCWSTR; lpCommandLine: LPWSTR;
    lpProcessAttributes, lpThreadAttributes: PSecurityAttributes; bInheritHandles: bool; dwCreationFlags: DWORD;
    lpEnvironment: pointer; lpCurrentDirectory: LPCWSTR; const lpStartupInfo: TStartupInfoW;
    var lpProcessInformation: TProcessInformation): bool; stdcall;
  RealExitProcess: procedure(uExitCode: UINT); stdcall;
  RealGetCommandLineW: function: LPWSTR; stdcall;

  RealSocket: function(af, type_, protocol: integer): TSocket; stdcall;
  RealWSASocket: function(af, type_, protocol: integer; lpProtocolInfo: LPWSAPROTOCOL_INFO; g: GROUP; dwFlags: DWORD)
    : TSocket; stdcall;
  RealWSASend: function(s: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: PDWORD;
    dwFlags: DWORD; lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE)
    : integer; stdcall;
  RealWSASendTo: function(s: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: LPDWORD;
    dwFlags: DWORD; const lpTo: TSockAddr; iTolen: integer; lpOverlapped: LPWSAOVERLAPPED;
    lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
  RealSendTo: function(s: TSocket; const buf; len, flags: integer; to_: PSockAddr; tolen: integer)
    : integer; stdcall;
  RealSend: function(s: TSocket; const buf; len, flags: integer): integer; stdcall;
  RealRecv: function(s: TSocket; var buf; len, flags: integer): integer; stdcall;
  RealWinHttpGetIEProxyConfigForCurrentUser: function(pProxyConfig: PWinHttpCurrentUserIEProxyConfig): DWORD; stdcall;

  currentModulePath: string;
  currentProcessDir: string;
  isPhoenixProcess: boolean;
  sockManager: TSocketManager;
  droverOptions: TDroverOptions;
  proxyValue: TProxyValue;
  commandLineCache: string;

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

procedure MyCoreUICallComputeMaximumMessageSize; asm JMP [RealCoreUICallComputeMaximumMessageSize] end;
procedure MyCoreUICallCreateConversationHost; asm JMP [RealCoreUICallCreateConversationHost] end;
procedure MyCoreUICallCreateEndpointHost; asm JMP [RealCoreUICallCreateEndpointHost] end;
procedure MyCoreUICallCreateEndpointHostWithSendPriority; asm JMP [RealCoreUICallCreateEndpointHostWithSendPriority] end;
procedure MyCoreUICallGetAddressOfParameterInBuffer; asm JMP [RealCoreUICallGetAddressOfParameterInBuffer] end;
procedure MyCoreUICallReceive; asm JMP [RealCoreUICallReceive] end;
procedure MyCoreUICallSend; asm JMP [RealCoreUICallSend] end;
procedure MyCoreUICallSendVaList; asm JMP [RealCoreUICallSendVaList] end;
procedure MyCoreUIConfigureTestHost; asm JMP [RealCoreUIConfigureTestHost] end;
procedure MyCoreUIConfigureUserIntegration; asm JMP [RealCoreUIConfigureUserIntegration] end;
procedure MyCoreUICreate; asm JMP [RealCoreUICreate] end;
procedure MyCoreUICreateAnonymousStream; asm JMP [RealCoreUICreateAnonymousStream] end;
procedure MyCoreUICreateEx; asm JMP [RealCoreUICreateEx] end;
procedure MyCoreUIInitializeTestService; asm JMP [RealCoreUIInitializeTestService] end;
procedure MyCoreUIOpenExisting; asm JMP [RealCoreUIOpenExisting] end;
procedure MyCoreUIRouteToTestRegistrar; asm JMP [RealCoreUIRouteToTestRegistrar] end;
procedure MyCoreUIUninitializeTestService; asm JMP [RealCoreUIUninitializeTestService] end;
procedure MyCreateDispatcherQueueController; asm JMP [RealCreateDispatcherQueueController] end;
procedure MyCreateDispatcherQueueForCurrentThread; asm JMP [RealCreateDispatcherQueueForCurrentThread] end;
procedure MyDllCanUnloadNow; asm JMP [RealDllCanUnloadNow] end;
procedure MyDllGetActivationFactory; asm JMP [RealDllGetActivationFactory] end;
procedure MyDllGetClassObject; asm JMP [RealDllGetClassObject] end;
procedure MyGetDispatcherQueueForCurrentThread; asm JMP [RealGetDispatcherQueueForCurrentThread] end;
procedure MyMsgBlobCreateShared; asm JMP [RealMsgBlobCreateShared] end;
procedure MyMsgBlobCreateStack; asm JMP [RealMsgBlobCreateStack] end;
procedure MyMsgBufferShare; asm JMP [RealMsgBufferShare] end;
procedure MyMsgRelease; asm JMP [RealMsgRelease] end;
procedure MyMsgStringCreateShared; asm JMP [RealMsgStringCreateShared] end;
procedure MyMsgStringCreateStack; asm JMP [RealMsgStringCreateStack] end;
procedure MyServiceMain; asm JMP [RealServiceMain] end;
procedure MySvchostPushServiceGlobals; asm JMP [RealSvchostPushServiceGlobals] end;

function MyGetEnvironmentVariableW(lpName: LPCWSTR; lpBuffer: LPWSTR; nSize: DWORD): DWORD; stdcall;
var
  s: string;
  newValue: string;
  requiredSize: DWORD;
  matched: boolean;
begin
  if proxyValue.isSpecified and (lpName <> nil) then
  begin
    s := lpName;
    if isPhoenixProcess then
    begin
      matched := SameText(s, 'http_proxy') or SameText(s, 'https_proxy') or SameText(s, 'all_proxy');
      newValue := proxyValue.FormatToProxyUrl;
    end
    else
    begin
      matched := SameText(s, 'http_proxy') or SameText(s, 'https_proxy');
      newValue := proxyValue.FormatToHttpEnv;
    end;

    if matched then
    begin
      requiredSize := DWORD(Length(newValue)) + 1;
      if (lpBuffer = nil) or (nSize < requiredSize) then
        exit(requiredSize);
      StringToWideChar(newValue, lpBuffer, nSize);
      result := Length(newValue);
      exit;
    end;
  end;

  result := RealGetEnvironmentVariableW(lpName, lpBuffer, nSize);
end;

function MyWinHttpGetIEProxyConfigForCurrentUser(pProxyConfig: PWinHttpCurrentUserIEProxyConfig): DWORD; stdcall;
var
  proxyStr: string;
  proxyBuf: PWideChar;
  byteLen: SIZE_T;
begin
  if isPhoenixProcess and proxyValue.isSpecified and (pProxyConfig <> nil) then
  begin
    proxyStr := proxyValue.FormatToProxyUrl;
    byteLen := SIZE_T((Length(proxyStr) + 1) * SizeOf(WideChar));
    proxyBuf := PWideChar(GlobalAlloc(GPTR, byteLen));
    if proxyBuf <> nil then
    begin
      FillChar(pProxyConfig^, SizeOf(TWinHttpCurrentUserIEProxyConfig), 0);
      pProxyConfig.fAutoDetect := False;
      Move(PWideChar(proxyStr)^, proxyBuf^, byteLen);
      pProxyConfig.lpszProxy := proxyBuf;
      exit(1);
    end;
  end;

  if Assigned(RealWinHttpGetIEProxyConfigForCurrentUser) then
    result := RealWinHttpGetIEProxyConfigForCurrentUser(pProxyConfig)
  else
    result := 0;
end;

procedure FindDiscordDirs(list: TStringList);
var
  subdirs: TArray<string>;
  s, subdir, baseDir, prefix: string;
begin
  baseDir := IncludeTrailingPathDelimiter(ExtractFilePath(ExcludeTrailingPathDelimiter(currentProcessDir)));
  if TDirectory.Exists(baseDir) then
  begin
    for prefix in DISCORD_DIR_PREFIXES do
    begin
      subdirs := TDirectory.GetDirectories(baseDir, prefix + '*', TSearchOption.soTopDirectoryOnly);
      for subdir in subdirs do
      begin
        s := IncludeTrailingPathDelimiter(subdir);
        if DirHasDiscordExecutable(s) then
        begin
          list.Add(s);
        end;
      end;
    end;
  end;
end;

procedure CopyFilesToAllDiscordDirs;
var
  dirs: TStringList;
  dir, filename, srcPath: string;
  srcOptionsPath, srcDllPath, dstOptionsPath, dstDllPath: string;
  extraFilenames: TArray<string>;
begin
  srcOptionsPath := currentProcessDir + OPTIONS_FILENAME;
  if currentModulePath <> '' then
    srcDllPath := currentModulePath
  else
    srcDllPath := currentProcessDir + GetTargetDllFilename(isPhoenixProcess);

  if not FileExists(srcOptionsPath) or not FileExists(srcDllPath) then
    exit;

  extraFilenames := GetExtraFilenames(currentProcessDir, false);

  dirs := TStringList.Create;
  try
    FindDiscordDirs(dirs);

    for dir in dirs do
    begin
      dstOptionsPath := dir + OPTIONS_FILENAME;
      dstDllPath := dir + GetTargetDllFilename(IsPhoenixDir(dir));

      if DirHasDiscordExecutable(dir) and not FileExists(dstOptionsPath) and not FileExists(dstDllPath) then
      begin
        CopyFile(PChar(srcOptionsPath), PChar(dstOptionsPath), true);
        CopyFile(PChar(srcDllPath), PChar(dstDllPath), true);

        for filename in extraFilenames do
        begin
          srcPath := currentProcessDir + filename;
          if FileExists(srcPath) then
            CopyFile(PChar(srcPath), PChar(dir + filename), true);
        end;
      end;
    end;
  finally
    dirs.Free;
  end;
end;

procedure CopyFilesOnCreateProcessIfNeeded(lpApplicationName: LPCWSTR);
var
  appName: string;
begin
  if lpApplicationName = nil then
    exit;

  appName := ExtractFileName(lpApplicationName);

  if IsDiscordExecutable(appName) or SameText(appName, 'reg.exe') or SameText(appName, 'updater_bootstrap.exe') then
    CopyFilesToAllDiscordDirs;
end;

function MyCreateProcessW(lpApplicationName: LPCWSTR; lpCommandLine: LPWSTR;
  lpProcessAttributes, lpThreadAttributes: PSecurityAttributes; bInheritHandles: bool; dwCreationFlags: DWORD;
  lpEnvironment: pointer; lpCurrentDirectory: LPCWSTR; const lpStartupInfo: TStartupInfoW;
  var lpProcessInformation: TProcessInformation): bool; stdcall;
begin
  CopyFilesOnCreateProcessIfNeeded(lpApplicationName);

  result := RealCreateProcessW(lpApplicationName, lpCommandLine, lpProcessAttributes, lpThreadAttributes,
    bInheritHandles, dwCreationFlags, lpEnvironment, lpCurrentDirectory, lpStartupInfo, lpProcessInformation);
end;

procedure MyExitProcess(uExitCode: UINT); stdcall;
begin
  try
    CopyFilesToAllDiscordDirs;
  except
  end;
  if Assigned(RealExitProcess) then
    RealExitProcess(uExitCode);
end;

procedure BuildCommandLineCache;
var
  s: string;
begin
  if Assigned(RealGetCommandLineW) then
    s := RealGetCommandLineW
  else
    s := GetCommandLineW;
  if proxyValue.isSpecified then
  begin
    if IsDiscordExecutable(ExtractFileName(ParamStr(0))) then
    begin
      if isPhoenixProcess then
        s := s + ' --proxy-server=' + proxyValue.FormatToProxyUrl
      else
        s := s + ' --proxy-server=' + proxyValue.FormatToChromeProxy;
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
  if result <> INVALID_SOCKET then
    sockManager.Add(result, type_, protocol);
end;

function MyWSASocket(af, type_, protocol: integer; lpProtocolInfo: LPWSAPROTOCOL_INFO; g: GROUP; dwFlags: DWORD)
  : TSocket; stdcall;
begin
  result := RealWSASocket(af, type_, protocol, lpProtocolInfo, g, dwFlags);
  if result <> INVALID_SOCKET then
  begin
    if (type_ = FROM_PROTOCOL_INFO) and (lpProtocolInfo <> nil) then
      sockManager.Add(result, lpProtocolInfo.iSocketType, lpProtocolInfo.iProtocol)
    else
      sockManager.Add(result, type_, protocol);
  end;
end;

function AddHttpProxyAuthorizationHeader(socketManagerItem: TSocketManagerItem; lpBuffers: LPWSABUF;
  dwBufferCount: DWORD; lpNumberOfBytesSent: PDWORD; dwFlags: DWORD; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): boolean;
var
  pck, injectedData, filler: RawByteString;
  uaStartPos, uaEndPos, uaLen, fillerLen: integer;
begin
  result := false;

  if (not proxyValue.isSpecified) or (not proxyValue.isHttp) or (not proxyValue.isAuth) or (not socketManagerItem.isTcp)
  then
    exit;

  if (lpBuffers = nil) or (dwBufferCount <> 1) or (lpBuffers.len < 1) then
    exit;

  SetLength(pck, lpBuffers.len);
  Move(lpBuffers.buf^, pck[1], lpBuffers.len);

  if Pos(RawByteString(#13#10 + 'Proxy-Authorization: '), pck) > 0 then
    exit;

  uaStartPos := Pos(RawByteString('User-Agent:'), pck);
  if uaStartPos < 1 then
    exit;

  uaEndPos := Pos(RawByteString(#13#10), pck, uaStartPos);
  if uaEndPos < 1 then
    exit;

  uaLen := uaEndPos - uaStartPos;

  injectedData := 'Proxy-Authorization: Basic ' +
    RawByteString(TNetEncoding.Base64.EncodeBytesToString(BytesOf(RawByteString(proxyValue.login + ':' +
    proxyValue.password))));

  fillerLen := uaLen - Length(injectedData);
  if fillerLen < 6 then
    exit;

  filler := #13#10 + 'X: ' + RawByteString(StringOfChar('X', fillerLen - 5));
  injectedData := injectedData + filler;
  if Length(injectedData) <> uaLen then
    exit;

  Move(injectedData[1], pck[uaStartPos], uaLen);
  Move(pck[1], lpBuffers.buf^, lpBuffers.len);

  result := true;
end;

function MyWSASend(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: PDWORD;
  dwFlags: DWORD; lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE)
  : integer; stdcall;
var
  sockManagerItem: TSocketManagerItem;
begin
  if sockManager.IsFirstSend(sock, sockManagerItem) then
  begin
    AddHttpProxyAuthorizationHeader(sockManagerItem, lpBuffers, dwBufferCount, lpNumberOfBytesSent, dwFlags,
      lpOverlapped, lpCompletionRoutine);
  end;

  result := RealWSASend(sock, lpBuffers, dwBufferCount, lpNumberOfBytesSent, dwFlags, lpOverlapped,
    lpCompletionRoutine);
end;

procedure SendUdpBypass(sock: TSocket; payloadLen: integer; toAddr: PSockAddr; toLen: integer);
var
  payload: byte;
  sockManagerItem: TSocketManagerItem;
  packetData: TBytes;
  packetPath: string;
begin
  if not sockManager.IsFirstSend(sock, sockManagerItem) then
    exit;

  if sockManagerItem.isUdp and (toAddr <> nil) and (toLen > 0) and (payloadLen = 74) and Assigned(RealSendTo) then
  begin
    packetPath := currentProcessDir + PACKET_FILENAME;
    if FileExists(packetPath) then
    begin
      try
        packetData := TFile.ReadAllBytes(packetPath);
        if Length(packetData) > 0 then
          RealSendTo(sock, packetData[0], Length(packetData), 0, toAddr, toLen);
      except
      end;
    end;
    payload := 0;
    RealSendTo(sock, payload, 1, 0, toAddr, toLen);
    payload := 1;
    RealSendTo(sock, payload, 1, 0, toAddr, toLen);
    Sleep(50);
  end;
end;

function MyWSASendTo(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: LPDWORD;
  dwFlags: DWORD; const lpTo: TSockAddr; iTolen: integer; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
begin
  if (lpBuffers <> nil) and (dwBufferCount > 0) then
    SendUdpBypass(sock, lpBuffers.len, @lpTo, iTolen);

  result := RealWSASendTo(sock, lpBuffers, dwBufferCount, lpNumberOfBytesSent, dwFlags, lpTo, iTolen, lpOverlapped,
    lpCompletionRoutine);
end;

function MySendTo(sock: TSocket; const buf; len, flags: integer; to_: PSockAddr; tolen: integer): integer; stdcall;
begin
  SendUdpBypass(sock, len, to_, tolen);

  result := RealSendTo(sock, buf, len, flags, to_, tolen);
end;

function ConvertHttpToSocks5(socketManagerItem: TSocketManagerItem; const buf; len, flags: integer): boolean;
var
  s, targetHost: RawByteString;
  targetPort: word;
  fdSet: TFDSet;
  tv: TTimeVal;
  i: integer;
  match: TMatch;
  sock: TSocket;
begin
  result := false;

  if (not proxyValue.isSpecified) or (not proxyValue.isSocks5) or (not socketManagerItem.isTcp) then
    exit;

  i := 8;
  if len < i then
    exit;
  SetLength(s, i);
  Move(buf, s[1], i);
  if s <> 'CONNECT ' then
    exit;

  SetLength(s, len);
  Move(buf, s[1], len);
  match := TRegEx.match(string(s), '\ACONNECT ([a-z\d.-]+):(\d+)', [roIgnoreCase]);
  if not match.Success then
    exit;
  targetHost := RawByteString(match.Groups[1].Value);
  targetPort := StrToIntDef(match.Groups[2].Value, 0);

  sock := socketManagerItem.sock;

  s := #$05#$01#$00;
  i := Length(s);
  if RealSend(sock, s[1], i, flags) <> i then
    exit;

  FD_ZERO(fdSet);
  _FD_SET(sock, fdSet);
  tv.tv_sec := 10;
  tv.tv_usec := 0;

  if select(0, @fdSet, nil, nil, @tv) < 1 then
    exit;
  if not FD_ISSET(sock, fdSet) then
    exit;

  i := 2;
  SetLength(s, i);
  if RealRecv(sock, s[1], i, 0) <> i then
    exit;

  if s <> #$05#$00 then
    exit;

  s := #$05#$01#$00#$03 + RawByteString(AnsiChar(Length(targetHost))) + targetHost +
    RawByteString(AnsiChar(Hi(targetPort))) + RawByteString(AnsiChar(Lo(targetPort)));
  i := Length(s);
  if RealSend(sock, s[1], i, flags) <> i then
    exit;

  sockManager.SetFakeHttpProxyFlag(sock);

  result := true;
end;

function MySend(sock: TSocket; const buf; len, flags: integer): integer; stdcall;
var
  sockManagerItem: TSocketManagerItem;
begin
  if sockManager.IsFirstSend(sock, sockManagerItem) then
  begin
    if (not isPhoenixProcess) and ConvertHttpToSocks5(sockManagerItem, buf, len, flags) then
      exit(len);
  end;

  result := RealSend(sock, buf, len, flags);
end;

function MyRecv(sock: TSocket; var buf; len, flags: integer): integer; stdcall;
var
  s: RawByteString;
  i: integer;
begin
  result := RealRecv(sock, buf, len, flags);

  if isPhoenixProcess then
    exit;

  if (result > 0) and sockManager.ResetFakeHttpProxyFlag(sock) then
  begin
    if result >= 10 then
    begin
      // Potential issue: real server data may mix with the SOCKS5 response
      SetLength(s, result);
      Move(buf, s[1], result);
      if Copy(s, 1, 3) = #$05#$00#$00 then
      begin
        s := 'HTTP/1.1 200 Connection Established' + #13#10 + #13#10;
        i := Length(s);
        if i <= len then
        begin
          Move(s[1], buf, i);
          exit(i);
        end;
      end;
    end;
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

procedure LoadOriginalSystemDll;
var
  hOriginal: THandle;
begin
  if SameText(ExtractFileName(currentModulePath), PHOENIX_DLL_FILENAME) then
  begin
    hOriginal := LoadLibrary(PChar(GetSystemFolder + PHOENIX_DLL_FILENAME));
    if hOriginal = 0 then
      raise Exception.Create('Error.');

    RealCoreUICallComputeMaximumMessageSize := GetProcAddress(hOriginal, 'CoreUICallComputeMaximumMessageSize');
    RealCoreUICallCreateConversationHost := GetProcAddress(hOriginal, 'CoreUICallCreateConversationHost');
    RealCoreUICallCreateEndpointHost := GetProcAddress(hOriginal, 'CoreUICallCreateEndpointHost');
    RealCoreUICallCreateEndpointHostWithSendPriority := GetProcAddress(hOriginal, 'CoreUICallCreateEndpointHostWithSendPriority');
    RealCoreUICallGetAddressOfParameterInBuffer := GetProcAddress(hOriginal, 'CoreUICallGetAddressOfParameterInBuffer');
    RealCoreUICallReceive := GetProcAddress(hOriginal, 'CoreUICallReceive');
    RealCoreUICallSend := GetProcAddress(hOriginal, 'CoreUICallSend');
    RealCoreUICallSendVaList := GetProcAddress(hOriginal, 'CoreUICallSendVaList');
    RealCoreUIConfigureTestHost := GetProcAddress(hOriginal, 'CoreUIConfigureTestHost');
    RealCoreUIConfigureUserIntegration := GetProcAddress(hOriginal, 'CoreUIConfigureUserIntegration');
    RealCoreUICreate := GetProcAddress(hOriginal, 'CoreUICreate');
    RealCoreUICreateAnonymousStream := GetProcAddress(hOriginal, 'CoreUICreateAnonymousStream');
    RealCoreUICreateEx := GetProcAddress(hOriginal, 'CoreUICreateEx');
    RealCoreUIInitializeTestService := GetProcAddress(hOriginal, 'CoreUIInitializeTestService');
    RealCoreUIOpenExisting := GetProcAddress(hOriginal, 'CoreUIOpenExisting');
    RealCoreUIRouteToTestRegistrar := GetProcAddress(hOriginal, 'CoreUIRouteToTestRegistrar');
    RealCoreUIUninitializeTestService := GetProcAddress(hOriginal, 'CoreUIUninitializeTestService');
    RealCreateDispatcherQueueController := GetProcAddress(hOriginal, 'CreateDispatcherQueueController');
    RealCreateDispatcherQueueForCurrentThread := GetProcAddress(hOriginal, 'CreateDispatcherQueueForCurrentThread');
    RealDllCanUnloadNow := GetProcAddress(hOriginal, 'DllCanUnloadNow');
    RealDllGetActivationFactory := GetProcAddress(hOriginal, 'DllGetActivationFactory');
    RealDllGetClassObject := GetProcAddress(hOriginal, 'DllGetClassObject');
    RealGetDispatcherQueueForCurrentThread := GetProcAddress(hOriginal, 'GetDispatcherQueueForCurrentThread');
    RealMsgBlobCreateShared := GetProcAddress(hOriginal, 'MsgBlobCreateShared');
    RealMsgBlobCreateStack := GetProcAddress(hOriginal, 'MsgBlobCreateStack');
    RealMsgBufferShare := GetProcAddress(hOriginal, 'MsgBufferShare');
    RealMsgRelease := GetProcAddress(hOriginal, 'MsgRelease');
    RealMsgStringCreateShared := GetProcAddress(hOriginal, 'MsgStringCreateShared');
    RealMsgStringCreateStack := GetProcAddress(hOriginal, 'MsgStringCreateStack');
    RealServiceMain := GetProcAddress(hOriginal, 'ServiceMain');
    RealSvchostPushServiceGlobals := GetProcAddress(hOriginal, 'SvchostPushServiceGlobals');
    exit;
  end;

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
  MyVerQueryValueW index 17 name 'VerQueryValueW',
  MyCoreUICallComputeMaximumMessageSize index 18 name 'CoreUICallComputeMaximumMessageSize',
  MyCoreUICallCreateConversationHost index 19 name 'CoreUICallCreateConversationHost',
  MyCoreUICallCreateEndpointHost index 20 name 'CoreUICallCreateEndpointHost',
  MyCoreUICallCreateEndpointHostWithSendPriority index 21 name 'CoreUICallCreateEndpointHostWithSendPriority',
  MyCoreUICallGetAddressOfParameterInBuffer index 22 name 'CoreUICallGetAddressOfParameterInBuffer',
  MyCoreUICallReceive index 23 name 'CoreUICallReceive',
  MyCoreUICallSend index 24 name 'CoreUICallSend',
  MyCoreUICallSendVaList index 25 name 'CoreUICallSendVaList',
  MyCoreUIConfigureTestHost index 26 name 'CoreUIConfigureTestHost',
  MyCoreUIConfigureUserIntegration index 27 name 'CoreUIConfigureUserIntegration',
  MyCoreUICreate index 28 name 'CoreUICreate',
  MyCoreUICreateAnonymousStream index 29 name 'CoreUICreateAnonymousStream',
  MyCoreUICreateEx index 30 name 'CoreUICreateEx',
  MyCoreUIInitializeTestService index 31 name 'CoreUIInitializeTestService',
  MyCoreUIOpenExisting index 32 name 'CoreUIOpenExisting',
  MyCoreUIRouteToTestRegistrar index 33 name 'CoreUIRouteToTestRegistrar',
  MyCoreUIUninitializeTestService index 34 name 'CoreUIUninitializeTestService',
  MyCreateDispatcherQueueController index 35 name 'CreateDispatcherQueueController',
  MyCreateDispatcherQueueForCurrentThread index 36 name 'CreateDispatcherQueueForCurrentThread',
  MyDllCanUnloadNow index 37 name 'DllCanUnloadNow',
  MyDllGetActivationFactory index 38 name 'DllGetActivationFactory',
  MyDllGetClassObject index 39 name 'DllGetClassObject',
  MyGetDispatcherQueueForCurrentThread index 40 name 'GetDispatcherQueueForCurrentThread',
  MyMsgBlobCreateShared index 41 name 'MsgBlobCreateShared',
  MyMsgBlobCreateStack index 42 name 'MsgBlobCreateStack',
  MyMsgBufferShare index 43 name 'MsgBufferShare',
  MyMsgRelease index 44 name 'MsgRelease',
  MyMsgStringCreateShared index 45 name 'MsgStringCreateShared',
  MyMsgStringCreateStack index 46 name 'MsgStringCreateStack',
  MyServiceMain index 47 name 'ServiceMain',
  MySvchostPushServiceGlobals index 48 name 'SvchostPushServiceGlobals';

var
  hWinHttp: THandle;
  pWinHttpGetIEProxy: pointer;

begin
  currentModulePath := GetModuleName(HInstance);
  if currentModulePath <> '' then
    currentProcessDir := IncludeTrailingPathDelimiter(ExtractFilePath(currentModulePath))
  else
    currentProcessDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)));
  isPhoenixProcess := IsPhoenixDir(currentProcessDir);
  sockManager := TSocketManager.Create;

  droverOptions := LoadOptions(currentProcessDir + OPTIONS_FILENAME);

  proxyValue.ParseFromString(droverOptions.proxy);

  LoadOriginalSystemDll;

  BuildCommandLineCache;

  RealGetEnvironmentVariableW := InterceptCreate(@GetEnvironmentVariableW, @MyGetEnvironmentVariableW, nil);
  RealCreateProcessW := InterceptCreate(@CreateProcessW, @MyCreateProcessW, nil);
  RealExitProcess := InterceptCreate(@ExitProcess, @MyExitProcess, nil);
  RealGetCommandLineW := InterceptCreate(@GetCommandLineW, @MyGetCommandLineW, nil);

  RealSocket := InterceptCreate(@socket, @MySocket, nil);
  RealWSASocket := InterceptCreate(@WSASocket, @MyWSASocket, nil);
  RealWSASend := InterceptCreate(@WSASend, @MyWSASend, nil);
  RealWSASendTo := InterceptCreate(@WSASendTo, @MyWSASendTo, nil);
  RealSendTo := InterceptCreate(@sendto, @MySendTo, nil);
  RealSend := InterceptCreate(@send, @MySend, nil);
  RealRecv := InterceptCreate(@recv, @MyRecv, nil);

  hWinHttp := GetModuleHandle('winhttp.dll');
  if hWinHttp <> 0 then
  begin
    pWinHttpGetIEProxy := GetProcAddress(hWinHttp, 'WinHttpGetIEProxyConfigForCurrentUser');
    if pWinHttpGetIEProxy <> nil then
      RealWinHttpGetIEProxyConfigForCurrentUser := InterceptCreate(pWinHttpGetIEProxy,
        @MyWinHttpGetIEProxyConfigForCurrentUser, nil);
  end;

end.
