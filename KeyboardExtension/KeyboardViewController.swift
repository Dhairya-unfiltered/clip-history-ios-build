import UIKit
import UniformTypeIdentifiers

private final class ClickInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

/// Keep the visual key gap, but accept touches in the adjoining half-gap.
/// No giant overlapping hit regions or autocorrection of typed letters.
private class TouchKeyButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard isEnabled, !isHidden else { return false }
        return bounds.insetBy(dx: -1.5, dy: -1.5).contains(point)
    }
}

/// Track the actual finger, not a UILongPressGestureRecognizer that cancels
/// UIButton's touch-up on stationary holds. Accessibility activation is a tap.
private final class SpaceKeyButton: TouchKeyButton {
    private var tracker = SpaceHoldTracker()
    private weak var activeTouch: UITouch?
    var onStart: (() -> Void)?
    var onCursor: ((Int) -> Void)?
    var onFinish: (() -> Void)?
    var onSpace: (() -> Void)?
    var isTrackingFinger: Bool { activeTouch != nil }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard activeTouch == nil, let touch = touches.first, isEnabled else { return }
        activeTouch = touch
        tracker.begin(time: touch.timestamp, x: Double(touch.location(in: self).x))
        onStart?()
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = activeTouch, touches.contains(touch) else { return }
        let steps = tracker.move(time: touch.timestamp, x: Double(touch.location(in: self).x))
        if steps != 0 { onCursor?(steps) }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = activeTouch, touches.contains(touch) else { return }
        let point = touch.location(in: self)
        let result = tracker.finish(time: touch.timestamp, x: Double(point.x), inside: self.point(inside: point, with: event))
        activeTouch = nil
        if result.offset != 0 { onCursor?(result.offset) }
        onFinish?()
        if result.insertSpace { onSpace?() }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { cancelInput() }
    func cancelInput() {
        guard activeTouch != nil else { return }
        activeTouch = nil
        tracker.cancel()
        onFinish?()
    }
    override func accessibilityActivate() -> Bool {
        guard isEnabled else { return false }
        onStart?(); onFinish?(); onSpace?()
        return true
    }
}

final class KeyboardViewController: UIInputViewController {
    private enum Panel { case keys, history, emoji, voice, wordSettings, localSyncSetup }
    private lazy var store = HistoryStore.shared // never open the database during controller construction
    private let toolbar = UIStackView()
    private let bodyStack = UIStackView()
    private let table = UITableView(frame: .zero, style: .plain)
    private let empty = UILabel()
    private let historyPageBar = UIStackView()
    private let historyNewer = UIButton(type: .system)
    private let historyOlder = UIButton(type: .system)
    private let historyNewest = UIButton(type: .system)
    private let historyStatus = UILabel()
    private let historyRecoveryButton = UIButton(type: .system)
    private var recoveryArmed = false
    private var documentRevision = 0
    private var historyRefreshInFlight = false
    private var historyPagingInFlight = false
    private let localSyncClient = LocalClipSyncClient()
    private var localSyncPair: Data?
    private var localSyncPulling = false
    private var localSyncNext: TimeInterval = 0
    private var shortcutSyncNext: TimeInterval = 0
    private var localSyncPullToken = UUID()
    private var localSyncSavingPair = false
    private weak var localSyncSetupStatus: UILabel?
    private var historyTapInFlight = false
    private var historyTapToken = UUID()
    private let clipboardButton = UIButton(type: .system)
    private let voiceButton = UIButton(type: .system)
    private var sarvamKeyEditing = false
    private var sarvamKeyDraft = ""
    private var sarvamKeyPage = 0
    private weak var sarvamKeyMask: UILabel?
    private var sarvamSavingKey = false
    private var voiceSession: KeyboardVoiceSession?
    private var voiceState: KeyboardVoiceSession.State = .idle
    private var voiceToken = UUID()
    private weak var voiceCaptureView: UIView?
    private weak var voiceStatus: UILabel?
    private weak var voiceControl: UIButton?
    private weak var voiceChangeKey: UIButton?
    private weak var voiceSpinner: UIActivityIndicatorView?
    private var pendingVoice: String?
    private var pendingVoiceReason: String?
    private weak var voiceReviewScroll: UIScrollView?
    private weak var voiceReviewLabel: UILabel?
    private struct VoiceDestination: Equatable {
        let document: UUID
        let before: String?
        let after: String?
        let selection: String?
        let hasText: Bool
        var contextIsKnown: Bool { before != nil || after != nil || !hasText }
    }
    private var voiceDestination: VoiceDestination?
    private let suggestionBar = UIStackView()
    private let wordSettingsButton = UIButton(type: .custom)
    private var clearLearningArmed = false
    private var wordTracker = LearnedWordTracker()
    private lazy var learnedWords = LearnedWordsStore.shared
    private lazy var legacyDictionaryWords = WordDictionaryStore.load()
    private lazy var suggestionEngine = WordSuggestionEngine(additionalWords: learnedWords.rankedWords + legacyDictionaryWords)
    private var suggestionButtons: [UIButton] = []
    private struct SuggestionBinding {
        let word: WordSuggestion
        let document: UUID
    }
    private var suggestionBindings: [SuggestionBinding] = []
    private var pressedSuggestion: (index: Int, binding: SuggestionBinding)?
    private var keyboardHeight: NSLayoutConstraint?
    private let editButton = UIButton(type: .system)
    private let pasteButton = UIButton(type: .system)
    private var panel: Panel = .keys
    private var selecting = false
    private var selected = Set<UUID>()
    private var shift = false
    private var capsLock = false
    private var lastShiftTap = Date.distantPast
    private var symbols = false
    private var moreSymbols = false
    private var timer: Timer?
    private var deleteTimer: Timer?
    private let clipboard = UIKitClipboardPort()
    private var presentation = HistoryPresentation()
    private var pendingRowTap: HistoryItem?
    private var letterKeys: [(UIButton, Character)] = []
    private weak var shiftKeyButton: UIButton?
    private var notice: UILabel?
    private var noticeWork: DispatchWorkItem?
    private lazy var engine = ClipboardEngine(
        store: store,
        // Pasteboard changeCount is a process-local checkpoint, not a reboot-stable ID.
        handledCount: nil,
        onAliases: { [weak self] aliases in
            self?.emojiAliases.replace(aliases)
            if self?.panel == .emoji { self?.refreshEmojiResults() }
        })
    private weak var activeSpaceButton: SpaceKeyButton?
    private var keyboardVisible = false
    private var lastKeyInteraction = ProcessInfo.processInfo.systemUptime
    private var repeatingDelete = false
    private var toolbarRefreshQueued = false
    private var lastPasteboardCount: Int?
    private var lastPasteboardAccess = false
    private var editGlyph: String?
    private var displayedShiftGlyph: String?
    private lazy var shiftGlyphs = ["shift": UIImage(systemName:"shift"), "shift.fill": UIImage(systemName:"shift.fill"), "capslock.fill": UIImage(systemName:"capslock.fill")]
    private struct CachedKeyLayout {
        let view: UIStackView
        let letters: [(UIButton, Character)]
        let shift: UIButton
        let space: SpaceKeyButton?
        let needsGlobe: Bool
    }
    private var keyLayouts: [Int: CachedKeyLayout] = [:]
    private var copyButton: UIButton?
    private var emojiCatalog: EmojiCatalog?
    private var emojiCatalogLoading = false
    private lazy var emojiAliases = EmojiAliases.shared
    private var emojiPageOffset = 0
    private let emojiPageSize = 150
    private var emojiSearchGeneration = 0
    private let emojiSearchQueue = DispatchQueue(label: "cliphistory.emoji-search", qos: .userInitiated)
    private weak var emojiPageLabel: UILabel?
    private weak var emojiPageBack: UIButton?
    private weak var emojiPageNext: UIButton?
    private var emojiQuery = ""
    private var emojiSearching = false
    private var emojiResults: [EmojiEntry] = []
    private var emojiCollection: UICollectionView?
    private var emojiSearchButton: UIButton?
    private weak var emojiClearButton: UIButton?
    private var preview: UILabel?
    private let feedback = UISelectionFeedbackGenerator()
    private var suggestionRefreshQueued = false

