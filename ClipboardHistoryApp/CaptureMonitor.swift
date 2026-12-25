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
    @Published private(set) var errorMessage: String?
    @Published private(set) var transferPrepared = false
    private let sessionKey = "floating-capture-session-v2"
    private let transferKey = "floating-capture-transferred-v2"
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

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: sessionKey),
           let saved = try? JSONDecoder().decode([HistoryItem].self, from: data) {
            items = saved
        }
        transferPrepared = UserDefaults.standard.bool(forKey: transferKey)
    }

    private func persistSession() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: sessionKey)
        }
        UserDefaults.standard.set(transferPrepared, forKey: transferKey)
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
            DispatchQueue.main.async { self?.isPossible = object.isPictureInPicturePossible }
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

    func togglePiP() {
        guard !isStarting else { return }
        if isActive {
            controller?.stopPictureInPicture()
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
        // Readiness may depend on an active playback audio session. Previously
        // the disabled button prevented this initialization from ever happening.
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            errorMessage = "Could not activate playback: " + error.localizedDescription
            return
        }
        errorMessage = nil
        isStarting = true
        playing = true
        pip.invalidatePlaybackState()
        renderFrame()
        startWhenReady(pip, remaining: 24)
    }

    private func startWhenReady(_ pip: AVPictureInPictureController, remaining: Int) {
        guard isStarting, controller === pip else { return }
        guard foreground else {
            finishStartFailure("Return to Clip History before starting the floating window.")
            return
        }
        if pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self = self, self.isStarting, !self.isActive else { return }
                self.finishStartFailure("iOS did not open Picture in Picture. Close any other floating window and retry.")
            }
        } else if remaining > 0 {
            renderFrame()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.startWhenReady(pip, remaining: remaining - 1)
            }
        } else {
            let detail = layer?.error?.localizedDescription
            finishStartFailure(detail ?? "Picture in Picture is not available right now. Close any other floating window and retry.")
        }
    }

    private func finishStartFailure(_ message: String) {
        isStarting = false
        errorMessage = message
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func updateTimer() {
        if (foreground || isActive) && captureTimer == nil {
            let timer = Timer(timeInterval: 0.8, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                if self.isActive && self.playing { self.captureIfChanged() }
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
            var batch = HistoryState(items: items)
            batch.capture(text)
            items = batch.items
            transferPrepared = false
            lastChange = snapshot.count
            blockedChange = nil
            persistSession()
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

    func remove(_ ids: Set<UUID>) {
        items.removeAll { ids.contains($0.id) }
        persistSession()
    }

    func exportToKeyboard() {
        EmojiAliases.shared.reload()
        if sharedHistory {
            guard store.importHistory(items) else {
                errorMessage = "Could not save the transfer. Your captured clips are still here."
                return
            }
        } else {
            let transfer = HistoryTransfer(items: items, emojiAliases: EmojiAliases.shared.values, origin: "app", deletions: nil)
            guard let count = clipboard.writeTransfer(transfer) else {
                errorMessage = "Could not verify the clipboard transfer. Your captured clips are still here."
                return
            }
            lastChange = count
            blockedChange = nil
        }
        errorMessage = nil
        if !items.isEmpty { transferPrepared = true }
        persistSession()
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
            let footer: NSString = playing && isActive ? "Capturing" : "Floating capture"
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
        isStarting = false
        errorMessage = nil
        // A completed prior batch is retained until the next actual session starts.
        if transferPrepared {
            items.removeAll()
            transferPrepared = false
            persistSession()
        }
        lastChange = clipboard.changeCount
        blockedChange = nil
        isActive = true
        updateTimer()
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        if isActive && playing { captureIfChanged() }
        isStarting = false
        isActive = false
        playing = true
        updateTimer()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        isActive = false
        updateTimer()
        finishStartFailure(error.localizedDescription)
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        if playing && !self.playing { lastChange = clipboard.changeCount; blockedChange = nil }
        self.playing = playing
        pictureInPictureController.invalidatePlaybackState()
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
