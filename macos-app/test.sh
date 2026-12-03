#!/bin/bash
set -euo pipefail

cd -- "$(dirname -- "$0")"
staging_dir=$(mktemp -d /tmp/bitwig-insert-command-test.XXXXXX)
trap 'rm -rf -- "$staging_dir"' EXIT
/usr/bin/xcrun swiftc -warnings-as-errors -target arm64-apple-macos14.0 \
    -module-cache-path "$staging_dir/ModuleCache" \
    Sources/ActivityLog.swift Sources/Commands.swift Sources/LauncherLayout.swift Sources/Library.swift \
    Tests/InsertCommandTest.swift -o "$staging_dir/InsertCommandTest"
"$staging_dir/InsertCommandTest"
