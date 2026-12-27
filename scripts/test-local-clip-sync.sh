#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
swiftc -swift-version 5 Shared/ClipboardCore.swift KeyboardExtension/HistoryStore.swift Shared/LocalClipSync.swift Shared/SpeechShortcuts.swift Tests/LocalClipSyncWireTests.swift -framework Security -framework Network -lsqlite3 -o "$TMP_DIR/sync-wire"
"$TMP_DIR/sync-wire"
if [[ "${1:-}" == "--loopback" ]]; then
  swiftc -swift-version 5 Shared/ClipboardCore.swift KeyboardExtension/HistoryStore.swift Shared/LocalClipSync.swift Shared/SpeechShortcuts.swift ClipboardHistoryApp/FloatingCaptureSession.swift Tests/LocalClipSyncLoopbackSmoke.swift -framework Security -framework Network -lsqlite3 -o "$TMP_DIR/sync-loopback"
  "$TMP_DIR/sync-loopback"
fi
