import UIKit

final class KeyboardViewController: UIInputViewController {
    private let store = HistoryStore.shared
    private let tableView = UITableView(frame: .zero, style: .plain)
    private let statusLabel = UILabel()
    private let emptyLabel = UILabel()
    private let pasteReceiver = PasteReceiverView()
    private var clipboardPollTimer: Timer?
    private var observedChangeCount = UIPasteboard.general.changeCount

    override func viewDidLoad() {
        super.viewDidLoad()
        configureInterface()
        configurePasteboardObservation()
        reloadHistory()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        observedChangeCount = UIPasteboard.general.changeCount
        startClipboardPolling()
        reloadHistory()
        DispatchQueue.main.async { [weak self] in
            self?.captureCurrentClipboard()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        clipboardPollTimer?.invalidate()
        clipboardPollTimer = nil
    }

    deinit {
        clipboardPollTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    private func configureInterface() {
        view.backgroundColor = .secondarySystemBackground
        let keyboardHeight = view.heightAnchor.constraint(equalToConstant: 300)
        keyboardHeight.priority = UILayoutPriority(999)
        keyboardHeight.isActive = true

        let globeButton = UIButton(type: .system)
        globeButton.setImage(UIImage(systemName: "globe"), for: .normal)
        globeButton.accessibilityLabel = "Next Keyboard"
        globeButton.addTarget(self, action: #selector(nextKeyboard), for: .touchUpInside)
        globeButton.widthAnchor.constraint(equalToConstant: 42).isActive = true

        let titleLabel = UILabel()
        titleLabel.text = "Clipboard History"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true

        var pasteConfiguration = UIPasteControl.Configuration()
        pasteConfiguration.displayMode = .labelOnly
        pasteConfiguration.cornerStyle = .capsule
        pasteConfiguration.baseBackgroundColor = .systemBlue
        pasteConfiguration.baseForegroundColor = .white
        let pasteControl = UIPasteControl(configuration: pasteConfiguration)
        pasteControl.target = pasteReceiver
        pasteControl.accessibilityLabel = "Capture current clipboard"

        let clearButton = UIButton(type: .system)
        clearButton.setImage(UIImage(systemName: "trash"), for: .normal)
        clearButton.tintColor = .systemRed
        clearButton.accessibilityLabel = "Clear History"
        clearButton.addTarget(self, action: #selector(confirmClear), for: .touchUpInside)
        clearButton.widthAnchor.constraint(equalToConstant: 42).isActive = true

        let spacer = UIView()
        let topBar = UIStackView(arrangedSubviews: [globeButton, titleLabel, spacer, pasteControl, clearButton])
        topBar.axis = .horizontal
        topBar.alignment = .center
        topBar.spacing = 8
        topBar.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .preferredFont(forTextStyle: .caption1)
        statusLabel.adjustsFontForContentSizeCategory = true
        statusLabel.textColor = .secondaryLabel
        statusLabel.numberOfLines = 2
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "HistoryCell")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        tableView.separatorInset = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        tableView.backgroundColor = .clear
        tableView.keyboardDismissMode = .none
        tableView.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.text = "Copy text, then reopen this keyboard\nor tap Paste to capture it."
        emptyLabel.font = .preferredFont(forTextStyle: .body)
        emptyLabel.adjustsFontForContentSizeCategory = true
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.textAlignment = .center
        emptyLabel.numberOfLines = 0
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        pasteReceiver.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(topBar)
        view.addSubview(statusLabel)
        view.addSubview(tableView)
        view.addSubview(emptyLabel)
        view.addSubview(pasteReceiver)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
            topBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            topBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            topBar.heightAnchor.constraint(equalToConstant: 40),

            statusLabel.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 2),
            statusLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 14),
            statusLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -14),

            tableView.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 4),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: tableView.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: tableView.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: tableView.leadingAnchor, constant: 24),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: tableView.trailingAnchor, constant: -24),

            pasteReceiver.widthAnchor.constraint(equalToConstant: 1),
            pasteReceiver.heightAnchor.constraint(equalToConstant: 1),
            pasteReceiver.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pasteReceiver.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        pasteReceiver.onReceiveText = { [weak self] text in
            self?.record(text, sourceMessage: "Captured by Paste")
        }
    }

    private func configurePasteboardObservation() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(pasteboardChanged),
            name: UIPasteboard.changedNotification,
            object: UIPasteboard.general
        )
    }

    private func startClipboardPolling() {
        clipboardPollTimer?.invalidate()
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(checkForClipboardChange), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        clipboardPollTimer = timer
    }

    private func reloadHistory() {
        store.reload()
        tableView.reloadData()
        emptyLabel.isHidden = !store.items.isEmpty

        if !hasFullAccess {
            statusLabel.text = "Enable Allow Full Access in Settings to read the clipboard."
            statusLabel.textColor = .systemOrange
        } else if statusLabel.text?.isEmpty ?? true {
            statusLabel.text = "Tap an item to insert it."
            statusLabel.textColor = .secondaryLabel
        }
    }

    private func captureCurrentClipboard() {
        guard hasFullAccess else {
            reloadHistory()
            return
        }

        let pasteboard = UIPasteboard.general
        guard pasteboard.hasStrings || pasteboard.hasURLs else {
            statusLabel.text = "The current clipboard is not text."
            statusLabel.textColor = .secondaryLabel
            return
        }

        let clipboardText = pasteboard.string ?? pasteboard.url?.absoluteString
        guard let text = clipboardText, !text.isEmpty else {
            statusLabel.text = "Clipboard access was not granted. Use Paste or check iOS paste permissions."
            statusLabel.textColor = .systemOrange
            return
        }

        record(text, sourceMessage: "Captured current clipboard")
    }

    private func record(_ text: String, sourceMessage: String) {
        let inserted = store.capture(text)
        tableView.reloadData()
        emptyLabel.isHidden = !store.items.isEmpty
        statusLabel.text = inserted ? sourceMessage : "Already the newest item"
        statusLabel.textColor = inserted ? .systemGreen : .secondaryLabel
    }

    @objc private func nextKeyboard() {
        advanceToNextInputMode()
    }

    @objc private func pasteboardChanged() {
        observedChangeCount = UIPasteboard.general.changeCount
        captureCurrentClipboard()
    }

    @objc private func checkForClipboardChange() {
        let changeCount = UIPasteboard.general.changeCount
        guard changeCount != observedChangeCount else { return }
        observedChangeCount = changeCount
        captureCurrentClipboard()
    }

    @objc private func confirmClear() {
        guard !store.items.isEmpty else { return }

        let alert = UIAlertController(
            title: "Clear clipboard history?",
            message: "This removes all locally saved items.",
            preferredStyle: .actionSheet
        )
        alert.addAction(UIAlertAction(title: "Clear", style: .destructive) { [weak self] _ in
            self?.store.clear()
            self?.reloadHistory()
            self?.statusLabel.text = "History cleared"
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))

        if let popover = alert.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: 0, width: 1, height: 1)
        }
        present(alert, animated: true)
    }
}

