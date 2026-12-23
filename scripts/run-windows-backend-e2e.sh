#!/bin/bash
# End-to-end suite for the Windows Rust backend (windows/src-tauri/src/e2e.rs)
# against two local fake S3 servers. Runs on macOS, Linux and Git Bash.
# Extra arguments go to the test binary, e.g. a test name filter.
set -uo pipefail
cd "$(dirname "$0")/.."

PYTHON=${PYTHON:-python3}
command -v "$PYTHON" >/dev/null 2>&1 || PYTHON=python
LOGDIR=$(mktemp -d "${TMPDIR:-/tmp}/bm-win-e2e.XXXXXX")
LOG1="$LOGDIR/server-1.log"
LOG2="$LOGDIR/server-2.log"
TESTLOG="$LOGDIR/cargo-test.log"

# A short part delay turns on the fake's large-cancel/ timing (part 1 fast,
# later parts held for seconds), which the cancel and pause tests rely on.
export FAKE_MULTIPART_DELAY=0.01
PYTHONUNBUFFERED=1 "$PYTHON" scripts/fake_s3.py 0 >"$LOG1" 2>&1 &
SERVER1=$!
PYTHONUNBUFFERED=1 "$PYTHON" scripts/fake_s3.py 0 >"$LOG2" 2>&1 &
SERVER2=$!
stop_servers() {
  kill "$SERVER1" "$SERVER2" 2>/dev/null || true
  wait "$SERVER1" "$SERVER2" 2>/dev/null || true
  rm -rf "$LOGDIR"
}
trap stop_servers EXIT

PORT1=""
PORT2=""
for _ in $(seq 1 300); do
  PORT1=$(grep -o 'LISTENING [0-9]*' "$LOG1" 2>/dev/null | awk '{print $2}' | tail -1 || true)
  PORT2=$(grep -o 'LISTENING [0-9]*' "$LOG2" 2>/dev/null | awk '{print $2}' | tail -1 || true)
  [ -n "$PORT1" ] && [ -n "$PORT2" ] && break
  sleep 0.1
done
if [ -z "$PORT1" ] || [ -z "$PORT2" ]; then
  echo "Fake S3 servers did not start."
  cat "$LOG1" "$LOG2"
  exit 1
fi

export BM_E2E_ENDPOINT="http://127.0.0.1:$PORT1"
export BM_E2E_ENDPOINT2="http://127.0.0.1:$PORT2"
export NO_PROXY=127.0.0.1,localhost
export no_proxy=127.0.0.1,localhost
echo "Fake S3 servers on ports $PORT1 and $PORT2"

START=$(date +%s)
cargo test --manifest-path windows/src-tauri/Cargo.toml --lib e2e:: -- --ignored --test-threads=1 "$@" 2>&1 | tee "$TESTLOG"
STATUS=${PIPESTATUS[0]}
ELAPSED=$(( $(date +%s) - START ))
for SERVER in "$SERVER1" "$SERVER2"; do
  if ! kill -0 "$SERVER" 2>/dev/null; then
    wait "$SERVER" 2>/dev/null
    echo "Fake S3 server (pid $SERVER) stopped during the tests, exit status $?."
    STATUS=1
  fi
done

echo
echo "=== Windows backend E2E summary ==="
grep -E '^test e2e::.* \.\.\. ' "$TESTLOG" | sed -E 's/^test e2e::/  /'
grep -E '^test result:' "$TESTLOG" | grep -v ' 0 passed; 0 failed' || true
echo "  exit status $STATUS after ${ELAPSED}s"
if [ "$STATUS" -ne 0 ]; then
  echo "--- fake S3 server 1 log ---"
  cat "$LOG1"
  echo "--- fake S3 server 2 log ---"
  cat "$LOG2"
fi
exit "$STATUS"