    override func loadView() {
        view = ClickInputView(frame: .zero, inputViewStyle: .keyboard)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        hasDictationKey = true  // Our top-bar microphone replaces the system dictation button.
        view.backgroundColor = .secondarySystemBackground
        let height = view.heightAnchor.constraint(equalToConstant: traitCollection.verticalSizeClass == .compact ? 214 : 282)
        height.priority = UILayoutPriority(999)
        height.isActive = true
        keyboardHeight = height

        toolbar.axis = .horizontal
        toolbar.alignment = .center
        toolbar.spacing = 4
        bodyStack.axis = .vertical
        bodyStack.spacing = 3
        bodyStack.distribution = .fill
        suggestionBar.axis = .horizontal
        suggestionBar.alignment = .fill
        suggestionBar.distribution = .fillEqually
        suggestionBar.spacing = 4
        let suggestionHeight = suggestionBar.heightAnchor.constraint(equalToConstant: 30)
        suggestionHeight.priority = UILayoutPriority(999)
        suggestionHeight.isActive = true
        for index in 0..<3 {
            let button = UIButton(type: .custom)
            button.setTitleColor(.label, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium)
            button.titleLabel?.adjustsFontSizeToFitWidth = true
            button.titleLabel?.minimumScaleFactor = 0.65
            button.titleLabel?.numberOfLines = 1
            button.titleLabel?.lineBreakMode = .byTruncatingTail
            button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            button.setContentHuggingPriority(.defaultLow, for: .horizontal)
            button.backgroundColor = .tertiarySystemFill
            button.layer.cornerRadius = 7
            button.accessibilityHint = "Complete this word"
            button.addAction(UIAction { [weak self] _ in
                guard let self = self, self.suggestionBindings.indices.contains(index) else { return }
                self.pressedSuggestion = (index, self.suggestionBindings[index])
            }, for: .touchDown)
            button.addAction(UIAction { [weak self] _ in self?.acceptSuggestion(index) }, for: .touchUpInside)
            button.addAction(UIAction { [weak self] _ in self?.pressedSuggestion = nil }, for: [.touchCancel, .touchUpOutside])
            suggestionButtons.append(button)
            suggestionBar.addArrangedSubview(button)
        }
        wordSettingsButton.setImage(UIImage(systemName: "gearshape"), for: .normal)
        wordSettingsButton.setTitle(nil, for: .normal)
        wordSettingsButton.contentHorizontalAlignment = .right
        wordSettingsButton.contentEdgeInsets = UIEdgeInsets(top: 0, left: 0, bottom: 0, right: 12)
        wordSettingsButton.tintColor = .secondaryLabel
        wordSettingsButton.setTitleColor(.secondaryLabel, for: .normal)
        wordSettingsButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)
        wordSettingsButton.accessibilityLabel = "Manage on-device word learning"
        wordSettingsButton.isHidden = true
        wordSettingsButton.addAction(UIAction { [weak self] _ in self?.show(.wordSettings) }, for: .touchUpInside)
        suggestionBar.addArrangedSubview(wordSettingsButton)
        let suggestionSettingsHold = UILongPressGestureRecognizer(target: self, action: #selector(suggestionSettingsHeld(_:)))
        suggestionSettingsHold.minimumPressDuration = 0.55
        suggestionSettingsHold.cancelsTouchesInView = true
        suggestionBar.addGestureRecognizer(suggestionSettingsHold)
        let root = UIStackView(arrangedSubviews: [toolbar, suggestionBar, bodyStack])
        root.axis = .vertical
        root.spacing = 5
        root.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
            root.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 5),
            root.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -5),
            root.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4),
        ])
        let toolbarHeight = toolbar.heightAnchor.constraint(equalToConstant: 36)
        toolbarHeight.priority = UILayoutPriority(999)
        toolbarHeight.isActive = true

        configureTool(voiceButton, icon: "mic", title: "Voice typing") { [weak self] in self?.voiceTapped() }
        configureTool(clipboardButton, icon: "clock", title: "History") { [weak self] in
            guard let self = self else { return }
            self.show(self.panel == .history ? .keys : .history)
        }
        configureTool(editButton, icon: "checkmark.circle", title: "Select clips") { [weak self] in self?.toggleSelection() }
        let copy = UIButton(type: .system)
        copy.setTitle("Copy", for: .normal)
        copy.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium)
        copy.setTitleColor(.label, for: .normal)
        copy.setTitleColor(.tertiaryLabel, for: .disabled)
        copy.backgroundColor = .tertiarySystemFill
        copy.layer.cornerRadius = 16
        copy.accessibilityLabel = "Copy selected text"
        copy.widthAnchor.constraint(equalToConstant: 62).isActive = true
        copy.heightAnchor.constraint(equalToConstant: 32).isActive = true
        copy.addAction(UIAction { [weak self] _ in self?.copyText() }, for: .touchUpInside)
        copyButton = copy
        toolbar.addArrangedSubview(copy)
        // A standard button renders reliably in the keyboard extension on iPhone.
        // Reading the pasteboard only after this explicit tap still obeys iOS permissions.
        pasteButton.setTitle("Paste", for: .normal)
        pasteButton.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium)
        pasteButton.setTitleColor(.label, for: .normal)
        pasteButton.setTitleColor(.tertiaryLabel, for: .disabled)
        pasteButton.backgroundColor = .tertiarySystemFill
        pasteButton.layer.cornerRadius = 16
        pasteButton.accessibilityLabel = "Paste at cursor"
        pasteButton.widthAnchor.constraint(equalToConstant: 68).isActive = true
        pasteButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
        pasteButton.addAction(UIAction { [weak self] _ in self?.pasteText() }, for: .touchUpInside)
        toolbar.addArrangedSubview(pasteButton)
        let flex = UIView()
        flex.setContentHuggingPriority(UILayoutPriority(1), for: .horizontal)
        flex.setContentCompressionResistancePriority(UILayoutPriority(1), for: .horizontal)
        toolbar.addArrangedSubview(flex)
        toolbar.addArrangedSubview(editButton)
        toolbar.addArrangedSubview(voiceButton)
        toolbar.addArrangedSubview(clipboardButton)

        table.dataSource = self
        table.delegate = self
        table.register(ClipHistoryCell.self, forCellReuseIdentifier: "clip")
        table.backgroundColor = .clear
        table.rowHeight = UITableView.automaticDimension
        table.estimatedRowHeight = 54
        table.separatorInset = UIEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        empty.text = "Copy text to start your history"
        empty.font = .preferredFont(forTextStyle: .subheadline)
        empty.textColor = .secondaryLabel
        empty.textAlignment = .center
        empty.numberOfLines = 2
        table.backgroundView = empty
        configureHistoryPaging()
        show(.keys)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        keyboardVisible = true
        localSyncPair = store.usesSharedContainer ? nil : LocalClipSyncKeyStore.load()
        localSyncNext = 0
        shortcutSyncNext = 0
        lastKeyInteraction = ProcessInfo.processInfo.systemUptime
        lastPasteboardCount = nil
        applyAutoCapitalization()
        if panel == .keys { refreshLetterKeys() }
        wordTracker.reset()
        timer?.invalidate()
        let t = Timer(timeInterval: 0.7, repeats: true) { [weak self] _ in
            self?.idleMaintenance()
        }
        // Do not run during UIKit touch tracking. Ordinary keyboard appearance
        // is independent of opening/migrating history or loading emoji data.
        RunLoop.main.add(t, forMode: .default)
        timer = t
        queueToolbarRefresh()
        queueSuggestionRefresh()
        if panel == .history { refreshHistory(force: true) }
        feedback.prepare()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The app’s nonsecret setup field only opens the connection UI. The user
        // still explicitly authorizes the system paste; no text or secret is inserted.
        if keyboardVisible, hasFullAccess, !store.usesSharedContainer,
           LocalClipPairing.isConnectionContext(textDocumentProxy.documentContextBeforeInput,
               textDocumentProxy.documentContextAfterInput, textDocumentProxy.selectedText) {
            show(.localSyncSetup)
        } else {
            pullLocalSyncIfNeeded()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        keyboardVisible = false
        localSyncPullToken = UUID()
        localSyncPulling = false
        localSyncClient.stop()
        localSyncPair = nil
        timer?.invalidate(); timer = nil
        activeSpaceButton?.cancelInput()
        stopDeleting()
        hidePreview()
        emojiSearchGeneration += 1
        pendingRowTap = nil
        historyTapToken = UUID()
        historyTapInFlight = false
        pressedSuggestion = nil
        wordTracker.reset()
        learnedWords.flush()
        stopVoice()
        if panel == .voice || panel == .localSyncSetup { show(.keys) }
        noticeWork?.cancel()
        notice?.removeFromSuperview()
        notice = nil
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        keyboardHeight?.constant = traitCollection.verticalSizeClass == .compact ? 214 : 282
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        documentRevision &+= 1
        voiceContextChanged()
        queueToolbarRefresh()
        queueSuggestionRefresh()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        documentRevision &+= 1
        voiceContextChanged()
        // Don't query UIPasteboard or rebuild toolbar icons for every keystroke.
        queueSuggestionRefresh()
    }

    private func configureTool(_ button: UIButton, icon: String, title: String, action: @escaping () -> Void) {
        button.setImage(UIImage(systemName: icon), for: .normal)
        button.tintColor = .label
        button.accessibilityLabel = title
        let width = button.widthAnchor.constraint(equalToConstant: 42)
        width.priority = .defaultHigh
        width.isActive = true
        button.heightAnchor.constraint(equalToConstant: 34).isActive = true
        button.layer.cornerRadius = 8
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    }

    private func noteKeyInteraction() {
        lastKeyInteraction = ProcessInfo.processInfo.systemUptime
    }

    private var maintenanceAllowed: Bool {
        keyboardVisible && viewIfLoaded?.window != nil &&
        KeyboardIdlePolicy.mayRunMaintenance(now: ProcessInfo.processInfo.systemUptime,
           lastInput: lastKeyInteraction, repeatingDelete: repeatingDelete,
           cursorDragging: activeSpaceButton?.isTrackingFinger == true)
    }

    private func idleMaintenance() {
        guard maintenanceAllowed else { return }
        captureIfChanged()
        pullLocalSyncIfNeeded()
        if panel == .history { refreshHistory() }
        updateClipboardButtons()
    }

    private func queueToolbarRefresh() {
        guard keyboardVisible, !toolbarRefreshQueued else { return }
        toolbarRefreshQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.23) { [weak self] in
            guard let self = self else { return }
            self.toolbarRefreshQueued = false
            guard self.maintenanceAllowed else { return }
            self.updateClipboardButtons()
        }
    }

    private func updateClipboardButtons(force: Bool = false) {
        guard keyboardVisible else { return }
        let access = hasFullAccess
        let count = access ? clipboard.changeCount : 0
        copyButton?.isEnabled = ClipboardEngine.copyEnabled(access: access, selection: access ? textDocumentProxy.selectedText : nil)
        if force || lastPasteboardCount != count || lastPasteboardAccess != access {
            lastPasteboardCount = count
            lastPasteboardAccess = access
            pasteButton.isEnabled = ClipboardEngine.pasteEnabled(access: access,
                hasText: access && (clipboard.canPasteText || VoiceTransfer.hasPending))
        }
    }

    private func updateActions() {
        // Appearance is based on panel/selection, not on clipboard polling.
        clipboardButton.backgroundColor = panel == .history ? .tertiarySystemFill : .clear
        editButton.isHidden = panel != .history
        if panel == .history {
            let icon = selecting ? (selected.isEmpty ? "xmark.circle" : "trash") : "checkmark.circle"
            if editGlyph != icon { editGlyph = icon; editButton.setImage(UIImage(systemName: icon), for: .normal) }
            editButton.accessibilityLabel = selecting ? (selected.isEmpty ? "Cancel selection" : "Delete selected clips") : "Select clips"
            editButton.tintColor = selecting && !selected.isEmpty ? .systemRed : .label
        }
        queueToolbarRefresh()
    }

    private var allowsSuggestions: Bool {
        guard panel == .keys, !symbols,
              textDocumentProxy.autocorrectionType != .no,
              textDocumentProxy.isSecureTextEntry != true else { return false }
        switch textDocumentProxy.keyboardType ?? .default {
        case .default, .asciiCapable, .twitter, .webSearch: return true
        default: return false
        }
    }

    private func refreshSuggestionEngine() {
        suggestionEngine = WordSuggestionEngine(additionalWords: learnedWords.rankedWords + legacyDictionaryWords)
    }

    private func buildWordSettings() {
        clearLearningArmed = false
        let title = UILabel()
        title.text = "Smart suggestions"
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        title.textAlignment = .center
        bodyStack.addArrangedSubview(title)

        let subtitle = UILabel()
        subtitle.text = "Learns individual words as you type. Everything stays on your iPhone."
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.textColor = .secondaryLabel
        subtitle.numberOfLines = 2
        subtitle.textAlignment = .center
        bodyStack.addArrangedSubview(subtitle)

        let learnLabel = UILabel()
        learnLabel.text = "Learn frequently used words"
        learnLabel.font = .systemFont(ofSize: 15, weight: .medium)
        let toggle = UISwitch()
        toggle.isOn = learnedWords.enabled
        toggle.accessibilityLabel = "Learn frequently used words"
        toggle.addAction(UIAction { [weak self, weak toggle] _ in
            guard let self = self, let toggle = toggle else { return }
            self.learnedWords.setEnabled(toggle.isOn)
            self.wordTracker.reset()
            self.refreshSuggestionEngine()
        }, for: .valueChanged)
        let toggleRow = row([learnLabel, toggle], height: 36, equal: false)
        toggleRow.alignment = .center
        bodyStack.addArrangedSubview(toggleRow)

        let clear = UIButton(type: .custom)
        clear.setTitle("Clear learned words", for: .normal)
        clear.setTitleColor(.systemRed, for: .normal)
        clear.titleLabel?.font = .systemFont(ofSize: 14, weight: .medium)
        clear.backgroundColor = .tertiarySystemFill
        clear.layer.cornerRadius = 8
        clear.addAction(UIAction { [weak self, weak clear] _ in
            guard let self = self else { return }
            if self.clearLearningArmed {
                self.learnedWords.reset()
                self.wordTracker.reset()
                self.refreshSuggestionEngine()
                self.clearLearningArmed = false
                clear?.setTitle("Learned words cleared", for: .normal)
            } else {
                self.clearLearningArmed = true
                clear?.setTitle("Tap again to clear learned words", for: .normal)
            }
        }, for: .touchUpInside)
        clear.heightAnchor.constraint(equalToConstant: 36).isActive = true
        bodyStack.addArrangedSubview(clear)
        bodyStack.addArrangedSubview(key("ABC", special: true) { [weak self] in self?.show(.keys) })
    }

    private func queueSuggestionRefresh() {
        guard keyboardVisible, !suggestionRefreshQueued else { return }
        suggestionRefreshQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.035) { [weak self] in
            guard let self = self else { return }
            self.suggestionRefreshQueued = false
            guard self.keyboardVisible, self.viewIfLoaded?.window != nil, !self.repeatingDelete else { return }
            self.refreshSuggestions()
        }
    }

    private func refreshSuggestions() {
        // Fixed strip height. The settings entry only occupies the strip when no
        // candidate exists, so the three autocomplete slots never squeeze or shift.
        suggestionBar.isHidden = panel != .keys
        guard keyboardVisible else { return }
        guard !suggestionBar.isHidden, allowsSuggestions else {
            wordTracker.reset()
            suggestionBindings = []
            wordSettingsButton.isHidden = true
            for button in suggestionButtons {
                button.isHidden = false
                button.setTitle(nil, for: .normal); button.isEnabled = false
                button.isAccessibilityElement = false; button.backgroundColor = .clear
            }
            return
        }
        let proxy = textDocumentProxy
        let before = proxy.documentContextBeforeInput
        let after = proxy.documentContextAfterInput
        let selection = proxy.selectedText
        if learnedWords.enabled {
            wordTracker.observe(before: before, after: after, selection: selection, documentID: proxy.documentIdentifier, eligible: true)
        } else { wordTracker.reset() }
        suggestionBindings = suggestionEngine.suggestions(
            before: before, after: after, selection: selection, limit: 3)
            .map { SuggestionBinding(word: $0, document: proxy.documentIdentifier) }
        wordSettingsButton.isHidden = !suggestionBindings.isEmpty
        UIView.performWithoutAnimation {
            for (index, button) in suggestionButtons.enumerated() {
                let title = suggestionBindings.indices.contains(index) ? suggestionBindings[index].word.title : nil
                if button.title(for: .normal) != title { button.setTitle(title, for: .normal) }
                button.isHidden = suggestionBindings.isEmpty
                button.isEnabled = title != nil
                button.isAccessibilityElement = title != nil
                button.accessibilityLabel = title
                button.backgroundColor = title == nil ? .clear : .tertiarySystemFill
            }
        }
    }

    @objc private func suggestionSettingsHeld(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, panel == .keys else { return }
        pressedSuggestion = nil
        show(.wordSettings)
    }

    private func acceptSuggestion(_ index: Int) {
        let captured = pressedSuggestion
        pressedSuggestion = nil
        let binding: SuggestionBinding?
        if let captured = captured {
            binding = captured.index == index ? captured.binding : nil
        } else {
            binding = suggestionBindings.indices.contains(index) ? suggestionBindings[index] : nil
        }
        let proxy = textDocumentProxy
        let before = proxy.documentContextBeforeInput
        guard allowsSuggestions, let binding = binding,
              binding.document == proxy.documentIdentifier,
              let suffix = binding.word.insertion(before: before,
                                                  after: proxy.documentContextAfterInput,
                                                  selection: proxy.selectedText) else { refreshSuggestions(); return }
        // Insert just the missing suffix, never delete or replace the typed prefix.
        let shouldLearn = learnedWords.enabled && allowsSuggestions
        wordTracker.reset()
        type(suffix)
        if learnedWords.recordAccepted(binding.word.title, eligible: shouldLearn, before: before) { queueLearningRankingRefresh() }
        UIDevice.current.playInputClick()
        feedback.selectionChanged()
    }

    private var currentVoiceDestination: VoiceDestination {
        let proxy = textDocumentProxy
        return VoiceDestination(document: proxy.documentIdentifier, before: proxy.documentContextBeforeInput,
                                after: proxy.documentContextAfterInput, selection: proxy.selectedText, hasText: proxy.hasText)
    }

    private func voiceContextChanged() {
        guard panel == .voice, voiceSession?.busy == true, let destination = voiceDestination else { return }
        let current = currentVoiceDestination
        // Permission sheets may transiently hide host context. Cancel real document
        // switches immediately, but don't mistake temporarily unavailable context
        // for a user edit. The final insertion still requires an exact destination.
        if current.document != destination.document ||
            (current.contextIsKnown && destination.contextIsKnown && current != destination) {
            stopVoice()
            updateVoiceState(.failed("Cursor changed. Tap Record to start again."))
        }
    }

    private func voiceTapped() {
        guard hasFullAccess else { showFailure("Enable Allow Full Access to use voice typing."); return }
        guard textDocumentProxy.isSecureTextEntry != true else { showFailure("Voice typing is unavailable here."); return }
        if panel == .voice {
            if sarvamKeyEditing { return }
            if pendingVoice != nil { pendingVoice = nil; pendingVoiceReason = nil; beginVoice() }
            else { voiceControlTapped() }
            return
        }
        show(.voice)
        beginVoice()
    }

    private func buildVoice() {
        if sarvamKeyEditing { buildSarvamKeyEntry(); return }
        let automatic = UILabel()
        automatic.text = "iPhone Microphone"
        automatic.font = .systemFont(ofSize: 12, weight: .medium)
        automatic.textColor = .secondaryLabel
        automatic.textAlignment = .center
        automatic.adjustsFontSizeToFitWidth = true
        automatic.minimumScaleFactor = 0.8
        bodyStack.addArrangedSubview(automatic)
        let capture = UIView()
        capture.backgroundColor = .clear
        capture.layer.cornerRadius = 8
        capture.clipsToBounds = true
        let captureHeight = capture.heightAnchor.constraint(equalToConstant: 78)
        captureHeight.priority = .defaultHigh
        captureHeight.isActive = true
        voiceCaptureView = capture
        bodyStack.addArrangedSubview(capture)
        let scroll = UIScrollView()
        scroll.backgroundColor = .tertiarySystemFill
        scroll.layer.cornerRadius = 8
        let transcript = UILabel()
        transcript.numberOfLines = 0
        transcript.font = .systemFont(ofSize: 15)
        transcript.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(transcript)
        NSLayoutConstraint.activate([
            transcript.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 6),
            transcript.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -6),
            transcript.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            transcript.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            transcript.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -16)
        ])
        scroll.isHidden = true
        voiceReviewScroll = scroll
        voiceReviewLabel = transcript
        bodyStack.addArrangedSubview(scroll)
        let status = UILabel()
        status.numberOfLines = 3
        status.font = .systemFont(ofSize: 18, weight: .semibold)
        status.textAlignment = .center
        status.textColor = .secondaryLabel
        voiceStatus = status
        bodyStack.addArrangedSubview(status)
        let control = UIButton(type: .system)
        control.setTitle("✓", for: .normal)
        control.setTitleColor(.systemBackground, for: .normal)
        control.titleLabel?.font = .systemFont(ofSize: 28, weight: .semibold)
        control.backgroundColor = .label
        control.layer.cornerRadius = 26
        control.addAction(UIAction { [weak self] _ in self?.voiceControlTapped() }, for: .touchUpInside)
        voiceControl = control
        let abc = UIButton(type: .system)
        abc.setTitle("×", for: .normal)
        abc.setTitleColor(.label, for: .normal)
        abc.titleLabel?.font = .systemFont(ofSize: 31, weight: .medium)
        abc.backgroundColor = .systemBackground
        abc.layer.cornerRadius = 26
        abc.addAction(UIAction { [weak self] _ in self?.show(.keys) }, for: .touchUpInside)
        for button in [abc, control] { button.widthAnchor.constraint(equalToConstant: 52).isActive = true }
        abc.accessibilityLabel = "Cancel voice"
        control.accessibilityLabel = "Confirm voice"
        let top = UIStackView(arrangedSubviews: [abc, UIView(), control])
        top.axis = .horizontal
        top.heightAnchor.constraint(equalToConstant: 52).isActive = true
        bodyStack.insertArrangedSubview(top, at: 0)
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.hidesWhenStopped = true
        voiceSpinner = spinner
        bodyStack.addArrangedSubview(spinner)
        if needsInputModeSwitchKey {
            let globe = key("", icon: "globe", special: true) { [weak self] in self?.stopVoice(); self?.advanceToNextInputMode() }
            globe.widthAnchor.constraint(equalToConstant: 42).isActive = true
            bodyStack.addArrangedSubview(row([globe, UIView()], height: 28, equal: false))
        }
        let change = key("Change key", special: true) { [weak self] in self?.openSarvamKey() }
        change.isHidden = true
        voiceChangeKey = change
        bodyStack.addArrangedSubview(change)
        updateVoiceState(.idle)
    }

    private func voiceControlTapped() {
        if let text = pendingVoice, !text.isEmpty {
            pendingVoice = nil
            show(.keys)
            type(text)
            return
        }
        switch voiceState {
        case .recording: voiceSession?.stop()
        case .starting, .processing: return
        case .idle: beginVoice()
        case .failed(let message):
            if message == SarvamVoiceError.auth.localizedDescription { openSarvamKey() }
            else { beginVoice() }
        }
    }

    private func beginVoice() {
        guard panel == .voice, let capture = voiceCaptureView, hasFullAccess,
              voiceSession?.busy != true else { return }
        guard let sarvamKey = SarvamKeyStore.load() else { openSarvamKey(); return }
        pendingVoice = nil
        pendingVoiceReason = nil
        voiceDestination = currentVoiceDestination
        voiceToken = UUID()
        let token = voiceToken
        let session = voiceSession ?? KeyboardVoiceSession()
        voiceSession = session
        updateVoiceState(.starting)
        // Make the reserved panel visible before requesting system microphone permission.
        DispatchQueue.main.async { [weak self, weak capture] in
            guard let self = self, let capture = capture,
                  self.panel == .voice, self.voiceToken == token else { return }
            self.view.layoutIfNeeded()
            let stateCallback: (KeyboardVoiceSession.State) -> Void = { [weak self] state in
                guard let self = self, self.panel == .voice, self.voiceToken == token else { return }
                self.updateVoiceState(state)
            }
            let resultCallback: (VoiceRecognitionResult) -> Void = { [weak self] result in
                guard let self = self, self.panel == .voice, self.voiceToken == token else { return }
                let destination = self.voiceDestination
                // Stop was an explicit request to dictate. Auto-insert only at the unchanged cursor.
                if !result.requiresReview, let destination = destination, destination.contextIsKnown,
                   self.currentVoiceDestination == destination {
                    self.show(.keys)
                    self.type(result.text)
                    self.feedback.selectionChanged()
                } else {
                    self.pendingVoice = result.text
                    self.pendingVoiceReason = result.reviewReason ?? "Review before inserting."
                    self.updateVoiceState(.idle)
                }
            }
            session.startSarvam(in: capture, explicitConsent: true, key: sarvamKey,
                                onState: stateCallback, onResult: resultCallback)
        }
    }

    private func updateVoiceState(_ state: KeyboardVoiceSession.State) {
        let wasRecording = voiceState == .recording
        voiceState = state
        if case .failed(let message) = state { voiceChangeKey?.isHidden = message != SarvamVoiceError.quota.localizedDescription } else { voiceChangeKey?.isHidden = true }
        if state == .recording && !wasRecording { feedback.selectionChanged() }
        let reviewing = state == .idle && pendingVoice != nil
        voiceCaptureView?.isHidden = reviewing || ![KeyboardVoiceSession.State.starting, .recording].contains(state)
        if state == .starting || state == .processing { voiceSpinner?.startAnimating() } else { voiceSpinner?.stopAnimating() }
        voiceReviewScroll?.isHidden = !reviewing
        voiceReviewLabel?.text = reviewing ? pendingVoice : nil
        switch state {
        case .starting:
            voiceStatus?.text = "Connecting…"
            voiceControl?.setTitle("✓", for: .normal)
            voiceControl?.isEnabled = false
        case .recording:
            voiceStatus?.text = "Listening…"
            voiceControl?.setTitle("✓", for: .normal)
            voiceControl?.isEnabled = true
        case .processing:
            voiceStatus?.text = "Transcribing…"
            voiceControl?.setTitle("Cancel", for: .normal)
        case .idle:
            voiceStatus?.text = pendingVoice == nil ? "Tap mic to dictate" : (pendingVoiceReason ?? "Review before inserting.")
            voiceControl?.setTitle("✓", for: .normal)
            voiceControl?.isEnabled = true
        case .failed(let message):
            voiceStatus?.text = message
            voiceControl?.setTitle(message == SarvamVoiceError.auth.localizedDescription ? "Key" : "↻", for: .normal)
            voiceControl?.accessibilityLabel = message == SarvamVoiceError.auth.localizedDescription ? "Update API key" : "Retry voice"
            voiceControl?.isEnabled = true
        }
        voiceButton.setImage(UIImage(systemName: state == .recording ? "stop.circle.fill" : "mic"), for: .normal)
        voiceButton.tintColor = state == .recording ? .systemRed : .label
        voiceButton.accessibilityLabel = state == .recording ? "Stop recording" : (reviewing ? "Discard and record again" : "Voice typing")
    }

    private func openSarvamKey() {
        guard !sarvamKeyEditing else { return }
        stopVoice()
        sarvamKeyEditing = true
        sarvamKeyDraft = ""
        sarvamKeyPage = 0
        show(.voice)
    }
    private func cancelSarvamKey() {
        sarvamKeyDraft.removeAll(keepingCapacity: false)
        sarvamKeyEditing = false
        show(.voice)
    }
    private func buildSarvamKeyEntry() {
        let note = UILabel()
        note.text = "Keep floating capture off. " + SarvamKeyStore.consent
        note.font = .systemFont(ofSize: 10, weight: .medium)
        note.numberOfLines = 3
        note.textAlignment = .center
        bodyStack.addArrangedSubview(note)
        let mask = UILabel()
        mask.textColor = .secondaryLabel
        mask.font = .systemFont(ofSize: 12)
        mask.textAlignment = .center
        mask.text = "Enter your Sarvam API key (\(sarvamKeyDraft.count))"
        sarvamKeyMask = mask
        bodyStack.addArrangedSubview(mask)
        let paste = key("Paste API key", special: true) { [weak self] in self?.pasteSarvamKey() }
        bodyStack.addArrangedSubview(row([paste], height: 30, equal: true))
        let chars = sarvamKeyPage == 0 ? ["qwertyuiop", "asdfghjkl", "zxcvbnm-_"] : sarvamKeyPage == 1 ? ["QWERTYUIOP", "ASDFGHJKL", "ZXCVBNM-_"] : ["1234567890", "!@#$%^&*()", "+=.,:/?~|"]
        for line in chars {
            bodyStack.addArrangedSubview(row(line.map { c in key(String(c)) { [weak self] in
                guard let self, self.sarvamKeyEditing, self.sarvamKeyDraft.utf8.count < 512 else { return }
                self.sarvamKeyDraft.append(c)
                self.sarvamKeyMask?.text = "Key entered: \(self.sarvamKeyDraft.count) characters"
            } }, height: 27, equal: true))
        }
        let page = key("Aa / 123", special: true) { [weak self] in
            guard let self else { return }; self.sarvamKeyPage = (self.sarvamKeyPage + 1) % 3; self.show(.voice)
        }
        let back = key("Delete", special: true) { [weak self] in
            guard let self, !self.sarvamKeyDraft.isEmpty else { return }
            self.sarvamKeyDraft.removeLast(); self.sarvamKeyMask?.text = "Key entered: \(self.sarvamKeyDraft.count) characters"
        }
        let save = key("Save & record", special: true) { [weak self] in
            guard let self else { return }
            self.saveSarvamKeyAndRecord()
        }
        let cancel = key("Cancel", special: true) { [weak self] in self?.cancelSarvamKey() }
        bodyStack.addArrangedSubview(row([page, back, save, cancel], height: 32, equal: false))
        if SarvamKeyStore.load() != nil {
            bodyStack.addArrangedSubview(row([key("Remove stored key", special: true) { [weak self] in
                guard SarvamKeyStore.remove() else { self?.sarvamKeyMask?.text = "Could not remove key"; return }
                self?.cancelSarvamKey()
            }], height: 25, equal: true))
        }
    }

    private func pasteSarvamKey() {
        guard sarvamKeyEditing else { return }
        let snapshot = clipboard.read()
        guard case .text(let secret) = snapshot.content, SarvamKeyStore.valid(secret) else {
            sarvamKeyMask?.text = "Clipboard does not contain a valid API key"
            return
        }
        sarvamKeyDraft = secret
        sarvamKeyMask?.text = "Key pasted · \(secret.utf8.count) characters"
    }
    private func saveSarvamKeyAndRecord() {
        guard sarvamKeyEditing, !sarvamSavingKey else { return }
        let secret = sarvamKeyDraft
        guard SarvamKeyStore.save(secret) else { sarvamKeyMask?.text = "Invalid key or Keychain unavailable"; return }
        sarvamKeyDraft.removeAll(keepingCapacity: false)
        sarvamSavingKey = true
        sarvamKeyMask?.text = "Saving privately…"
        store.scrubExactSecretAsync(secret) { [weak self] ok in
            if !ok { _ = SarvamKeyStore.remove() }
            guard let self else { return }
            self.sarvamSavingKey = false
            guard ok else {
                self.sarvamKeyMask?.text = "Could not remove matching history. Key not enabled."
                return
            }
            guard self.keyboardVisible, self.panel == .voice, self.sarvamKeyEditing else { return }
            self.cancelSarvamKey()
            self.beginVoice()
        }
    }

    private func stopVoice() {
        voiceToken = UUID()
        voiceSession?.cancel()
        voiceDestination = nil
        pendingVoice = nil
        pendingVoiceReason = nil
        voiceState = .idle
        voiceButton.setImage(UIImage(systemName: "mic"), for: .normal)
        voiceButton.tintColor = .label
        voiceButton.accessibilityLabel = "Voice typing"
    }

    private func buildLocalSyncSetup() {
        let title = UILabel()
        title.text = "Connect ClipHistory"
        title.font = .systemFont(ofSize: 16, weight: .semibold)
        title.textAlignment = .center
        bodyStack.addArrangedSubview(title)
        let note = UILabel()
        note.text = "Tap Paste to finish connecting. This happens once and keeps your shortcuts and clips on your iPhone."
        note.font = .systemFont(ofSize: 12); note.textAlignment = .center; note.numberOfLines = 4
        note.textColor = .secondaryLabel
        bodyStack.addArrangedSubview(note)
        let status = UILabel()
        status.text = "Ready to connect"
        status.numberOfLines = 2; status.textAlignment = .center
        status.font = .systemFont(ofSize: 12); status.textColor = .secondaryLabel
        status.accessibilityIdentifier = "local-sync-setup-status"
        localSyncSetupStatus = status
        bodyStack.addArrangedSubview(status)
        let cfg = UIPasteControl.Configuration()
        cfg.displayMode = .iconAndLabel
        let pasteKey = UIPasteControl(configuration: cfg)
        pasteKey.accessibilityLabel = "Connect keyboard"
        pasteKey.accessibilityIdentifier = "local-sync-paste-key"
        pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
        pasteKey.target = self
        bodyStack.addArrangedSubview(row([pasteKey], height: 36, equal: true))
        if localSyncPair != nil {
            let disable = key("Disconnect", special: true) { [weak self] in self?.disableLocalSync() }
            bodyStack.addArrangedSubview(row([disable], height: 30, equal: true))
        }
        let close = key("Cancel", special: true) { [weak self] in self?.show(.keys) }
        bodyStack.addArrangedSubview(row([close], height: 32, equal: true))
    }

    override func paste(itemProviders: [NSItemProvider]) {
        guard panel == .localSyncSetup else { return }
        guard hasFullAccess else {
            localSyncSetupStatus?.text = "Enable Full Access first."; return
        }
        guard !localSyncSavingPair,
              let provider = itemProviders.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else {
            localSyncSetupStatus?.text = "Open Settings in ClipHistory and connect again."; return
        }
        localSyncSetupStatus?.text = "Connecting…"
        provider.loadObject(ofClass: NSString.self) { [weak self] value, _ in
            let token = value as? String
            DispatchQueue.main.async {
                guard let self, self.panel == .localSyncSetup, self.keyboardVisible else { return }
                guard let token else {
                    self.localSyncSetupStatus?.text = "Could not connect. Try again."; return
                }
                self.acceptLocalSyncPairing(token)
            }
        }
    }

    private func acceptLocalSyncPairing(_ token: String) {
        guard panel == .localSyncSetup, hasFullAccess, !localSyncSavingPair else { return }
        guard let pair = LocalClipPairing.decode(token) else {
            localSyncSetupStatus?.text = "Connection expired. Reopen ClipHistory and try again."; return
        }
        localSyncClient.stop()
        localSyncPullToken = UUID()
        let setupToken = localSyncPullToken
        localSyncPulling = false
        localSyncSavingPair = true
        localSyncSetupStatus?.text = "Connecting securely…"
        // Fail closed: do not enable a new pairing until exact old secret text
        // was scrubbed successfully; no secret tombstone and no host-text insertion.
        store.scrubExactSecretAsync(token) { [weak self] ok in
            guard let self else { return }
            self.localSyncSavingPair = false
            guard self.localSyncPullToken == setupToken, self.keyboardVisible, self.panel == .localSyncSetup else { return }
            guard ok else { self.localSyncSetupStatus?.text = "Could not connect securely. Try again."; return }
            guard LocalClipSyncKeyStore.save(pair), LocalClipSyncKeyStore.load() == pair else {
                _ = LocalClipSyncKeyStore.remove()
                self.localSyncSetupStatus?.text = "Private storage unavailable. Connection not saved."
                return
            }
            self.localSyncPair = pair
            self.localSyncNext = 0
            self.shortcutSyncNext = 0
            self.show(.keys)
            self.pullLocalSyncIfNeeded()
        }
    }

    private func disableLocalSync() {
        guard LocalClipSyncKeyStore.remove() else { showFailure("Could not disconnect."); return }
        localSyncPullToken = UUID()
        localSyncPulling = false
        localSyncPair = nil
        localSyncClient.stop()
        show(.localSyncSetup)
    }

    private func pullLocalSyncIfNeeded() {
        guard keyboardVisible, hasFullAccess, !store.usesSharedContainer,
              !localSyncPulling, !sarvamKeyEditing, !sarvamSavingKey,
              panel != .localSyncSetup,
              let pair = localSyncPair,
              ProcessInfo.processInfo.systemUptime >= localSyncNext else { return }
        // A recording may finish before a delayed shortcut pull; allow only the
        // small authenticated shortcut snapshot to refresh during voice. Clip pulls wait.
        if panel == .voice && ProcessInfo.processInfo.systemUptime < shortcutSyncNext { return }
        localSyncPulling = true
        let token = UUID()
        localSyncPullToken = token
        if ProcessInfo.processInfo.systemUptime >= shortcutSyncNext {
            shortcutSyncNext = ProcessInfo.processInfo.systemUptime + 6
            localSyncClient.pullShortcuts(pair: pair, seen: SpeechShortcutStore.snapshot()?.id, durableImport: { [weak self] snapshot, done in
                guard let self, self.keyboardVisible, self.hasFullAccess, self.localSyncPullToken == token,
                      self.panel != .localSyncSetup else { done(false); return }
                guard let snapshot else { done(true); return }
                done(SpeechShortcutStore.importSnapshot(snapshot))
            }, completed: { [weak self] ok in
                guard let self, self.localSyncPullToken == token else { return }
                self.localSyncPulling = false
                self.localSyncNext = ProcessInfo.processInfo.systemUptime + 0.2
                if !ok { self.shortcutSyncNext = ProcessInfo.processInfo.systemUptime + 2 }
            })
            return
        }
        localSyncClient.pull(pair: pair, durableImport: { [weak self] clips, didImport in
            guard let self, self.keyboardVisible, self.hasFullAccess,
                  self.panel != .voice, self.panel != .localSyncSetup,
                  self.localSyncPullToken == token else {
                didImport(false); return
            }
            guard !clips.isEmpty else { didImport(true); return }
            self.store.importHistoryAsync(clips) { [weak self] ok in
                didImport(ok)
                guard let self, ok, self.keyboardVisible, self.panel == .history else { return }
                self.applyHistorySnapshot()
            }
        }, completed: { [weak self] ok in
            guard let self, self.localSyncPullToken == token else { return }
            self.localSyncPulling = false
            self.localSyncNext = ProcessInfo.processInfo.systemUptime + (ok ? 1.2 : 4)
        })
    }

    private func captureIfChanged() {
        guard !sarvamKeyEditing, !sarvamSavingKey, panel != .localSyncSetup else { return }
        // Reading/validating the current pasteboard happens on main, but durable
        // migration/capture and page refresh are on SQLite's serial worker.
        engine.pollAsync(access: hasFullAccess, clipboard: clipboard) { [weak self] result in
            guard let self = self, self.keyboardVisible else { return }
            if result == .captured || result == .imported {
                if self.panel == .history { self.applyHistorySnapshot() }
            } else if result == .storageFailed {
                self.showFailure(self.store.lastError ?? result.failureMessage ?? "History storage unavailable.")
            }
        }
    }

    private func pasteText() {
        if sarvamKeyEditing { pasteSarvamKey(); return }
        noteKeyInteraction()
        wordTracker.reset()
        if hasFullAccess, VoiceTransfer.hasPending {
            guard let transcript = VoiceTransfer.take() else {
                showFailure("Voice transcript expired or unavailable. Record again.")
                updateClipboardButtons(force: true)
                return
            }
            type(transcript)
            UIDevice.current.playInputClick()
            feedback.selectionChanged()
            updateClipboardButtons(force: true)
            return
        }
        engine.pasteAsync(access: hasFullAccess, clipboard: clipboard, insert: { [weak self] text in
            guard let self = self else { return }
            // Paste the exact explicit clipboard snapshot now, independent of DB persistence.
            self.textDocumentProxy.insertText(text)
            UIDevice.current.playInputClick()
            self.feedback.selectionChanged()
            self.queueSuggestionRefresh()
        }, completion: { [weak self] result in
            guard let self = self, self.keyboardVisible else { return }
            if let failure = result.failureMessage { self.showFailure(result == .pastedNotSaved ? (self.store.lastError ?? failure) : failure) }
            if self.panel == .history { self.applyHistorySnapshot() }
            self.queueToolbarRefresh()
        })
    }

    private func copyText() {
        guard !sarvamKeyEditing, !sarvamSavingKey else { return }
        noteKeyInteraction()
        let selection = hasFullAccess ? textDocumentProxy.selectedText : nil
        engine.copyAsync(access: hasFullAccess, selection: selection, clipboard: clipboard) { [weak self] result in
            guard let self = self, self.keyboardVisible else { return }
            if result == .copied || result == .copiedNotSaved {
                UIDevice.current.playInputClick()
                self.feedback.selectionChanged()
            }
            if let failure = result.failureMessage { self.showFailure(failure) }
            if self.panel == .history { self.applyHistorySnapshot() }
            self.updateClipboardButtons(force: true)
        }
    }

    private func showFailure(_ message: String) {
        noticeWork?.cancel()
        notice?.removeFromSuperview()
        let label = UILabel()
        label.text = message
        label.numberOfLines = 3
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .label
        label.backgroundColor = .secondarySystemGroupedBackground
        label.layer.cornerRadius = 10
        label.clipsToBounds = true
        label.isUserInteractionEnabled = false
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -16),
            label.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -48),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 330),
            label.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        notice = label
        UIAccessibility.post(notification: .announcement, argument: message)
        let work = DispatchWorkItem { [weak self, weak label] in
            label?.removeFromSuperview()
            if self?.notice === label { self?.notice = nil }
        }
        noticeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8, execute: work)
    }

    private func configureHistoryPaging() {
        historyPageBar.axis = .horizontal
        historyPageBar.distribution = .fillEqually
        historyPageBar.spacing = 4
        let buttons: [(UIButton,String,Int)] = [(historyNewest,"Newest",0),(historyNewer,"‹ Newer",-1),(historyOlder,"Older ›",1)]
        for (button,title,dir) in buttons {
            button.setTitle(title, for: .normal)
            button.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
            button.backgroundColor = .tertiarySystemFill
            button.layer.cornerRadius = 7
            button.addAction(UIAction { [weak self] _ in self?.changeHistoryPage(dir) }, for: .touchUpInside)
            historyPageBar.addArrangedSubview(button)
        }
        let h = historyPageBar.heightAnchor.constraint(equalToConstant: 28)
        h.priority = UILayoutPriority(999)
        h.isActive = true
        historyPageBar.isHidden = true
        historyStatus.numberOfLines = 2
        historyStatus.font = .systemFont(ofSize: 12)
        historyStatus.textColor = .secondaryLabel
        historyStatus.textAlignment = .center
        historyStatus.isHidden = true
        historyRecoveryButton.setTitle("Recover history…", for: .normal)
        historyRecoveryButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)
        historyRecoveryButton.isHidden = true
        historyRecoveryButton.addAction(UIAction { [weak self] _ in
            guard let self = self, self.store.canRecover else { return }
            if !self.recoveryArmed {
                self.recoveryArmed = true
                self.historyRecoveryButton.setTitle("Confirm: archive damaged file and recover", for: .normal)
                return
            }
            self.recoveryArmed = false
            self.historyRecoveryButton.isEnabled = false
            self.store.recoverCorruptDatabaseAsync { [weak self] ok in
                guard let self = self else { return }
                self.historyRecoveryButton.isEnabled = true
                self.historyRecoveryButton.setTitle("Recover history…", for: .normal)
                if !ok { self.showFailure(self.store.lastError ?? "Recovery failed. Original retained.") }
                self.refreshHistory(force: true)
            }
        }, for: .touchUpInside)
    }

    private func changeHistoryPage(_ direction: Int) {
        guard panel == .history, !historyPagingInFlight, !historyTapInFlight else { return }
        historyPagingInFlight = true
        updateHistoryPagingControls()
        let finish: (Bool) -> Void = { [weak self] ok in
            guard let self = self else { return }
            self.historyPagingInFlight = false
            guard self.panel == .history, self.keyboardVisible else { return }
            if !ok { self.showFailure(self.store.lastError ?? "Could not open history page.") }
            self.pendingRowTap = nil
            self.applyHistorySnapshot(force: true)
            if !self.presentation.rows.isEmpty { self.table.setContentOffset(.zero, animated: false) }
        }
        if direction == 0 { store.showNewestAsync(finish) }
        else if direction < 0 { store.showNewerAsync(finish) }
        else { store.showOlderAsync(finish) }
    }

    private func updateHistoryPagingControls() {
        historyPageBar.isHidden = !(store.hasOlder || store.hasNewer)
        historyNewest.isEnabled = store.hasNewer && !historyPagingInFlight
        historyNewer.isEnabled = store.hasNewer && !historyPagingInFlight
        historyOlder.isEnabled = store.hasOlder && !historyPagingInFlight
        historyStatus.text = store.lastError ?? store.recoveryNotice
        historyStatus.isHidden = historyStatus.text == nil
        historyRecoveryButton.isHidden = !store.canRecover
    }

    private func refreshHistory(force: Bool = false) {
        guard panel == .history, !historyRefreshInFlight, !historyPagingInFlight else { return }
        historyRefreshInFlight = true
        store.reloadAsync { [weak self] _ in
            guard let self = self else { return }
            self.historyRefreshInFlight = false
            guard self.keyboardVisible, self.panel == .history else { return }
            self.applyHistorySnapshot(force: force)
        }
    }

    private func applyHistorySnapshot(force: Bool = false) {
        guard panel == .history else { return }
        // Never reassign the visible row under a finger or discard selections on
        // another page. Only the actual saved UUID is used for paste/deletion.
        if force || (!table.isTracking && !table.isDragging && !table.isDecelerating && pendingRowTap == nil && !historyTapInFlight) {
            if presentation.update(store.items) || force { table.reloadData() }
        }
        empty.isHidden = !presentation.rows.isEmpty
        empty.text = !hasFullAccess ? "Enable Full Access to save copied text" :
            (store.lastError == nil ? "Copy text to start your history" : "History temporarily unavailable")
        updateHistoryPagingControls()
        updateActions()
    }

    private func show(_ newPanel: Panel) {
        if panel == .voice && newPanel != .voice { stopVoice(); sarvamKeyDraft.removeAll(keepingCapacity: false); sarvamKeyEditing = false }
        activeSpaceButton?.cancelInput()
        activeSpaceButton = nil
        stopDeleting()
        hidePreview()
        pendingRowTap = nil
        historyTapToken = UUID()
        historyTapInFlight = false
        letterKeys.removeAll()
        shiftKeyButton = nil
        displayedShiftGlyph = nil
        emojiSearchGeneration &+= 1
        emojiCollection = nil
        emojiResults = []
        if newPanel != .emoji { emojiSearching = false; emojiQuery = ""; emojiPageOffset = 0 }
        recoveryArmed = false
        historyRecoveryButton.setTitle("Recover history…", for: .normal)
        if newPanel != .history { selecting = false; selected.removeAll() }
        panel = newPanel
        if newPanel != .localSyncSetup { pasteConfiguration = nil; localSyncSetupStatus = nil }
        toolbar.isHidden = newPanel == .voice || newPanel == .localSyncSetup
        view.backgroundColor = .secondarySystemBackground
        bodyStack.arrangedSubviews.forEach { bodyStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        switch panel {
        case .keys: buildKeys()
        case .emoji: buildEmoji()
        case .voice: buildVoice()
        case .wordSettings: buildWordSettings()
        case .localSyncSetup: buildLocalSyncSetup()
        case .history:
            if !store.usesSharedContainer && localSyncPair == nil {
                let link = key("Connect keyboard", icon: nil, special: true) { [weak self] in self?.show(.localSyncSetup) }
                bodyStack.addArrangedSubview(row([link], height: 28, equal: true))
            }
            bodyStack.addArrangedSubview(historyStatus)
            bodyStack.addArrangedSubview(historyRecoveryButton)
            bodyStack.addArrangedSubview(table)
            bodyStack.addArrangedSubview(historyPageBar)
            bodyStack.addArrangedSubview(bottomRow(history: true))
            refreshHistory(force: true)
        }
        pressedSuggestion = nil
        wordTracker.reset()
        updateActions()
        refreshSuggestions()
    }

    private func key(_ title: String, icon: String? = nil, special: Bool = false, action: @escaping () -> Void) -> UIButton {
        // System buttons fade their titles/images on state and title changes.
        // Keyboard keys already provide explicit pressed-color, sound and pop-up feedback.
        let b = TouchKeyButton(type: .custom)
        b.isExclusiveTouch = false
        b.adjustsImageWhenHighlighted = false
        if let icon = icon {
            b.setImage(UIImage(systemName: icon), for: .normal)
            b.accessibilityLabel = title
        } else {
            b.setTitle(title, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: title.count > 3 ? 14 : 22, weight: .regular)
            b.titleLabel?.adjustsFontSizeToFitWidth = true
        }
        b.tintColor = .label
        b.setTitleColor(.label, for: .normal)
        b.backgroundColor = special ? .tertiarySystemFill : .systemBackground
        b.layer.cornerRadius = 6
        // Flat key faces do not allocate an offscreen shadow surface per key.
        let normalColor = b.backgroundColor
        let pop = !special && icon == nil && title.count == 1
        b.addAction(UIAction { [weak self, weak b] _ in
            guard let self = self, let b = b else { return }
            self.noteKeyInteraction()
            UIDevice.current.playInputClick()
            self.feedback.selectionChanged()
            b.backgroundColor = .systemGray3
            if pop { self.showPreview(b.currentTitle ?? title, over: b) }
        }, for: .touchDown)
        b.addAction(UIAction { [weak self, weak b] _ in
            // Deliver the text before doing visual cleanup.
            self?.noteKeyInteraction()
            action()
            self?.hidePreview()
            b?.backgroundColor = normalColor
        }, for: .touchUpInside)
        b.addAction(UIAction { [weak self, weak b] _ in
            self?.noteKeyInteraction()
            self?.hidePreview()
            b?.backgroundColor = normalColor
        }, for: [.touchCancel, .touchUpOutside, .touchDragExit])
        return b
    }

    private func showPreview(_ text: String, over button: UIView) {
        let rect = button.convert(button.bounds, to: view)
        let label: UILabel
        if let existing = preview {
            label = existing
        } else {
            label = UILabel()
            label.textAlignment = .center
            label.font = .systemFont(ofSize: 34, weight: .medium)
            label.textColor = .label
            label.backgroundColor = .systemBackground
            label.layer.cornerRadius = 9
            // Reuse a single non-interactive, flat pop-over.
            label.layer.borderWidth = 0.5
            label.layer.borderColor = UIColor.separator.cgColor
            label.layer.masksToBounds = false
            label.isUserInteractionEnabled = false
            label.isAccessibilityElement = false
            view.addSubview(label)
            preview = label
        }
        label.text = text
        let width = min(max(44, rect.width + 13), max(1, view.bounds.width - 4))
        let height = min(56, max(1, view.bounds.height - 2))
        let x = max(2, min(rect.midX - width / 2, view.bounds.width - width - 2))
        let y = max(1, min(rect.minY - height + 5, view.bounds.height - height - 1))
        label.frame = CGRect(x: x, y: y, width: width, height: height)
        view.bringSubviewToFront(label)
        label.isHidden = false
    }

    private func hidePreview() { preview?.isHidden = true }

    private func row(_ views: [UIView], height: CGFloat? = nil, equal: Bool = true) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: views)
        stack.axis = .horizontal
        stack.spacing = 3
        stack.distribution = equal ? .fillEqually : .fill
        if let h = height {
            let constraint = stack.heightAnchor.constraint(equalToConstant: h)
            constraint.priority = UILayoutPriority(750)
            constraint.isActive = true
        }
        return stack
    }

    private func capMode(_ trait: UITextAutocapitalizationType?) -> KeyboardTypingRules.Capitalization {
        switch trait ?? .sentences {
        case .allCharacters: return .all
        case .words: return .words
        case .sentences: return .sentences
        default: return .none
        }
    }

    private func applyAutoCapitalization() {
        guard !symbols, !capsLock else { return }
        let proxy = textDocumentProxy
        shift = KeyboardTypingRules.shouldShift(before: proxy.documentContextBeforeInput ?? "",
            mode: capMode(proxy.autocapitalizationType))
    }

    private var learningRankingRefreshQueued = false

    private func queueLearningRankingRefresh() {
        guard !learningRankingRefreshQueued else { return }
        learningRankingRefreshQueued = true
        // Rebuild the small prefix index AFTER committing the actual keystroke.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.learningRankingRefreshQueued = false
            self.refreshSuggestionEngine()
            if self.viewIfLoaded?.window != nil { self.refreshSuggestions() }
        }
    }

    private func type(_ text: String, learn: Bool = false) {
        noteKeyInteraction()
        let proxy = textDocumentProxy
        let mode = capMode(proxy.autocapitalizationType)
        var cachedContext: (before: String?, selection: String?)?
        func context() -> (before: String?, selection: String?) {
            if let cachedContext = cachedContext { return cachedContext }
            let snapshot = (before: proxy.documentContextBeforeInput, selection: proxy.selectedText)
            cachedContext = snapshot
            return snapshot
        }
        var learnedCandidate: String?
        if learn && learnedWords.enabled && panel == .keys && !symbols {
            if text.count == 1, text.first?.isLetter == true {
                wordTracker.appendOwnLetter(text)
            } else {
                let snapshot = context()
                learnedCandidate = wordTracker.finishBeforeBoundary(text, before: snapshot.before,
                    after: proxy.documentContextAfterInput, selection: snapshot.selection,
                    documentID: proxy.documentIdentifier, eligible: allowsSuggestions)
            }
        } else { wordTracker.reset() }
        // The word-boundary verification and double-space shortcut share one
        // snapshot. Plain letter taps never need a pre-insertion context read.
        let edit = KeyboardTypingRules.edit(for: text, sentenceCapitalization: text == " " && mode == .sentences, context: context)
        switch edit {
        case .insert(let exactText): proxy.insertText(exactText)
        case .replacePreviousSpaceWithPeriod:
            proxy.deleteBackward()
            proxy.insertText(". ")
        }
        if let word = learnedCandidate, learnedWords.record(word) { queueLearningRankingRefresh() }
        if panel == .keys && !symbols && !capsLock {
            let oldShift = shift
            if let next = KeyboardTypingRules.shiftAfterSingleLetter(text, allCharacters: mode == .all) {
                shift = next
            } else if let cached = cachedContext,
                      let inferred = KeyboardTypingRules.inferredBefore(after: edit, before: cached.before, selected: cached.selection) {
                shift = KeyboardTypingRules.shouldShift(before: inferred, mode: mode)
            } else {
                applyAutoCapitalization()
            }
            if oldShift != shift { refreshLetterKeys() }
        }
        queueSuggestionRefresh()
    }

    private var keyLayoutMode: Int { symbols ? (moreSymbols ? 2 : 1) : 0 }

    private func buildKeys() {
        let mode = keyLayoutMode
        let needsGlobe = needsInputModeSwitchKey
        if let cached = keyLayouts[mode], cached.needsGlobe == needsGlobe {
            bodyStack.addArrangedSubview(cached.view)
            letterKeys = cached.letters
            shiftKeyButton = cached.shift
            activeSpaceButton = cached.space
            refreshLetterKeys()
            return
        }
        let first = symbols ? (moreSymbols ? "[]{}#%^*+=" : "1234567890") : "qwertyuiop"
        let second = symbols ? (moreSymbols ? "_\\|~<>€£¥" : "-/:;()$&@") : "asdfghjkl"
        let third = symbols ? (moreSymbols ? ".,?!'\u{0022}:" : ".,?!'\u{0022}") : "zxcvbnm"
        let make: (Character) -> UIButton = { [weak self] c in
            guard let self = self else { return UIButton() }
            let button = self.key(self.displayCharacter(c)) { [weak self] in
                guard let self = self, self.panel == .keys, self.keyLayoutMode == mode else { return }
                self.stopDeleting()
                self.type(self.displayCharacter(c), learn: true)
            }
            if mode == 0 { self.letterKeys.append((button, c)) }
            return button
        }
        // Retain each tiny, lightweight key layout so swapping panels never
        // creates an entire QWERTY keyboard or dozens of closures again.
        let layout = UIStackView()
        layout.axis = .vertical
        layout.spacing = 3
        layout.distribution = .fillEqually
        layout.addArrangedSubview(row(first.map(make)))
        let middle = row(second.map(make))
        let padded = UIStackView(arrangedSubviews: [UIView(), middle, UIView()])
        padded.axis = .horizontal
        padded.arrangedSubviews.first?.widthAnchor.constraint(equalToConstant: 12).isActive = true
        padded.arrangedSubviews.last?.widthAnchor.constraint(equalToConstant: 12).isActive = true
        layout.addArrangedSubview(padded)
        let shiftKey = key(symbols ? (moreSymbols ? "123" : "#+=") : "Shift",
                           icon: symbols ? nil : (capsLock ? "capslock.fill" : shift ? "shift.fill" : "shift"),
                           special: true) { [weak self] in self?.toggleShift() }
        shiftKeyButton = shiftKey
        let letters = third.map(make)
        let del = backspace()
        let thirdRow = row([shiftKey] + letters + [del], equal: false)
        if let sample = letters.first {
            for letter in letters.dropFirst() { letter.widthAnchor.constraint(equalTo: sample.widthAnchor).isActive = true }
            shiftKey.widthAnchor.constraint(equalTo: sample.widthAnchor, multiplier: 1.65).isActive = true
            del.widthAnchor.constraint(equalTo: sample.widthAnchor, multiplier: 1.65).isActive = true
        }
        layout.addArrangedSubview(thirdRow)
        layout.addArrangedSubview(bottomRow(history: false))
        bodyStack.addArrangedSubview(layout)
        keyLayouts[mode] = CachedKeyLayout(view: layout, letters: letterKeys, shift: shiftKey, space: activeSpaceButton, needsGlobe: needsGlobe)
    }

    private func displayCharacter(_ c: Character) -> String {
        shift && !symbols ? String(c).uppercased() : String(c)
    }

    private func refreshLetterKeys() {
        guard panel == .keys, !symbols else { return }
        // Update existing keys in place, without any title crossfade or implicit animation.
        UIView.performWithoutAnimation {
            for (button, c) in letterKeys {
                let title = displayCharacter(c)
                if button.title(for: .normal) != title {
                    button.setTitle(title, for: .normal)
                }
            }
            let glyph = capsLock ? "capslock.fill" : shift ? "shift.fill" : "shift"
            if displayedShiftGlyph != glyph {
                displayedShiftGlyph = glyph
                shiftKeyButton?.setImage(shiftGlyphs[glyph] ?? nil, for: .normal)
            }
        }
    }

    private func toggleShift() {
        if symbols { moreSymbols.toggle(); show(.keys); return }
        let now = Date()
        if capsLock { capsLock = false; shift = false; lastShiftTap = .distantPast }
        else if now.timeIntervalSince(lastShiftTap) < 0.35 {
            capsLock = true; shift = true; lastShiftTap = .distantPast
        } else { shift.toggle(); lastShiftTap = now }
        refreshLetterKeys()
    }

    private func buildEmoji() {
        emojiAliases.reload()
        let bar = UIButton(type: .system)
        bar.contentHorizontalAlignment = .leading
        bar.backgroundColor = .tertiarySystemFill
        bar.layer.cornerRadius = 9
        bar.tintColor = .secondaryLabel
        bar.titleLabel?.font = .systemFont(ofSize: 14)
        bar.setImage(UIImage(systemName: "magnifyingglass"), for: .normal)
        bar.accessibilityLabel = "Search emoji"
        bar.addAction(UIAction { [weak self] _ in
            guard let self = self else { return }
            if !self.emojiSearching { self.emojiSearching = true; self.show(.emoji) }
        }, for: .touchUpInside)
        emojiSearchButton = bar
        let clear = key("Clear search", icon: "xmark.circle.fill", special: true) { [weak self] in
            self?.emojiQuery = ""
            self?.refreshEmojiResults()
        }
        clear.widthAnchor.constraint(equalToConstant: 38).isActive = true
        emojiClearButton = clear
        clear.isHidden = emojiQuery.isEmpty
        let done = key("ABC", special: true) { [weak self] in
            guard let self = self else { return }
            self.emojiSearching = false
            self.symbols = false
            self.moreSymbols = false
            self.show(.keys)
        }
        done.widthAnchor.constraint(equalToConstant: 46).isActive = true
        bodyStack.addArrangedSubview(row([bar, clear, done], height: 34, equal: false))

        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = emojiSearching ? .horizontal : .vertical
        layout.minimumInteritemSpacing = 2
        layout.minimumLineSpacing = 2
        let grid = UICollectionView(frame: .zero, collectionViewLayout: layout)
        grid.backgroundColor = .clear
        grid.dataSource = self
        grid.delegate = self
        grid.register(EmojiKeyCell.self, forCellWithReuseIdentifier: "emoji")
        grid.showsHorizontalScrollIndicator = false
        emojiCollection = grid
        bodyStack.addArrangedSubview(grid)
        if emojiSearching {
            let height = grid.heightAnchor.constraint(equalToConstant: 38)
            height.priority = UILayoutPriority(751)
            height.isActive = true
            buildSearchKeys()
        } else {
            let back = key("‹ Prev", special: true) { [weak self] in
                guard let self = self else { return }; self.emojiPageOffset = max(0, self.emojiPageOffset - self.emojiPageSize); self.refreshEmojiResults()
            }
            let next = key("Next ›", special: true) { [weak self] in
                guard let self = self, let catalog = self.emojiCatalog, self.emojiPageOffset + self.emojiPageSize < catalog.entries.count else { return }
                self.emojiPageOffset += self.emojiPageSize; self.refreshEmojiResults()
            }
            let label = UILabel(); label.font = .systemFont(ofSize: 12); label.textAlignment = .center; label.textColor = .secondaryLabel
            emojiPageBack = back; emojiPageNext = next; emojiPageLabel = label
            back.widthAnchor.constraint(equalToConstant: 65).isActive = true
            next.widthAnchor.constraint(equalToConstant: 65).isActive = true
            bodyStack.addArrangedSubview(row([back,label,next], height: 25, equal: false))
            bodyStack.addArrangedSubview(bottomRow(history: true))
        }
        refreshEmojiResults()
    }

    private func refreshEmojiResults() {
        guard panel == .emoji, let grid = emojiCollection else { return }
        emojiSearchGeneration &+= 1
        let generation = emojiSearchGeneration
        emojiSearchButton?.setTitle("  " + (emojiQuery.isEmpty ? "Search emoji" : emojiQuery), for: .normal)
        emojiClearButton?.isHidden = emojiQuery.isEmpty
        guard let catalog = emojiCatalog else {
            emojiPageLabel?.text = "Loading emojis…"
            emojiPageBack?.isEnabled = false; emojiPageNext?.isEnabled = false
            guard !emojiCatalogLoading else { return }
            emojiCatalogLoading = true
            emojiSearchQueue.async { [weak self] in
                let catalog = EmojiCatalog()
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.emojiCatalogLoading = false
                    guard self.panel == .emoji, self.keyboardVisible else { return }
                    self.emojiCatalog = catalog
                    self.refreshEmojiResults()
                }
            }
            return
        }
        let query = emojiQuery
        let aliases = emojiAliases.values
        let blank = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let offset = blank && !emojiSearching ? min(emojiPageOffset, max(0, catalog.entries.count-1)) : 0
        let size = emojiPageSize
        emojiPageBack?.isEnabled = blank && offset > 0
        emojiPageNext?.isEnabled = blank && offset + size < catalog.entries.count
        emojiPageLabel?.text = blank ? "\(min(offset+1,catalog.entries.count))–\(min(offset+size,catalog.entries.count))" : "Search results"
        emojiSearchQueue.async { [weak self, weak grid] in
            let results = blank ? catalog.browsePage(offset: offset, limit: size) : catalog.search(query, aliases: aliases, limit: size)
            DispatchQueue.main.async { [weak self, weak grid] in
                guard let self = self, let grid = grid, self.emojiCollection === grid,
                      self.panel == .emoji, self.emojiSearchGeneration == generation else { return }
                if self.emojiResults != results {
                    self.emojiResults = results
                    grid.reloadData()
                    if !results.isEmpty { grid.setContentOffset(.zero, animated: false) }
                }
            }
        }
    }

    private func buildSearchKeys() {
        for letters in ["qwertyuiop", "asdfghjkl", "zxcvbnm"] {
            var buttons = letters.map { letter in
                key(String(letter)) { [weak self] in
                    self?.emojiQuery.append(letter)
                    self?.refreshEmojiResults()
                }
            }
            if letters == "zxcvbnm" {
                buttons.append(key("Delete search character", icon: "delete.left", special: true) { [weak self] in
                    guard let self = self, !self.emojiQuery.isEmpty else { return }
                    self.emojiQuery.removeLast(); self.refreshEmojiResults()
                })
            }
            bodyStack.addArrangedSubview(row(buttons, height: 32))
        }
        let space = key("space") { [weak self] in self?.emojiQuery.append(" "); self?.refreshEmojiResults() }
        let done = key("Browse", special: true) { [weak self] in
            self?.emojiSearching = false; self?.show(.emoji)
        }
        done.widthAnchor.constraint(equalToConstant: 72).isActive = true
        bodyStack.addArrangedSubview(row([space, done], height: 32, equal: false))
    }

    private func bottomRow(history: Bool) -> UIStackView {
        var keys: [UIView] = []
        if needsInputModeSwitchKey {
            let globe = key("Next keyboard", icon: "globe", special: true) {}
            globe.removeTarget(nil, action: nil, for: .allEvents)
            globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
            globe.widthAnchor.constraint(equalToConstant: 39).isActive = true
            keys.append(globe)
        }
        let mode = key(history ? "ABC" : symbols ? "ABC" : "123", special: true) { [weak self] in
            guard let self = self else { return }
            if history { self.symbols = false } else { self.symbols.toggle() }
            self.moreSymbols = false
            self.show(.keys)
        }
        mode.widthAnchor.constraint(equalToConstant: 45).isActive = true
        keys.append(mode)
        let emoji = key("Emoji", icon: "face.smiling", special: true) { [weak self] in
            guard let self = self else { return }
            self.emojiSearching = false
            self.show(self.panel == .emoji ? .keys : .emoji)
        }
        emoji.widthAnchor.constraint(equalToConstant: 39).isActive = true
        keys.append(emoji)
        let space = makeSpaceKey()
        activeSpaceButton = space
        keys.append(space)
        let enter = key("Return", icon: "return", special: true) { [weak self] in self?.type("\n", learn: true) }
        enter.widthAnchor.constraint(equalToConstant: 52).isActive = true
        keys.append(enter)
        if history {
            let del = backspace()
            del.widthAnchor.constraint(equalToConstant: 48).isActive = true
            keys.append(del)
        }
        return row(keys, height: history ? 42 : nil, equal: false)
    }

    private func makeSpaceKey() -> SpaceKeyButton {
        let b = SpaceKeyButton(type: .custom)
        b.setTitle("ClipHistory", for: .normal)
        b.setTitleColor(.label, for: .normal)
        b.titleLabel?.font = .systemFont(ofSize: 14)
        b.titleLabel?.adjustsFontSizeToFitWidth = true
        b.backgroundColor = .systemBackground
        b.layer.cornerRadius = 6
        b.isAccessibilityElement = true
        b.accessibilityLabel = "Space"
        b.accessibilityHint = "Hold and drag to move the cursor; holding without dragging types a space."
        b.accessibilityTraits = [.button]
        b.onStart = { [weak self, weak b] in
            guard let self = self else { return }
            self.noteKeyInteraction()
            UIDevice.current.playInputClick()
            self.feedback.selectionChanged()
            b?.backgroundColor = .systemGray3
        }
        b.onCursor = { [weak self, weak b] offset in
            guard let self = self else { return }
            self.noteKeyInteraction()
            self.wordTracker.reset()
            b?.setTitle(" ", for: .normal)
            self.textDocumentProxy.adjustTextPosition(byCharacterOffset: offset)
            self.feedback.selectionChanged()
            self.queueSuggestionRefresh()
        }
        b.onFinish = { [weak self, weak b] in
            self?.noteKeyInteraction()
            b?.backgroundColor = .systemBackground
            b?.setTitle("ClipHistory", for: .normal)
        }
        b.onSpace = { [weak self] in
            guard let self = self else { return }
            self.stopDeleting()
            self.type(" ", learn: true)
        }
        return b
    }

    private func backspace() -> UIButton {
        let b = key("Backspace", icon: "delete.left", special: true) { [weak self] in self?.deleteCharacter() }
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(holdDelete(_:)))
        hold.minimumPressDuration = 0.35
        b.addGestureRecognizer(hold)
        return b
    }

    @objc private func holdDelete(_ gesture: UILongPressGestureRecognizer) {
        if gesture.state == .began {
            stopDeleting()
            repeatingDelete = true
            deleteCharacter()
            let t = Timer(timeInterval: 0.085, repeats: true) { [weak self] _ in self?.deleteCharacter() }
            RunLoop.main.add(t, forMode: .common)
            deleteTimer = t
        } else if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
            stopDeleting()
        }
    }

    private func deleteCharacter() {
        noteKeyInteraction()
        wordTracker.reset()
        textDocumentProxy.deleteBackward()
        if repeatingDelete { return } // update labels/suggestions once after the repeat gesture
        if panel == .keys && !symbols && !capsLock {
            let oldShift = shift
            applyAutoCapitalization()
            if oldShift != shift { refreshLetterKeys() }
        }
        queueSuggestionRefresh()
    }

    private func stopDeleting() {
        deleteTimer?.invalidate(); deleteTimer = nil
        let wasRepeating = repeatingDelete
        repeatingDelete = false
        if wasRepeating && keyboardVisible && panel == .keys && !symbols && !capsLock {
            let old = shift
            applyAutoCapitalization()
            if old != shift { refreshLetterKeys() }
        }
        if wasRepeating { queueSuggestionRefresh() }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        // Preserve only the active key layout; others can be rebuilt on demand.
        if panel == .keys, let active = keyLayouts[keyLayoutMode] {
            keyLayouts = [keyLayoutMode: active]
        } else { keyLayouts.removeAll() }
        if panel != .emoji { emojiCatalog = nil; emojiResults.removeAll(keepingCapacity: false) }
    }

    private func toggleSelection() {
        if selecting && !selected.isEmpty {
            let ids = selected
            store.removeAsync(ids: ids) { [weak self] ok in
                guard let self = self else { return }
                if ok {
                    self.selected.subtract(ids)
                    if self.selected.isEmpty { self.selecting = false }
                } else { self.showFailure(self.store.lastError ?? "Could not delete clips.") }
                if self.panel == .history { self.applyHistorySnapshot(force: true) }
            }
        } else { selecting.toggle(); selected.removeAll(); applyHistorySnapshot(force: true) }
    }
}

