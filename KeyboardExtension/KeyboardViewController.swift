import UIKit
import UniformTypeIdentifiers

private final class ClickInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

final class KeyboardViewController: UIInputViewController {
    private enum Panel { case keys, history, emoji }
    private let store = HistoryStore.shared
    private let toolbar = UIStackView()
    private let bodyStack = UIStackView()
    private let table = UITableView(frame: .zero, style: .plain)
    private let empty = UILabel()
    private let clipboardButton = UIButton(type: .system)
    private let lettersButton = UIButton(type: .system)
    private let editButton = UIButton(type: .system)
    private let floatingButton = UIButton(type: .system)
    private let pasteControl: UIPasteControl = {
        var configuration = UIPasteControl.Configuration()
        configuration.displayMode = .labelOnly
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = .tertiarySystemFill
        configuration.baseForegroundColor = .label
        return UIPasteControl(configuration: configuration)
    }()
    private let pasteReceiver = PasteReceiverView()
    private var panel: Panel = .keys
    private var selecting = false
    private var showingFloatingHelp = false
    private var floatingHelpLabel: UILabel?
    private var selected = Set<UUID>()
    private var shift = false
    private var capsLock = false
    private var lastShiftTap = Date.distantPast
    private var symbols = false
    private var moreSymbols = false
    private var timer: Timer?
    private var deleteTimer: Timer?
    private var lastCount: Int? = UserDefaults.standard.object(forKey: "keyboard-last-pasteboard-count") as? Int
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

    override func loadView() {
        view = ClickInputView(frame: .zero, inputViewStyle: .keyboard)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .secondarySystemBackground
        let height = view.heightAnchor.constraint(equalToConstant: 292)
        height.priority = UILayoutPriority(999)
        height.isActive = true

        toolbar.axis = .horizontal
        toolbar.alignment = .center
        toolbar.spacing = 4
        bodyStack.axis = .vertical
        bodyStack.spacing = 5
        bodyStack.distribution = .fill
        let root = UIStackView(arrangedSubviews: [toolbar, bodyStack])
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

        configureTool(lettersButton, icon: "keyboard", title: "Letters") { [weak self] in self?.show(.keys) }
        configureTool(clipboardButton, icon: "clock.arrow.circlepath", title: "History") { [weak self] in self?.show(.history) }
        configureTool(editButton, icon: "checkmark.circle", title: "Select clips") { [weak self] in self?.toggleSelection() }
        toolbar.addArrangedSubview(lettersButton)
        toolbar.addArrangedSubview(clipboardButton)
        toolbar.addArrangedSubview(UIView())
        toolbar.addArrangedSubview(editButton)
        configureTool(floatingButton, icon: "pip.enter", title: "Floating capture and transfer") { [weak self] in
            self?.showFloatingHelp()
        }
        toolbar.addArrangedSubview(floatingButton)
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
        // Native paste control inserts at the caret; it isn't used to capture history.
        pasteControl.target = pasteReceiver
        pasteControl.accessibilityLabel = "Paste at cursor"
        pasteControl.widthAnchor.constraint(equalToConstant: 68).isActive = true
        pasteControl.heightAnchor.constraint(equalToConstant: 32).isActive = true
        toolbar.addArrangedSubview(pasteControl)
        pasteReceiver.onReceiveText = { [weak self] text in
            guard let self = self else { return }
            self.textDocumentProxy.insertText(text)
            if self.hasFullAccess { self.store.capture(text); self.refreshHistory() }
        }
        pasteReceiver.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pasteReceiver)
        NSLayoutConstraint.activate([
            pasteReceiver.widthAnchor.constraint(equalToConstant: 1),
            pasteReceiver.heightAnchor.constraint(equalToConstant: 1),
            pasteReceiver.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            pasteReceiver.trailingAnchor.constraint(equalTo: view.trailingAnchor)
        ])

