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
    @Published var artworkImage: UIImage? = nil

    private let player = MPMusicPlayerController.systemMusicPlayer
    private var timer: Timer?
    private var lastSongID: String = ""
    private var requestSequence: Int = 0

    init() {
        requestAuthorization()
        startMonitoring()
    }

    deinit {
        timer?.invalidate()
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
        lastSongID = ""
        syncPlayback()
    }

    private func syncPlayback() {
        guard let item = player.nowPlayingItem else {
            return
        }

        let title = item.title ?? ""
        let artist = item.artist ?? ""
        let album = item.albumTitle ?? ""
        let duration = item.playbackDuration
        let songID = "\(title)-\(artist)-\(album)"

        if songID != lastSongID && !title.isEmpty {
            lastSongID = songID
            requestSequence += 1
            let token = requestSequence
            let artwork = item.artwork?.image(at: CGSize(width: 160, height: 160))
            lines = []

            DispatchQueue.main.async {
                self.trackTitle = title
                self.artistName = artist
                self.currentLyric = "正在匹配歌词..."
                self.nextLyric = ""
                self.currentTranslation = nil
                self.statusMessage = "正在从网易云 / QQ / LRCLIB 获取歌词..."
                self.artworkImage = artwork
            }

            MultiSourceLyricService.shared.fetchLyrics(title: title, artist: artist, album: album, duration: duration) { [weak self] result in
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
            statusMessage = "网易云 / QQ / LRCLIB 均未找到时间轴歌词"
            return
        }

        lines = result.lines
        lyricsRevision += 1
        let wordHint = result.isWordByWord ? "真逐字" : "逐行整句亮"
        let transHint: String
        switch result.translationSource {
        case .human:
            transHint = "人工翻译"
        case .machine:
            transHint = "机翻兜底"
        case .none:
            if result.lines.isEmpty {
                transHint = "无翻译(未获取到歌词)"
            } else if LyricLanguageDetector.isChinese(result.lines.map { $0.text }.joined(separator: " ")) {
                transHint = "无翻译(中文歌曲)"
            } else {
                transHint = "无翻译(人工翻译不足，机翻兜底中)"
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
        if let activeIndex = lines.lastIndex(where: { $0.startTime <= now }) {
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
