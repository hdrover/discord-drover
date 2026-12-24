unit Injector;

interface

uses
  {$IFNDEF FPC}System.{$ENDIF}SysUtils,
  {$IFNDEF FPC}Winapi.{$ENDIF}Windows;

function NormalizeWinPath(const path: string): string;

function TryRedirectRootLauncherTarget(const discordRootDir, rawSrcPath, rawTargetPath: string;
  out redirectedTarget: string): boolean;
procedure RestoreShimFromBackup(const rawTargetPath: string; overwriteExisting: boolean);

function InjectDllIntoProcess(hProcess: THandle; const dllFullPath: string): boolean;
function ExtractExecutableFromCommandLine(lpApplicationName: LPCWSTR; lpCommandLine: LPCWSTR): string;
function ShouldInjectTargetProcess(const exePath: string): boolean;

implementation

uses
  DiscordFolders;

function StripVerbatimPrefix(const path: string): string;
begin
  result := path;
  if SameText(Copy(result, 1, 8), '\\?\UNC\') or SameText(Copy(result, 1, 8), '\??\UNC\') then
    result := '\\' + Copy(result, 9, MaxInt)
  else if (Copy(result, 1, 4) = '\\?\') or (Copy(result, 1, 4) = '\??\') then
    result := Copy(result, 5, MaxInt);
end;

function NormalizeWinPath(const path: string): string;
var
  clean: string;
  buf: array [0 .. 4095] of WideChar;
  filePart: PWideChar;
  len: DWORD;
begin
  clean := StripVerbatimPrefix(Trim(path));
  len := GetFullPathNameW(PWideChar(clean), Length(buf), buf, filePart);
  if (len > 0) and (len < DWORD(Length(buf))) then
    SetString(result, buf, len)
  else
    result := clean;
end;

function TryRedirectRootLauncherTarget(const discordRootDir, rawSrcPath, rawTargetPath: string;
  out redirectedTarget: string): boolean;
var
  normTarget, targetDir, normSrc: string;
begin
  result := false;
  normTarget := NormalizeWinPath(rawTargetPath);
  targetDir := ExtractFilePath(normTarget);
  if (not IsDiscordExecutable(ExtractFileName(normTarget))) or
    (not SameText(targetDir, IncludeTrailingPathDelimiter(NormalizeWinPath(discordRootDir)))) or
    ((not IsDroverShim(targetDir + BACKUP_LAUNCHER_FILENAME)) and (not IsDroverShim(normTarget))) then
    exit;

  // Do not redirect the shim onto Discord_orig.exe (e.g. on updater rollback)
  normSrc := NormalizeWinPath(rawSrcPath);
  if (normSrc <> '') and (SameText(ExtractFileName(normSrc), BACKUP_LAUNCHER_FILENAME) or IsDroverShim(normSrc)) then
    exit;

  redirectedTarget := targetDir + DISCORD_ORIG_FILENAME;
  result := true;
end;

procedure RestoreShimFromBackup(const rawTargetPath: string; overwriteExisting: boolean);
var
  target, backupPath: string;
begin
  target := NormalizeWinPath(rawTargetPath);
  backupPath := ExtractFilePath(target) + BACKUP_LAUNCHER_FILENAME;
  if IsDroverShim(backupPath) and ((not overwriteExisting) or (not IsDroverShim(target))) then
    CopyFileW(PWideChar(backupPath), PWideChar(target), not overwriteExisting);
end;

function InjectDllIntoProcess(hProcess: THandle; const dllFullPath: string): boolean;
var
  allocSize, bytesWritten: SIZE_T;
  remoteMem: Pointer;
  hThread: THandle;
  threadId, waitRes: DWORD;
begin
  result := false;
  allocSize := SIZE_T(Length(dllFullPath) + 1) * SizeOf(WideChar);
  remoteMem := VirtualAllocEx(hProcess, nil, allocSize, MEM_COMMIT or MEM_RESERVE, PAGE_READWRITE);
  if remoteMem = nil then
    exit;

  hThread := 0;
  if WriteProcessMemory(hProcess, remoteMem, PWideChar(dllFullPath), allocSize, bytesWritten) then
    hThread := CreateRemoteThread(hProcess, nil, 0, GetProcAddress(GetModuleHandleW(kernel32), 'LoadLibraryW'),
      remoteMem, 0, threadId);
  if hThread = 0 then
  begin
    VirtualFreeEx(hProcess, remoteMem, 0, MEM_RELEASE);
    exit;
  end;

  // On timeout, leak remoteMem in case the remote thread is still reading it
  waitRes := WaitForSingleObject(hThread, 10000);
  if waitRes = WAIT_OBJECT_0 then
    VirtualFreeEx(hProcess, remoteMem, 0, MEM_RELEASE);
  CloseHandle(hThread);
  result := (waitRes = WAIT_OBJECT_0) or (waitRes = WAIT_TIMEOUT);
end;

function ExtractExecutableFromCommandLine(lpApplicationName: LPCWSTR; lpCommandLine: LPCWSTR): string;
var
  s: string;
  i: integer;
begin
  if (lpApplicationName <> nil) and (lpApplicationName^ <> #0) then
    exit(Trim(string(lpApplicationName)));

  s := TrimLeft(string(lpCommandLine));
  if s = '' then
    exit('');

  if s[1] = '"' then
  begin
    i := 2;
    while (i <= Length(s)) and (s[i] <> '"') do
      Inc(i);
    result := Copy(s, 2, i - 2);
  end
  else
  begin
    i := 1;
    while (i <= Length(s)) and (s[i] > ' ') do
      Inc(i);
    result := Copy(s, 1, i - 1);
  end;
end;

function ShouldInjectTargetProcess(const exePath: string): boolean;
var
  exeName, exeDir: string;
begin
  exeName := ExtractFileName(exePath);
  exeDir := ExtractFilePath(exePath);
  if not IsDiscordExecutable(exeName) then
    exit(IsOrigLauncherExecutable(exeName) or IsInjectableAuxiliaryExecutable(exeName));

  result := not((IsAppHostDir(exeDir) and FileExists(exeDir + DLL_FILENAME)) or
    ((not IsClientHostDir(exeDir)) and IsDroverShim(exePath)));
end;

end.
