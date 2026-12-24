unit Options;

interface

uses
  {$IFNDEF FPC}System.{$ENDIF}SysUtils;

type
  TDroverOptions = record
    proxy: string;
    voice: string;
  end;

  TProxyValue = record
    isSpecified: boolean;
    prot: string;
    login: string;
    password: string;
    host: string;
    port: integer;
    isHttp: boolean;
    isSocks5: boolean;
    isAuth: boolean;

    procedure ParseFromString(url: string);
    function FormatToHttpEnv: string;
    function FormatToChromeProxy: string;
  end;

function LoadOptions(filename: string): TDroverOptions;
function SaveOptions(filename: string; opt: TDroverOptions): boolean;

implementation

uses
  {$IFNDEF FPC}System.{$ENDIF}IniFiles,
  {$IFDEF FPC}RegExpr;{$ELSE}System.RegularExpressions;{$ENDIF}

function PercentEncodeUserInfo(const s: string): string;
const
  HEX: array [0 .. 15] of Char = ('0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F');
var
  b: Byte;
begin
  result := '';
  for b in TEncoding.UTF8.GetBytes(s) do
  begin
    if ((b >= Ord('a')) and (b <= Ord('z'))) or ((b >= Ord('A')) and (b <= Ord('Z'))) or
      ((b >= Ord('0')) and (b <= Ord('9'))) or (b = Ord('-')) or (b = Ord('.')) or (b = Ord('_')) or (b = Ord('~')) then
      result := result + Char(b)
    else
      result := result + '%' + HEX[b shr 4] + HEX[b and $0F];
  end;
end;

procedure TProxyValue.ParseFromString(url: string);
var
  {$IFDEF FPC}match: TRegExpr;{$ELSE}match: TMatch;{$ENDIF}
begin
  isSpecified := false;
  prot := '';
  login := '';
  password := '';
  host := '';
  port := 0;
  isHttp := false;
  isSocks5 := false;
  isAuth := false;

  {$IFDEF FPC}
  match := TRegExpr.Create('^(([a-z\d]+)://)?(([^:]+):(.+)@)?(.+):(\d+)/?$');
  try
    match.ModifierI := true;
    if not match.Exec(Trim(url)) then exit;
    prot := LowerCase(Trim(match.Match[2]));
    if (prot = '') or (prot = 'https') then prot := 'http';
    login := Trim(match.Match[4]);
    password := Trim(match.Match[5]);
    host := Trim(match.Match[6]);
    port := StrToIntDef(match.Match[7], 0);
    isSpecified := true;
  finally
    match.Free;
  end;
  {$ELSE}
  match := TRegEx.match(Trim(url), '\A(?:([a-z\d]+)://)?(?:([^:]+):(.+)@)?(.+):(\d+)/?\z', [roIgnoreCase]);
  if not match.Success then
    exit;

  isSpecified := true;

  prot := LowerCase(Trim(match.Groups[1].Value));
  if (prot = '') or (prot = 'https') then
    prot := 'http';

  login := Trim(match.Groups[2].Value);
  password := Trim(match.Groups[3].Value);

  host := Trim(match.Groups[4].Value);
  port := StrToIntDef(match.Groups[5].Value, 0);
  {$ENDIF}
  isHttp := (prot = 'http');
  isSocks5 := (prot = 'socks5');
  isAuth := (login <> '') and (password <> '');
end;

function TProxyValue.FormatToHttpEnv: string;
begin
  if not isSpecified then
    exit('');

  result := 'http://';
  if isAuth then
    result := result + PercentEncodeUserInfo(login) + ':' + PercentEncodeUserInfo(password) + '@';
  result := result + host + ':' + IntToStr(port);
end;

function TProxyValue.FormatToChromeProxy: string;
begin
  if isSpecified then
    result := Format('%s://%s:%d', [prot, host, port])
  else
    result := '';
end;

function LoadOptions(filename: string): TDroverOptions;
var
  f: TIniFile;
begin
  result := Default (TDroverOptions);

  try
    f := TIniFile.Create(filename);
    try
      with f do
      begin
        result.proxy := ReadString('drover', 'proxy', '');
        result.voice := Trim(ReadString('drover', 'voice', ''));
      end;
    finally
      f.Free;
    end;
  except
  end;
end;

function SaveOptions(filename: string; opt: TDroverOptions): boolean;
var
  f: TextFile;
begin
  try
    AssignFile(f, filename);
    try
      Rewrite(f);
      WriteLn(f, '[drover]');
      WriteLn(f, Trim('proxy = ' + opt.proxy));
      if opt.voice <> '' then
        WriteLn(f, 'voice = ' + opt.voice);
    finally
      CloseFile(f);
    end;
    result := true;
  except
    result := false;
  end;
end;

end.
