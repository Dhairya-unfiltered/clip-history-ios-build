import UIKit
import UniformTypeIdentifiers

final class KeyboardViewController: UIInputViewController {
    private enum Panel { case keys, history, emoji }
    private let store = HistoryStore.shared
    private let toolbar = UIStackView()
    private let bodyStack = UIStackView()
    private let table = UITableView(frame: .zero, style: .plain)
    private let empty = UILabel()
    private let clipboardButton = UIButton(type: .system)
    private let lettersButton = UIButton(type: .system)
    private let emojiButton = UIButton(type: .system)
    private let editButton = UIButton(type: .system)
    private let pasteControl: UIPasteControl = {
        var configuration = UIPasteControl.Configuration()
        configuration.displayMode = .iconOnly
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = .tertiarySystemFill
        configuration.baseForegroundColor = .label
        return UIPasteControl(configuration: configuration)
    }()
    private let pasteReceiver = PasteReceiverView()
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
    private var lastCount: Int? = UserDefaults.standard.object(forKey: "keyboard-last-pasteboard-count") as? Int
    private var dragX: CGFloat = 0
    private var copyButton: UIButton?
    private let emojis = Array("😀😃😄😁😆😅😂🤣🥹😊🙂🙃😉😍🥰😘😎🤔🤩😴😭😤😅😇🤗😬🙌👏👍👎🤝🙏💪✌️🤞👀❤️🧡💛💚💙💜🤍🖤🔥✨🎉💯✅🚀💻📱📋📌☕🍕🎂🌙☀️🌈🎵⭐️").map(String.init)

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
        configureTool(clipboardButton, icon: "doc.on.clipboard", title: "History") { [weak self] in self?.show(.history) }
        configureTool(emojiButton, icon: "face.smiling", title: "Emoji") { [weak self] in self?.show(.emoji) }
        configureTool(editButton, icon: "checkmark.circle", title: "Select clips") { [weak self] in self?.toggleSelection() }
        toolbar.addArrangedSubview(lettersButton)
        toolbar.addArrangedSubview(clipboardButton)
        toolbar.addArrangedSubview(emojiButton)
        toolbar.addArrangedSubview(UIView())
        toolbar.addArrangedSubview(editButton)
        let copy = UIButton(type: .system)
        configureTool(copy, icon: "doc.on.doc", title: "Copy selected text") { [weak self] in self?.copyText() }
        copyButton = copy
        toolbar.addArrangedSubview(copy)
        // Native paste control inserts at the caret; it isn't used to capture history.
        pasteControl.target = pasteReceiver
        pasteControl.accessibilityLabel = "Paste at cursor"
        pasteControl.widthAnchor.constraint(equalToConstant: 46).isActive = true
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
        button.widthAnchor.constraint(equalToConstant: 42).isActive = true
        button.heightAnchor.constraint(equalToConstant: 34).isActive = true
        button.layer.cornerRadius = 8
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    }

    private func updateActions() {
        copyButton?.isEnabled = hasFullAccess && !(textDocumentProxy.selectedText ?? "").isEmpty
        pasteControl.isEnabled = hasFullAccess
        lettersButton.backgroundColor = panel == .keys ? .tertiarySystemFill : .clear
        clipboardButton.backgroundColor = panel == .history ? .tertiarySystemFill : .clear
        emojiButton.backgroundColor = panel == .emoji ? .tertiarySystemFill : .clear
        editButton.isHidden = panel != .history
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
           let data = board.data(forPasteboardType: HistoryStore.transferType),
           let rows = try? JSONDecoder().decode([HistoryItem].self, from: data) {
            store.importHistory(rows)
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
        if newPanel != .history { selecting = false; selected.removeAll() }
        panel = newPanel
        bodyStack.arrangedSubviews.forEach { bodyStack.removeArrangedSubview($0); $0.removeFromSuperview() }
        switch panel {
        case .keys: buildKeys()
        case .emoji: buildEmoji()
        case .history:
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
        b.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return b
    }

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
        let scroll = UIScrollView()
        let grid = UIStackView()
        grid.axis = .vertical
        grid.spacing = 4
        grid.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            grid.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            grid.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            grid.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor)
        ])
        for i in stride(from: 0, to: emojis.count, by: 8) {
            var buttons: [UIView] = emojis[i..<min(i+8,emojis.count)].map { emoji in
                key(emoji) { [weak self] in self?.type(emoji) }
            }
            while buttons.count < 8 { buttons.append(UIView()) }
            grid.addArrangedSubview(row(buttons, height: 42))
        }
        bodyStack.addArrangedSubview(scroll)
        bodyStack.addArrangedSubview(bottomRow(history: true))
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
        mode.widthAnchor.constraint(equalToConstant: 50).isActive = true
        keys.append(mode)
        let space = key("space") { [weak self] in self?.type(" ") }
        space.accessibilityHint = "Hold and drag to move the cursor"
        let drag = UILongPressGestureRecognizer(target: self, action: #selector(moveCursor(_:)))
        drag.minimumPressDuration = 0.3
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
        let x = gesture.location(in: v).x
        if gesture.state == .began { dragX = x }
        if gesture.state == .changed {
            let steps = Int((x - dragX) / 12)
            if steps != 0 {
                textDocumentProxy.adjustTextPosition(byCharacterOffset: steps)
                dragX += CGFloat(steps) * 12
            }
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
