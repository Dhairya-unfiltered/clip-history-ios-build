import UIKit
import UniformTypeIdentifiers

private final class ClickInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

/// Keep the visual key gap, but accept touches in the adjoining half-gap.
/// No giant overlapping hit regions or autocorrection of typed letters.
private final class TouchKeyButton: UIButton {
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        guard isEnabled, !isHidden else { return false }
        return bounds.insetBy(dx: -1.5, dy: -1.5).contains(point)
    }
}

final class KeyboardViewController: UIInputViewController {
    private enum Panel { case keys, history, emoji, voice, wordSettings }
    private let store = HistoryStore.shared
    private let toolbar = UIStackView()
    private let bodyStack = UIStackView()
    private let table = UITableView(frame: .zero, style: .plain)
    private let empty = UILabel()
    private let clipboardButton = UIButton(type: .system)
    private let voiceButton = UIButton(type: .system)
    private var voiceSession: KeyboardVoiceSession?
    private var voiceState: KeyboardVoiceSession.State = .idle
    private var voiceToken = UUID()
    private weak var voiceCaptureView: UIView?
    private weak var voiceStatus: UILabel?
    private weak var voiceControl: UIButton?
    private var pendingVoice: String?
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
    private let learnedWords = LearnedWordsStore.shared
    private let legacyDictionaryWords = WordDictionaryStore.load()
    private lazy var suggestionEngine = WordSuggestionEngine(additionalWords: legacyDictionaryWords + learnedWords.rankedWords)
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
        handledCount: UserDefaults.standard.object(forKey: "keyboard-last-pasteboard-count") as? Int,
        onHandled: { count in UserDefaults.standard.set(count, forKey: "keyboard-last-pasteboard-count") },
        onAliases: { [weak self] aliases in
            self?.emojiAliases.replace(aliases)
            if self?.panel == .emoji { self?.refreshEmojiResults() }
        })
    private var dragX: CGFloat = 0
    private var copyButton: UIButton?
    private let emojiCatalog = EmojiCatalog.shared
    private let emojiAliases = EmojiAliases.shared
    private var emojiQuery = ""
    private var emojiSearching = false
    private var emojiResults: [EmojiEntry] = []
    private var emojiCollection: UICollectionView?
    private var emojiSearchButton: UIButton?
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
        bodyStack.spacing = 5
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
        wordSettingsButton.setTitle(" Suggestions", for: .normal)
        wordSettingsButton.tintColor = .secondaryLabel
        wordSettingsButton.setTitleColor(.secondaryLabel, for: .normal)
        wordSettingsButton.titleLabel?.font = .systemFont(ofSize: 13, weight: .medium)
        wordSettingsButton.accessibilityLabel = "Manage on-device word learning"
        wordSettingsButton.isHidden = true
        wordSettingsButton.addAction(UIAction { [weak self] _ in self?.show(.wordSettings) }, for: .touchUpInside)
        suggestionBar.addArrangedSubview(wordSettingsButton)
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
            toolbar.heightAnchor.constraint(equalToConstant: 36)
        ])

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
        show(.keys)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshHistory()
        captureIfChanged()
        applyAutoCapitalization()
        if panel == .keys { refreshLetterKeys() }
        wordTracker.reset()
        timer?.invalidate()
        let t = Timer(timeInterval: 0.7, repeats: true) { [weak self] _ in
            self?.captureIfChanged()
            if self?.panel == .history { self?.refreshHistory() }
            self?.updateActions()
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        updateActions()
        refreshSuggestions()
        feedback.prepare()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        timer?.invalidate(); timer = nil
        stopDeleting()
        hidePreview()
        pendingRowTap = nil
        pressedSuggestion = nil
        wordTracker.reset()
        learnedWords.flush()
        stopVoice()
        if panel == .voice { show(.keys) }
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
        voiceContextChanged()
        copyButton?.isEnabled = ClipboardEngine.copyEnabled(access: hasFullAccess, selection: hasFullAccess ? textDocumentProxy.selectedText : nil)
        queueSuggestionRefresh()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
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

    private func updateActions() {
        copyButton?.isEnabled = ClipboardEngine.copyEnabled(access: hasFullAccess, selection: hasFullAccess ? textDocumentProxy.selectedText : nil)
        pasteButton.isEnabled = ClipboardEngine.pasteEnabled(access: hasFullAccess, hasText: hasFullAccess && (clipboard.canPasteText || VoiceTransfer.hasPending))
        clipboardButton.backgroundColor = panel == .history ? .tertiarySystemFill : .clear
        editButton.isHidden = panel != .history
        let icon = selecting ? (selected.isEmpty ? "xmark.circle" : "trash") : "checkmark.circle"
        editButton.setImage(UIImage(systemName: icon), for: .normal)
        editButton.accessibilityLabel = selecting ? (selected.isEmpty ? "Cancel selection" : "Delete selected clips") : "Select clips"
        editButton.tintColor = selecting && !selected.isEmpty ? .systemRed : .label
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
        suggestionEngine = WordSuggestionEngine(additionalWords: legacyDictionaryWords + learnedWords.rankedWords)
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
        guard !suggestionRefreshQueued else { return }
        suggestionRefreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.suggestionRefreshQueued = false
            guard self.viewIfLoaded?.window != nil else { return }
            self.refreshSuggestions()
        }
    }

    private func refreshSuggestions() {
        // Fixed strip height. The settings entry only occupies the strip when no
        // candidate exists, so the three autocomplete slots never squeeze or shift.
        suggestionBar.isHidden = panel != .keys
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
        suggestionBindings = (before?.isEmpty == false ? suggestionEngine.suggestions(
            before: before, after: after, selection: selection, limit: 3) : [])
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
            voiceControlTapped()
            return
        }
        // A mic tap always means record now, never paste a previously prepared result.
        show(.voice)
        beginVoice()
    }

    private func buildVoice() {
        let automatic = UILabel()
        automatic.text = "Auto-detect • English, Hindi, Gujarati"
        automatic.font = .systemFont(ofSize: 12, weight: .medium)
        automatic.textColor = .secondaryLabel
        automatic.textAlignment = .center
        automatic.adjustsFontSizeToFitWidth = true
        automatic.minimumScaleFactor = 0.8
        bodyStack.addArrangedSubview(automatic)
        let capture = UIView()
        capture.backgroundColor = .tertiarySystemFill
        capture.layer.cornerRadius = 8
        capture.clipsToBounds = true
        let captureHeight = capture.heightAnchor.constraint(equalToConstant: 50)
        captureHeight.priority = .defaultHigh
        captureHeight.isActive = true
        voiceCaptureView = capture
        bodyStack.addArrangedSubview(capture)
        let status = UILabel()
        status.numberOfLines = 3
        status.font = .systemFont(ofSize: 13, weight: .medium)
        status.textAlignment = .center
        status.textColor = .secondaryLabel
        voiceStatus = status
        bodyStack.addArrangedSubview(status)
        let control = key("Record", special: true) { [weak self] in self?.voiceControlTapped() }
        voiceControl = control
        let abc = key("ABC", special: true) { [weak self] in self?.show(.keys) }
        abc.widthAnchor.constraint(equalToConstant: 72).isActive = true
        bodyStack.addArrangedSubview(row([abc, control], height: 42, equal: false))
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
        case .starting, .processing: stopVoice(); updateVoiceState(.idle)
        case .idle, .failed: beginVoice()
        }
    }

    private func beginVoice() {
        guard panel == .voice, let capture = voiceCaptureView, hasFullAccess,
              voiceSession?.busy != true else { return }
        pendingVoice = nil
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
            session.start(in: capture, language: .automatic, onState: { [weak self] state in
                guard let self = self, self.panel == .voice, self.voiceToken == token else { return }
                self.updateVoiceState(state)
            }, onResult: { [weak self] text in
                guard let self = self, self.panel == .voice, self.voiceToken == token else { return }
                let destination = self.voiceDestination
                // Stop was an explicit request to dictate. Auto-insert only at the unchanged cursor.
                if let destination = destination, destination.contextIsKnown,
                   self.currentVoiceDestination == destination {
                    self.show(.keys)
                    self.type(text)
                    self.feedback.selectionChanged()
                } else {
                    self.pendingVoice = text
                    self.updateVoiceState(.idle)
                }
            })
        }
    }

    private func updateVoiceState(_ state: KeyboardVoiceSession.State) {
        voiceState = state
        switch state {
        case .starting:
            voiceStatus?.text = "Starting microphone…"
            voiceControl?.setTitle("Cancel", for: .normal)
        case .recording:
            voiceStatus?.text = "Listening… Tap Stop when finished."
            voiceControl?.setTitle("Stop", for: .normal)
        case .processing:
            voiceStatus?.text = "Transcribing locally…"
            voiceControl?.setTitle("Cancel", for: .normal)
        case .idle:
            voiceStatus?.text = pendingVoice ?? "Tap Record to dictate. No audio leaves your phone."
            voiceControl?.setTitle(pendingVoice == nil ? "Record" : "Insert", for: .normal)
        case .failed(let message):
            voiceStatus?.text = message
            voiceControl?.setTitle("Retry", for: .normal)
        }
        voiceButton.setImage(UIImage(systemName: state == .recording ? "stop.circle.fill" : "mic"), for: .normal)
        voiceButton.tintColor = state == .recording ? .systemRed : .label
        voiceButton.accessibilityLabel = state == .recording ? "Stop recording" : "Voice typing"
    }

    private func stopVoice() {
        voiceToken = UUID()
        voiceSession?.cancel()
        voiceDestination = nil
        pendingVoice = nil
        voiceState = .idle
        voiceButton.setImage(UIImage(systemName: "mic"), for: .normal)
        voiceButton.tintColor = .label
        voiceButton.accessibilityLabel = "Voice typing"
    }

    private func captureIfChanged() {
        let result = engine.poll(access: hasFullAccess, clipboard: clipboard)
        if result == .captured || result == .imported { refreshHistory() }
        else if result == .storageFailed { showFailure(result.failureMessage ?? "History storage unavailable.") }
    }

    private func pasteText() {
        wordTracker.reset()
        // A voice transcript explicitly sent from the app is the current typed
        // pasteboard item. The mic always starts recording; only Paste imports it.
        if hasFullAccess, VoiceTransfer.hasPending {
            guard let transcript = VoiceTransfer.take() else {
                showFailure("Voice transcript expired or unavailable. Record again.")
                updateActions()
                return
            }
            type(transcript)
            UIDevice.current.playInputClick()
            feedback.selectionChanged()
            updateActions()
            return
        }
        let result = engine.paste(access: hasFullAccess, clipboard: clipboard) { [weak self] text in
            self?.textDocumentProxy.insertText(text)
        }
        if result == .pasted || result == .pastedNotSaved {
            UIDevice.current.playInputClick()
            feedback.selectionChanged()
        }
        if let failure = result.failureMessage { showFailure(failure) }
        refreshHistory()
        refreshSuggestions()
    }

    private func copyText() {
        let result = engine.copy(access: hasFullAccess,
                                 selection: hasFullAccess ? textDocumentProxy.selectedText : nil,
                                 clipboard: clipboard)
        if result == .copied || result == .copiedNotSaved {
            UIDevice.current.playInputClick()
            feedback.selectionChanged()
        }
        if let failure = result.failureMessage { showFailure(failure) }
        refreshHistory()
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

    private func refreshHistory(force: Bool = false) {
        _ = store.reload()
        selected.formIntersection(Set(store.items.map(\.id)))
        // Keep a consistent immutable snapshot until a drag/tap has finished.
        // A recopy that keeps the same row count still changes the snapshot.
        if force || (!table.isTracking && !table.isDragging && !table.isDecelerating && pendingRowTap == nil) {
            if presentation.update(store.items) || force { table.reloadData() }
        }
        empty.isHidden = !presentation.rows.isEmpty
        empty.text = !hasFullAccess ? "Enable Full Access to save copied text" :
            (store.lastError == nil ? "Copy text to start your history" : "History is temporarily unavailable")
        updateActions()
    }

    private func show(_ newPanel: Panel) {
        if panel == .voice && newPanel != .voice { stopVoice() }
        stopDeleting()
        hidePreview()
        pendingRowTap = nil
        letterKeys.removeAll()
        shiftKeyButton = nil
        if newPanel != .emoji { emojiSearching = false; emojiQuery = "" }
        if newPanel != .history { selecting = false; selected.removeAll() }
        panel = newPanel
        bodyStack.arrangedSubviews.forEach { bodyStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        switch panel {
        case .keys: buildKeys()
        case .emoji: buildEmoji()
        case .voice: buildVoice()
        case .wordSettings: buildWordSettings()
        case .history:
            bodyStack.addArrangedSubview(table)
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
        b.layer.shadowColor = UIColor.black.cgColor
        b.layer.shadowOpacity = 0.10
        b.layer.shadowOffset = CGSize(width: 0, height: 1)
        b.layer.shadowRadius = 0
        let normalColor = b.backgroundColor
        let pop = !special && icon == nil && title.count == 1
        b.addAction(UIAction { [weak self, weak b] _ in
            guard let self = self, let b = b else { return }
            UIDevice.current.playInputClick()
            self.feedback.selectionChanged()
            b.backgroundColor = .systemGray3
            if pop { self.showPreview(b.currentTitle ?? title, over: b) }
        }, for: .touchDown)
        b.addAction(UIAction { [weak self, weak b] _ in
            // Deliver the text before doing visual cleanup.
            action()
            self?.hidePreview()
            b?.backgroundColor = normalColor
        }, for: .touchUpInside)
        b.addAction(UIAction { [weak self, weak b] _ in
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
            label.layer.shadowColor = UIColor.black.cgColor
            label.layer.shadowOpacity = 0.22
            label.layer.shadowRadius = 5
            label.layer.shadowOffset = CGSize(width: 0, height: 2)
            label.layer.borderWidth = 0.5
            label.layer.borderColor = UIColor.separator.cgColor
            label.layer.masksToBounds = false
            label.isUserInteractionEnabled = false
            label.isAccessibilityElement = false
            view.addSubview(label)
            preview = label
        }
        label.text = text
        let width = max(48, rect.width + 13)
        label.frame = CGRect(x: max(2, min(rect.midX - width / 2, view.bounds.width - width - 2)),
                             y: max(1, rect.minY - 60), width: width, height: 61)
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

    private func applyAutoCapitalization() {
        guard !symbols, !capsLock else { return }
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        switch textDocumentProxy.autocapitalizationType ?? .sentences {
        case .allCharacters: shift = true
        case .words: shift = before.isEmpty || before.last?.isWhitespace == true
        case .sentences:
            let trimmed = before.trimmingCharacters(in: .whitespaces)
            shift = trimmed.isEmpty || trimmed.last == "\n" ||
                (before.last?.isWhitespace == true && (trimmed.last == "." || trimmed.last == "?" || trimmed.last == "!"))
        default: shift = false
        }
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
        // Normal letter taps do not pre-read host document context. The transient
        // token is verified at a boundary and against coalesced context updates.
        let proxy = textDocumentProxy
        var learnedCandidate: String?
        if learn && learnedWords.enabled && panel == .keys && !symbols {
            if text.count == 1, text.first?.isLetter == true {
                wordTracker.appendOwnLetter(text)
            } else {
                learnedCandidate = wordTracker.finishBeforeBoundary(text, before: proxy.documentContextBeforeInput,
                    after: proxy.documentContextAfterInput, selection: proxy.selectedText,
                    documentID: proxy.documentIdentifier, eligible: allowsSuggestions)
            }
        } else { wordTracker.reset() }
        let edit = KeyboardTypingRules.edit(for: text, sentenceCapitalization: text == " " && proxy.autocapitalizationType == .sentences) {
            (proxy.documentContextBeforeInput, proxy.selectedText)
        }
        switch edit {
        case .insert(let exactText): proxy.insertText(exactText)
        case .replacePreviousSpaceWithPeriod:
            proxy.deleteBackward()
            proxy.insertText(". ")
        }
        if let word = learnedCandidate, learnedWords.record(word) { queueLearningRankingRefresh() }
        if panel == .keys && !symbols && !capsLock {
            let oldShift = shift
            if let next = KeyboardTypingRules.shiftAfterSingleLetter(text, allCharacters: proxy.autocapitalizationType == .allCharacters) {
                shift = next
            } else {
                applyAutoCapitalization()
            }
            if oldShift != shift { refreshLetterKeys() }
        }
        queueSuggestionRefresh()
    }

    private func buildKeys() {
        let first = symbols ? (moreSymbols ? "[]{}#%^*+=" : "1234567890") : "qwertyuiop"
        let second = symbols ? (moreSymbols ? "_\\|~<>€£¥" : "-/:;()$&@") : "asdfghjkl"
        let third = symbols ? (moreSymbols ? ".,?!'\u{0022}:" : ".,?!'\u{0022}") : "zxcvbnm"
        let make: (Character) -> UIButton = { [weak self] c in
            guard let self = self else { return UIButton() }
            let button = self.key(self.displayCharacter(c)) { [weak self] in
                guard let self = self else { return }
                self.type(self.displayCharacter(c), learn: true)
            }
            if !self.symbols { self.letterKeys.append((button, c)) }
            return button
        }
        bodyStack.addArrangedSubview(row(first.map(make)))
        let middle = row(second.map(make))
        let padded = UIStackView(arrangedSubviews: [UIView(), middle, UIView()])
        padded.axis = .horizontal
        padded.arrangedSubviews.first?.widthAnchor.constraint(equalToConstant: 12).isActive = true
        padded.arrangedSubviews.last?.widthAnchor.constraint(equalToConstant: 12).isActive = true
        bodyStack.addArrangedSubview(padded)
        let shiftKey = key(symbols ? (moreSymbols ? "123" : "#+=") : "Shift",
                           icon: symbols ? nil : (capsLock ? "capslock.fill" : shift ? "shift.fill" : "shift"),
                           special: true) { [weak self] in self?.toggleShift() }
        shiftKeyButton = shiftKey
        let thirdRow = row([shiftKey] + third.map(make) + [backspace()], equal: true)
        bodyStack.addArrangedSubview(thirdRow)
        let bottom = bottomRow(history: false)
        bodyStack.addArrangedSubview(bottom)
        if let firstRow = bodyStack.arrangedSubviews.first {
            for sibling in bodyStack.arrangedSubviews.dropFirst() {
                sibling.heightAnchor.constraint(equalTo: firstRow.heightAnchor).isActive = true
            }
        }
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
            shiftKeyButton?.setImage(UIImage(systemName: capsLock ? "capslock.fill" : shift ? "shift.fill" : "shift"), for: .normal)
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
        let done = key("ABC", special: true) { [weak self] in
            guard let self = self else { return }
            if self.emojiSearching { self.emojiSearching = false; self.show(.emoji) }
            else { self.show(.keys) }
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
            bodyStack.addArrangedSubview(bottomRow(history: true))
        }
        refreshEmojiResults()
    }

    private func refreshEmojiResults() {
        emojiResults = emojiCatalog.search(emojiQuery, aliases: emojiAliases.values)
        emojiSearchButton?.setTitle("  " + (emojiQuery.isEmpty ? "Search emoji" : emojiQuery), for: .normal)
        emojiCollection?.reloadData()
        if !emojiResults.isEmpty { emojiCollection?.setContentOffset(.zero, animated: false) }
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
        let done = key("Done", special: true) { [weak self] in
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
        let space = key("ClipHistory") { [weak self] in self?.type(" ", learn: true) }
        space.accessibilityLabel = "Space"
        space.accessibilityHint = "Hold and drag to move the cursor"
        let drag = UILongPressGestureRecognizer(target: self, action: #selector(moveCursor(_:)))
        drag.minimumPressDuration = 0.20
        drag.allowableMovement = 14
        space.addGestureRecognizer(drag)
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

    @objc private func moveCursor(_ gesture: UILongPressGestureRecognizer) {
        guard let v = gesture.view else { return }
        let x = gesture.location(in: view).x
        switch gesture.state {
        case .began:
            wordTracker.reset()
            dragX = x
            hidePreview()
            v.backgroundColor = .systemGray3
            (v as? UIButton)?.setTitle(" ", for: .normal)
            feedback.selectionChanged()
        case .changed:
            let steps = Int((x - dragX) / 6)
            if steps != 0 {
                textDocumentProxy.adjustTextPosition(byCharacterOffset: steps)
                dragX += CGFloat(steps) * 6
                feedback.selectionChanged()
                queueSuggestionRefresh()
            }
        case .ended, .cancelled, .failed:
            v.backgroundColor = .systemBackground
            (v as? UIButton)?.setTitle("ClipHistory", for: .normal)
            refreshSuggestions()
        default: break
        }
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
            deleteCharacter()
            let t = Timer(timeInterval: 0.085, repeats: true) { [weak self] _ in self?.deleteCharacter() }
            RunLoop.main.add(t, forMode: .common)
            deleteTimer = t
        } else if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
            stopDeleting()
        }
    }

    private func deleteCharacter() {
        wordTracker.reset()
        textDocumentProxy.deleteBackward()
        if panel == .keys && !symbols && !capsLock {
            let oldShift = shift
            applyAutoCapitalization()
            if oldShift != shift { refreshLetterKeys() }
        }
        queueSuggestionRefresh()
    }

    private func stopDeleting() { deleteTimer?.invalidate(); deleteTimer = nil }

    private func toggleSelection() {
        if selecting && !selected.isEmpty {
            guard store.remove(ids: selected) else {
                showFailure(ClipboardOutcome.storageFailed.failureMessage ?? "Could not delete clips.")
                return
            }
            selected.removeAll()
            selecting = false
        } else { selecting.toggle(); selected.removeAll() }
        refreshHistory(force: true)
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
        cell.accessibilityHint = selecting ? "Select for deletion" : "Insert full text at cursor"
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
            guard self.store.remove(ids: [id]) else {
                complete(false); self.showFailure(ClipboardOutcome.storageFailed.failureMessage ?? "Could not delete clip."); return
            }
            self.selected.remove(id)
            self.pendingRowTap = nil
            complete(true)
            DispatchQueue.main.async { [weak self] in self?.refreshHistory(force: true) }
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
        guard let displayed = displayed, store.reload(),
              let item = HistoryPresentation.resolve(displayed, in: store.items) else {
            showFailure("Clip changed or was removed. Select it again.")
            refreshHistory(force: true)
            return
        }
        if selecting {
            if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
            refreshHistory(force: true)
        } else {
            // Use the full exact string associated with the displayed cell, never
            // the current positional index. No clipping or normalization.
            textDocumentProxy.insertText(item.text)
            UIDevice.current.playInputClick()
            feedback.selectionChanged()
            refreshHistory()
            refreshSuggestions()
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
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { emojiResults.count }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "emoji", for: indexPath) as! EmojiKeyCell
        let entry = emojiResults[indexPath.item]
        cell.entry = entry
        cell.label.text = entry.emoji
        cell.accessibilityLabel = entry.name
        return cell
    }
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard let cell = collectionView.cellForItem(at: indexPath) as? EmojiKeyCell,
              let entry = cell.entry else { return }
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
