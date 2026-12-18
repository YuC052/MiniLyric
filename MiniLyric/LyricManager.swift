import Foundation
import MediaPlayer
import Combine
import UIKit

final class LyricManager: ObservableObject {
    @Published var trackTitle: String = "未在播放"
    @Published var artistName: String = "请先在 Apple Music 中播放歌曲"
    @Published var currentLyric: String = "等待 Apple Music 播放..."
    @Published var nextLyric: String = ""
    @Published var currentTranslation: String? = nil
    @Published var statusMessage: String = "就绪"
    @Published var lines: [LyricLine] = []
    @Published var lyricsRevision: Int = 0
    @Published var currentSongKey: String = ""
    @Published var artworkImage: UIImage? = nil
    @Published var playbackStateRaw: Int = 0

    private let player = MPMusicPlayerController.systemMusicPlayer
    private var timer: Timer?
    private var nowPlayingObserver: NSObjectProtocol?
    private var playbackStateObserver: NSObjectProtocol?
    private var lastSongID: String = ""
    private var requestSequence: Int = 0
    private var pendingForceRefresh: Bool = false

    init() {
        requestAuthorization()
        player.beginGeneratingPlaybackNotifications()
        nowPlayingObserver = NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerNowPlayingItemDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.syncPlayback()
        }
        playbackStateObserver = NotificationCenter.default.addObserver(
            forName: .MPMusicPlayerControllerPlaybackStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.syncPlayback()
        }
        startMonitoring()
    }

    deinit {
        timer?.invalidate()
        if let observer = nowPlayingObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = playbackStateObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        player.endGeneratingPlaybackNotifications()
    }

    func requestAuthorization() {
        MPMediaLibrary.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                switch status {
                case .authorized:
                    self?.statusMessage = "已获取媒体库权限"
                case .denied, .restricted:
                    self?.statusMessage = "请在系统设置中允许访问“媒体与 Apple Music”"
                default:
                    self?.statusMessage = "等待授权"
                }
            }
        }
    }

    func startMonitoring() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            self?.syncPlayback()
        }
    }

    func refreshCurrentSong() {
        pendingForceRefresh = true
        lastSongID = ""
        syncPlayback()
    }

    private func syncPlayback() {
        let stateRaw = player.playbackState.rawValue
        if playbackStateRaw != stateRaw {
            playbackStateRaw = stateRaw
        }

        guard let item = player.nowPlayingItem else {
            return
        }

        let title = item.title ?? ""
        let artist = item.artist ?? ""
        let album = item.albumTitle ?? ""
        let duration = item.playbackDuration
        let roundedDuration = duration > 0 ? Int(duration.rounded()) : 0
        let songID = "\(item.playbackStoreID)|\(title)|\(artist)|\(album)|\(roundedDuration)"

        if songID != lastSongID && !title.isEmpty {
            let forceRefresh = pendingForceRefresh
            pendingForceRefresh = false
            lastSongID = songID
            requestSequence += 1
            let token = requestSequence
            let artwork = item.artwork?.image(at: CGSize(width: 160, height: 160))

            DispatchQueue.main.async {
                self.currentSongKey = songID
                self.trackTitle = title
                self.artistName = artist
                self.lines = []
                self.currentLyric = "正在匹配歌词..."
                self.nextLyric = ""
                self.currentTranslation = nil
                self.statusMessage = forceRefresh
                    ? "正在重新匹配（跳过缓存）：AMLL / 网易云 / 酷狗 / QQ..."
                    : "正在从 AMLL / 网易云 / 酷狗 / QQ / LRCLIB 获取歌词..."
                self.artworkImage = artwork
                self.lyricsRevision += 1
            }

            MultiSourceLyricService.shared.fetchLyrics(
                title: title,
                artist: artist,
                album: album,
                duration: duration,
                storeID: item.playbackStoreID,
                forceRefresh: forceRefresh
            ) { [weak self] result in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    guard self.requestSequence == token else { return }
                    self.apply(result, token: token)
                }
            }
        }

        updateDisplay(at: player.currentPlaybackTime)
    }

    private func apply(_ result: LyricFetchResult, token: Int) {
        guard requestSequence == token else { return }
        guard !result.lines.isEmpty else {
            lines = []
            lyricsRevision += 1
            currentLyric = "暂未找到该歌曲歌词"
            nextLyric = ""
            currentTranslation = nil
            statusMessage = "AMLL / 网易云 / 酷狗 / QQ / LRCLIB 均未找到时间轴歌词"
            return
        }

        lines = result.lines
        lyricsRevision += 1
        let wordHint = result.isWordByWord ? "真逐字" : "逐行整句亮"
        let transHint: String
        switch result.translationSource {
        case .human:
            transHint = "人工翻译"
        case .hybrid:
            transHint = "人工+机翻补全"
        case .machine:
            transHint = "机翻兜底"
        case .none:
            if result.lines.isEmpty {
                transHint = "无翻译(未获取到歌词)"
            } else if LyricLanguageDetector.isChinese(lines: result.lines) {
                transHint = "无翻译(中文歌曲)"
            } else {
                transHint = "翻译补全中..."
            }
        }
        let displaySource = result.source
            .replacingOccurrences(of: "NetEase-YRC", with: "网易云YRC")
            .replacingOccurrences(of: "NetEase-LRC", with: "网易云")
            .replacingOccurrences(of: "Kugou-KRC", with: "酷狗KRC")
        statusMessage = "\(displaySource) · \(wordHint) · \(result.lines.count) 行 · \(transHint)"
        updateDisplay(at: player.currentPlaybackTime)
    }

    private func updateDisplay(at now: TimeInterval) {
        guard !lines.isEmpty else { return }
        let safeNow = now.isNaN ? 0 : max(0, now)
        if let activeIndex = lines.lastIndex(where: { $0.startTime <= safeNow }) {
            let line = lines[activeIndex]
            let upcoming = activeIndex + 1 < lines.count ? lines[activeIndex + 1].text : ""
            if currentLyric != line.text { currentLyric = line.text }
            if nextLyric != upcoming { nextLyric = upcoming }
            if currentTranslation != line.translation { currentTranslation = line.translation }
        } else {
            let firstText = lines.first?.text ?? ""
            if currentLyric != "♪ 前奏" { currentLyric = "♪ 前奏" }
            if nextLyric != firstText { nextLyric = firstText }
            if currentTranslation != nil { currentTranslation = nil }
        }
    }
}
