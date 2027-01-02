#!/usr/bin/env bash
# Native plugin protocol integration test against a real DSH (docs/design/native-plugins-protocol.md):
# boots `dsh web` from <dsh-prefix> with a throwaway HOME/DSH_HOME, runtime/bridge/dsh-go-bridge and
# the test plugins in runtime/tests/fixtures (loaded by path), runs runtime/tests/native-bridge.mjs;
# boots with the v1.2 fixture (fixtures/native-voice) for runtime/tests/native-capabilities-live.mjs;
# then boots again without the fixtures and checks that nothing changes when no plugin declares
# dshGo. Never touches ~/.dsh.
#
#   runtime/tests/run-native-tests.sh <dsh-prefix> [--port N]
#
# <dsh-prefix> is an `npm --prefix` tree such as runtime/.work/x86_64/dsh-prefix.
set -euo pipefail
HERE="$(CDPATH= cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNTIME="$(dirname "$HERE")"
PREFIX="$(CDPATH= cd "${1:?usage: run-native-tests.sh <dsh-prefix> [--port N]}" && pwd)"; shift
PORT=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --port) PORT="$2"; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
NODE_VERSION="${NODE_VERSION:-$(sed -nE 's/^NODE_VERSION="\$\{NODE_VERSION:-(.+)\}"$/\1/p' "$RUNTIME/build-runtime.sh")}"
NODE="$RUNTIME/.cache/host-node/node-v$NODE_VERSION-linux-x64/bin/node"
[[ -x "$NODE" ]] || NODE="$(command -v node)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/dsh-native-test.XXXXXX")"
DSH_PID=""
stop_dsh() {
  if [[ -n "$DSH_PID" ]]; then kill -TERM "$DSH_PID" 2>/dev/null || true; wait "$DSH_PID" 2>/dev/null || true; DSH_PID=""; fi
}
cleanup() { stop_dsh; rm -rf "$TMP"; }
trap cleanup EXIT

# The bridge with shortened timers (heartbeat 1 s, idle 4 s, feed linger 1.5 s); protocol limits unchanged.
cat > "$TMP/bridge.patch.yml" <<YML
- insert:
    - id: dsh-go-bridge
      name: $RUNTIME/bridge/dsh-go-bridge/lib/index.js
      config:
        native:
          heartbeatSeconds: 1
          idleTimeoutSeconds: 4
          feedLingerMs: 1500
YML
cat > "$TMP/fixtures.patch.yml" <<YML
- insert:
    - id: fx-usage
      name: $HERE/fixtures/native-usage/index.js
    - id: fx-quick
      name: $HERE/fixtures/native-quick/index.js
    - id: fx-static
      name: $HERE/fixtures/native-static/index.js
YML
cat > "$TMP/voice.patch.yml" <<YML
- insert:
    - id: fx-voice
      name: $HERE/fixtures/native-voice/index.js
YML

run_case() { # run_case <label> <port> <script> <extra_arg_or_empty> <patch files...>
  local label="$1" port="$2" script="$3" extra="$4"; shift 4
  local -a patches=()
  for p in "$@"; do patches+=(--patch "$p"); done
  local home="$TMP/home-$label" log="$TMP/dsh-web-$label.log" pid="" token="" rc=0
  mkdir -p "$home/.dsh"
  : > "$log"
  stop_local() {
    if [[ -n "$pid" ]]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=""; fi
  }
  env -i PATH="$(dirname "$NODE"):/usr/bin:/bin" HOME="$home" DSH_HOME="$home/.dsh" LANG=C.UTF-8 \
    DEEPSEEK_API_KEY=sk-dsh-app-native-test-not-a-real-key UV_USE_IO_URING=0 \
    "$NODE" "$PREFIX/node_modules/@deepseek-ai/dsh/lib/bin.js" web "${patches[@]}" \
    --host 127.0.0.1 --port "$port" --no-open > "$log" 2>&1 &
  pid=$!
  DSH_PID="$pid"
  for _ in $(seq 1 240); do
    token="$(sed -n 's#^dsh web: http://127\.0\.0\.1:[0-9]*/?token=\([A-Za-z0-9_-]*\).*#\1#p' "$log" | head -1)"
    [[ -n "$token" ]] && break
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.5
  done
  if [[ -z "$token" ]]; then
    echo "dsh web ($label) did not start:" >&2
    tail -40 "$log" >&2
    stop_local
    DSH_PID=""
    return 1
  fi
  # Port 0 lets dsh web pick one; probed beforehand, it could be taken before dsh web binds it.
  port="$(sed -n 's#^dsh web: http://127\.0\.0\.1:\([0-9]*\)/.*#\1#p' "$log" | head -1)"
  if [[ -n "$extra" ]]; then
    "$NODE" "$script" "http://127.0.0.1:$port" "$token" "$extra" || rc=$?
  else
    "$NODE" "$script" "http://127.0.0.1:$port" "$token" || rc=$?
  fi
  if [[ "$label" != empty ]] && grep -qE 'TypeError|ReferenceError|SyntaxError|unhandled' "$log"; then
    echo "unexpected errors in dsh web log ($label):" >&2
    grep -nE 'TypeError|ReferenceError|SyntaxError|unhandled' "$log" | head -20 >&2
    rc=1
  fi
  if [[ "$label" == fixtures && -n "${NATIVE_TEST_LOG:-}" ]]; then
    cp "$log" "$NATIVE_TEST_LOG" 2>/dev/null || true
  fi
  stop_local
  DSH_PID=""
  return "$rc"
}

rc=0
if [[ -n "$PORT" ]]; then
  run_case fixtures "$PORT" "$HERE/native-bridge.mjs" "" "$TMP/bridge.patch.yml" "$TMP/fixtures.patch.yml" || rc=$?
  run_case voice "$PORT" "$HERE/native-capabilities-live.mjs" "" "$TMP/bridge.patch.yml" "$TMP/voice.patch.yml" || rc=$?
  run_case empty "$PORT" "$HERE/native-bridge.mjs" "--empty" "$TMP/bridge.patch.yml" || rc=$?
else
  # Each case has its own DSH_HOME and ephemeral port, so all three boots overlap.
  (run_case fixtures 0 "$HERE/native-bridge.mjs" "" "$TMP/bridge.patch.yml" "$TMP/fixtures.patch.yml") >"$TMP/out-fixtures.log" 2>&1 & pid1=$!
  (run_case voice 0 "$HERE/native-capabilities-live.mjs" "" "$TMP/bridge.patch.yml" "$TMP/voice.patch.yml") >"$TMP/out-voice.log" 2>&1 & pid2=$!
  (run_case empty 0 "$HERE/native-bridge.mjs" "--empty" "$TMP/bridge.patch.yml") >"$TMP/out-empty.log" 2>&1 & pid3=$!
  wait "$pid1" || rc=$?; cat "$TMP/out-fixtures.log"
  wait "$pid2" || rc=$?; cat "$TMP/out-voice.log"
  wait "$pid3" || rc=$?; cat "$TMP/out-empty.log"
fi
exit $rc
