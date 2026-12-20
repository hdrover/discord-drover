#!/bin/bash
# Runs the scenarios of the UDP proxy (udptest.exe) and the checks of a built DLL (dllhost.exe), each
# against socks5_test_server.py. Build first with tests\build.ps1.
#
#   bash tests/run-regression.sh             # everything
#   bash tests/run-regression.sh basic dll   # only these; "dll" is the checks of the DLL
#   DROVER_DLL=dist/version.dll bash tests/run-regression.sh dll      # of the release DLL
#   PORT=1185 ECHO_PORT=40200 bash tests/run-regression.sh churn     # at the same time as another run
#
# The exit code is the number of failed checks, plus the groups of checks that this machine cannot
# make because it has no route, unless ALLOW_SKIPS=1.

DROVER_DLL="$(realpath "${DROVER_DLL:-$(dirname "$0")/Win64/dll/version.dll}")"
cd "$(dirname "$0")" || exit 1
PORT="${PORT:-1085}"
ECHO_PORT="${ECHO_PORT:-40100}"
LOGS="./logs"
DLLRUN="./Win64/dllrun"
failed=0
skipped=0
SRV_PID=""

for file in ./Win64/udptest.exe ./Win64/dllhost.exe "$DROVER_DLL"; do
  [ -f "$file" ] || { echo "missing $file - run tests\\build.ps1 first"; exit 1; }
done
command -v python >/dev/null || { echo "python not found on PATH"; exit 1; }
mkdir -p "$LOGS"

kill_server() {
  [ -n "$SRV_PID" ] || return 0
  kill "$SRV_PID" 2>/dev/null
  wait "$SRV_PID" 2>/dev/null
  SRV_PID=""
}
trap kill_server EXIT

start_server() { # log [server args...]
  python socks5_test_server.py --port "$PORT" --echo-port "$ECHO_PORT" "${@:2}" > "$1" 2>&1 &
  SRV_PID=$!
}

server_listens() { # log
  for _ in $(seq 1 100); do
    grep -q 'SOCKS5 listening' "$1" && return 0
    kill -0 "$SRV_PID" 2>/dev/null || return 1
    sleep 0.1
  done
  return 1
}

count_assoc() { # log
  grep -c 'UDP ASSOCIATE' "$1"
}

report() { # label problem output
  if [ -z "$2" ]; then
    printf '%-52s PASS\n' "$1"
  else
    printf '%-52s FAIL (%s)\n' "$1" "$2"
    echo "$3" | sed 's/^/    /'
    failed=$((failed + 1))
  fi
}

# Runs a program, sets rc and out. Its output goes to a file: a process that hangs at its exit would keep
# a pipe open even after -k, and the run would wait for it.
limited() { # seconds output-file program [args...]
  timeout -k 5 "$1" "${@:3}" > "$2" 2>&1; rc=$?
  out="$(cat "$2")"
}

# One udptest scenario. associations is how many the server must see: N, <=N, or - for any number.
# delay: start the server that many seconds after the scenario, or never. Windows gives up connecting to
# a closed port after 2 s, so 3 is the least that makes the first attempt fail.
run() { # name scenario host associations delay|now|never [server args...]
  local name="$1" expected="$4" delay="$5" log="$LOGS/$1.log" out rc n problem=""
  : > "$log"
  if [ "$delay" = now ]; then
    start_server "$log" "${@:6}"
    server_listens "$log" || problem="the test server did not start"
  elif [ "$delay" != never ]; then
    ( sleep "$delay"; exec python socks5_test_server.py --port "$PORT" --echo-port "$ECHO_PORT" "${@:6}" > "$log" 2>&1 ) &
    SRV_PID=$!
  fi
  if [ -z "$problem" ]; then
    limited 120 "$LOGS/$name.out" ./Win64/udptest.exe "$2" "$3" "$PORT" "$ECHO_PORT"
    kill_server
    n=$(count_assoc "$log")
    # Without the last line the scenario crashed, or the worker thread did not stop.
    if [ "$rc" != 0 ] || ! grep -q 'worker joined cleanly' <<< "$out" || grep -q '^FAIL' <<< "$out"; then
      problem="exit code $rc"
    elif [ "$expected" != - ] && [ "$n" != "$expected" ] && { [ "${expected#<=}" = "$expected" ] || [ "$n" -gt "${expected#<=}" ]; }; then
      problem="$n associations, expected $expected"
    fi
  fi
  kill_server
  report "$name" "$problem" "$(grep -v '^PASS' <<< "$out")"
}

