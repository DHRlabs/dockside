#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT

swiftc -module-cache-path "$temp/modules" -parse-as-library \
    "$root/Sources/Dockside/SystemStats.swift" "$root/Sources/Dockside/Subprocess.swift" \
    "$root/Scripts/check-system-stats.swift" -o "$temp/check"
"$temp/check" "$@"