private final class ClipHistoryCell: UITableViewCell {
    var representedItem: HistoryItem?
    override func prepareForReuse() {
        super.prepareForReuse()
        representedItem = nil
    }
}

extension KeyboardViewController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { presentation.rows.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "clip", for: indexPath) as! ClipHistoryCell
        guard let item = presentation.row(at: indexPath.row) else { return cell }
        cell.representedItem = item
        var content = cell.defaultContentConfiguration()
        content.text = item.text
        content.textProperties.numberOfLines = 2
        content.textProperties.lineBreakMode = .byTruncatingTail
        cell.contentConfiguration = content
        cell.backgroundColor = .clear
        cell.accessoryType = selecting && selected.contains(item.id) ? .checkmark : .none
        cell.accessibilityHint = selecting ? "Select for deletion" :
            ((item.contentBytes ?? 0) > HistoryStore.maxClipBytes ? "Saved clip too large to paste safely" : "Insert exact full text at cursor")
        return cell
    }

    private func boundItem(at indexPath: IndexPath, in tableView: UITableView) -> HistoryItem? {
        (tableView.cellForRow(at: indexPath) as? ClipHistoryCell)?.representedItem
    }

    func tableView(_ tableView: UITableView, didHighlightRowAt indexPath: IndexPath) {
        pendingRowTap = boundItem(at: indexPath, in: tableView)
    }

    func tableView(_ tableView: UITableView, didUnhighlightRowAt indexPath: IndexPath) {
        let pending = pendingRowTap
        DispatchQueue.main.async { [weak self] in
            if self?.pendingRowTap == pending { self?.pendingRowTap = nil }
        }
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !selecting, let item = boundItem(at: indexPath, in: tableView) else { return nil }
        let id = item.id
        let action = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, complete in
            guard let self = self else { complete(false); return }
            self.store.removeAsync(ids: [id]) { [weak self] ok in
                complete(ok)
                guard let self = self else { return }
                if ok { self.selected.remove(id); self.pendingRowTap = nil }
                else { self.showFailure(self.store.lastError ?? "Could not delete clip.") }
                DispatchQueue.main.async { [weak self] in
                    guard let self = self, self.panel == .history else { return }
                    self.applyHistorySnapshot(force: true)
                }
            }
        }
        action.image = UIImage(systemName: "trash")
        let config = UISwipeActionsConfiguration(actions: [action])
        config.performsFirstActionWithFullSwipe = true
        return config
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        let displayed = pendingRowTap ?? boundItem(at: indexPath, in: tableView)
        pendingRowTap = nil
        tableView.deselectRow(at: indexPath, animated: true)
        guard let displayed = displayed else {
            showFailure("Clip changed or was removed. Select it again.")
            return
        }
        if selecting {
            if selected.contains(displayed.id) { selected.remove(displayed.id) } else { selected.insert(displayed.id) }
            applyHistorySnapshot(force: true)
            return
        }
        guard !historyTapInFlight else {
            showFailure("Finishing the previous clip. Tap again.")
            return
        }
        historyTapInFlight = true
        historyTapToken = UUID()
        let token = historyTapToken
        let destination = currentVoiceDestination
        let revision = documentRevision
        // Resolve the full BLOB by its stable ID and digest off-main, never paste
        // the visible preview or look up a changed positional index.
        store.resolveAsync(displayed) { [weak self] item in
            guard let self = self, self.historyTapToken == token else { return }
            self.historyTapInFlight = false
            guard self.keyboardVisible, self.panel == .history else { return }
            guard let item = item else {
                self.showFailure(self.store.lastError ?? "Clip changed or was removed. Select it again.")
                self.refreshHistory(force: true)
                return
            }
            guard self.currentVoiceDestination == destination && (destination.contextIsKnown || self.documentRevision == revision) else {
                self.showFailure("Cursor changed. Tap the clip again.")
                return
            }
            self.wordTracker.reset()
            self.textDocumentProxy.insertText(item.text)
            UIDevice.current.playInputClick()
            self.feedback.selectionChanged()
            self.applyHistorySnapshot()
            self.queueSuggestionRefresh()
        }
    }
}