# ---- the checks of the DLL ----

prepare() { # folder ini-line...
  mkdir -p "$DLLRUN/$1"
  cp ./Win64/dllhost.exe "$DLLRUN/$1/Discord.exe"
  cp "$DROVER_DLL" "$DLLRUN/$1/version.dll"
  printf '%s\n' '[drover]' "${@:2}" > "$DLLRUN/$1/drover.ini"
}

# Runs dllhost in a prepared folder; checks its exit code and how many associations the server saw
# meanwhile. HOST names another copy of dllhost in that folder.
check() { # label exit-code associations folder dllhost-args...
  local before out rc n problem=""
  before=$(count_assoc "$LOGS/dll.log")
  limited "${LIMIT:-60}" "$LOGS/dll.out" "$DLLRUN/$4/${HOST:-Discord.exe}" "${@:5}"
  n=$(($(count_assoc "$LOGS/dll.log") - before))
  [ "$rc" = "$2" ] && [ "$n" = "$3" ] || problem="exit code $rc and $n associations, expected $2 and $3"
  [[ "$out" != *secret* ]] || problem="the password is in the trace"
  report "dll: $1" "$problem" "$out"
}

dll_stage() {
  local mode how route=1 route6=1 proxy="proxy = socks5://127.0.0.1:$PORT" remote="192.0.2.1 53"
  echo "dll: checking $DROVER_DLL"
  rm -rf "$DLLRUN"
  start_server "$LOGS/dll.log"
  server_listens "$LOGS/dll.log" || { report "dll" "the test server did not start" ""; return; }

  # What this machine does without drover. $remote is a documentation address: what is sent there
  # directly is lost (4), what goes through the test server comes back (0).
  prepare base 'proxy ='
  "$DLLRUN/base/Discord.exe" $remote sendto nodll > /dev/null
  [ $? = 4 ] || { route=0; skipped=$((skipped + 1)); echo "dll: SKIPPED the checks of direct sends: no route"; }
  "$DLLRUN/base/Discord.exe" - - ip6 untouched nodll > /dev/null
  [ $? = 0 ] || { route6=0; skipped=$((skipped + 1)); echo "dll: SKIPPED the checks of IPv6: no route"; }

  # proxy-udp off, or not applicable: UDP is left alone, and only the direct mode's manipulation happens.
  prepare off "$proxy" 'proxy-udp = 0'
  prepare absent "$proxy"
  prepare yes "$proxy" 'proxy-udp = yes'
  prepare empty 'proxy =' 'proxy-udp = 1'
  for mode in off absent yes empty; do
    check "$mode: no function hooked for proxy-udp" 0 0 $mode - - hooks off
    check "$mode: the discovery is manipulated" 0 0 $mode - - seq manipulated
    [ $route = 0 ] || check "$mode: a datagram goes out directly" 4 0 $mode $remote sendto
    [ $route6 = 0 ] || check "$mode: IPv6 goes out" 0 0 $mode - - ip6 untouched
  done
  check "off: ... also when sent with sendto" 0 0 off - - seq manipulated sendto
  printf packet > "$DLLRUN/off/drover-packet.bin"
  check "off: drover-packet.bin is sent first" 0 0 off - - seq manipulated
  check "off: ... also when sent with sendto" 0 0 off - - seq manipulated sendto
  check "off: TCP goes through the proxy" 0 0 off 127.0.0.1 "$PORT" tcp

  # proxy-udp on.
  prepare on "$proxy" 'proxy-udp = 1'
  cp ./Win64/dllhost.exe "$DLLRUN/on/discord_media.exe"
  check "on: the functions are hooked" 0 0 on - - hooks on
  for how in sendto wsa wsarecv msg msgext dup; do
    check "on: $how goes through the proxy" 0 1 on $remote $how
  done
  if [ $route = 1 ]; then
    check "on: a connected socket goes out directly" 4 0 on $remote connected
    check "on: ... also with WSASendTo" 4 0 on $remote connectedwsa
  fi
  [ $route6 = 0 ] || check "on: IPv6 is refused" 0 0 on - - ip6 refused
  printf packet > "$DLLRUN/on/drover-packet.bin"
  check "on: no manipulation" 0 0 on - - seq plain
  check "on: ... also when sent with sendto" 0 0 on - - seq plain sendto
  check "on: TCP goes through the proxy" 0 0 on 127.0.0.1 "$PORT" tcp
  check "on: a started discord_media.exe gets drover" 0 0 on - - spawn
  check "on: socket() keeps its error" 0 0 on - - sockerr
  for how in 1 2 3 4 5 6 7 8 9 10; do
    LIMIT=5 check "on: the process ends while its threads are busy, $how" 0 0 on - - exit
  done
  prepare socks "proxy = socks://127.0.0.1:$PORT" 'proxy-udp = 1'
  check "socks://: a datagram is refused" 3 0 socks $remote sendto
  check "socks://: TCP gets the address as it is" 0 0 socks - - env "http://127.0.0.1:$PORT"
  prepare spaces "proxy = socks5:// 127.0.0.1 :$PORT"
  check "spaces around the host: TCP goes through the proxy" 0 0 spaces 127.0.0.1 "$PORT" tcp

  # A real installation: the DLL and drover.ini in the root, the clients one level down.
  prepare root "$proxy" 'proxy-udp = 1'
  mkdir -p "$DLLRUN/root/app-1.0" "$DLLRUN/root/phoenix-2.0"
  cp ./Win64/dllhost.exe "$DLLRUN/root/app-1.0/Discord.exe"
  cp ./Win64/dllhost.exe "$DLLRUN/root/phoenix-2.0/Discord.exe"
  cp ./Win64/dllhost.exe "$DLLRUN/root/phoenix-2.0/discord_media.exe"
  export DROVER_TEST_DLL_FROM_PARENT=1
  check "installed: Electron goes through the proxy" 0 1 root/app-1.0 $remote wsa
  check "installed: so does Phoenix" 0 1 root/phoenix-2.0 $remote dup
  HOST=discord_media.exe check "installed: and discord_media.exe" 0 1 root/phoenix-2.0 $remote dup
  unset DROVER_TEST_DLL_FROM_PARENT

  # proxy-udp on with a proxy it cannot use: refused, although the server is up.
  prepare noport 'proxy = socks5://127.0.0.1' 'proxy-udp = 1'
  prepare nohost "proxy = socks5://:$PORT" 'proxy-udp = 1'
  prepare badport "proxy = socks5://127.0.0.1:$((PORT + 65536))" 'proxy-udp = 1'
  prepare socks4 "proxy = socks4://127.0.0.1:$PORT" 'proxy-udp = 1'
  prepare login "proxy = socks5://user:secret@127.0.0.1:$PORT" 'proxy-udp = 1'
  prepare user "proxy = socks5://user@127.0.0.1:$PORT" 'proxy-udp = 1'
  prepare password "proxy = socks5://:secret@127.0.0.1:$PORT" 'proxy-udp = 1'
  prepare slash "proxy = socks5://us/er@127.0.0.1:$PORT" 'proxy-udp = 1'
  prepare typo "proxy = socks5:127.0.0.1:$PORT" 'proxy-udp = 1'
  prepare typoscheme "proxy = sock5:127.0.0.1:$PORT" 'proxy-udp = 1'
  prepare typoslash "proxy = sock5//127.0.0.1:$PORT" 'proxy-udp = 1'
  prepare typologin "proxy = socks5:://user:secret@127.0.0.1:$PORT" 'proxy-udp = 1'
  prepare typoboth "proxy = sock_5://user:secret@127.0.0.1:$PORT" 'proxy-udp = 1'
  prepare http "proxy = http://127.0.0.1:$PORT" 'proxy-udp = 1'
  prepare httplogin "proxy = user:pa://ss@127.0.0.1:$PORT" 'proxy-udp = 1'
  prepare httpport "proxy = http://127.0.0.1:$((PORT + 65536))" 'proxy-udp = 1'
  if [ $route = 1 ]; then
    for mode in noport nohost badport socks4 login user password slash typo typoscheme typoslash typologin typoboth http httplogin httpport; do
      for how in sendto wsa msgext dup; do
        check "$mode: $how is refused" 3 0 $mode $remote $how
      done
    done
    check "login: a connected socket goes out directly" 4 0 login $remote connected
  fi
  [ $route6 = 0 ] || check "login: IPv6 is refused" 0 0 login - - ip6 refused
  # TCP is given even such an address: without it the client would connect directly.
  check "typo: TCP gets the address as it is" 0 0 typo - - env "http://socks5:127.0.0.1:$PORT"
  prepare token "proxy = http://token:@127.0.0.1:$PORT"
  check "token: so it does with a login only" 0 0 token - - env "http://token:@127.0.0.1:$PORT"

  kill_server
  if [ $route = 1 ]; then
    for how in sendto wsa msg msgext dup; do
      check "the proxy is down: $how is refused" 3 0 on $remote $how
    done
  fi
}

