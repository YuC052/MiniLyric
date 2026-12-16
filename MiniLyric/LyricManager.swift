import Foundation
import MediaPlayer
import Combine

struct LyricLine: Equatable {
    let time: TimeInterval
    let text: String
}

final class LyricManager: ObservableObject {
    @Published var trackTitle: String = "未在播放"
    @Published var artistName: String = "请先在 Apple Music 中播放歌曲"
    @Published var currentLyric: String = "等待 Apple Music 播放..."
    @Published var nextLyric: String = ""
    @Published var statusMessage: String = "就绪"

    private let player = MPMusicPlayerController.systemMusicPlayer
    private var lyrics: [LyricLine] = []
    private var timer: Timer?
    private var lastSongID: String = ""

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
        let songID = "\(title)-\(artist)"

        if songID != lastSongID && !title.isEmpty {
            lastSongID = songID
            lyrics = []
            DispatchQueue.main.async {
                self.trackTitle = title
                self.artistName = artist
                self.currentLyric = "正在匹配歌词..."
                self.nextLyric = ""
                self.statusMessage = "正在从 LRCLIB 获取歌词..."
            }
            fetchLyrics(title: title, artist: artist)
        }

        let now = player.currentPlaybackTime
        guard !now.isNaN, now >= 0, !lyrics.isEmpty else { return }

        if let activeIndex = lyrics.lastIndex(where: { $0.time <= now }) {
            let activeText = lyrics[activeIndex].text
            let upcomingText = (activeIndex + 1 < lyrics.count) ? lyrics[activeIndex + 1].text : ""
            if currentLyric != activeText || nextLyric != upcomingText {
                DispatchQueue.main.async {
                    self.currentLyric = activeText
                    self.nextLyric = upcomingText
                }
            }
        }
    }

    private func fetchLyrics(title: String, artist: String) {
        var components = URLComponents(string: "https://lrclib.net/api/get")!
        components.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist)
        ]

        guard let url = components.url else { return }

        var request = URLRequest(url: url)
        request.setValue("MiniLyric-iOS/1.0", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10

        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard let self = self else { return }
            if let error = error {
                DispatchQueue.main.async {
                    self.currentLyric = "歌词获取失败"
                    self.nextLyric = ""
                    self.statusMessage = "网络错误：\(error.localizedDescription)"
                }
                return
            }

            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                DispatchQueue.main.async {
                    self.currentLyric = "暂未找到该歌曲歌词"
                    self.nextLyric = ""
                    self.statusMessage = "LRCLIB 未收录此曲"
                }
                return
            }

            if let synced = json["syncedLyrics"] as? String, !synced.isEmpty {
                let parsed = self.parseLRC(synced)
                DispatchQueue.main.async {
                    self.lyrics = parsed
                    self.statusMessage = "已加载 \(parsed.count) 行时间轴歌词"
                    if parsed.isEmpty {
                        self.currentLyric = "歌词格式解析失败"
                    }
                }
            } else {
                DispatchQueue.main.async {
                    self.lyrics = []
                    self.currentLyric = "该歌曲暂无时间轴歌词"
                    self.nextLyric = ""
                    self.statusMessage = "仅找到纯文本歌词，无法滚动"
                }
            }
        }.resume()
    }

    private func parseLRC(_ lrc: String) -> [LyricLine] {
        var result: [LyricLine] = []
        let pattern = #"\[(\d+):(\d+(?:\.\d+)?)\](.*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }

        for line in lrc.components(separatedBy: .newlines) {
            let nsRange = NSRange(line.startIndex..., in: line)
            if let match = regex.firstMatch(in: line, range: nsRange),
               let minRange = Range(match.range(at: 1), in: line),
               let secRange = Range(match.range(at: 2), in: line),
               let txtRange = Range(match.range(at: 3), in: line) {
                let minutes = Double(line[minRange]) ?? 0
                let seconds = Double(line[secRange]) ?? 0
                let text = String(line[txtRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    result.append(LyricLine(time: minutes * 60.0 + seconds, text: text))
                }
            }
        }
        return result.sorted { $0.time < $1.time }
    }
}
