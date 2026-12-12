#!/bin/bash
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
temp_dir="$(mktemp -d)"
trap 'rm -rf "$temp_dir"' EXIT

# Keep the private layout and poll timer available to the check, as in check-compact-layout.sh.
cat "$repo_root/Sources/Dockside/Usage.swift" \
    "$repo_root/Sources/Dockside/BubblePanel.swift" \
    "$repo_root/Scripts/check-spark-cell.swift" > "$temp_dir/SparkCellCheck.swift"

source_files=()
for source in "$repo_root"/Sources/Dockside/*.swift; do
    case "$source" in
        */Usage.swift|*/BubblePanel.swift|*/main.swift) continue ;;
    esac
    source_files+=("$source")
done

swiftc -module-cache-path "$temp_dir/modules" -parse-as-library \
    "$temp_dir/SparkCellCheck.swift" "${source_files[@]}" -o "$temp_dir/check"
cp -R "$repo_root/Sources/Dockside/AccountIcons" "$temp_dir/"
"$temp_dir/check" "${DOCKSIDE_SPARK_RENDER_DIR:-/tmp/ladder-glance/dockside-shots}"