# ---- what to run ----

all() {
  scenario basic      basic      127.0.0.1 2 now
  scenario bndzero    basic      127.0.0.1 2 now --bnd-zero
  scenario bndv6any   basic      127.0.0.1 2 now --bnd-v6any
  scenario atyp4      basic      127.0.0.1 2 now --atyp4
  scenario hostname   hostname   localhost 1 now
  scenario rules      rules      127.0.0.1 0 now
  scenario direct     direct     127.0.0.1 1 now
  scenario connected  connected  127.0.0.1 0 now
  scenario ipv6       ipv6       127.0.0.1 - now
  scenario overlapped overlapped 127.0.0.1 1 now
  scenario pending    pending    127.0.0.1 1 now
  scenario msg        msg        127.0.0.1 1 now
  scenario golive     golive     127.0.0.1 1 now
  scenario regions    regions    127.0.0.1 1 now --slow-associate 600
  scenario dup        dup        127.0.0.1 8 now
  scenario dupslow    dupslow    127.0.0.1 1 now --slow-associate 1500
  scenario slowassoc  slowassoc  127.0.0.1 1 now --slow-associate 2500
  scenario churn      churn      127.0.0.1 - now
  scenario badframes  badframes  127.0.0.1 1 now --bad-frames 1
  scenario killctrl   killctrl   127.0.0.1 - now
  scenario idlerecover idlerecover 127.0.0.1 2 now
  scenario relaydeath relaydeath 127.0.0.1 2 now --kill-relay-after 150
  scenario ctrlflap   ctrlflap   127.0.0.1 '<=3' now --close-after-associate
  scenario down       down       127.0.0.1 0 never
  scenario refused    down       127.0.0.1 0 now --refuse
  scenario stall      stall      127.0.0.1 0 never
  scenario silent     stall      127.0.0.1 - now --slow-associate 60000
  scenario recover    recover    127.0.0.1 1 3
  scenario closereuse closereuse 127.0.0.1 2 3 --slow-associate 2500
  scenario dll
}

wanted=("$@")
known=" "
scenario() { known="$known$1 "; }
all
for name in "${wanted[@]}"; do
  [[ "$known" = *" $name "* ]] || { echo "unknown scenario: $name; known:$known"; exit 1; }
done

scenario() {
  [ ${#wanted[@]} = 0 ] || [[ " ${wanted[*]} " = *" $1 "* ]] || return
  if [ "$1" = dll ]; then dll_stage; else run "$@"; fi
}
all

echo
echo "$failed failed, $skipped groups skipped"
[ "${ALLOW_SKIPS:-0}" = 1 ] && skipped=0
exit $((failed + skipped))
