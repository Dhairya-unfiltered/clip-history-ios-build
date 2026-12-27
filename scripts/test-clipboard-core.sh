#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT
swiftc -swift-version 5 Shared/ClipboardCore.swift KeyboardExtension/HistoryStore.swift Shared/EmojiCatalog.swift Tests/ClipboardRegressionTests.swift -lsqlite3 -o "$TMP_DIR/clipboard-tests"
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
swiftc -O Shared/KeyboardInteractionRules.swift Shared/KeyboardTypingRules.swift Tests/KeyboardInteractionTests.swift -o "$TMP_DIR/interaction-tests"
"$TMP_DIR/interaction-tests"
swiftc Shared/ClipboardCore.swift KeyboardExtension/HistoryStore.swift ClipboardHistoryApp/FloatingCaptureSession.swift Tests/FloatingCaptureTests.swift -lsqlite3 -o "$TMP_DIR/floating-tests"
"$TMP_DIR/floating-tests"

# Wire cryptography and bounded payload checks. Physical iPhone/PiP proof is separate.
bash scripts/test-local-clip-sync.sh --loopback

# Dictation shortcuts, literal escape, exact replacements, and encrypted transfer.
swiftc Shared/SpeechShortcuts.swift Shared/SpeechShortcutSync.swift Tests/SpeechShortcutTests.swift -o "$TMP_DIR/speech-shortcuts-tests"
"$TMP_DIR/speech-shortcuts-tests"
