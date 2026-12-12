program launcher;

{$APPTYPE GUI}
{$SETPEUSERVERSION 17490.20310}
{$R *.res}

uses
  System.SysUtils,
  Winapi.Windows,
  DiscordFolders in '..\DiscordFolders.pas',
  Injector in '..\Injector.pas';

const
  // Required in the root launcher binary by Discord's updater
  DISCORD_CAPABILITY_MARKER = 'discord-launcher-capability-version=2;';
  GLauncherMarker: array [0 .. Length(DISCORD_CAPABILITY_MARKER) - 1] of AnsiChar = DISCORD_CAPABILITY_MARKER;

procedure ShowError(const text: string);
begin
  MessageBoxW(0, PChar(text), 'Discord Drover', MB_ICONERROR or MB_OK);
end;

function ErrorText(code: DWORD): string;
var
  msg: string;
begin
  result := Format('Error %d', [code]);
  msg := SysErrorMessage(code);
  if msg <> '' then
    result := result + ': ' + msg;
end;

function FailureExitCode(err: DWORD): DWORD;
begin
  if err = 0 then
    result := 1
  else
    result := err;
end;

procedure AbortLaunch(const pi: TProcessInformation; const text: string; exitCode: DWORD);
begin
  TerminateProcess(pi.hProcess, 1);
  CloseHandle(pi.hThread);
  CloseHandle(pi.hProcess);
  ShowError(text);
  ExitProcess(exitCode);
end;

procedure RunLauncher;
var
  rootDir, origPath, dllPath, cmdLine: string;
  si: TStartupInfoW;
  pi: TProcessInformation;
  err, exitCode: DWORD;
begin
  // Prevent the linker from stripping GLauncherMarker
  if GLauncherMarker[0] = #0 then
    ExitProcess(1);

  rootDir := ExtractFilePath(GetModuleName(0));
  origPath := rootDir + DISCORD_ORIG_FILENAME;
  dllPath := rootDir + DLL_FILENAME;
  if not IsNativeDiscordLauncher(origPath) then
  begin
    ShowError(Format(ORIG_LAUNCHER_INVALID_MESSAGE, [origPath]));
    ExitProcess(1);
  end;
  if not FileExists(dllPath) then
  begin
    ShowError(Format('%s is missing. Please run Discord Drover again.', [dllPath]));
    ExitProcess(1);
  end;

  cmdLine := GetCommandLineW; // writable copy for CreateProcessW

  GetStartupInfoW(si);
  // Clear inherited std handles and CRT fd table since bInheritHandles = false
  si.dwFlags := si.dwFlags and (not STARTF_USESTDHANDLES);
  si.cbReserved2 := 0;
  si.lpReserved2 := nil;

  if not CreateProcessW(PWideChar(origPath), PWideChar(cmdLine), nil, nil, false, CREATE_SUSPENDED, nil, nil, si, pi)
  then
  begin
    err := GetLastError;
    ShowError(Format('%s could not be started.'#13#10#13#10'%s', [origPath, ErrorText(err)]));
    ExitProcess(FailureExitCode(err));
  end;

  if not InjectDllIntoProcess(pi.hProcess, dllPath) then
    AbortLaunch(pi, Format('Could not load %s into Discord.', [dllPath]), 1);

  if ResumeThread(pi.hThread) = DWORD(-1) then
  begin
    err := GetLastError;
    AbortLaunch(pi, Format('Discord could not be started.'#13#10#13#10'%s', [ErrorText(err)]), FailureExitCode(err));
  end;
  CloseHandle(pi.hThread);

  if WaitForSingleObject(pi.hProcess, INFINITE) <> WAIT_OBJECT_0 then
    exitCode := FailureExitCode(GetLastError)
  else if not GetExitCodeProcess(pi.hProcess, exitCode) then
    exitCode := FailureExitCode(GetLastError);
  CloseHandle(pi.hProcess);
  ExitProcess(exitCode);
end;

begin
  RunLauncher;

end.
