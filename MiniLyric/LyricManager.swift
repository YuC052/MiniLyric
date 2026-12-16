import Foundation
import MediaPlayer
import Combine

struct LyricLine: Equatable {
    let time: TimeInterval
    let text: String
}

private struct LRCLibTrack: Decodable {
    let trackName: String?
    let artistName: String?
    let albumName: String?
    let duration: TimeInterval?
    let syncedLyrics: String?
    let plainLyrics: String?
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
    private var requestSequence: Int = 0
    private var activeTask: URLSessionDataTask?

    init() {
        requestAuthorization()
        startMonitoring()
    }

    deinit {
        timer?.invalidate()
        activeTask?.cancel()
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
            lyrics = []
            DispatchQueue.main.async {
                self.trackTitle = title
                self.artistName = artist
                self.currentLyric = "正在匹配歌词..."
                self.nextLyric = ""
                self.statusMessage = "正在从 LRCLIB 获取歌词..."
            }
            fetchLyrics(title: title, artist: artist, album: album, duration: duration)
        }

        applyCurrentLine(at: player.currentPlaybackTime)
    }

    private func applyCurrentLine(at now: TimeInterval) {
        guard !now.isNaN, now >= 0, !lyrics.isEmpty else { return }
        guard let activeIndex = lyrics.lastIndex(where: { $0.time <= now }) else { return }

        let activeText = displayText(lyrics[activeIndex].text)
        var upcomingText = ""
        if activeIndex + 1 < lyrics.count {
            upcomingText = displayText(lyrics[activeIndex + 1].text)
            if upcomingText == "♪" {
                upcomingText = ""
            }
        }

        if currentLyric != activeText || nextLyric != upcomingText {
            DispatchQueue.main.async {
                self.currentLyric = activeText
                self.nextLyric = upcomingText
            }
        }
    }

    private func displayText(_ text: String) -> String {
        return text.isEmpty ? "♪" : text
    }

    private func fetchLyrics(title: String, artist: String, album: String, duration: TimeInterval) {
        activeTask?.cancel()
        requestSequence += 1
        let token = requestSequence

        var query = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist)
        ]
        if !album.isEmpty {
            query.append(URLQueryItem(name: "album_name", value: album))
        }
        if duration > 0 {
            query.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded()))))
        }

        guard let url = makeURL(path: "/api/get", query: query) else { return }
        var request = URLRequest(url: url)
        request.setValue("MiniLyric-iOS/1.0 (https://github.com/YuC052/MiniLyric)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10

        activeTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            if (error as NSError?)?.code == NSURLErrorCancelled { return }

            DispatchQueue.main.async {
                guard self.requestSequence == token else { return }

                if let error = error {
                    self.showNetworkError(error)
                    return
                }

                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200,
                   let data = data,
                   let track = try? JSONDecoder().decode(LRCLibTrack.self, from: data),
                   let synced = track.syncedLyrics,
                   !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.apply(synced)
                    return
                }

                self.fetchViaSearch(title: title, artist: artist, album: album, duration: duration, token: token)
            }
        }
        activeTask?.resume()
    }

    private func fetchViaSearch(title: String, artist: String, album: String, duration: TimeInterval, token: Int) {
        var query = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist)
        ]
        if !album.isEmpty {
            query.append(URLQueryItem(name: "album_name", value: album))
        }

        guard let url = makeURL(path: "/api/search", query: query) else { return }
        var request = URLRequest(url: url)
        request.setValue("MiniLyric-iOS/1.0 (https://github.com/YuC052/MiniLyric)", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 10

        activeTask?.cancel()
        activeTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            if (error as NSError?)?.code == NSURLErrorCancelled { return }

            DispatchQueue.main.async {
                guard self.requestSequence == token else { return }

                if let error = error {
                    self.showNetworkError(error)
                    return
                }

                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                var tracks: [LRCLibTrack] = []
                if status == 200, let data = data,
                   let decoded = try? JSONDecoder().decode([LRCLibTrack].self, from: data) {
                    tracks = decoded
                }

                if let best = Self.bestMatch(in: tracks, title: title, artist: artist, duration: duration),
                   let synced = best.syncedLyrics,
                   !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.apply(synced)
                } else {
                    self.lyrics = []
                    self.currentLyric = "暂未找到该歌曲歌词"
                    self.nextLyric = ""
                    self.statusMessage = "LRCLIB 未收录此曲或暂无时间轴歌词"
                }
            }
        }
        activeTask?.resume()
    }

    private func showNetworkError(_ error: Error) {
        currentLyric = "歌词获取失败"
        nextLyric = ""
        statusMessage = "网络错误：\(error.localizedDescription)"
    }

    private func apply(_ synced: String) {
        let parsed = Self.parseLRC(synced)
        lyrics = parsed
        let lyricCount = parsed.filter { !$0.text.isEmpty }.count
        guard !parsed.isEmpty, lyricCount > 0 else {
            currentLyric = "歌词格式解析失败"
            nextLyric = ""
            statusMessage = "已获取歌词但格式解析失败"
            return
        }
        statusMessage = "已加载 \(lyricCount) 行时间轴歌词"
        if let first = parsed.first {
            let firstText = displayText(first.text)
            if first.time > 0.8 {
                currentLyric = "♪ 前奏"
                nextLyric = firstText
            } else {
                currentLyric = firstText
                nextLyric = parsed.count > 1 ? displayText(parsed[1].text) : ""
            }
        }
    }

    private static func bestMatch(in tracks: [LRCLibTrack], title: String, artist: String, duration: TimeInterval) -> LRCLibTrack? {
        let usable = tracks.filter { track in
            guard let synced = track.syncedLyrics else { return false }
            return !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !usable.isEmpty else { return nil }

        let wantedTitle = title.lowercased()
        let wantedArtist = artist.lowercased()

        func score(_ track: LRCLibTrack) -> Double {
            var value = 0.0
            let candidateTitle = (track.trackName ?? "").lowercased()
            let candidateArtist = (track.artistName ?? "").lowercased()
            if !wantedTitle.isEmpty, !candidateTitle.isEmpty,
               candidateTitle.contains(wantedTitle) || wantedTitle.contains(candidateTitle) {
                value += 1.0
            }
            if !wantedArtist.isEmpty, !candidateArtist.isEmpty,
               candidateArtist.contains(wantedArtist) || wantedArtist.contains(candidateArtist) {
                value += 1.0
            }
            if duration > 0, let trackDuration = track.duration {
                value += max(0.0, 1.0 - abs(trackDuration - duration) / 15.0)
            }
            return value
        }

        return usable.max { score($0) < score($1) }
    }

    private func makeURL(path: String, query: [URLQueryItem]) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "lrclib.net"
        components.path = path
        components.queryItems = query
        return components.url
    }

    static func parseLRC(_ lrc: String) -> [LyricLine] {
        var offset: TimeInterval = 0
        if let offsetRegex = try? NSRegularExpression(pattern: #"\[offset:\s*([+-]?\d+)\s*\]"#, options: .caseInsensitive) {
            let fullRange = NSRange(lrc.startIndex..., in: lrc)
            if let match = offsetRegex.firstMatch(in: lrc, range: fullRange),
               let valueRange = Range(match.range(at: 1), in: lrc),
               let milliseconds = Double(lrc[valueRange]) {
                offset = milliseconds / 1000.0
            }
        }

        guard let tagRegex = try? NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]"#),
              let enhancedRegex = try? NSRegularExpression(pattern: #"<[^>]*>"#) else {
            return []
        }

        var result: [LyricLine] = []

        for rawLine in lrc.components(separatedBy: .newlines) {
            let nsRange = NSRange(rawLine.startIndex..., in: rawLine)
            let matches = tagRegex.matches(in: rawLine, range: nsRange)
            guard let lastMatch = matches.last else { continue }

            let textStart = lastMatch.range.location + lastMatch.range.length
            let textRange = NSRange(location: textStart, length: nsRange.length - textStart)
            let rawText = (rawLine as NSString).substring(with: textRange)
            let textNSRange = NSRange(rawText.startIndex..., in: rawText)
            let cleanedText = enhancedRegex.stringByReplacingMatches(in: rawText, range: textNSRange, withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)

            for match in matches {
                guard let minuteRange = Range(match.range(at: 1), in: rawLine),
                      let secondRange = Range(match.range(at: 2), in: rawLine) else { continue }
                let minutes = Double(rawLine[minuteRange]) ?? 0
                let seconds = Double(rawLine[secondRange]) ?? 0
                var fraction = 0.0
                if match.range(at: 3).location != NSNotFound,
                   let fractionRange = Range(match.range(at: 3), in: rawLine) {
                    let fractionString = String(rawLine[fractionRange])
                    if let value = Double(fractionString) {
                        fraction = value / pow(10.0, Double(fractionString.count))
                    }
                }
                let time = max(0, minutes * 60.0 + seconds + fraction + offset)
                result.append(LyricLine(time: time, text: cleanedText))
            }
        }

        return result.sorted { $0.time < $1.time }
    }
}
