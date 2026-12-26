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
    @Published private(set) var compatibilityAvailable = false
    @Published private(set) var pausedForMedia = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var transferPrepared = false
    @Published private(set) var hasUnreadableSession = false
    @Published private(set) var requiresBatchAction = false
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
                if self.isPossible { self.compatibilityAvailable = false }
            }
        }
        renderFrame()
    }

    func setForeground(_ active: Bool) {
        foreground = active
        if active {
            if isActive && playing { captureIfChanged() }
            renderFrame()
        }
        updateTimer()
    }

    func togglePiP(compatibilityConfirmed: Bool = false) {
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
        let audio = AVAudioSession.sharedInstance()
        compatibilityAvailable = false
        // The user is asking for our floating clipboard, not to take over a currently
        // visible media window. AVKit owns this decision; another PiP may be silent.
        guard !audio.secondaryAudioShouldBeSilencedHint else {
            errorMessage = "Another app is playing primary audio. Leave its media running and try again after it stops."
            return
        }
        if audio.isOtherAudioPlaying && !audio.categoryOptions.contains(.mixWithOthers) {
            errorMessage = "Another app is playing audio. To avoid interrupting it, try floating capture after playback stops."
            return
        }
        // When AVKit is ready, start without activating audio. Configure the
        // documented mixable playback category only when no other audio plays
        // and readiness or a nonmixable category requires it. This protects
        // media that may start after the floating clipboard has opened.
        if !audio.isOtherAudioPlaying && (!pip.isPictureInPicturePossible || !audio.categoryOptions.contains(.mixWithOthers)) {
            do { try configureMixablePlayback(audio) }
            catch { errorMessage = "Could not prepare floating playback. Try again after other media stops."; return }
        }
        if !pip.isPictureInPicturePossible && !compatibilityConfirmed {
            compatibilityAvailable = !audio.isOtherAudioPlaying && !audio.secondaryAudioShouldBeSilencedHint
            errorMessage = "Picture in Picture is unavailable. Close any other floating video and retry. iOS allows only one PiP window."
            // Category configuration is not session activation. Leave the mixable
            // category ready for a later explicit retry, without acquiring audio.
            return
        }
        if !pip.isPictureInPicturePossible {
            // This is a separate, warned, user-confirmed compatibility attempt on
            // older devices. We still refuse if any other audio is present.
            guard compatibilityConfirmed,
                  !audio.isOtherAudioPlaying, !audio.secondaryAudioShouldBeSilencedHint else {
                errorMessage = "Compatibility start is unavailable while another app is playing audio."
                return
            }
            do {
                try configureMixablePlayback(audio)
                try audio.setActive(true)
                ownsPlaybackActivation = true
            } catch {
                releaseOwnedPlayback()
                errorMessage = "Could not prepare compatibility playback. Your previous clips are kept."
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
        startWhenReady(pip, token: startToken, remaining: ownsPlaybackActivation ? 8 : 0)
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
        let audio = AVAudioSession.sharedInstance()
        guard !audio.secondaryAudioShouldBeSilencedHint,
              !ownsPlaybackActivation || !audio.isOtherAudioPlaying else {
            finishStartFailure("Other media is playing. ClipHistory will not take over its audio.")
            return
        }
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
            finishStartFailure("Picture in Picture remains unavailable. Close other floating videos and retry later.")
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
        compatibilityAvailable = false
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
        errorMessage = "Floating capture stopped for other audio. Retry when playback ends."
        if isActive { controller?.stopPictureInPicture() }
        else { finishStartFailure("Other audio interrupted floating capture. Retry when playback ends.") }
    }

    private func updateTimer() {
        if (foreground || isActive) && captureTimer == nil {
            let timer = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                if self.isActive && self.playing {
                    if self.controller?.isPictureInPictureSuspended == true {
                        self.playing = false
                        self.pausedForMedia = true
                        self.errorMessage = "iOS suspended floating capture. Close the window and retry when other media ends."
                        self.controller?.invalidatePlaybackState()
                    } else { self.captureIfChanged() }
                }
                if self.foreground || self.isActive { self.renderFrame() }
            }
            RunLoop.main.add(timer, forMode: .common)
            captureTimer = timer
        } else if !foreground && !isActive {
            captureTimer?.invalidate()
            captureTimer = nil
        }
    }

    private func captureIfChanged() {
        guard isActive, playing, controller?.isPictureInPictureSuspended != true else { return }
        let current = clipboard.changeCount
        guard current != lastChange, current != blockedChange else { return }
        let snapshot = clipboard.read()
        switch snapshot.content {
        case .text(let text) where !text.isEmpty:
            if SarvamKeyStore.matchesSavedKey(text) { lastChange = snapshot.count; blockedChange = nil; return }
            do {
                let candidate = try committedBatch.capturing(text)
                try commit(candidate)
                requiresBatchAction = false
                errorMessage = nil
                lastChange = snapshot.count
                blockedChange = nil
            } catch let limit as FloatingCaptureBatch.Limit {
                pauseForBatchAction(limit.localizedDescription + " Previous clips are kept. Resume capture and copy again when ready.", rejectedCount: snapshot.count)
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
        guard !hasUnreadableSession else { return }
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
            guard store.importHistory(items) else {
                errorMessage = "Could not save the transfer. Your captured clips are still here."
                return
            }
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
            UIColor(red: 0.10, green: 0.12, blue: 0.16, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let icon = UIImage(systemName: "keyboard", withConfiguration: UIImage.SymbolConfiguration(pointSize: 50, weight: .medium))?.withTintColor(.white, renderingMode: .alwaysOriginal)
            icon?.draw(in: CGRect(x: 215, y: 33, width: 50, height: 58))
            let style = NSMutableParagraphStyle()
            style.alignment = .center
            let title: NSString = "ClipHistory"
            title.draw(in: CGRect(x: 0, y: 105, width: width, height: 43), withAttributes: [.font: UIFont.systemFont(ofSize: 34, weight: .semibold), .foregroundColor: UIColor.white, .paragraphStyle: style])
            let subtitle = "\(items.count) captured" as NSString
            subtitle.draw(in: CGRect(x: 0, y: 157, width: width, height: 40), withAttributes: [.font: UIFont.systemFont(ofSize: 25, weight: .medium), .foregroundColor: UIColor.lightGray, .paragraphStyle: style])
            let footer: NSString = requiresBatchAction && !playing ? "Paused · Open ClipHistory" :
                (playing && isActive ? "Capturing" : "Floating capture")
            footer.draw(in: CGRect(x: 0, y: 209, width: width, height: 35), withAttributes: [.font: UIFont.systemFont(ofSize: 20), .foregroundColor: UIColor.lightGray, .paragraphStyle: style])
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
        // Only a successful shared-container storage transfer is a confirmed import.
        // Free-signing clipboard transfer is merely prepared, not known imported.
        // Preserve such a batch until the user explicitly clears or removes it.
        isActive = true
        if transferPrepared {
            var next = committedBatch
            if sharedHistory { next = FloatingCaptureBatch() }
            else { next.transferPrepared = false }
            do { try commit(next) }
            catch { pauseForBatchAction("Could not prepare a new session safely. Previous clips are kept.") }
        }
        lastChange = clipboard.changeCount
        blockedChange = nil
        updateTimer()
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
        finishStartFailure("iOS could not start floating capture. Keep other media open and try again after it stops.")
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        if playing && !self.playing {
            if pausedForMedia || pictureInPictureController.isPictureInPictureSuspended || AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint {
                self.playing = false
                pausedForMedia = true
                errorMessage = "Floating capture paused for other media. Stop and retry in ClipHistory when playback ends."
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
