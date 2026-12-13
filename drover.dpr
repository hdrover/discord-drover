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
  RealCreateProcessW: function(lpApplicationName: LPCWSTR; lpCommandLine: LPWSTR;
    lpProcessAttributes, lpThreadAttributes: PSecurityAttributes; bInheritHandles: bool; dwCreationFlags: DWORD;
    lpEnvironment: pointer; lpCurrentDirectory: LPCWSTR; const lpStartupInfo: TStartupInfoW;
    var lpProcessInformation: TProcessInformation): bool; stdcall;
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
  RealSend: function(s: TSocket; const buf; len, flags: integer): integer; stdcall;
  RealRecv: function(s: TSocket; var buf; len, flags: integer): integer; stdcall;

  // Discord Phoenix (native client): its media engine (discord_media_core.dll, loaded into Discord.exe)
  // creates UDP sockets with WSASocketW and sends with sendto / WSASendMsg instead of WSASendTo.
  RealWSASocketW: function(af, type_, protocol: integer; lpProtocolInfo: pointer; g: GROUP; dwFlags: DWORD)
    : TSocket; stdcall;
  RealSendTo: function(s: TSocket; buf: pointer; len, flags: integer; addrTo: PSockAddr; toLen: integer)
    : integer; stdcall;
  RealWSASendMsg: function(s: TSocket; lpMsg: pointer; dwFlags: DWORD; lpNumberOfBytesSent: LPDWORD;
    lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;

  currentProcessDir: string;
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
  end;

  result := RealGetEnvironmentVariableW(lpName, lpBuffer, nSize);
end;

procedure FindDiscordDirs(list: TStringList);
var
  baseDir: string;
begin
  baseDir := IncludeTrailingPathDelimiter(ExtractFilePath(ExcludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)))));
  AddDiscordAppDirs(baseDir, list); // app-1.0.* (Electron) and phoenix-2.0.* (native)
end;

procedure CopyFilesToAllDiscordDirs;
var
  dirs: TStringList;
  dir, filename, srcPath: string;
  srcOptionsPath, srcDllPath, dstOptionsPath, dstDllPath: string;
  extraFilenames: TArray<string>;
begin
  srcOptionsPath := currentProcessDir + OPTIONS_FILENAME;
  srcDllPath := currentProcessDir + DLL_FILENAME;

  if not FileExists(srcOptionsPath) or not FileExists(srcDllPath) then
    exit;

  extraFilenames := GetExtraFilenames(currentProcessDir, false);

  dirs := TStringList.Create;
  try
    FindDiscordDirs(dirs);

    for dir in dirs do
    begin
      dstOptionsPath := dir + OPTIONS_FILENAME;
      dstDllPath := dir + DLL_FILENAME;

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

  if IsDiscordExecutable(appName) or SameText(appName, 'reg.exe') then
    CopyFilesToAllDiscordDirs;
end;

function GetChildExePath(lpApplicationName: LPCWSTR; lpCommandLine: LPWSTR): string;
var
  cmd: string;
  i: integer;
begin
  if lpApplicationName <> nil then
    exit(lpApplicationName);

  result := '';
  if lpCommandLine = nil then
    exit;

  cmd := TrimLeft(string(lpCommandLine));
  if cmd.StartsWith('"') then
  begin
    i := Pos('"', cmd, 2);
    if i > 0 then
      result := Copy(cmd, 2, i - 2);
  end
  else
  begin
    i := Pos(' ', cmd);
    if i > 0 then
      result := Copy(cmd, 1, i - 1)
    else
      result := cmd;
  end;
end;

// Phoenix normally runs its media engine inside Discord.exe (where this DLL is already loaded), but it
// can also start it out of process as discord_media.exe. That executable does not import version.dll,
// so the proxy DLL never gets loaded there by itself; load it explicitly into the child instead.
function ShouldLoadIntoChild(const exePath: string): boolean;
begin
  result := SameText(ExtractFileName(exePath), DISCORD_MEDIA_HELPER_FILENAME) and
    FileExists(currentProcessDir + DLL_FILENAME);