        table.dataSource = self
        table.delegate = self
        table.register(UITableViewCell.self, forCellReuseIdentifier: "clip")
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
        if panel == .keys { show(.keys) }
        timer?.invalidate()
        let t = Timer(timeInterval: 0.7, repeats: true) { [weak self] _ in
            self?.captureIfChanged()
            if self?.panel == .history { self?.refreshHistory() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        updateActions()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        timer?.invalidate(); timer = nil
        stopDeleting()
        hidePreview()
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        updateActions()
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        updateActions()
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
        copyButton?.isEnabled = hasFullAccess && !(textDocumentProxy.selectedText ?? "").isEmpty
        pasteControl.isEnabled = hasFullAccess
        lettersButton.backgroundColor = panel == .keys ? .tertiarySystemFill : .clear
        clipboardButton.backgroundColor = panel == .history ? .tertiarySystemFill : .clear
        editButton.isHidden = panel != .history
        floatingButton.isHidden = panel != .history
        let icon = selecting ? (selected.isEmpty ? "xmark.circle" : "trash") : "checkmark.circle"
        editButton.setImage(UIImage(systemName: icon), for: .normal)
        editButton.accessibilityLabel = selecting ? (selected.isEmpty ? "Cancel selection" : "Delete selected clips") : "Select clips"
        editButton.tintColor = selecting && !selected.isEmpty ? .systemRed : .label
    }

    private func captureIfChanged() {
        guard hasFullAccess else { return }
        let board = UIPasteboard.general
        let count = board.changeCount
        guard count != lastCount else { return }
        lastCount = count
        UserDefaults.standard.set(count, forKey: "keyboard-last-pasteboard-count")
        if board.contains(pasteboardTypes: [HistoryStore.transferType]),
           let data = board.data(forPasteboardType: HistoryStore.transferType) {
            if let transfer = try? JSONDecoder().decode(HistoryTransfer.self, from: data) {
                if transfer.origin != "keyboard" {
                    store.importHistory(transfer.items, deleted: transfer.deletions ?? [:])
                    emojiAliases.replace(transfer.emojiAliases)
                }
                if panel == .emoji { refreshEmojiResults() }
            } else if let rows = try? JSONDecoder().decode([HistoryItem].self, from: data) {
                store.importHistory(rows)
            }
            table.reloadData()
            refreshHistory()
            return
        }
        guard board.hasStrings || board.hasURLs,
              let text = board.string ?? board.url?.absoluteString, !text.isEmpty else { return }
        store.capture(text)
        table.reloadData()
        refreshHistory()
    }

    private func showFloatingHelp() {
        showingFloatingHelp.toggle()
        show(.history)
    }

    private func floatingHelpRow() -> UIStackView {
        let label = UILabel()
        label.text = "Open ClipHistory from your Home Screen, then tap PiP."
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabel
        label.numberOfLines = 2
        floatingHelpLabel = label
        var views: [UIView] = [label]
        if !store.usesSharedContainer && hasFullAccess {
            let send = UIButton(type: .system)
            send.setTitle("Send to app", for: .normal)
            send.titleLabel?.font = .systemFont(ofSize: 12, weight: .medium)
            send.accessibilityHint = "Replaces the clipboard with a local history transfer. Open the app to import."
            send.addAction(UIAction { [weak self] _ in
                self?.sendHistoryToApp()
                self?.floatingHelpLabel?.text = "History transfer prepared. Open ClipHistory to import."
            }, for: .touchUpInside)
            send.widthAnchor.constraint(equalToConstant: 94).isActive = true
            views.append(send)
        }
        let close = UIButton(type: .system)
        close.setImage(UIImage(systemName: "xmark"), for: .normal)
        close.tintColor = .secondaryLabel
        close.accessibilityLabel = "Close floating capture help"
        close.widthAnchor.constraint(equalToConstant: 28).isActive = true
        close.addAction(UIAction { [weak self] _ in self?.showFloatingHelp() }, for: .touchUpInside)
        views.append(close)
        return row(views, height: 48, equal: false)
    }

    private func sendHistoryToApp() {
        guard hasFullAccess else { return }
        store.reload()
        let transfer = HistoryTransfer(items: store.items, emojiAliases: [:], origin: "keyboard", deletions: store.deletionRecords)
        guard let data = try? JSONEncoder().encode(transfer) else { return }
        var entry: [String: Any] = [HistoryStore.transferType: data]
        if let first = store.items.first { entry[UTType.utf8PlainText.identifier] = first.text }
        let board = UIPasteboard.general
        board.setItems([entry], options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(600)])
        lastCount = board.changeCount
        UserDefaults.standard.set(board.changeCount, forKey: "keyboard-last-pasteboard-count")
    }

    private func copyText() {
        guard hasFullAccess, let text = textDocumentProxy.selectedText, !text.isEmpty else { return }
        UIPasteboard.general.string = text
        lastCount = UIPasteboard.general.changeCount
        UserDefaults.standard.set(UIPasteboard.general.changeCount, forKey: "keyboard-last-pasteboard-count")
        store.capture(text)
        refreshHistory()
    }

