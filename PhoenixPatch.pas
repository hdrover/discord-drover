unit PhoenixPatch;

// Discord Phoenix (the native Rust client) builds Discord.exe with the PE DependentLoadFlags field set
// to LOAD_LIBRARY_SEARCH_SYSTEM32 (0x0800). That forces every statically-imported DLL - version.dll
// included - to load only from System32, so a proxy version.dll placed next to Discord.exe is ignored
// and Drover never runs. Clearing that one bit restores the normal search order (application directory
// first), exactly as on the legacy Electron client, which never set the flag.
//
// This unit edits only those 2 bytes in Discord.exe and keeps a backup. The legacy app-1.0.* client does
// not set the flag, so its executable is left untouched.

interface

uses
  System.SysUtils,
  System.Classes,
  Winapi.Windows,
  DiscordFolders;

const
  PHOENIX_BACKUP_SUFFIX = '.drover-bak';
  DEPENDENT_LOAD_SEARCH_SYSTEM32 = $0800;

// Clears the System32-only DependentLoadFlags bit in the Discord executable found in dir, backing the
// file up first. Returns False only on a real failure. changed is True when a byte was actually written.
// A non-Phoenix dir, a missing executable, or a flag that is already clear all count as success with
// changed = False.
function PatchDiscordExeInDir(const dir: string; out changed: boolean): boolean;

// Restores the backup written by PatchDiscordExeInDir, if one exists, and removes it. Returns False only
// when a present backup could not be restored.
function RestoreDiscordExeInDir(const dir: string): boolean;

implementation

function FindDiscordExe(const dir: string): string;
var
  name: string;
begin
  for name in DISCORD_FILENAMES do
    if FileExists(dir + name) then
      exit(dir + name);
  result := '';
end;

// Locates the file offset of the DependentLoadFlags WORD in a PE32+ image. Returns False if the image is
// not PE32+ or has no load-config directory.
function GetDependentLoadFlagsOffset(stream: TStream; out fileOffset: Int64): boolean;
var
  peOff, sig, lcRva, lcSize: LongWord;
  magic, nSections, optSize: Word;
  optStart, secTableOff: Int64;
  i: integer;
  secVA, secVSize, secRawSize, secRawPtr, span: LongWord;
begin
  result := false;
  fileOffset := 0;

  stream.Position := $3C;
  if stream.Read(peOff, 4) <> 4 then
    exit;

  stream.Position := peOff;
  if stream.Read(sig, 4) <> 4 then
    exit;
  if sig <> $00004550 then // 'PE'#0#0
    exit;

  // IMAGE_FILE_HEADER: Machine(+4), NumberOfSections(+6), SizeOfOptionalHeader(+20)
  stream.Position := peOff + 6;
  stream.Read(nSections, 2);
  stream.Position := peOff + 20;
  stream.Read(optSize, 2);

  optStart := peOff + 24; // IMAGE_OPTIONAL_HEADER
  stream.Position := optStart;
  stream.Read(magic, 2);
  if magic <> $020B then // PE32+ only; the 64-bit Discord clients are all PE32+
    exit;

  // Data directory 10 = Load Config. For PE32+ the directories start at optional-header offset 112.
  stream.Position := optStart + 112 + 10 * 8;
  stream.Read(lcRva, 4);
  stream.Read(lcSize, 4);
  if lcRva = 0 then
    exit;

  secTableOff := optStart + optSize;
  for i := 0 to nSections - 1 do
  begin
    stream.Position := secTableOff + Int64(i) * 40 + 8; // skip Name(8)
    stream.Read(secVSize, 4);
    stream.Read(secVA, 4);
    stream.Read(secRawSize, 4);
    stream.Read(secRawPtr, 4);

    span := secVSize;
    if secRawSize > span then
      span := secRawSize;

    if (lcRva >= secVA) and (lcRva < secVA + span) then
    begin
      // IMAGE_LOAD_CONFIG_DIRECTORY64.DependentLoadFlags is at offset 0x4E.
      fileOffset := Int64(lcRva - secVA + secRawPtr) + $4E;
      exit(true);
    end;
  end;
end;

function PatchDiscordExeInDir(const dir: string; out changed: boolean): boolean;
var
  exePath, bakPath: string;
  stream: TFileStream;
  off: Int64;
  flags: Word;
begin
  changed := false;
  result := true;

  // The legacy Electron client (app-1.0.*) never sets the flag; nothing to do.
  if not IsPhoenixDir(dir) then
    exit;

  exePath := FindDiscordExe(dir);
  if exePath = '' then
    exit;

  // Read phase.
  try
    stream := TFileStream.Create(exePath, fmOpenRead or fmShareDenyNone);
  except
    exit(false);
  end;
  try
    if not GetDependentLoadFlagsOffset(stream, off) then
      exit; // not a recognizable PE32+ / no load config: leave it alone, treat as success
    stream.Position := off;
    if stream.Read(flags, 2) <> 2 then
      exit(false);
  finally
    stream.Free;
  end;

  if (flags and DEPENDENT_LOAD_SEARCH_SYSTEM32) = 0 then
    exit; // already patched or never set

  // Back up before the first modification.
  bakPath := exePath + PHOENIX_BACKUP_SUFFIX;
  if not FileExists(bakPath) then
    if not CopyFile(PChar(exePath), PChar(bakPath), true) then
      exit(false);

  // Write phase: clear only the System32-only bit, preserving any others.
  try
    stream := TFileStream.Create(exePath, fmOpenReadWrite or fmShareDenyWrite);
  except
    exit(false);
  end;
  try
    stream.Position := off;
    flags := Word(flags and not DEPENDENT_LOAD_SEARCH_SYSTEM32);
    if stream.Write(flags, 2) <> 2 then
      exit(false);
  finally
    stream.Free;
  end;

  changed := true;
end;

function RestoreDiscordExeInDir(const dir: string): boolean;
var
  exePath, bakPath: string;
begin
  result := true;

  exePath := FindDiscordExe(dir);
  if exePath = '' then
    exit;

  bakPath := exePath + PHOENIX_BACKUP_SUFFIX;
  if not FileExists(bakPath) then
    exit; // nothing to restore

  // Overwrite the (patched) executable with the pristine backup, then drop the backup.
  result := CopyFile(PChar(bakPath), PChar(exePath), false);
  if result then
    DeleteFile(PChar(bakPath));
end;

end.