end;

procedure LoadSelfIntoProcess(hProcess: THandle);
var
  dllPath: string;
  remoteMem, loadLibraryW: pointer;
  size: NativeUInt;
  written: NativeUInt;
  hThread: THandle;
  threadId: DWORD;
begin
  dllPath := GetModuleName(HInstance);
  size := (Length(dllPath) + 1) * SizeOf(char);

  loadLibraryW := GetProcAddress(GetModuleHandle(kernel32), 'LoadLibraryW');
  if loadLibraryW = nil then
    exit;

  remoteMem := VirtualAllocEx(hProcess, nil, size, MEM_COMMIT or MEM_RESERVE, PAGE_READWRITE);
  if remoteMem = nil then
    exit;

  if WriteProcessMemory(hProcess, remoteMem, PChar(dllPath), size, written) and (written = size) then
  begin
    hThread := CreateRemoteThread(hProcess, nil, 0, TFNThreadStartRoutine(loadLibraryW), remoteMem, 0, threadId);
    if hThread <> 0 then
    begin
      // Free the path buffer only once LoadLibraryW has returned; on timeout leak it (a few bytes).
      if WaitForSingleObject(hThread, 10000) = WAIT_OBJECT_0 then
        VirtualFreeEx(hProcess, remoteMem, 0, MEM_RELEASE);
      CloseHandle(hThread);
      exit;
    end;
  end;

  VirtualFreeEx(hProcess, remoteMem, 0, MEM_RELEASE);
end;

function MyCreateProcessW(lpApplicationName: LPCWSTR; lpCommandLine: LPWSTR;
  lpProcessAttributes, lpThreadAttributes: PSecurityAttributes; bInheritHandles: bool; dwCreationFlags: DWORD;
  lpEnvironment: pointer; lpCurrentDirectory: LPCWSTR; const lpStartupInfo: TStartupInfoW;
  var lpProcessInformation: TProcessInformation): bool; stdcall;
var
  exePath: string;
  loadIntoChild: boolean;
  flags: DWORD;
begin
  // Phoenix's updater may pass lpApplicationName = nil and put the exe only in the command line.
  exePath := GetChildExePath(lpApplicationName, lpCommandLine);
  CopyFilesOnCreateProcessIfNeeded(PChar(exePath));

  loadIntoChild := ShouldLoadIntoChild(exePath);
  flags := dwCreationFlags;
  if loadIntoChild then
    flags := flags or CREATE_SUSPENDED;

  result := RealCreateProcessW(lpApplicationName, lpCommandLine, lpProcessAttributes, lpThreadAttributes,
    bInheritHandles, flags, lpEnvironment, lpCurrentDirectory, lpStartupInfo, lpProcessInformation);

  if result and loadIntoChild then
  begin
    LoadSelfIntoProcess(lpProcessInformation.hProcess);
    if (dwCreationFlags and CREATE_SUSPENDED) = 0 then
      ResumeThread(lpProcessInformation.hThread);
  end;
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
      s := s + ' --proxy-server=' + proxyValue.FormatToChromeProxy;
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

function MyWSASocket(af, type_, protocol: integer; lpProtocolInfo: LPWSAPROTOCOL_INFO; g: GROUP; dwFlags: DWORD)
  : TSocket; stdcall;
begin
  result := RealWSASocket(af, type_, protocol, lpProtocolInfo, g, dwFlags);
  sockManager.Add(result, type_, protocol);
end;

// Rust's std/socket2/mio create every socket through WSASocketW (WSA_FLAG_OVERLAPPED |
// WSA_FLAG_NO_HANDLE_INHERIT), so this must be hooked for Phoenix's sockets to be tracked.
function MyWSASocketW(af, type_, protocol: integer; lpProtocolInfo: pointer; g: GROUP; dwFlags: DWORD)
  : TSocket; stdcall;