private final class EmojiKeyCell: UICollectionViewCell {
    let label = UILabel()
    var entry: EmojiEntry?
    override func prepareForReuse() { super.prepareForReuse(); entry = nil }
    override init(frame: CGRect) {
        super.init(frame: frame)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = .systemFont(ofSize: 28)
        label.textAlignment = .center
        contentView.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            label.topAnchor.constraint(equalTo: contentView.topAnchor),
            label.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
        contentView.layer.cornerRadius = 7
        isAccessibilityElement = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isHighlighted: Bool {
        didSet { contentView.backgroundColor = isHighlighted ? .tertiarySystemFill : .clear }
    }
}

extension KeyboardViewController: UICollectionViewDataSource, UICollectionViewDelegateFlowLayout {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { collectionView === emojiCollection ? emojiResults.count : 0 }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "emoji", for: indexPath) as! EmojiKeyCell
        guard collectionView === emojiCollection, emojiResults.indices.contains(indexPath.item) else {
            cell.entry = nil; cell.label.text = nil; cell.accessibilityLabel = nil; return cell
        }
        let entry = emojiResults[indexPath.item]
        cell.entry = entry
        cell.label.text = entry.emoji
        cell.accessibilityLabel = entry.name
        return cell
    }
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard collectionView === emojiCollection, emojiResults.indices.contains(indexPath.item),
              let cell = collectionView.cellForItem(at: indexPath) as? EmojiKeyCell,
              let entry = cell.entry, entry == emojiResults[indexPath.item] else { return }
        UIDevice.current.playInputClick()
        feedback.selectionChanged()
        textDocumentProxy.insertText(entry.emoji)
        collectionView.deselectItem(at: indexPath, animated: false)
    }
    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        if emojiSearching { return CGSize(width: 44, height: 42) }
        return CGSize(width: max(28, floor((collectionView.bounds.width - 16) / 8)), height: 42)
    }
}