extension KeyboardViewController: UITableViewDataSource, UITableViewDelegate {
    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        store.items.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "HistoryCell", for: indexPath)
        let item = store.items[indexPath.row]

        var content = cell.defaultContentConfiguration()
        content.text = item.text
        content.textProperties.numberOfLines = 2
        content.textProperties.lineBreakMode = .byTruncatingTail
        content.secondaryText = RelativeDateTimeFormatter().localizedString(for: item.capturedAt, relativeTo: Date())
        content.secondaryTextProperties.color = .secondaryLabel
        cell.contentConfiguration = content
        cell.backgroundColor = .clear
        cell.accessoryType = .none
        cell.accessibilityHint = "Inserts this text"
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard store.items.indices.contains(indexPath.row) else { return }
        textDocumentProxy.insertText(store.items[indexPath.row].text)
        statusLabel.text = "Inserted"
        statusLabel.textColor = .systemGreen
    }

    func tableView(
        _ tableView: UITableView,
        commit editingStyle: UITableViewCell.EditingStyle,
        forRowAt indexPath: IndexPath
    ) {
        guard editingStyle == .delete else { return }
        store.remove(at: indexPath.row)
        tableView.deleteRows(at: [indexPath], with: .automatic)
        emptyLabel.isHidden = !store.items.isEmpty
    }
}