begin
  result := RealWSASocketW(af, type_, protocol, lpProtocolInfo, g, dwFlags);
  if result <> INVALID_SOCKET then
    sockManager.Add(result, type_, protocol);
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

const
  // Discord voice UDP IP discovery request: type(2) + length(2) + SSRC(4) + address(64) + port(2).
  // Both the Electron client and Phoenix (logged as "IP discovery attempts") send it as the first
  // datagram on a fresh voice socket.
  IP_DISCOVERY_PACKET_SIZE = 74;

type
  // WSAMSG from mswsock.h (natural alignment, matches the x86 and x64 C layout).
  PDroverWSAMsg = ^TDroverWSAMsg;

  TDroverWSAMsg = record
    name: PSockAddr;
    namelen: integer;
    lpBuffers: LPWSABUF;
    dwBufferCount: DWORD;
    Control: WSABUF;
    dwFlags: DWORD;
  end;

function GetWSABufTotalLength(lpBuffers: LPWSABUF; dwBufferCount: DWORD): UInt64;
var
  i: DWORD;
  p: LPWSABUF;
begin
  result := 0;
  if lpBuffers = nil then
    exit;
  p := lpBuffers;
  for i := 1 to dwBufferCount do
  begin
    Inc(result, p.len);
    Inc(p);
  end;
end;

// Sends drover-packet.bin (if present) and the two 1-byte datagrams in front of the first UDP datagram
// of a socket. Always goes through the original (unhooked) sendto, so it never re-enters the hooks and
// never touches the caller's overlapped I/O: these are plain synchronous sends on a datagram socket,
// which queue no IOCP completion, so Rust/tokio's completion bookkeeping is unaffected.
procedure SendUdpPrelude(sock: TSocket; addrTo: PSockAddr; toLen: integer);
var
  payload: byte;
  packetData: TBytes;
  packetPath: string;
  sendToProc: function(s: TSocket; buf: pointer; len, flags: integer; addrTo: PSockAddr; toLen: integer)
    : integer; stdcall;
begin
  sendToProc := RealSendTo;
  if not Assigned(sendToProc) then
    @sendToProc := GetProcAddress(GetModuleHandle('ws2_32.dll'), 'sendto');
  if not Assigned(sendToProc) then
    exit;

  // addrTo = nil is valid for a connect()ed UDP socket: the datagrams then go to the connected peer.
  if addrTo = nil then
    toLen := 0;

  packetPath := currentProcessDir + PACKET_FILENAME;
  if FileExists(packetPath) then
  begin
    try
      packetData := TFile.ReadAllBytes(packetPath);
      if Length(packetData) > 0 then
        sendToProc(sock, @packetData[0], Length(packetData), 0, addrTo, toLen);
    except
    end;
  end;
  payload := 0;
  sendToProc(sock, @payload, 1, 0, addrTo, toLen);
  payload := 1;
  sendToProc(sock, @payload, 1, 0, addrTo, toLen);
  Sleep(50);
end;

procedure HandleUdpSend(sock: TSocket; totalLen: UInt64; addrTo: PSockAddr; toLen: integer);
var
  sockManagerItem: TSocketManagerItem;
begin
  if sockManager.IsFirstSend(sock, sockManagerItem) then
  begin
    if sockManagerItem.isUdp and (totalLen = IP_DISCOVERY_PACKET_SIZE) then
      SendUdpPrelude(sock, addrTo, toLen);
  end;
end;

