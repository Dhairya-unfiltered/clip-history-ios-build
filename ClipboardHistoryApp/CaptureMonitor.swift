import AVKit
import AVFoundation
import CoreMedia
import CoreVideo
import SwiftUI
import UIKit
import UniformTypeIdentifiers

final class CaptureMonitor: NSObject, ObservableObject {
    @Published private(set) var items: [HistoryItem] = []
    @Published private(set) var isActive = false
    @Published private(set) var isPossible = false
    @Published private(set) var isStarting = false
    @Published private(set) var pausedForMedia = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var transferPrepared = false
    @Published private(set) var hasUnreadableSession = false
    @Published private(set) var requiresBatchAction = false
    @Published private(set) var autoSyncInFlight = false
    @Published private(set) var autoSyncNotice: String?
    private var nextAutoSyncAttempt: TimeInterval = 0
    private var waitingForAutoSyncCapacity = false
    @Published private(set) var localSyncConfigured = LocalClipSyncKeyStore.load() != nil
    @Published private(set) var localSyncNotice: String?
    private static let shortcutReceiptKey = "ClipHistory.LastConfirmedShortcutRevision"
    @Published private(set) var confirmedShortcutRevision: UUID? = UserDefaults.standard.string(forKey: "ClipHistory.LastConfirmedShortcutRevision").flatMap(UUID.init(uuidString:))
    private let localSyncServer = LocalClipSyncServer()
    private var runningLocalKey: Data?
    private var localSyncGeneration = UUID()
    var automaticSync: Bool { sharedHistory || localSyncConfigured }
    private let sessionStore = FloatingCaptureStore()
    private var committedBatch = FloatingCaptureBatch()
    private let store = HistoryStore.shared
    var sharedHistory: Bool { store.usesSharedContainer }
    private var layer: AVSampleBufferDisplayLayer?
    private var controller: AVPictureInPictureController?
    private var observation: NSKeyValueObservation?
    private var clock: CMTimebase?
    private var captureTimer: Timer?
    private var foreground = false
    private var lastChange: Int?
    private var blockedChange: Int?
    private let clipboard = UIKitClipboardPort()
    private var playing = true
    private var startToken = UUID()
    private var interruptionObserver: NSObjectProtocol?
    private var ownsPlaybackActivation = false
    private struct AudioConfiguration {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions
    }
    private var previousAudioConfiguration: AudioConfiguration?

