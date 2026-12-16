import AVKit
import AVFoundation
import UIKit
import Combine

final class PiPRenderer: NSObject, ObservableObject, AVPictureInPictureSampleBufferPlaybackDelegate, AVPictureInPictureControllerDelegate {
    @Published var isPiPActive: Bool = false
    @Published var errorMessage: String = ""

    private weak var displayLayer: AVSampleBufferDisplayLayer?
    private var pipController: AVPictureInPictureController?
    private let canvasSize = CGSize(width: 900, height: 200)
    private var pipRetryCount: Int = 0
    private var retryWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        setupAudioSession()
    }

    func attach(displayLayer: AVSampleBufferDisplayLayer, initialCurrent: String, initialNext: String) {
        guard self.displayLayer !== displayLayer else { return }
        self.displayLayer = displayLayer
        displayLayer.videoGravity = .resizeAspect
        setupAudioSession()

        if AVPictureInPictureController.isPictureInPictureSupported() {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self
            )
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            controller.requiresLinearPlayback = true
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            self.pipController = controller
        } else {
            DispatchQueue.main.async {
                self.errorMessage = "当前设备不支持画中画"
            }
        }

        renderText(current: initialCurrent, next: initialNext)
    }

    private func setupAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            DispatchQueue.main.async {
                self.errorMessage = "音频会话初始化失败：\(error.localizedDescription)"
            }
        }
    }

    func togglePiP(currentText: String, nextText: String) {
        guard let pip = pipController else {
            errorMessage = "画中画控制器尚未就绪，请稍后再试"
            return
        }
        if pip.isPictureInPictureActive {
            retryWorkItem?.cancel()
            retryWorkItem = nil
            pip.stopPictureInPicture()
        } else {
            retryWorkItem?.cancel()
            retryWorkItem = nil
            pipRetryCount = 0
            errorMessage = ""
            setupAudioSession()
            renderText(current: currentText, next: nextText)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self = self, let pip = self.pipController else { return }
                self.startPiPWhenReady(pip: pip, attemptsLeft: 4)
            }
        }
    }

    private func startPiPWhenReady(pip: AVPictureInPictureController, attemptsLeft: Int) {
        guard !pip.isPictureInPictureActive else { return }
        if pip.isPictureInPicturePossible {
            pip.startPictureInPicture()
            return
        }
        if attemptsLeft > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self = self, let pip = self.pipController else { return }
                self.startPiPWhenReady(pip: pip, attemptsLeft: attemptsLeft - 1)
            }
        } else {
            errorMessage = "画中画暂不可用，请确认系统设置中画中画已开启后重试"
        }
    }

    func renderText(current: String, next: String) {
        guard let layer = displayLayer,
              let pixelBuffer = createPixelBuffer(current: current, next: next),
              let sampleBuffer = createSampleBuffer(from: pixelBuffer) else { return }
        if layer.status == .failed {
            layer.flush()
        }
        layer.flush()
        layer.enqueue(sampleBuffer)
    }

    private func fittedFont(text: String, maxSize: CGFloat, minSize: CGFloat, weight: UIFont.Weight) -> UIFont {
        let maxWidth = canvasSize.width - 64
        var size = maxSize
        while size > minSize {
            let font = UIFont.systemFont(ofSize: size, weight: weight)
            let width = (text as NSString).size(withAttributes: [.font: font]).width
            if width <= maxWidth {
                return font
            }
            size -= 2
        }
        return UIFont.systemFont(ofSize: minSize, weight: weight)
    }

    private func createPixelBuffer(current: String, next: String) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(canvasSize.width),
            Int(canvasSize.height),
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer = buffer else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(pixelBuffer),
            width: Int(canvasSize.width),
            height: Int(canvasSize.height),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }

        // 深色背景
        context.setFillColor(UIColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0).cgColor)
        context.fill(CGRect(origin: .zero, size: canvasSize))

        UIGraphicsPushContext(context)
        context.translateBy(x: 0, y: canvasSize.height)
        context.scaleBy(x: 1, y: -1)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail

        let currentAttrs: [NSAttributedString.Key: Any] = [
            .font: fittedFont(text: current, maxSize: 42, minSize: 20, weight: .bold),
            .foregroundColor: UIColor.white,
            .paragraphStyle: paragraph
        ]

        let nextAttrs: [NSAttributedString.Key: Any] = [
            .font: fittedFont(text: next, maxSize: 28, minSize: 14, weight: .medium),
            .foregroundColor: UIColor(white: 0.65, alpha: 1.0),
            .paragraphStyle: paragraph
        ]

        if next.isEmpty {
            let singleRect = CGRect(x: 32, y: (canvasSize.height - 56) / 2, width: canvasSize.width - 64, height: 64)
            (current as NSString).draw(in: singleRect, withAttributes: currentAttrs)
        } else {
            let topRect = CGRect(x: 32, y: 38, width: canvasSize.width - 64, height: 60)
            let bottomRect = CGRect(x: 32, y: 112, width: canvasSize.width - 64, height: 48)
            (current as NSString).draw(in: topRect, withAttributes: currentAttrs)
            (next as NSString).draw(in: bottomRect, withAttributes: nextAttrs)
        }

        UIGraphicsPopContext()
        return pixelBuffer
    }

    private func createSampleBuffer(from pixelBuffer: CVPixelBuffer) -> CMSampleBuffer? {
        var formatDesc: CMVideoFormatDescription?
        let formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDesc
        )
        guard formatStatus == noErr, let format = formatDesc else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let buffer = sampleBuffer else { return nil }

        // 关键修复：强制立即显示帧，否则 AVSampleBufferDisplayLayer 可能保持黑屏并触发 Pegasus -1003
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let rawDict: UnsafeRawPointer? = CFArrayGetValueAtIndex(attachments, 0)
            if let rawDict = rawDict {
                let dict = unsafeBitCast(rawDict, to: CFMutableDictionary.self)
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
        }
        return buffer
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }

    // MARK: - AVPictureInPictureControllerDelegate
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.retryWorkItem?.cancel()
            self.retryWorkItem = nil
            self.pipRetryCount = 0
            self.isPiPActive = true
            self.errorMessage = ""
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.retryWorkItem?.cancel()
            self.retryWorkItem = nil
            self.isPiPActive = false
        }
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        DispatchQueue.main.async {
            let nsError = error as NSError
            if nsError.domain == "PGPegasusErrorDomain", self.pipRetryCount < 2 {
                self.pipRetryCount += 1
                self.retryWorkItem?.cancel()
                self.errorMessage = "正在重试开启悬浮歌词..."
                let work = DispatchWorkItem { [weak self] in
                    guard let self = self, let pip = self.pipController else { return }
                    self.setupAudioSession()
                    self.startPiPWhenReady(pip: pip, attemptsLeft: 2)
                }
                self.retryWorkItem = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: work)
                return
            }
            self.isPiPActive = false
            self.errorMessage = "启动画中画失败：\(error.localizedDescription)"
        }
    }
}