function MyWSASendTo(sock: TSocket; lpBuffers: LPWSABUF; dwBufferCount: DWORD; lpNumberOfBytesSent: LPDWORD;
  dwFlags: DWORD; const lpTo: TSockAddr; iTolen: integer; lpOverlapped: LPWSAOVERLAPPED;
  lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
begin
  // Electron client (discord_voice.node)
  HandleUdpSend(sock, GetWSABufTotalLength(lpBuffers, dwBufferCount), @lpTo, iTolen);

  result := RealWSASendTo(sock, lpBuffers, dwBufferCount, lpNumberOfBytesSent, dwFlags, lpTo, iTolen, lpOverlapped,
    lpCompletionRoutine);
end;

function MySendTo(sock: TSocket; buf: pointer; len, flags: integer; addrTo: PSockAddr; toLen: integer)
  : integer; stdcall;
begin
  // Phoenix (discord_media_core.dll); also Rust std::net::UdpSocket::send_to
  if len >= 0 then
    HandleUdpSend(sock, UInt64(len), addrTo, toLen);

  result := RealSendTo(sock, buf, len, flags, addrTo, toLen);
end;

function MyWSASendMsg(sock: TSocket; lpMsg: pointer; dwFlags: DWORD; lpNumberOfBytesSent: LPDWORD;
  lpOverlapped: LPWSAOVERLAPPED; lpCompletionRoutine: LPWSAOVERLAPPED_COMPLETION_ROUTINE): integer; stdcall;
var
  msg: PDroverWSAMsg;
begin
  // Phoenix (discord_media_core.dll, Rust UDP transport). The payload is read here, at call time,
  // before the (possibly overlapped) send is queued, so overlapped/IOCP callers are handled the same way.
  msg := lpMsg;
  if msg <> nil then
    HandleUdpSend(sock, GetWSABufTotalLength(msg.lpBuffers, msg.dwBufferCount), msg.name, msg.namelen);

  result := RealWSASendMsg(sock, lpMsg, dwFlags, lpNumberOfBytesSent, lpOverlapped, lpCompletionRoutine);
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
    if ConvertHttpToSocks5(sockManagerItem, buf, len, flags) then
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
  currentProcessDir := IncludeTrailingPathDelimiter(ExtractFilePath(ParamStr(0)));
  sockManager := TSocketManager.Create;

  droverOptions := LoadOptions(currentProcessDir + OPTIONS_FILENAME);

  proxyValue.ParseFromString(droverOptions.proxy);

  LoadOriginalVersionDll;

  BuildCommandLineCache;

  RealGetEnvironmentVariableW := InterceptCreate(@GetEnvironmentVariableW, @MyGetEnvironmentVariableW, nil);
  RealCreateProcessW := InterceptCreate(@CreateProcessW, @MyCreateProcessW, nil);
  RealGetCommandLineW := InterceptCreate(@GetCommandLineW, @MyGetCommandLineW, nil);

  RealSocket := InterceptCreate(@socket, @MySocket, nil);
  RealWSASocket := InterceptCreate(@WSASocket, @MyWSASocket, nil);
  RealWSASend := InterceptCreate(@WSASend, @MyWSASend, nil);
  RealWSASendTo := InterceptCreate(@WSASendTo, @MyWSASendTo, nil);
  RealSend := InterceptCreate(@send, @MySend, nil);
  RealRecv := InterceptCreate(@recv, @MyRecv, nil);

  // Discord Phoenix (native Rust client). Hooks are installed on the ws2_32 exports themselves, so they
  // also catch calls made from discord_media_core.dll, which Phoenix loads into Discord.exe.
  // If the Delphi WSASocket import above already resolves to WSASocketW, DDetours chains the two hooks;
  // TSocketManager.Add is idempotent per socket, so the double registration is harmless.
  RealWSASocketW := InterceptCreate('ws2_32.dll', 'WSASocketW', @MyWSASocketW, nil);
  RealSendTo := InterceptCreate('ws2_32.dll', 'sendto', @MySendTo, nil);
  RealWSASendMsg := InterceptCreate('ws2_32.dll', 'WSASendMsg', @MyWSASendMsg, nil);

end.