    override init() {
        super.init()
        loadSession()
        interruptionObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main) { [weak self] notice in
            guard let raw = notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  raw == AVAudioSession.InterruptionType.began.rawValue else { return }
            self?.audioInterrupted()
        }
    }

    deinit {
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        captureTimer?.invalidate()
        localSyncServer.stop()
    }

    private func loadSession() {
        let loaded = sessionStore.load()
        hasUnreadableSession = loaded.batch == nil
        if let batch = loaded.batch {
            committedBatch = batch
            items = batch.items
            transferPrepared = batch.transferPrepared
        }
        requiresBatchAction = hasUnreadableSession || loaded.notice != nil
        errorMessage = loaded.notice
    }

    /// Retry reading without changing unreadable or protected original data.
    func retrySessionRead() {
        guard !isActive && !isStarting else { return }
        loadSession()
        nextAutoSyncAttempt = 0
        syncSharedBatchIfNeeded()
    }

    private func commit(_ next: FloatingCaptureBatch, allowRecovery: Bool = false) throws {
        // The visible batch changes only after a bounded atomic write has succeeded.
        try sessionStore.save(next, allowRecovery: allowRecovery)
        committedBatch = next
        items = next.items
        transferPrepared = next.transferPrepared
        hasUnreadableSession = false
    }

    private func pauseForBatchAction(_ message: String, rejectedCount: Int? = nil) {
        if let rejectedCount = rejectedCount { blockedChange = rejectedCount }
        errorMessage = message
        requiresBatchAction = true
        playing = false
        controller?.invalidatePlaybackState()
        renderFrame()
    }

    /// Intended for an explicitly confirmed Clear saved batch action.
    func clearSession() {
        // A shared batch currently being committed cannot be "unsent".
        guard !autoSyncInFlight else { return }
        waitingForAutoSyncCapacity = false
        autoSyncNotice = nil
        do {
            try commit(FloatingCaptureBatch())
            requiresBatchAction = false
            errorMessage = nil
            lastChange = clipboard.changeCount
            blockedChange = nil
            renderFrame()
        } catch {
            pauseForBatchAction("Could not clear the saved batch. Original data is kept.")
        }
    }

    func prepare(_ display: AVSampleBufferDisplayLayer) {
        guard layer !== display else { return }
        // Do not replace the picture-in-picture source while the system is using it.
        guard !isActive && !isStarting else { return }
        layer = display
        display.videoGravity = .resizeAspect
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase) == noErr,
           let timebase = timebase {
            CMTimebaseSetTime(timebase, time: .zero)
            CMTimebaseSetRate(timebase, rate: 1)
            display.controlTimebase = timebase
            clock = timebase
        }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            errorMessage = "Floating capture is unavailable on this device."
            return
        }
        // Supply an actual frame before asking AVKit to evaluate the content source.
        renderFrame()
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: display, playbackDelegate: self)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = false
        pip.requiresLinearPlayback = true
        controller = pip
        observation = pip.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] object, _ in
            DispatchQueue.main.async {
                guard let self, self.controller === object else { return }
                self.isPossible = object.isPictureInPicturePossible
            }
        }
        renderFrame()
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if active {
            localSyncConfigured = LocalClipSyncKeyStore.load() != nil
            syncSharedBatchIfNeeded()
            if isActive && playing { captureIfChanged() }
            renderFrame()
        }
        updateTimer()
    }

    func togglePiP() {
        guard !isStarting else { return }
        if isActive {
            controller?.stopPictureInPicture()
            return
        }
        guard !hasUnreadableSession else {
            errorMessage = "Saved floating batch could not be read. Retry reading or explicitly clear it before capturing."
            requiresBatchAction = true
            return
        }
        if let problem = committedBatch.persistedLimitProblem {
            errorMessage = problem.localizedDescription + " Previous clips are kept."
            requiresBatchAction = true
            return
        }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            errorMessage = "Picture in Picture is not supported on this device."
            return
        }
        guard let pip = controller else {
            errorMessage = "Floating preview is not ready. Reopen the app and try again."
            return
        }
        guard foreground else {
            errorMessage = "Return to ClipHistory before starting the floating window."
            return
        }
        // Explicit Start gives ClipHistory priority. Prefer the direct AVKit
        // path when it is already possible; otherwise use the mixable playback
        // session needed by older iOS readiness, even if other media is playing.
        // iOS alone decides which PiP window can be presented.
        let audio = AVAudioSession.sharedInstance()
        if !pip.isPictureInPicturePossible {
            do {
                try configureMixablePlayback(audio)
                try audio.setActive(true)
                ownsPlaybackActivation = true
            } catch {
                releaseOwnedPlayback()
                errorMessage = "iOS could not activate floating playback. Try Start again."
                return
            }
        }
        errorMessage = nil
        requiresBatchAction = false
        pausedForMedia = false
        isStarting = true
        playing = true
        startToken = UUID()
        pip.invalidatePlaybackState()
        renderFrame()
        startWhenReady(pip, token: startToken, remaining: ownsPlaybackActivation ? 24 : 0)
    }

    private func configureMixablePlayback(_ audio: AVAudioSession) throws {
        guard audio.category != .playback || audio.mode != .moviePlayback ||
              audio.categoryOptions != [.mixWithOthers] else { return }
        let previous = AudioConfiguration(category: audio.category, mode: audio.mode, options: audio.categoryOptions)
        try audio.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        previousAudioConfiguration = previous
    }

    private func startWhenReady(_ pip: AVPictureInPictureController, token: UUID, remaining: Int) {
        guard isStarting, controller === pip, startToken == token else { return }
        guard foreground else { finishStartFailure("Return to ClipHistory before starting the floating window."); return }
        if pip.isPictureInPicturePossible {
            // Exactly one request on this explicit attempt. No automatic restart.
            pip.startPictureInPicture()
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, self.isStarting, self.startToken == token, !self.isActive else { return }
                self.finishStartFailure("iOS did not open Picture in Picture. Close other floating windows and retry.")
            }
        } else if ownsPlaybackActivation && remaining > 0 {
            renderFrame()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.startWhenReady(pip, token: token, remaining: remaining - 1)
            }
        } else {
            finishStartFailure("iOS still cannot open floating capture. Tap Start to retry; another PiP window may need to close.")
        }
    }

    private func releaseOwnedPlayback() {
        let audio = AVAudioSession.sharedInstance()
        if ownsPlaybackActivation {
            ownsPlaybackActivation = false
            try? audio.setActive(false, options: .notifyOthersOnDeactivation)
        }
        // Do not overwrite an audio category that another app feature changed,
        // or restore a nonmixable mode while external media is playing.
        if let previous = previousAudioConfiguration,
           audio.category == .playback, audio.mode == .moviePlayback,
           audio.categoryOptions == [.mixWithOthers],
           !audio.isOtherAudioPlaying, !audio.secondaryAudioShouldBeSilencedHint {
            try? audio.setCategory(previous.category, mode: previous.mode, options: previous.options)
        }
        previousAudioConfiguration = nil
    }

    private func finishStartFailure(_ message: String) {
        startToken = UUID()
        isStarting = false
        playing = false
        errorMessage = message
        releaseOwnedPlayback()
        updateTimer()
    }

    private func audioInterrupted() {
        guard isActive || isStarting else { return }
        // The system has deactivated interrupted audio already. Never reacquire it.
        ownsPlaybackActivation = false
        pausedForMedia = true
        playing = false
        startToken = UUID()
        errorMessage = "iOS interrupted floating capture. Tap Start to try again."
        if isActive { controller?.stopPictureInPicture() }
        else { finishStartFailure("iOS interrupted floating capture. Tap Start to try again.") }
    }

    private func updateTimer() {
        updateLocalSyncServer()
        if (foreground || isActive) && captureTimer == nil {
            let timer = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                if self.isActive && self.playing {
                    if self.controller?.isPictureInPictureSuspended == true {
                        self.playing = false
                        self.pausedForMedia = true
                        self.errorMessage = "iOS suspended floating capture. Stop and tap Start to try again."
                        self.controller?.invalidatePlaybackState()
                    } else { self.captureIfChanged() }
                }
                self.syncSharedBatchIfNeeded()
                self.updateLocalSyncServer()
                if self.foreground || self.isActive { self.renderFrame() }
            }
            RunLoop.main.add(timer, forMode: .common)
            captureTimer = timer
        } else if !foreground && !isActive {
            captureTimer?.invalidate()
            captureTimer = nil
        }
    }

    /// Explicit one-time setup. This is the only new clipboard write: the user
    /// pressed Connect keyboard, not an automatic history transfer. The secret is
    /// this-device-only, expires from the clipboard, and is filtered from history.
    @discardableResult func prepareKeyboardConnection() -> Bool {
        guard !sharedHistory else { return false }
        let key: Data
        if let existing = LocalClipSyncKeyStore.load() {
            key = existing
        } else if let created = LocalClipSyncKeyStore.random(), LocalClipSyncKeyStore.save(created) {
            key = created
        } else {
            localSyncNotice = "Could not start the connection. Try again."
            return false
        }
        // The keychain is the only durable key store; this text is intentionally
        // copied by the user once for the keyboard setup.
        // An empty dictionary also gets an acknowledged revision, proving the connection.
        confirmedShortcutRevision = nil
        UserDefaults.standard.removeObject(forKey: Self.shortcutReceiptKey)
        _ = SpeechShortcutStore.ensureSnapshot()
        let token = LocalClipPairing.encode(key)
        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: token]],
                                      options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)])
        let count = clipboard.changeCount
        let ready = UIPasteboard.general.string == token && clipboard.changeCount == count
        if ready {
            lastChange = count
            blockedChange = nil
            localSyncConfigured = true
            localSyncNotice = "Choose ClipHistory, then tap Paste to connect."
        } else {
            localSyncConfigured = true
            localSyncNotice = "Could not prepare the connection. Try again."
        }
        _ = scrubExactSecret(token)
        _ = store.scrubExactSecret(token)
        updateLocalSyncServer()
        return ready
    }

    func retryLocalSync() {
        guard localSyncConfigured else { return }
        stopLocalSyncServer()
        updateLocalSyncServer()
        localSyncNotice = "Local connection restarted. Open the ClipHistory keyboard."
    }

    func disableLocalSync() {
        guard !sharedHistory, LocalClipSyncKeyStore.remove() else { return }
        localSyncConfigured = false
        confirmedShortcutRevision = nil
        UserDefaults.standard.removeObject(forKey: Self.shortcutReceiptKey)
        localSyncNotice = "Keyboard disconnected. Pending clips are kept."
        waitingForAutoSyncCapacity = false
        stopLocalSyncServer()
    }

    private func localSyncAvailableNow() -> Bool {
        !sharedHistory && localSyncConfigured &&
        (foreground || (isActive && playing && controller?.isPictureInPictureSuspended != true))
    }

    private func stopLocalSyncServer() {
        guard runningLocalKey != nil else { return }
        runningLocalKey = nil
        localSyncGeneration = UUID()
        localSyncServer.stop()
    }

    private func updateLocalSyncServer() {
        guard localSyncAvailableNow() else { stopLocalSyncServer(); return }
        // Do not repeatedly query Keychain on the capture timer.
        guard runningLocalKey == nil, let key = LocalClipSyncKeyStore.load() else { return }
        runningLocalKey = key
        let generation = UUID()
        localSyncGeneration = generation
        localSyncServer.start(pair: key, pending: { [weak self] in
            guard let self, self.localSyncGeneration == generation, self.localSyncAvailableNow(),
                  !self.hasUnreadableSession else { return [] }
            // Oldest clips first. The wire codec applies a separate strict cap
            // to the authenticated payload. Keep the entire durable outbox.
            return Array(self.committedBatch.items.suffix(LocalClipSyncWire.maxItems).reversed())
        }, acknowledge: { [weak self] clips in
            guard let self, self.localSyncGeneration == generation, self.localSyncAvailableNow(),
                  !self.hasUnreadableSession else { return false }
            if clips.isEmpty { return true }
            // Client sends this only after importHistoryAsync actually succeeds.
            do {
                try self.commit(self.committedBatch.acknowledging(clips), allowRecovery: true)
                self.localSyncNotice = "Clips synced automatically to keyboard."
                if self.waitingForAutoSyncCapacity {
                    self.waitingForAutoSyncCapacity = false
                    self.requiresBatchAction = false
                    self.errorMessage = nil
                }
                self.renderFrame()
                return true
            } catch {
                self.localSyncNotice = "Keyboard received clips. Pending confirmation kept for safe retry."
                return false
            }
        }, shortcuts: { [weak self] in
            guard let self, self.localSyncGeneration == generation, self.localSyncAvailableNow() else { return nil }
            return SpeechShortcutStore.snapshot()
        }, shortcutAcknowledged: { [weak self] revision in
            guard let self, self.localSyncGeneration == generation, self.localSyncAvailableNow(),
                  SpeechShortcutStore.snapshot()?.id == revision else { return }
            if self.confirmedShortcutRevision != revision {
                UserDefaults.standard.set(revision.uuidString, forKey: Self.shortcutReceiptKey)
                self.confirmedShortcutRevision = revision
            }
        }, unavailable: { [weak self] in
            guard let self, self.localSyncGeneration == generation else { return }
            // Keep key and pending data but do not retry/bind every timer tick.
            self.localSyncNotice = "Keyboard unavailable. Reopen ClipHistory or reconnect in Settings."
        })
    }

    /// The batch is a durable outbox until the shared SQLite transaction confirms
    /// import. Repeat imports are harmless: HistoryStore preserves identity and
    /// honors tombstones. Acknowledging a snapshot never removes a concurrent recopy.
    private func syncSharedBatchIfNeeded() {
        guard sharedHistory, !hasUnreadableSession, !autoSyncInFlight,
              foreground || (isActive && playing && controller?.isPictureInPictureSuspended != true),
              !committedBatch.items.isEmpty, committedBatch.limitProblem == nil,
              ProcessInfo.processInfo.systemUptime >= nextAutoSyncAttempt else { return }
        let sent = committedBatch.items
        autoSyncInFlight = true
        store.importHistoryAsync(sent) { [weak self] ok in
            guard let self else { return }
            self.autoSyncInFlight = false
            if ok {
                do {
                    try self.commit(self.committedBatch.acknowledging(sent), allowRecovery: true)
                    self.nextAutoSyncAttempt = 0
                    self.autoSyncNotice = "Synced to keyboard automatically."
                    if self.waitingForAutoSyncCapacity {
                        self.waitingForAutoSyncCapacity = false
                        if self.committedBatch.limitProblem == nil {
                            self.requiresBatchAction = false
                            self.errorMessage = nil
                        }
                    }
                } catch {
                    // Both a crash and an outbox write failure leave the same
                    // snapshot available for idempotent retry, not data loss.
                    self.nextAutoSyncAttempt = ProcessInfo.processInfo.systemUptime + 4
                    self.autoSyncNotice = "Keyboard received clips, but confirmation could not be saved. Retrying without changing the clipboard."
                }
            } else {
                self.nextAutoSyncAttempt = ProcessInfo.processInfo.systemUptime + 4
                self.autoSyncNotice = "Waiting to sync saved clips to keyboard. Your copies are kept."
            }
            self.renderFrame()
            self.syncSharedBatchIfNeeded()
        }
    }

    private func captureIfChanged() {
        guard isActive, playing, !waitingForAutoSyncCapacity,
              controller?.isPictureInPictureSuspended != true else { return }
        let current = clipboard.changeCount
        guard current != lastChange, current != blockedChange else { return }
        let snapshot = clipboard.read()
        switch snapshot.content {
        case .text(let text) where !text.isEmpty:
            if SarvamKeyStore.matchesSavedKey(text) || LocalClipPairing.decode(text) != nil {
                lastChange = snapshot.count; blockedChange = nil; return
            }
            do {
                let candidate = try committedBatch.capturing(text)
                try commit(candidate)
                requiresBatchAction = false
                errorMessage = nil
                lastChange = snapshot.count
                blockedChange = nil
                syncSharedBatchIfNeeded()
            } catch let limit as FloatingCaptureBatch.Limit {
                // A full shared outbox may drain as soon as the importer commits.
                // Keep the current clipboard count eligible for retry after the
                // acknowledgement; never overwrite it or pretend it was captured.
                if automaticSync, limit != .itemTooLarge, !committedBatch.items.isEmpty,
                   committedBatch.limitProblem == nil {
                    waitingForAutoSyncCapacity = true
                    let notice = "Waiting for keyboard sync. Keep this copy until capture resumes."
                    if sharedHistory { autoSyncNotice = notice } else { localSyncNotice = notice }
                    syncSharedBatchIfNeeded()
                } else {
                    pauseForBatchAction(limit.localizedDescription + " Previous clips are kept. Resume capture and copy again when ready.", rejectedCount: snapshot.count)
                }
            } catch {
                pauseForBatchAction("Could not save this clip. Previous clips are kept. Send or remove saved clips, then retry.", rejectedCount: snapshot.count)
            }
        case .unavailable:
            // Respect a denied read; no repeated permission prompts for one copy.
            blockedChange = snapshot.count
        case .unstable: break
        default:
            // Never import a keyboard transfer or capture unsupported content.
            lastChange = snapshot.count
            blockedChange = nil
        }
    }

    /// Remove exactly the saved credential from this isolated floating batch.
    func scrubExactSecret(_ text: String) -> Bool {
        guard !hasUnreadableSession else { return false }
        let ids = Set(items.filter { $0.text.utf8.elementsEqual(text.utf8) }.map(\.id))
        guard !ids.isEmpty else { return true }
        do {
            try commit(committedBatch.removing(ids), allowRecovery: true)
            renderFrame()
            return true
        } catch { return false }
    }

    func remove(_ ids: Set<UUID>) {
        guard !hasUnreadableSession, !autoSyncInFlight else { return }
        waitingForAutoSyncCapacity = false
        let next = committedBatch.removing(ids)
        guard next != committedBatch else { return }
        do {
            // An older oversized batch may be reduced gradually. Explicit removal is
            // allowed within the hard recovery ceiling even if it is still over normal limits.
            try commit(next, allowRecovery: true)
            let problem = next.persistedLimitProblem
            requiresBatchAction = problem != nil
            errorMessage = problem.map { _ in "Previous batch is still over the floating limit. Remove more clips." }
            renderFrame()
            syncSharedBatchIfNeeded()
        } catch {
            pauseForBatchAction("Could not remove clips safely. Previous clips are kept.")
        }
    }

    func exportToKeyboard() {
        guard !hasUnreadableSession else {
            errorMessage = "Saved floating batch could not be read. Retry reading or explicitly clear it."
            return
        }
        if let problem = committedBatch.persistedLimitProblem {
            errorMessage = problem.localizedDescription + " Previous clips are kept."
            requiresBatchAction = true
            return
        }
        EmojiAliases.shared.reload()
        if sharedHistory {
            // App-group captures are already synced from their durable outbox.
            // The legacy explicit action is just a retry, never a clipboard write.
            nextAutoSyncAttempt = 0
            syncSharedBatchIfNeeded()
            return
        } else {
            let transfer = HistoryTransfer(items: items, emojiAliases: EmojiAliases.shared.values, origin: "app", deletions: nil)
            // A bounded raw text batch can still expand under JSON escaping. Check the
            // actual entire transfer size before writing the system clipboard.
            guard let payload = try? JSONEncoder().encode(transfer),
                  payload.count <= FloatingCaptureBatch.maximumEncodedBytes else {
                errorMessage = "Batch is too large to transfer safely. Remove clips and try again."
                requiresBatchAction = true
                return
            }
            guard let count = clipboard.writeTransfer(transfer) else {
                errorMessage = "Could not verify the clipboard transfer. Your captured clips are still here."
                return
            }
            lastChange = count
            blockedChange = nil
        }
        // Emoji-only transfers intentionally leave the batch flag unchanged.
        guard !items.isEmpty else { errorMessage = nil; return }
        var next = committedBatch
        next.transferPrepared = true
        do {
            try commit(next)
            errorMessage = nil
        } catch {
            // Transfer already succeeded. Do not claim otherwise or discard the source.
            errorMessage = sharedHistory
                ? "Clips sent to keyboard, but local batch status could not be saved. Previous clips are kept."
                : "Clipboard transfer is prepared, but local batch status could not be saved. Previous clips are kept."
            requiresBatchAction = true
        }
    }

    private func renderFrame() {
        guard let layer = layer, let clock = clock else { return }
        if layer.status == .failed { layer.flush() }
        guard layer.isReadyForMoreMediaData else { return }
        let width = 480, height = 270
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            // Neutral high-contrast canvas: no status color or copied text in
            // a window that floats over unrelated apps.
            UIColor(white: 0.075, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let secondary = UIColor(white: 0.66, alpha: 1)
            let icon = UIImage(systemName: "doc.on.clipboard", withConfiguration: UIImage.SymbolConfiguration(pointSize: 24, weight: .medium))?.withTintColor(secondary, renderingMode: .alwaysOriginal)
            icon?.draw(in: CGRect(x: 29, y: 23, width: 25, height: 30))
            ("ClipHistory" as NSString).draw(in: CGRect(x: 66, y: 25, width: 360, height: 32),
                withAttributes: [.font: UIFont.systemFont(ofSize: 23, weight: .semibold), .foregroundColor: secondary])

            let centered = NSMutableParagraphStyle()
            centered.alignment = .center
            ("\(items.count)" as NSString).draw(in: CGRect(x: 0, y: 65, width: width, height: 100),
                withAttributes: [.font: UIFont.monospacedDigitSystemFont(ofSize: 76, weight: .regular),
                                 .foregroundColor: UIColor.white, .paragraphStyle: centered])
            let description: NSString = automaticSync ? "pending sync" : (items.count == 1 ? "clip captured" : "clips captured")
            description.draw(in: CGRect(x: 0, y: 168, width: width, height: 38),
                withAttributes: [.font: UIFont.systemFont(ofSize: 26, weight: .medium),
                                 .foregroundColor: UIColor.white, .paragraphStyle: centered])
            let state: NSString = requiresBatchAction && !playing ? "Paused · Open ClipHistory" :
                (playing && isActive ? "Capturing" : (isStarting ? "Starting…" : "Floating capture"))
            state.draw(in: CGRect(x: 0, y: 220, width: width, height: 31),
                withAttributes: [.font: UIFont.systemFont(ofSize: 20),
                                 .foregroundColor: secondary, .paragraphStyle: centered])
        }
        var pixel: CVPixelBuffer?
        let attributes = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ] as [String: Any] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &pixel) == kCVReturnSuccess,
              let pixel = pixel, let cg = image.cgImage else { return }
        CVPixelBufferLockBaseAddress(pixel, [])
        if let context = CGContext(data: CVPixelBufferGetBaseAddress(pixel), width: width, height: height, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(pixel), space: CGColorSpaceCreateDeviceRGB(),
                                   bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue) {
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescriptionOut: &description) == noErr,
              let description = description else { return }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 1), presentationTimeStamp: CMTimebaseGetTime(clock), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        if CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescription: description, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
           let sample = sample {
            // The preview is live and should not wait for an old presentation timestamp.
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary],
               let first = attachments.first {
                first[kCMSampleAttachmentKey_DisplayImmediately as String] = true
            }
            layer.enqueue(sample)
        }
    }
}

