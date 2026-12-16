import AVKit
import AVFoundation
import UIKit
import Combine

final class LyricsPiPViewController: AVPictureInPictureVideoCallViewController {
    private let currentLabel = UILabel()
    private let nextLabel = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(red: 0.08, green: 0.08, blue: 0.10, alpha: 1.0)
        configure(currentLabel, size: 56, weight: .bold, color: .white)
        configure(nextLabel, size: 36, weight: .medium, color: UIColor(white: 0.68, alpha: 1.0))
        view.addSubview(currentLabel)
        view.addSubview(nextLabel)
    }

    private func configure(_ label: UILabel, size: CGFloat, weight: UIFont.Weight, color: UIColor) {
        label.textColor = color
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textAlignment = .center
        label.numberOfLines = 1
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.35
        label.lineBreakMode = .byTruncatingTail
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutLabels()
    }

    private func layoutLabels() {
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        let inset: CGFloat = 24
        let width = max(0, bounds.width - inset * 2)
        let hasNext = !(nextLabel.text ?? "").isEmpty
        if hasNext {
            let topHeight = bounds.height * 0.58
            currentLabel.frame = CGRect(x: inset, y: 0, width: width, height: topHeight)
            nextLabel.frame = CGRect(x: inset, y: topHeight, width: width, height: bounds.height - topHeight)
        } else {
            currentLabel.frame = CGRect(x: inset, y: 0, width: width, height: bounds.height)
            nextLabel.frame = .zero
        }
    }

    func update(current: String, next: String) {
        if !isViewLoaded {
            loadViewIfNeeded()
        }
        currentLabel.text = current
        nextLabel.text = next
        nextLabel.isHidden = next.isEmpty
        layoutLabels()
    }
}

final class PiPRenderer: NSObject, ObservableObject, AVPictureInPictureControllerDelegate {
    @Published var isPiPActive: Bool = false
    @Published var errorMessage: String = ""

    private weak var sourceView: UIView?
    private var pipController: AVPictureInPictureController?
    private let pipContentViewController = LyricsPiPViewController()
    private var pipRetryCount: Int = 0
    private var retryWorkItem: DispatchWorkItem?

    override init() {
        super.init()
        setupAudioSession()
    }

    func attach(sourceView: UIView, initialCurrent: String, initialNext: String) {
        pipContentViewController.update(current: initialCurrent, next: initialNext)
        guard self.sourceView !== sourceView else { return }
        self.sourceView = sourceView
        setupAudioSession()

        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            DispatchQueue.main.async {
                self.errorMessage = "当前设备不支持画中画"
            }
            return
        }

        pipContentViewController.preferredContentSize = CGSize(width: 640, height: 180)
        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: sourceView,
            contentViewController: pipContentViewController
        )
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        self.pipController = controller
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
        if Thread.isMainThread {
            pipContentViewController.update(current: current, next: next)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.pipContentViewController.update(current: current, next: next)
            }
        }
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
