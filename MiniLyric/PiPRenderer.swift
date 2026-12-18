import AVKit
import AVFoundation
import UIKit
import Combine
import MediaPlayer
import QuartzCore
import Dispatch

final class PiPRenderer: NSObject, ObservableObject, AVPictureInPictureSampleBufferPlaybackDelegate, AVPictureInPictureControllerDelegate {
    @Published var isPiPActive: Bool = false
    @Published var errorMessage: String = ""

    @Published private(set) var onsetDelayMS = 0

    func setOnsetDelay(_ value: Int) {
        guard !currentSongKey.isEmpty else { return }
        onsetDelayMS = min(500, max(0, value))
        UserDefaults.standard.set(onsetDelayMS, forKey: "onset." + currentSongKey)
        renderCurrentFrame(force: true)
    }

    private var displayLayer: AVSampleBufferDisplayLayer?
    private var pipController: AVPictureInPictureController?
    private var lines: [LyricLine] = []
    private var currentSongKey: String = ""
    private var placeholderText: String? = nil
    private var artworkBackground: CGImage?
    private var artworkSongKey: String = ""
    private let player = MPMusicPlayerController.systemMusicPlayer

    private var renderTimer: DispatchSourceTimer?
    private var playbackObserver: NSObjectProtocol?
    private var nowPlayingObserver: NSObjectProtocol?
    private var lastSyncedPlaybackTime: TimeInterval = 0
    private var lastSyncWallTime: CFTimeInterval = 0
    private var lastActiveLineIndex: Int?
    private var previousLine: LyricLine?
    private var transitionStartWallTime: CFTimeInterval = 0
    private var transitionDuration: CFTimeInterval = 0.38
    private var isSequentialAdvance: Bool = true
    private var lastStaticFrameSignature: String = ""

