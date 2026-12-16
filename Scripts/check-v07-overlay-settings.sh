#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT

sources=()
for source in "$root"/Sources/Dockside/*.swift; do
    case "$source" in
        */BubblePanel.swift|*/SystemStatsView.swift|*/main.swift) continue ;;
    esac
    sources+=("$source")
done
cat "$root/Sources/Dockside/BubblePanel.swift" "$root/Sources/Dockside/SystemStatsView.swift" \
    "$root/Scripts/check-v07-overlay-settings.swift" > "$temp/Check.swift"
swiftc -module-cache-path "$temp/modules" -parse-as-library "$temp/Check.swift" "${sources[@]}" -o "$temp/check"
cp -R "$root/Sources/Dockside/AccountIcons" "$temp/"
"$temp/check"
