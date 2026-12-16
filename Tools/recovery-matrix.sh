#!/bin/bash
# Kills a process at every delivery and replacement boundary, then recovers in a fresh process.
# Usage: Tools/recovery-matrix.sh <disposable folder>. Originals go to that volume's Trash, so use a scratch disk image.
set -euo pipefail
[[ $# == 1 && -d $1 ]] || { echo "Usage: $0 <existing disposable folder>" >&2; exit 2; }
root=$(cd "$1" && pwd -P)
cd "$(dirname "$0")/.."
build_dir=${VOXTAP_TOOL_BUILD:-$(mktemp -d "${TMPDIR:-/tmp}/voxtap-recovery.XXXXXX")}
mkdir -p "$build_dir"
sources=()
while IFS= read -r file; do sources+=("$file"); done < <(find voxtap -name '*.swift' ! -name MyApp.swift | sort)
xcrun clang -O2 -arch arm64 -mmacosx-version-min=14.2 -c voxtap/Capture/VTCapture.c -o "$build_dir/VTCapture.o"
xcrun swiftc -O -swift-version 6 -target arm64-apple-macosx14.2 -module-cache-path "$build_dir/cache" -parse-as-library \
    -import-objc-header voxtap/Capture/VTCapture.h "${sources[@]}" Tools/RecoveryMatrix.swift "$build_dir/VTCapture.o" \
    -o "$build_dir/voxtap-recovery"
tool=$build_dir/voxtap-recovery
run=$(mktemp -d "$root/matrix.XXXXXX")
failures=0 total=0
attempt() { # kind stage option
    local directory="$run/$1-$2-$3" status=0
    printf '%-8s %-16s %-8s' "$1" "$2" "$3"
    total=$((total + 1))
    "$tool" prepare "$directory"
    { "$tool" "$1" "$directory" "$2" "$3"; } 2>/dev/null || status=$?
    if [[ $2 == none && $status != 0 || $2 != none && $status != 137 ]]; then
        echo "  FAIL exit status $status"; failures=$((failures + 1)); return
    fi
    "$tool" check "$directory" "$1" "$2" "$3" || failures=$((failures + 1))
}
for option in keep delete; do
    for stage in queued converting verified journaled published committed originalTrashed cleanupRecorded none; do
        [[ $option == keep && $stage == originalTrashed ]] || attempt deliver "$stage" "$option"
    done
done
for option in same other; do
    for stage in converting journaled displaced published metadataSaved originalsMoved none; do
        [[ $option == other && $stage == displaced ]] || attempt replace "$stage" "$option"
    done
done
echo "$((total - failures)) of $total recovered correctly"
[[ $failures == 0 ]]
