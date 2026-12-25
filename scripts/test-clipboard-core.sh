#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
swiftc -swift-version 5 Shared/ClipboardCore.swift KeyboardExtension/HistoryStore.swift Shared/EmojiCatalog.swift Tests/ClipboardRegressionTests.swift -o "$TMP_DIR/clipboard-tests"
"$TMP_DIR/clipboard-tests"
swiftc -O Shared/WordSuggestions.swift Tests/WordSuggestionsTests.swift -o "$TMP_DIR/word-tests"
"$TMP_DIR/word-tests"
swiftc -O Shared/WordDictionaryTransfer.swift Tests/WordDictionaryTests.swift -o "$TMP_DIR/dictionary-tests"
"$TMP_DIR/dictionary-tests"
swiftc -O Shared/KeyboardTypingRules.swift Tests/KeyboardTypingTests.swift -o "$TMP_DIR/typing-tests"
"$TMP_DIR/typing-tests"
swiftc -O Shared/LearnedWords.swift Tests/LearnedWordsTests.swift -o "$TMP_DIR/learn-tests"
"$TMP_DIR/learn-tests"
swiftc -O Shared/VoiceText.swift Tests/VoiceTextTests.swift -o "$TMP_DIR/voice-text-tests"
"$TMP_DIR/voice-text-tests"
