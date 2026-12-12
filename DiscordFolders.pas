unit DiscordFolders;

interface

uses
  System.SysUtils,
  System.Classes;

const
  DISCORD_FILENAME_MAIN = 'Discord.exe';
  DISCORD_FILENAME_CANARY = 'DiscordCanary.exe';
  DISCORD_FILENAME_PTB = 'DiscordPTB.exe';
  DISCORD_FILENAMES: array [0 .. 2] of string = (DISCORD_FILENAME_MAIN, DISCORD_FILENAME_CANARY, DISCORD_FILENAME_PTB);

function IsDiscordExecutable(filename: string): boolean;
function DirHasDiscordExecutable(dir: string): boolean;
function FileIsWin64(const filename: string): boolean;
function DiscordExeIsWin64(const dir: string): boolean;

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

// A version.dll is only loaded by a Discord executable of the same bitness, so the bitness of the
// target executable decides which DLL build has to be deployed.
function FileIsWin64(const filename: string): boolean;
var
  fs: TFileStream;
  buf: array [0 .. 4095] of byte;
  n, peOff: integer;
begin
  result := false;

  try
    fs := TFileStream.Create(filename, fmOpenRead or fmShareDenyNone);
    try
      n := fs.Read(buf, SizeOf(buf));
    finally
      fs.Free;
    end;

    if n < $40 then
      exit;

    peOff := buf[$3C] + (buf[$3D] shl 8) + (buf[$3E] shl 16) + (buf[$3F] shl 24); // e_lfanew
    if (peOff + 6 > n) then
      exit;
    if (buf[peOff] <> Ord('P')) or (buf[peOff + 1] <> Ord('E')) then
      exit;

    result := (buf[peOff + 4] + (buf[peOff + 5] shl 8)) = $8664; // IMAGE_FILE_MACHINE_AMD64
  except
  end;
end;

function DiscordExeIsWin64(const dir: string): boolean;
var
  s: string;
begin
  for s in DISCORD_FILENAMES do
  begin
    if FileExists(dir + s) then
      exit(FileIsWin64(dir + s));
  end;

  result := false;
end;

end.