    private func refreshHistory() {
        let old = store.items
        store.reload()
        selected.formIntersection(Set(store.items.map(\.id)))
        if old != store.items || table.numberOfRows(inSection: 0) != store.items.count {
            table.reloadData()
        }
        empty.isHidden = !store.items.isEmpty
        empty.text = hasFullAccess ? "Copy text to start your history" : "Enable Full Access to save copied text"
        updateActions()
    }

    private func show(_ newPanel: Panel) {
        stopDeleting()
        hidePreview()
        if newPanel != .emoji { emojiSearching = false; emojiQuery = "" }
        if newPanel != .history { selecting = false; selected.removeAll(); showingFloatingHelp = false }
        panel = newPanel
        bodyStack.arrangedSubviews.forEach { bodyStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        switch panel {
        case .keys: buildKeys()
        case .emoji: buildEmoji()
        case .history:
            if showingFloatingHelp { bodyStack.addArrangedSubview(floatingHelpRow()) }
            bodyStack.addArrangedSubview(table)
            table.reloadData()
            bodyStack.addArrangedSubview(bottomRow(history: true))
            refreshHistory()
        }
        updateActions()
    }

    private func key(_ title: String, icon: String? = nil, special: Bool = false, action: @escaping () -> Void) -> UIButton {
        let b = UIButton(type: .system)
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
            self.feedback.prepare()
            b.backgroundColor = .systemGray3
            if pop { self.showPreview(title, over: b) }
        }, for: .touchDown)
        b.addAction(UIAction { [weak self, weak b] _ in
            self?.hidePreview()
            b?.backgroundColor = normalColor
            action()
        }, for: .touchUpInside)
        b.addAction(UIAction { [weak self, weak b] _ in
            self?.hidePreview()
            b?.backgroundColor = normalColor
        }, for: [.touchCancel, .touchUpOutside, .touchDragExit])
        return b
    }

    private func showPreview(_ text: String, over button: UIView) {
        hidePreview()
        let rect = button.convert(button.bounds, to: view)
        let label = UILabel()
        label.text = text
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
        let width = max(48, rect.width + 13)
        label.frame = CGRect(x: max(2, min(rect.midX - width / 2, view.bounds.width - width - 2)),
                             y: max(1, rect.minY - 60), width: width, height: 61)
        view.addSubview(label)
        preview = label
    }

    private func hidePreview() { preview?.removeFromSuperview(); preview = nil }

    private func row(_ views: [UIView], height: CGFloat? = nil, equal: Bool = true) -> UIStackView {
        let stack = UIStackView(arrangedSubviews: views)
        stack.axis = .horizontal
        stack.spacing = 4
        stack.distribution = equal ? .fillEqually : .fill
        if let h = height { stack.heightAnchor.constraint(equalToConstant: h).isActive = true }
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

    private func type(_ text: String) {
        let before = textDocumentProxy.documentContextBeforeInput ?? ""
        // Standard double-space shortcut, only in ordinary sentence-capitalized fields.
        if text == " ", textDocumentProxy.autocapitalizationType == .sentences,
           before.last == " ", before.dropLast().last?.isLetter == true,
           (textDocumentProxy.selectedText ?? "").isEmpty {
            textDocumentProxy.deleteBackward()
            textDocumentProxy.insertText(". ")
        } else {
            textDocumentProxy.insertText(text)
        }
        if panel == .keys && !symbols && !capsLock {
            let oldShift = shift
            applyAutoCapitalization()
            if oldShift != shift { show(.keys) }
        }
    }

    private func buildKeys() {
        let first = symbols ? (moreSymbols ? "[]{}#%^*+=" : "1234567890") : "qwertyuiop"
        let second = symbols ? (moreSymbols ? "_\\|~<>€£¥" : "-/:;()$&@") : "asdfghjkl"
        let third = symbols ? (moreSymbols ? ".,?!'\u{0022}:" : ".,?!'\u{0022}") : "zxcvbnm"
        let make: (Character) -> UIButton = { [weak self] c in
            let value = self?.shift == true && self?.symbols == false ? String(c).uppercased() : String(c)
            return self?.key(value) { [weak self] in self?.type(value) } ?? UIButton()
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

    private func toggleShift() {
        if symbols { moreSymbols.toggle() }
        else {
            let now = Date()
            if now.timeIntervalSince(lastShiftTap) < 0.35 && shift { capsLock = true }
            else { shift.toggle(); capsLock = false }
            lastShiftTap = now
        }
        show(.keys)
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
            let height = grid.heightAnchor.constraint(equalToConstant: 45)
            height.priority = UILayoutPriority(999)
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
            bodyStack.addArrangedSubview(row(buttons, height: 34))
        }
        let space = key("space") { [weak self] in self?.emojiQuery.append(" "); self?.refreshEmojiResults() }
        let done = key("Done", special: true) { [weak self] in
            self?.emojiSearching = false; self?.show(.emoji)
        }
        done.widthAnchor.constraint(equalToConstant: 72).isActive = true
        bodyStack.addArrangedSubview(row([space, done], height: 34, equal: false))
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
        let space = key("ClipHistory") { [weak self] in self?.type(" ") }
        space.accessibilityLabel = "Space"
        space.accessibilityHint = "Hold and drag to move the cursor"
        let drag = UILongPressGestureRecognizer(target: self, action: #selector(moveCursor(_:)))
        drag.minimumPressDuration = 0.20
        drag.allowableMovement = 14
        space.addGestureRecognizer(drag)
        keys.append(space)
        let enter = key("Return", icon: "return", special: true) { [weak self] in self?.type("\n") }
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
            }
        case .ended, .cancelled, .failed:
            v.backgroundColor = .systemBackground
            (v as? UIButton)?.setTitle("ClipHistory", for: .normal)
        default: break
        }
    }

    private func backspace() -> UIButton {
        let b = key("Backspace", icon: "delete.left", special: true) { [weak self] in self?.textDocumentProxy.deleteBackward() }
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(holdDelete(_:)))
        hold.minimumPressDuration = 0.35
        b.addGestureRecognizer(hold)
        return b
    }

    @objc private func holdDelete(_ gesture: UILongPressGestureRecognizer) {
        if gesture.state == .began {
            stopDeleting()
            textDocumentProxy.deleteBackward()
            let t = Timer(timeInterval: 0.085, repeats: true) { [weak self] _ in self?.textDocumentProxy.deleteBackward() }
            RunLoop.main.add(t, forMode: .common)
            deleteTimer = t
        } else if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
            stopDeleting()
        }
    }

    private func stopDeleting() { deleteTimer?.invalidate(); deleteTimer = nil }

    private func toggleSelection() {
        if selecting && !selected.isEmpty {
            store.remove(ids: selected)
            selected.removeAll()
            selecting = false
            table.reloadData()
        } else { selecting.toggle(); selected.removeAll() }
        table.reloadData()
        refreshHistory()
    }
}

