unit DiscordFolders;

interface

uses
  System.SysUtils,
  System.Classes,
  System.IOUtils;

const
  DISCORD_FILENAME_MAIN = 'Discord.exe';
  DISCORD_FILENAME_CANARY = 'DiscordCanary.exe';
  DISCORD_FILENAME_PTB = 'DiscordPTB.exe';
  DISCORD_FILENAMES: array [0 .. 2] of string = (DISCORD_FILENAME_MAIN, DISCORD_FILENAME_CANARY, DISCORD_FILENAME_PTB);

  // Legacy Electron client: app-1.0.*; native Phoenix client: phoenix-2.0.*.
  // Note: Phoenix keeps its data in a sibling folder named just 'phoenix' (no dash), which the
  // masks below deliberately do not match.
  DISCORD_APP_DIR_MASKS: array [0 .. 1] of string = ('app-*', 'phoenix-*');

  // Out-of-process media engine helper shipped with Phoenix. Phoenix normally runs the media engine
  // inside Discord.exe, but can fall back to this separate process.
  DISCORD_MEDIA_HELPER_FILENAME = 'discord_media.exe';

  // Regex fragment matching a versioned Discord app folder name, capturing the version.
  DISCORD_APP_DIR_VERSION_REGEX = '(?:app|phoenix)-([\d.]+)';

function IsDiscordExecutable(filename: string): boolean;
function DirHasDiscordExecutable(dir: string): boolean;
function IsPhoenixDir(dir: string): boolean;
procedure AddDiscordAppDirs(const baseDir: string; list: TStrings);

implementation

function IsDiscordExecutable(filename: string): boolean;
var
  s: string;
begin
  for s in DISCORD_FILENAMES do
  begin
    if SameText(s, filename) then
      exit(true);
  end;

  result := false;
end;

function DirHasDiscordExecutable(dir: string): boolean;
var
  s: string;
begin
  for s in DISCORD_FILENAMES do
  begin
    if FileExists(dir + s) then
      exit(true);
  end;

  result := false;
end;

function IsPhoenixDir(dir: string): boolean;
begin
  result := ExtractFileName(ExcludeTrailingPathDelimiter(dir)).StartsWith('phoenix-', true);
end;

procedure AddDiscordAppDirs(const baseDir: string; list: TStrings);
var
  mask, subdir, s: string;
begin
  if not TDirectory.Exists(baseDir) then
    exit;

  for mask in DISCORD_APP_DIR_MASKS do
  begin
    for subdir in TDirectory.GetDirectories(baseDir, mask, TSearchOption.soTopDirectoryOnly) do
    begin
      s := IncludeTrailingPathDelimiter(subdir);
      if DirHasDiscordExecutable(s) then
        list.Add(s);
    end;
  end;
end;

end.