    private var pipRetryCount: Int = 0
    private var retryWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        setupAudioSession()
        player.beginGeneratingPlaybackNotifications()
        playbackObserver = NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerPlaybackStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handlePlaybackStateChange()
        }
        nowPlayingObserver = NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerNowPlayingItemDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleNowPlayingItemChange()
        }
    }

    deinit {
        renderTimer?.cancel()
        if let observer = playbackObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = nowPlayingObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        player.endGeneratingPlaybackNotifications()
    }

    func attach(displayLayer: AVSampleBufferDisplayLayer) {
        if self.displayLayer === displayLayer {
            renderCurrentFrame(force: true)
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

        renderCurrentFrame(force: true)
    }

    func setLyrics(_ newLines: [LyricLine], songKey: String = "", placeholderText: String? = nil) {
        let isSongSwitch = (!songKey.isEmpty && songKey != currentSongKey) || newLines.isEmpty
        if !songKey.isEmpty && songKey != currentSongKey {
            currentSongKey = songKey
            onsetDelayMS = UserDefaults.standard.integer(forKey: "onset." + songKey)
        }
        self.placeholderText = placeholderText
        if isSongSwitch {
            previousLine = nil
            lastActiveLineIndex = nil
            transitionStartWallTime = 0
            transitionDuration = 0.38
            isSequentialAdvance = true
            syncPlaybackTime(force: true)
        }
        lines = newLines
        lastStaticFrameSignature = ""
        renderCurrentFrame(force: true)
        ensureRenderTimerSynced()
    }

    func updateArtwork(_ image: UIImage?, songKey: String) {
        guard songKey != artworkSongKey || (artworkBackground == nil && image != nil) else { return }
        artworkSongKey = songKey
        artworkBackground = LyricSampleBufferFactory.makeBackgroundImage(from: image)
        lastStaticFrameSignature = ""
        print("[PiP-V3.0] artworkBg cached=\(artworkBackground != nil) song=\(songKey)")
        if pipController?.isPictureInPictureActive == true {
            renderCurrentFrame(force: true)
        }
    }

    /// Self-healing check invoked periodically or on state updates so PiP never stays frozen after pause/resume
    func ensureRenderTimerSynced() {
        guard pipController?.isPictureInPictureActive == true else { return }
        if player.playbackState == .playing {
            if renderTimer == nil {
                syncPlaybackTime(force: true)
                startRenderTimerIfNeeded()
                renderCurrentFrame(force: true)
            }
        } else if renderTimer != nil {
            stopRenderTimer()
        }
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

    func togglePiP() {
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
            syncPlaybackTime(force: true)
            renderCurrentFrame(force: true)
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

    // MARK: - Playback clock & timer

    private func syncPlaybackTime(force: Bool) {
        let wall = CACurrentMediaTime()
        if force || lastSyncWallTime == 0 || wall - lastSyncWallTime >= 0.45 {
            let reported = player.currentPlaybackTime
            lastSyncedPlaybackTime = reported.isNaN ? 0 : max(0, reported)
            lastSyncWallTime = wall
        }
    }

    private func currentPlaybackTime() -> TimeInterval {
        let wall = CACurrentMediaTime()
        let isPlaying = player.playbackState == .playing
        if !isPlaying {
            let reported = player.currentPlaybackTime
            lastSyncedPlaybackTime = reported.isNaN ? 0 : max(0, reported)
            lastSyncWallTime = wall
            return lastSyncedPlaybackTime
        }
        if lastSyncWallTime == 0 || wall - lastSyncWallTime >= 0.45 {
            let reported = player.currentPlaybackTime
            lastSyncedPlaybackTime = reported.isNaN ? 0 : max(0, reported)
            lastSyncWallTime = wall
        }
        if lastSyncedPlaybackTime.isNaN { return 0 }
        let elapsed = max(0, wall - lastSyncWallTime)
        return max(0, lastSyncedPlaybackTime + elapsed)
    }

    private func handlePlaybackStateChange() {
        guard pipController?.isPictureInPictureActive == true else {
            stopRenderTimer()
            return
        }
        if player.playbackState == .playing {
            syncPlaybackTime(force: true)
            startRenderTimerIfNeeded()
            renderCurrentFrame(force: true)
        } else {
            syncPlaybackTime(force: true)
            stopRenderTimer()
            renderCurrentFrame(force: true)
        }
    }

    private func handleNowPlayingItemChange() {
        syncPlaybackTime(force: true)
        lastStaticFrameSignature = ""
        if pipController?.isPictureInPictureActive == true {
            renderCurrentFrame(force: true)
            ensureRenderTimerSynced()
        }
    }

    private func startRenderTimerIfNeeded() {
        guard pipController?.isPictureInPictureActive == true, player.playbackState == .playing else { return }
        if renderTimer != nil { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            self?.tick()
        }
        renderTimer = timer
        timer.resume()
    }

    private func stopRenderTimer() {
        renderTimer?.cancel()
        renderTimer = nil
    }

    private func tick() {
        guard pipController?.isPictureInPictureActive == true else {
            stopRenderTimer()
            return
        }
        guard player.playbackState == .playing else {
            stopRenderTimer()
            return
        }
        renderCurrentFrame(force: false)
    }

    private func wordSweepPosition(for line: LyricLine, at time: TimeInterval) -> Double? {
        guard let words = line.words, !words.isEmpty else { return nil }
        return LyricSampleBufferFactory.computeWordSweepCharPosition(words: words, currentTime: line.sweepTime(time, delayMS: onsetDelayMS))
    }

    private func renderCurrentFrame(force: Bool = false) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.renderCurrentFrame(force: force)
            }
            return
        }
        guard let layer = displayLayer else { return }

        let now = CACurrentMediaTime()
        let time = currentPlaybackTime()
        let activeIndex = lines.lastIndex(where: { $0.startTime <= time })

        if activeIndex != lastActiveLineIndex {
            let oldIndex = lastActiveLineIndex
            if let oldIndex = oldIndex, oldIndex >= 0, oldIndex < lines.count {
                previousLine = lines[oldIndex]
            } else {
                previousLine = nil
            }
            if let oldIndex = oldIndex, let newIndex = activeIndex, newIndex == oldIndex + 1 {
                isSequentialAdvance = true
                transitionDuration = 0.38
            } else {
                isSequentialAdvance = false
                transitionDuration = 0.25
            }
            lastActiveLineIndex = activeIndex
            transitionStartWallTime = now
        }

        let elapsed = now - transitionStartWallTime
        let rawT: CGFloat
        if transitionDuration > 0 && transitionStartWallTime > 0 {
            rawT = min(max(CGFloat(elapsed / transitionDuration), 0.0), 1.0)
        } else {
            rawT = 1.0
        }

        let currentLine: LyricLine? = activeIndex.map { lines[$0] }
        let nextLine: LyricLine?
        if let activeIndex = activeIndex {
            nextLine = activeIndex + 1 < lines.count ? lines[activeIndex + 1] : nil
        } else {
            nextLine = lines.first
        }
        let wordSweep: Double? = currentLine.flatMap { wordSweepPosition(for: $0, at: time) }

        // Skip redundant pixel buffer allocations on static frames (line-only lyrics or finished sweep)
        if !force && rawT >= 1.0 && wordSweep == nil {
            let signature = "\(activeIndex ?? -1)|\(currentLine?.text ?? "")|\(currentLine?.translation ?? "")|\(nextLine?.text ?? "")|\(placeholderText ?? "")|\(artworkSongKey)"
            if signature == lastStaticFrameSignature {
                return
            }
            lastStaticFrameSignature = signature
        } else {
            lastStaticFrameSignature = ""
        }

        guard let sampleBuffer = LyricSampleBufferFactory.makeSampleBuffer(
            currentLine: currentLine,
            nextLine: nextLine,
            progress: 0.0,
            wordSweepCharPosition: wordSweep,
            translation: currentLine?.translation,
            previousLine: previousLine,
            rawT: rawT,
            isSequentialAdvance: isSequentialAdvance,
            background: artworkBackground,
            placeholderText: placeholderText
        ) else { return }

        if layer.status == .failed {
            layer.flush()
        }
        layer.enqueue(sampleBuffer)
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
        renderCurrentFrame(force: true)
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
            self.syncPlaybackTime(force: true)
            self.renderCurrentFrame(force: true)
            self.startRenderTimerIfNeeded()
        }
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        DispatchQueue.main.async {
            self.retryWorkItem?.cancel()
            self.retryWorkItem = nil
            self.isPiPActive = false
            self.stopRenderTimer()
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
                    self.syncPlaybackTime(force: true)
                    self.renderCurrentFrame(force: true)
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