extension CaptureMonitor: AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard controller === pictureInPictureController, isStarting else {
            // Late success after cancellation / interruption is not a new request.
            pictureInPictureController.stopPictureInPicture(); return
        }
        isStarting = false
        errorMessage = nil
        // Never discard an old transfer snapshot merely because a new session
        // started. A shared-container batch is acknowledged only by its import.
        isActive = true
        if transferPrepared {
            var next = committedBatch
            next.transferPrepared = false
            do { try commit(next) }
            catch { pauseForBatchAction("Could not prepare a new session safely. Previous clips are kept.") }
        }
        lastChange = clipboard.changeCount
        blockedChange = nil
        updateTimer()
        syncSharedBatchIfNeeded()
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard controller === pictureInPictureController else { return }
        if isActive && playing { captureIfChanged() }
        startToken = UUID()
        isStarting = false
        isActive = false
        playing = false
        updateTimer()
        releaseOwnedPlayback()
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard controller === pictureInPictureController else { return }
        isActive = false
        updateTimer()
        finishStartFailure("iOS could not start floating capture. Tap Start to retry; iOS may require the other PiP window to close.")
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        if playing && !self.playing {
            if pausedForMedia || pictureInPictureController.isPictureInPictureSuspended {
                self.playing = false
                pausedForMedia = true
                errorMessage = "iOS paused floating capture. Stop and tap Start to try again."
                pictureInPictureController.invalidatePlaybackState()
                return
            }
            if hasUnreadableSession || committedBatch.persistedLimitProblem != nil {
                pauseForBatchAction("Remove or explicitly clear the saved batch before resuming.")
                return
            }
            lastChange = clipboard.changeCount
            blockedChange = nil
            requiresBatchAction = false
            errorMessage = nil
        }
        self.playing = playing
        updateLocalSyncServer()
        if playing { syncSharedBatchIfNeeded() }
        pictureInPictureController.invalidatePlaybackState()
        renderFrame()
    }
    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }
    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        !playing
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}

struct PiPPreview: UIViewRepresentable {
    let monitor: CaptureMonitor
    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.onReady = { [weak monitor] layer in monitor?.prepare(layer) }
        return view
    }
    func updateUIView(_ uiView: Preview, context: Context) {}
    final class Preview: UIView {
        override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
        var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
        var onReady: ((AVSampleBufferDisplayLayer) -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            guard window != nil, bounds.width > 0, bounds.height > 0 else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, self.window != nil else { return }
                self.onReady?(self.displayLayer)
            }
        }
    }
}
