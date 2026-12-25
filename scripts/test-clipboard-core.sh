#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
swiftc -swift-version 5 Shared/ClipboardCore.swift KeyboardExtension/HistoryStore.swift Shared/EmojiCatalog.swift Tests/ClipboardRegressionTests.swift -o "$TMP_DIR/clipboard-tests"
"$TMP_DIR/clipboard-tests"
