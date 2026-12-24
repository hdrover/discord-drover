unit SocketManager;

interface

uses
  {$IFNDEF FPC}System.{$ENDIF}SysUtils,
  {$IFNDEF FPC}Winapi.{$ENDIF}Windows,
  WinSock2,
  SyncObjs;

type
  TSocketManagerItem = record
    sock: TSocket;
    isTcp: boolean;
    isUdp: boolean;
    hasSent: boolean;
    udpDiscoveryDone: boolean;
    fakeHttpProxyFlag: boolean;
    proxyReplyPending: RawByteString;
    createdAt: int64;
  end;

  TSocketManager = class
  private
    items: array of TSocketManagerItem;
    criticalSection: TCriticalSection;

    function FindIndexBySock(sock: TSocket): integer;
    procedure DeleteByIndex(index: integer);
    procedure CollectGarbage;
  public
    procedure Add(sock: TSocket; sockType, sockProtocol: integer);
    procedure Remove(sock: TSocket);
    function IsFirstSend(sock: TSocket; var item: TSocketManagerItem): boolean;
    function TryMarkUdpDiscovery(sock: TSocket): boolean;
    procedure SetFakeHttpProxyFlag(sock: TSocket);
    function GetProxyReply(sock: TSocket; out pending: RawByteString): boolean;
    procedure SetProxyReplyPending(sock: TSocket; const pending: RawByteString);

    constructor Create;
    destructor Destroy; override;
  end;

implementation

constructor TSocketManager.Create;
begin
  criticalSection := TCriticalSection.Create;
end;

destructor TSocketManager.Destroy;
begin
  criticalSection.Free;
end;

function TSocketManager.FindIndexBySock(sock: TSocket): integer;
var
  i: integer;
begin
  for i := 0 to High(items) do
  begin
    if items[i].sock = sock then
      exit(i);
  end;
  result := -1;
end;

procedure TSocketManager.DeleteByIndex(index: integer);
var
  lastIndex: integer;
begin
  lastIndex := High(items);
  if index < lastIndex then
    items[index] := items[lastIndex];
  SetLength(items, lastIndex);
end;

procedure TSocketManager.CollectGarbage;
const
  TCP_TTL_MS = 30 * 1000;
  UDP_TTL_MS = 10 * 60 * 1000;
var
  i: integer;
  tick, ttl: int64;
begin
  tick := GetTickCount64;
  for i := High(items) downto 0 do
  begin
    ttl := TCP_TTL_MS;
    if items[i].isUdp then
      ttl := UDP_TTL_MS;
    if tick - items[i].createdAt > ttl then
      self.DeleteByIndex(i);
  end;
end;

procedure TSocketManager.Add(sock: TSocket; sockType, sockProtocol: integer);
var
  item: TSocketManagerItem;
  i: integer;
begin
  if sock = INVALID_SOCKET then
    exit;

  item.sock := sock;
  item.isTcp := (sockType = SOCK_STREAM) and ((sockProtocol = IPPROTO_TCP) or (sockProtocol = 0));
  item.isUdp := (sockType = SOCK_DGRAM) and ((sockProtocol = IPPROTO_UDP) or (sockProtocol = 0));
  item.hasSent := false;
  item.udpDiscoveryDone := false;
  item.fakeHttpProxyFlag := false;
  item.proxyReplyPending := '';
  item.createdAt := GetTickCount64;

  criticalSection.Enter;
  try
    CollectGarbage;

    i := FindIndexBySock(sock);
    if i = -1 then
    begin
      i := Length(items);
      SetLength(items, i + 1);
    end;

    items[i] := item;
  finally
    criticalSection.Leave;
  end;
end;

procedure TSocketManager.Remove(sock: TSocket);
var
  i: integer;
begin
  criticalSection.Enter;
  try
    i := FindIndexBySock(sock);
    if i >= 0 then
      DeleteByIndex(i);
  finally
    criticalSection.Leave;
  end;
end;

function TSocketManager.IsFirstSend(sock: TSocket; var item: TSocketManagerItem): boolean;
var
  i: integer;
begin
  criticalSection.Enter;
  try
    i := FindIndexBySock(sock);
    if (i = -1) or items[i].hasSent then
      exit(false);

    items[i].hasSent := true;
    item := items[i];
    result := true;
  finally
    criticalSection.Leave;
  end;
end;

function TSocketManager.TryMarkUdpDiscovery(sock: TSocket): boolean;
var
  i: integer;
begin
  criticalSection.Enter;
  try
    i := FindIndexBySock(sock);
    result := (i >= 0) and items[i].isUdp and not items[i].udpDiscoveryDone;
    if result then
      items[i].udpDiscoveryDone := true;
  finally
    criticalSection.Leave;
  end;
end;

procedure TSocketManager.SetFakeHttpProxyFlag(sock: TSocket);
var
  i: integer;
begin
  criticalSection.Enter;
  try
    i := FindIndexBySock(sock);
    if i >= 0 then
    begin
      items[i].fakeHttpProxyFlag := true;
      items[i].createdAt := GetTickCount64;
    end;
  finally
    criticalSection.Leave;
  end;
end;

function TSocketManager.GetProxyReply(sock: TSocket; out pending: RawByteString): boolean;
var
  i: integer;
begin
  criticalSection.Enter;
  try
    i := FindIndexBySock(sock);
    result := (i >= 0) and items[i].fakeHttpProxyFlag;
    if result then
      pending := items[i].proxyReplyPending;
  finally
    criticalSection.Leave;
  end;
end;

procedure TSocketManager.SetProxyReplyPending(sock: TSocket; const pending: RawByteString);
var
  i: integer;
begin
  criticalSection.Enter;
  try
    i := FindIndexBySock(sock);
    if i >= 0 then
    begin
      items[i].proxyReplyPending := pending;
      items[i].fakeHttpProxyFlag := pending <> '';
      items[i].createdAt := GetTickCount64;
    end;
  finally
    criticalSection.Leave;
  end;
end;

end.
