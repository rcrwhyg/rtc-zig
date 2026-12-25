#!/usr/bin/env sh
# Live HelloRTC interop, both directions.
#
#   tools/interop/run_live.sh [base-port]
#
# Scenario 1: upstream C++ client -> Zig server  (hello_live)
# Scenario 2: upstream C++ server -> Zig client  (hello_server)
# Scenario 3: malformed/concurrent traffic -> Zig server  (hello_stress)
#
# Requires a Windows host and manually built harness binaries. The public
# repository does not vendor the external reference sources or expose an
# interop build target.
set -eu

HOST=127.0.0.1
BASE_PORT=${1:-9100}
PORT_A=$BASE_PORT
PORT_B=$((BASE_PORT + 1))
PORT_C=$((BASE_PORT + 2))

if [ "$(uname -s)" = "MINGW64_NT" ] || [ "$(uname -s)" = "MSYS_NT" ] || [ -n "${MSYSTEM:-}" ]; then
    EXE=.exe
else
    EXE=
fi

BIN=zig-out/bin
TMP=${TMPDIR:-/tmp}

for binary in hello_live hello_server hello_stress; do
    if [ ! -x "$BIN/$binary$EXE" ]; then
        echo "missing $BIN/$binary$EXE; build the harnesses manually against ../rtcbook"
        exit 1
    fi
done

echo "== scenario 1: C++ client -> Zig server (port $PORT_A) =="
"$BIN/rtc-zig$EXE" run ch01/03_hello_rtc_server --host "$HOST" --port "$PORT_A" --seconds 4 \
    > "$TMP/rtc-zig-server.log" 2>&1 &
SERVER_PID=$!
sleep 1

set +e
"$BIN/hello_live$EXE" "$HOST" "$PORT_A"
STATUS_A=$?
wait "$SERVER_PID" 2>/dev/null
set -e

if [ "$STATUS_A" -ne 0 ]; then
    echo "scenario 1 failed (exit $STATUS_A)"
    cat "$TMP/rtc-zig-server.log"
    exit 1
fi

echo "== scenario 2: C++ server -> Zig client (port $PORT_B) =="
"$BIN/hello_server$EXE" "$PORT_B" 6 > "$TMP/rtc-cpp-server.log" 2>&1 &
SERVER_PID=$!
sleep 1

set +e
"$BIN/rtc-zig$EXE" run ch01/04_hello_rtc_client --host "$HOST" --port "$PORT_B" \
    --name zig-a --to 1 --message hi
STATUS_B=$?
wait "$SERVER_PID" 2>/dev/null
set -e

if [ "$STATUS_B" -ne 0 ]; then
    echo "scenario 2 failed (exit $STATUS_B)"
    cat "$TMP/rtc-cpp-server.log"
    exit 1
fi

echo "both directions passed"

echo "== scenario 3: robustness against the Zig server (port $PORT_C) =="
"$BIN/rtc-zig$EXE" run ch01/03_hello_rtc_server --host "$HOST" --port "$PORT_C" --seconds 8 \
    > "$TMP/rtc-zig-stress.log" 2>&1 &
SERVER_PID=$!
sleep 1

set +e
"$BIN/hello_stress$EXE" "$HOST" "$PORT_C"
STATUS_C=$?
wait "$SERVER_PID" 2>/dev/null
set -e

if [ "$STATUS_C" -ne 0 ]; then
    echo "scenario 3 failed (exit $STATUS_C)"
    cat "$TMP/rtc-zig-stress.log"
    exit 1
fi

echo "all scenarios passed"
