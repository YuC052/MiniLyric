import AVKit
import AVFoundation
import UIKit
import Combine

final class PiPRenderer: NSObject, ObservableObject, AVPictureInPictureSampleBufferPlaybackDelegate, AVPictureInPictureControllerDelegate {
    @Published var isPiPActive: Bool = false
    @Published var errorMessage: String = ""

    private var displayLayer: AVSampleBufferDisplayLayer?
    private var pipController: AVPictureInPictureController?
    private var currentLyric: String = ""
    private var nextLyric: String = ""
    private var pipRetryCount: Int = 0
    private var retryWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        setupAudioSession()
    }

    func attach(displayLayer: AVSampleBufferDisplayLayer, initialCurrent: String, initialNext: String) {
        currentLyric = initialCurrent
        nextLyric = initialNext

        if self.displayLayer === displayLayer {
            renderLyric()
            return
        }

        self.displayLayer = displayLayer
        displayLayer.videoGravity = .resizeAspect
        setupAudioSession()
        print("[PiP-Verify] attach layer=\(ObjectIdentifier(displayLayer)) bounds=\(displayLayer.bounds)")

        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            DispatchQueue.main.async {
                self.errorMessage = "当前设备不支持画中画"
            }
            return
        }

        let source = AVPictureInPictureController.ContentSource(
            sampleBufferDisplayLayer: displayLayer,
            playbackDelegate: self
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        self.pipController = controller

        renderLyric()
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
            currentLyric = currentText
            nextLyric = nextText
            setupAudioSession()
            renderLyric()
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
        currentLyric = current
        nextLyric = next
        renderLyric()
    }

    private func renderLyric() {
        if Thread.isMainThread {
            enqueueCurrentFrame()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.enqueueCurrentFrame()
            }
        }
    }

    private func enqueueCurrentFrame() {
        guard let layer = displayLayer,
              let sampleBuffer = LyricSampleBufferFactory.makeSampleBuffer(current: currentLyric, next: nextLyric) else { return }
        print("[PiP-Verify] enqueue-pre layer=\(ObjectIdentifier(layer)) status=\(layer.status.rawValue) ready=\(layer.isReadyForMoreMediaData) error=\(String(describing: layer.error))")
        if layer.status == .failed {
            layer.flush()
        }
        layer.enqueue(sampleBuffer)
        print("[PiP-Verify] enqueue-post layer=\(ObjectIdentifier(layer)) status=\(layer.status.rawValue) ready=\(layer.isReadyForMoreMediaData) error=\(String(describing: layer.error))")
    }

    private func logDelegateEvent(_ name: String, size: CMVideoDimensions? = nil) {
        let layerID = displayLayer.map { String(describing: ObjectIdentifier($0)) } ?? "nil"
        let sizeText = size.map { "\($0.width)x\($0.height)" } ?? "-"
        print("[PiP-Verify] \(name) active=\(isPiPActive) layer=\(layerID) renderSize=\(sizeText)")
    }

    // MARK: - AVPictureInPictureSampleBufferPlaybackDelegate
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {}

    func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        return CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        return false
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        logDelegateEvent("didTransitionToRenderSize", size: newRenderSize)
        renderLyric()
    }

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
            self.logDelegateEvent("didStartPictureInPicture")
            self.renderLyric()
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
                    self.renderLyric()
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
