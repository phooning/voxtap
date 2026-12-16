#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
scenario=${1:-quiet}
seconds=${2:-60}
case "$scenario" in quiet|compile|cpu|memory|copy|overlap) ;; *) echo 'Use quiet, compile, cpu, memory, copy or overlap.' >&2; exit 2 ;; esac
if [[ ! $seconds =~ ^[0-9]+$ ]] || ((seconds < 10 || seconds > 300)); then
    echo 'Use a duration of 10–300 seconds per contention run.' >&2
    exit 2
fi
workspace=$(mktemp -d "${TMPDIR:-/tmp}/voxtap-contention.XXXXXX")
echo "ARTIFACTS=$workspace"
worker=
cleanup() {
    if [[ -n $worker ]]; then
        kill "$worker" 2>/dev/null || true
        wait "$worker" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
if [[ ${VOXTAP_TOOLS_READY:-0} != 1 ]]; then
    export VOXTAP_TOOL_BUILD="$workspace/tools"
    Tools/live-soak.sh 60 build
    export VOXTAP_TOOLS_READY=1
fi
/usr/bin/memory_pressure -Q > "$workspace/pressure-before.txt"
if [[ $scenario == copy ]]; then
    /bin/dd if=/dev/urandom of="$workspace/input" bs=1m count=64 2> "$workspace/prepare-copy.log"
fi
if [[ $scenario == compile ]]; then
    xcrun --find clang > "$workspace/compiler-path"
fi
if [[ $scenario == compile || $scenario == cpu || $scenario == memory || $scenario == copy ]]; then
    /usr/bin/nice -n 10 /usr/bin/python3 - "$scenario" "$seconds" "$workspace" "$PWD" <<'PY' &
import hashlib
import pathlib
import shutil
import subprocess
import sys
import time

scenario, seconds, workspace, repo = sys.argv[1:]
workspace, repo = pathlib.Path(workspace), pathlib.Path(repo)
deadline = time.monotonic() + int(seconds) + 12
if scenario == "memory":
    data = bytearray(128 * 1024 * 1024)
    for offset in range(0, len(data), 4096):
        data[offset] = (offset // 4096) % 251
    while time.monotonic() < deadline:
        for offset in range(0, len(data), 4096):
            data[offset] ^= 1
        time.sleep(0.4)
elif scenario == "cpu":
    block = bytes(512 * 1024)
    while time.monotonic() < deadline:
        active_until = time.monotonic() + 0.06
        while time.monotonic() < active_until:
            hashlib.sha256(block).digest()
        time.sleep(0.04)
elif scenario == "copy":
    while time.monotonic() < deadline:
        with (workspace / "input").open("rb") as source, (workspace / "copy").open("wb") as destination:
            shutil.copyfileobj(source, destination, 1024 * 1024)
            destination.flush()
        time.sleep(0.6)
elif scenario == "compile":
    clang = (workspace / "compiler-path").read_text().strip()
    while time.monotonic() < deadline:
        subprocess.run([clang, "-O2", "-c", str(repo / "voxtap/Capture/VTCapture.c"),
                        "-o", str(workspace / "load.o")], check=True, timeout=5)
        time.sleep(0.2)
PY
    worker=$!
fi
mode=active
if [[ $scenario == overlap ]]; then mode=overlap; fi
status=0
Tools/live-soak.sh "$seconds" "$mode" "$workspace/recording" || status=$?
/usr/bin/memory_pressure -Q > "$workspace/pressure-after.txt"
if [[ -n $worker ]] && ! kill -0 "$worker" 2>/dev/null; then
    wait "$worker" || { echo 'Contention worker failed.' >&2; status=1; }
    worker=
fi
exit "$status"