extension KeyboardViewController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { store.items.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "clip", for: indexPath)
        let item = store.items[indexPath.row]
        var content = cell.defaultContentConfiguration()
        content.text = item.text
        content.textProperties.numberOfLines = 2
        content.textProperties.lineBreakMode = .byTruncatingTail
        cell.contentConfiguration = content
        cell.backgroundColor = .clear
        cell.accessoryType = selecting && selected.contains(item.id) ? .checkmark : .none
        cell.accessibilityHint = selecting ? "Select for deletion" : "Insert at cursor"
        return cell
    }

    func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !selecting, store.items.indices.contains(indexPath.row) else { return nil }
        let id = store.items[indexPath.row].id
        let action = UIContextualAction(style: .destructive, title: "Delete") { [weak self] _, _, complete in
            guard let self = self else { complete(false); return }
            self.store.remove(ids: [id])
            self.selected.remove(id)
            tableView.reloadData()
            self.refreshHistory()
            complete(true)
        }
        action.image = UIImage(systemName: "trash")
        let config = UISwipeActionsConfiguration(actions: [action])
        config.performsFirstActionWithFullSwipe = true
        return config
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard store.items.indices.contains(indexPath.row) else { return }
        let item = store.items[indexPath.row]
        if selecting {
            if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
            tableView.reloadRows(at: [indexPath], with: .none)
            updateActions()
        } else {
            textDocumentProxy.insertText(item.text)
        }
    }
}

private final class EmojiKeyCell: UICollectionViewCell {
    let label = UILabel()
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
        cell.label.text = entry.emoji
        cell.accessibilityLabel = entry.name
        return cell
    }
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard emojiResults.indices.contains(indexPath.item) else { return }
        UIDevice.current.playInputClick()
        feedback.selectionChanged()
        textDocumentProxy.insertText(emojiResults[indexPath.item].emoji)
        collectionView.deselectItem(at: indexPath, animated: false)
    }
    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        if emojiSearching { return CGSize(width: 44, height: 42) }
        return CGSize(width: max(28, floor((collectionView.bounds.width - 16) / 8)), height: 42)
    }
}
