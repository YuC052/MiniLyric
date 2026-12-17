import Foundation

struct LyricFetchResult {
    let lines: [LyricLine]
    let source: String
    let isWordByWord: Bool
    let hasTranslation: Bool
    var translationSource: TranslationSource = .none
}

final class MultiSourceLyricService {
    static let shared = MultiSourceLyricService()

    private struct CachedLyrics: Codable {
        let lines: [LyricLine]
        let source: String
        let isWordByWord: Bool
        let hasTranslation: Bool
        let translationSource: TranslationSource?
    }

    private var memoryCache: [String: LyricFetchResult] = [:]
    private let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"
    private let lrclibUserAgent = "MiniLyric-iOS/1.0 (https://github.com/YuC052/MiniLyric)"

    func fetchLyrics(title: String, artist: String, album: String, duration: TimeInterval, onUpdate: @escaping (LyricFetchResult) -> Void) {
        let cleanTitle = TrackQueryNormalizer.cleanTitle(title)
        let key = "v2.7_\(artist.lowercased())|\(title.lowercased())"

        if let cached = memoryCache[key] {
            deliverCached(cached, key: key, onUpdate: onUpdate)
            return
        }
        if let disk = loadDiskCache(key: key) {
            memoryCache[key] = disk
            deliverCached(disk, key: key, onUpdate: onUpdate)
            return
        }

        fetchNetEase(title: cleanTitle, artist: artist, duration: duration) { [weak self] netease in
            guard let self = self else { return }
            if let netease = netease {
                let combinedText = netease.lines.map { $0.text }.joined(separator: " ")
                let isChinese = LyricLanguageDetector.isChinese(combinedText)
                let coverage = isChinese ? 0 : self.translationCoverage(lines: netease.lines)
                if isChinese || coverage >= 0.3 {
                    self.finalize(result: netease, key: key, onUpdate: onUpdate)
                    return
                }
                self.fetchQQ(title: cleanTitle, artist: artist, duration: duration) { [weak self] qq in
                    guard let self = self else { return }
                    if let qq = qq, qq.hasTranslation {
                        var mergedLines = netease.lines
                        LRCUtility.mergeTranslations(from: qq.lines, to: &mergedLines)
                        let hasTrans = mergedLines.contains { !($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                        let merged = LyricFetchResult(lines: mergedLines, source: netease.source, isWordByWord: netease.isWordByWord, hasTranslation: hasTrans)
                        self.finalize(result: merged, key: key, onUpdate: onUpdate)
                    } else {
                        self.finalize(result: netease, key: key, onUpdate: onUpdate)
                    }
                }
                return
            }

            self.fetchQQ(title: cleanTitle, artist: artist, duration: duration) { [weak self] qq in
                guard let self = self else { return }
                if let qq = qq {
                    self.finalize(result: qq, key: key, onUpdate: onUpdate)
                    return
                }
                self.fetchLRCLIB(title: cleanTitle, artist: artist, album: album, duration: duration) { [weak self] lrclib in
                    guard let self = self else { return }
                    if let lrclib = lrclib {
                        self.finalize(result: lrclib, key: key, onUpdate: onUpdate)
                    } else {
                        DispatchQueue.main.async {
                            onUpdate(LyricFetchResult(lines: [], source: "None", isWordByWord: false, hasTranslation: false))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Finalize, language detection, translation fallback & cache

    private func translationCoverage(lines: [LyricLine]) -> Double {
        let textLines = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !textLines.isEmpty else { return 0 }
        let translatedCount = textLines.filter {
            !($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.count
        return Double(translatedCount) / Double(textLines.count)
    }

    private func deliverCached(_ cached: LyricFetchResult, key: String, onUpdate: @escaping (LyricFetchResult) -> Void) {
        let combinedText = cached.lines.map { $0.text }.joined(separator: " ")
        let isChinese = LyricLanguageDetector.isChinese(combinedText)
        let coverage = isChinese ? 0 : translationCoverage(lines: cached.lines)
        if cached.lines.isEmpty || isChinese || coverage >= 0.3 {
            DispatchQueue.main.async { onUpdate(cached) }
            return
        }
        let base = LyricFetchResult(
            lines: cached.lines,
            source: cached.source.replacingOccurrences(of: "+AutoTrans", with: ""),
            isWordByWord: cached.isWordByWord,
            hasTranslation: cached.hasTranslation,
            translationSource: .none
        )
        finalize(result: base, key: key, onUpdate: onUpdate)
    }

    private func finalize(result: LyricFetchResult, key: String, onUpdate: @escaping (LyricFetchResult) -> Void) {
        var lines = result.lines
        let combinedText = lines.map { $0.text }.joined(separator: " ")
        let isChinese = LyricLanguageDetector.isChinese(combinedText)
        if isChinese {
            for index in lines.indices {
                lines[index].translation = nil
            }
        }
        let coverage = isChinese ? 0 : translationCoverage(lines: lines)
        let hasHumanTranslation = coverage >= 0.3
        let hasTranslation = lines.contains { !($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let isWordByWord = lines.contains { ($0.words?.isEmpty == false) }
        var resolved = LyricFetchResult(
            lines: lines,
            source: result.source,
            isWordByWord: isWordByWord,
            hasTranslation: hasTranslation,
            translationSource: hasHumanTranslation ? .human : .none
        )
        let needsFallback = !isChinese && !hasHumanTranslation && !lines.isEmpty

        print("[PiP-V2.5] source=\(resolved.source) wordByWord=\(resolved.isWordByWord) translationSource=\(resolved.translationSource.rawValue) coverage=\(String(format: "%.2f", coverage))")
        print("[PiP-V2.5] isChinese=\(isChinese) fallbackTranslation=\(needsFallback)")

        saveDiskCache(resolved, key: key)
        memoryCache[key] = resolved
        DispatchQueue.main.async { onUpdate(resolved) }

        guard needsFallback else { return }
        translateLines(lines) { [weak self] translatedLines in
            guard let self = self else { return }
            let updatedHasTranslation = translatedLines.contains { !($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let updated = LyricFetchResult(
                lines: translatedLines,
                source: resolved.source + "+AutoTrans",
                isWordByWord: resolved.isWordByWord,
                hasTranslation: updatedHasTranslation,
                translationSource: updatedHasTranslation ? .machine : .none
            )
            self.saveDiskCache(updated, key: key)
            self.memoryCache[key] = updated
            DispatchQueue.main.async { onUpdate(updated) }
        }
    }

    // MARK: - NetEase

    private func fetchNetEase(title: String, artist: String, duration: TimeInterval, completion: @escaping (LyricFetchResult?) -> Void) {
        let cleanTitle = TrackQueryNormalizer.cleanTitle(title)
        let cleanArtist = TrackQueryNormalizer.cleanTitle(artist)
        let firstQuery = [cleanTitle, cleanArtist].filter { !$0.isEmpty }.joined(separator: " ")

        searchNetEase(query: firstQuery) { [weak self] songs in
            guard let self = self else { return }
            if songs.isEmpty && !cleanTitle.isEmpty && firstQuery != cleanTitle {
                self.searchNetEase(query: cleanTitle) { fallbackSongs in
                    self.selectNetEaseSong(songs: fallbackSongs, title: cleanTitle, artist: cleanArtist, duration: duration, completion: completion)
                }
            } else {
                self.selectNetEaseSong(songs: songs, title: cleanTitle, artist: cleanArtist, duration: duration, completion: completion)
            }
        }
    }

    private func searchNetEase(query: String, completion: @escaping ([[String: Any]]) -> Void) {
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "s", value: query),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "8"),
            URLQueryItem(name: "offset", value: "0")
        ]
        let body = components.percentEncodedQuery ?? ""
        let headers = [
            "User-Agent": userAgent,
            "Referer": "https://music.163.com/",
            "Content-Type": "application/x-www-form-urlencoded",
            "Cookie": "appver=1.5.0.75771;"
        ]
        guard let postURL = URL(string: "https://music.163.com/api/cloudsearch/pc") else {
            completion([])
            return
        }
        requestJSON(url: postURL, headers: headers, method: "POST", body: body) { [weak self] json, _ in
            guard let self = self else { return }
            let songs = self.extractNetEaseSongs(from: json)
            if !songs.isEmpty {
                completion(songs)
                return
            }
            var getComponents = URLComponents(string: "https://music.163.com/api/search/get/web")
            getComponents?.queryItems = [
                URLQueryItem(name: "s", value: query),
                URLQueryItem(name: "type", value: "1"),
                URLQueryItem(name: "limit", value: "8")
            ]
            guard let getURL = getComponents?.url else {
                completion([])
                return
            }
            self.requestJSON(url: getURL, headers: headers, method: "GET", body: nil) { fallbackJSON, _ in
                completion(self.extractNetEaseSongs(from: fallbackJSON))
            }
        }
    }

    private func extractNetEaseSongs(from json: Any?) -> [[String: Any]] {
        if let root = json as? [String: Any],
           let result = root["result"] as? [String: Any],
           let songs = result["songs"] as? [[String: Any]] {
            return songs
        }
        return []
    }

    private func selectNetEaseSong(songs: [[String: Any]], title: String, artist: String, duration: TimeInterval, completion: @escaping (LyricFetchResult?) -> Void) {
        guard !songs.isEmpty else {
            completion(nil)
            return
        }
        var bestID: Int64?
        var bestScore = -Double.greatestFiniteMagnitude
        for song in songs {
            guard let songID = asInt64(song["id"]) else { continue }
            let name = song["name"] as? String ?? ""
            let artistList = (song["artists"] as? [[String: Any]]) ?? (song["ar"] as? [[String: Any]]) ?? []
            let artists = artistList.compactMap { $0["name"] as? String }.joined(separator: " ")
            let durationMs = asDouble(song["dt"]) ?? asDouble(song["duration"]) ?? 0
            var candidateDuration: TimeInterval? = nil
            if durationMs > 0 {
                candidateDuration = durationMs > 100 ? durationMs / 1000.0 : durationMs
            }
            let score = TrackQueryNormalizer.score(title: name, artist: artists, duration: candidateDuration, wantedTitle: title, wantedArtist: artist, wantedDuration: duration)
            if score > bestScore {
                bestScore = score
                bestID = songID
            }
        }
        guard let selectedID = bestID else {
            completion(nil)
            return
        }
        fetchNetEaseLyric(songID: selectedID, completion: completion)
    }

    private func fetchNetEaseLyric(songID: Int64, completion: @escaping (LyricFetchResult?) -> Void) {
        var components = URLComponents(string: "https://music.163.com/api/song/lyric")
        components?.queryItems = [
            URLQueryItem(name: "id", value: String(songID)),
            URLQueryItem(name: "lv", value: "-1"),
            URLQueryItem(name: "tv", value: "-1"),
            URLQueryItem(name: "yv", value: "-1"),
            URLQueryItem(name: "rv", value: "-1"),
            URLQueryItem(name: "os", value: "pc")
        ]
        guard let url = components?.url else { completion(nil); return }

        requestJSON(url: url, headers: ["User-Agent": userAgent, "Referer": "https://music.163.com/"]) { json, _ in
            guard let root = json as? [String: Any] else { completion(nil); return }
            let yrc = ((root["yrc"] as? [String: Any])?["lyric"] as? String) ?? ""
            let lrc = ((root["lrc"] as? [String: Any])?["lyric"] as? String) ?? ""
            let tlyric = ((root["tlyric"] as? [String: Any])?["lyric"] as? String) ?? ""

            var lines: [LyricLine] = []
            var source = ""
            var isWordByWord = false
            if !yrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let parsed = YRCParser.parse(yrc)
                if !parsed.isEmpty {
                    lines = parsed
                    source = "NetEase-YRC"
                    isWordByWord = true
                }
            }
            if lines.isEmpty && !lrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines = LRCUtility.parseLRC(lrc).filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                source = "NetEase-LRC"
            }
            guard !lines.isEmpty else { completion(nil); return }
            if !tlyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                LRCUtility.attachTranslations(to: &lines, from: tlyric)
            }
            let hasTranslation = lines.contains { !($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            completion(LyricFetchResult(lines: lines, source: source, isWordByWord: isWordByWord, hasTranslation: hasTranslation))
        }
    }

    // MARK: - QQ Music

    private func fetchQQ(title: String, artist: String, duration: TimeInterval, completion: @escaping (LyricFetchResult?) -> Void) {
        let query = [title, artist].filter { !$0.isEmpty }.joined(separator: " ")
        var components = URLComponents(string: "https://c.y.qq.com/soso/fcgi-bin/client_search_cp")
        components?.queryItems = [
            URLQueryItem(name: "w", value: query),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "p", value: "1"),
            URLQueryItem(name: "n", value: "5"),
            URLQueryItem(name: "cr", value: "1"),
            URLQueryItem(name: "new_json", value: "1")
        ]
        guard let url = components?.url else { completion(nil); return }

        requestJSON(url: url, headers: ["User-Agent": userAgent, "Referer": "https://y.qq.com/"]) { [weak self] json, _ in
            guard let self = self,
                  let root = json as? [String: Any],
                  let data = root["data"] as? [String: Any],
                  let songRoot = data["song"] as? [String: Any],
                  let list = songRoot["list"] as? [[String: Any]],
                  !list.isEmpty else {
                completion(nil)
                return
            }

            var bestMid: String?
            var bestScore = -Double.greatestFiniteMagnitude
            for item in list {
                let mid = (item["mid"] as? String) ?? (item["songmid"] as? String) ?? ""
                guard !mid.isEmpty else { continue }
                let name = (item["name"] as? String) ?? (item["title"] as? String) ?? ""
                let singers = (item["singer"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }.joined(separator: " ")
                let interval = self.asDouble(item["interval"])
                let score = TrackQueryNormalizer.score(title: name, artist: singers, duration: interval, wantedTitle: title, wantedArtist: artist, wantedDuration: duration)
                if score > bestScore {
                    bestScore = score
                    bestMid = mid
                }
            }
            guard let selectedMid = bestMid else { completion(nil); return }
            self.fetchQQLyric(songMid: selectedMid, completion: completion)
        }
    }

    private func fetchQQLyric(songMid: String, completion: @escaping (LyricFetchResult?) -> Void) {
        var components = URLComponents(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg")
        components?.queryItems = [
            URLQueryItem(name: "songmid", value: songMid),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "nobase64", value: "0")
        ]
        guard let url = components?.url else { completion(nil); return }

        requestJSON(url: url, headers: ["User-Agent": userAgent, "Referer": "https://y.qq.com/"]) { [weak self] json, _ in
            guard let self = self, let root = json as? [String: Any] else { completion(nil); return }
            let lyricText = self.decodeQQText(root["lyric"] as? String ?? "")
            let transText = self.decodeQQText(root["trans"] as? String ?? "")
            var lines = LRCUtility.parseLRC(lyricText).filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard !lines.isEmpty else { completion(nil); return }
            if !transText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                LRCUtility.attachTranslations(to: &lines, from: transText)
            }
            let hasTranslation = lines.contains { !($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            completion(LyricFetchResult(lines: lines, source: "QQ", isWordByWord: false, hasTranslation: hasTranslation))
        }
    }

    private func decodeQQText(_ raw: String) -> String {
        let compact = raw.components(separatedBy: .whitespacesAndNewlines).joined()
        if let data = Data(base64Encoded: compact, options: .ignoreUnknownCharacters), let decoded = String(data: data, encoding: .utf8) {
            return Self.decodeHTMLEntities(decoded)
        }
        return Self.decodeHTMLEntities(raw)
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        var result = text
        let replacements = [
            ("&apos;", "'"),
            ("&#39;", "'"),
            ("&#x27;", "'"),
            ("&quot;", "\""),
            ("&lt;", "<"),
            ("&gt;", ">"),
            ("&nbsp;", " "),
            ("&#10;", "\n"),
            ("&#x0A;", "\n"),
            ("&#xA;", "\n"),
            ("&amp;", "&")
        ]
        for (entity, value) in replacements {
            result = result.replacingOccurrences(of: entity, with: value)
        }
        return result
    }

    // MARK: - LRCLIB fallback

    private func fetchLRCLIB(title: String, artist: String, album: String, duration: TimeInterval, completion: @escaping (LyricFetchResult?) -> Void) {
        var query = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist)
        ]
        if !album.isEmpty { query.append(URLQueryItem(name: "album_name", value: album)) }
        if duration > 0 { query.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }
        guard let getURL = makeURL(path: "/api/get", query: query) else { completion(nil); return }

        requestJSON(url: getURL, headers: ["User-Agent": lrclibUserAgent]) { [weak self] json, _ in
            guard let self = self else { return }
            if let root = json as? [String: Any],
               let synced = root["syncedLyrics"] as? String,
               !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let lines = LRCUtility.parseLRC(synced).filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if !lines.isEmpty {
                    completion(LyricFetchResult(lines: lines, source: "LRCLIB", isWordByWord: false, hasTranslation: false))
                    return
                }
            }
            self.fetchLRCLIBSearch(title: title, artist: artist, duration: duration, completion: completion)
        }
    }

    private func fetchLRCLIBSearch(title: String, artist: String, duration: TimeInterval, completion: @escaping (LyricFetchResult?) -> Void) {
        let query = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist)
        ]
        guard let url = makeURL(path: "/api/search", query: query) else { completion(nil); return }

        requestJSON(url: url, headers: ["User-Agent": lrclibUserAgent]) { [weak self] json, _ in
            guard let self = self, let tracks = json as? [[String: Any]], !tracks.isEmpty else { completion(nil); return }
            var bestScore = -Double.greatestFiniteMagnitude
            var bestSynced: String?
            for track in tracks {
                guard let synced = track["syncedLyrics"] as? String,
                      !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let name = track["trackName"] as? String ?? ""
                let singer = track["artistName"] as? String ?? ""
                let trackDuration = self.asDouble(track["duration"])
                let score = TrackQueryNormalizer.score(title: name, artist: singer, duration: trackDuration, wantedTitle: title, wantedArtist: artist, wantedDuration: duration)
                if score > bestScore {
                    bestScore = score
                    bestSynced = synced
                }
            }
            guard let synced = bestSynced else { completion(nil); return }
            let lines = LRCUtility.parseLRC(synced).filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard !lines.isEmpty else { completion(nil); return }
            completion(LyricFetchResult(lines: lines, source: "LRCLIB", isWordByWord: false, hasTranslation: false))
        }
    }

    private func makeURL(path: String, query: [URLQueryItem]) -> URL? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "lrclib.net"
        components.path = path
        components.queryItems = query
        return components.url
    }

    // MARK: - Translation fallback

    private func translateLines(_ input: [LyricLine], completion: @escaping ([LyricLine]) -> Void) {
        var lines = input
        let targetIndices = lines.indices.filter {
            !lines[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (lines[$0].translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !targetIndices.isEmpty else { completion(lines); return }

        var batches: [[Int]] = []
        var start = 0
        while start < targetIndices.count {
            let end = min(start + 25, targetIndices.count)
            batches.append(Array(targetIndices[start..<end]))
            start = end
        }

        let group = DispatchGroup()
        let lock = NSLock()
        var outputs: [Int: [String]] = [:]

        for (batchIndex, batch) in batches.enumerated() {
            group.enter()
            let joined = batch.map { input[$0].text.replacingOccurrences(of: "|||", with: " ") }.joined(separator: "|||")
            requestTranslation(text: joined) { translated in
                if let translated = translated {
                    let parts = translated.components(separatedBy: "|||").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    if parts.count == batch.count {
                        lock.lock()
                        outputs[batchIndex] = parts
                        lock.unlock()
                    } else if batch.count == 1, !translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        lock.lock()
                        outputs[batchIndex] = [translated.trimmingCharacters(in: .whitespacesAndNewlines)]
                        lock.unlock()
                    }
                }
                group.leave()
            }
        }

        group.notify(queue: .main) {
            for (batchIndex, batch) in batches.enumerated() {
                guard let parts = outputs[batchIndex], parts.count == batch.count else { continue }
                for (offset, lineIndex) in batch.enumerated() {
                    let value = parts[offset].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty {
                        lines[lineIndex].translation = value
                    }
                }
            }
            completion(lines)
        }
    }

    private func requestTranslation(text: String, completion: @escaping (String?) -> Void) {
        translateWithGoogle(text: text) { [weak self] result in
            if let result = result, !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                completion(result)
                return
            }
            self?.translateWithMyMemory(text: text, completion: completion)
        }
    }

    private func translateWithGoogle(text: String, completion: @escaping (String?) -> Void) {
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        components?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: "auto"),
            URLQueryItem(name: "tl", value: "zh-CN"),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: text)
        ]
        guard let url = components?.url else { completion(nil); return }
        requestJSON(url: url, headers: ["User-Agent": userAgent], timeout: 6) { json, _ in
            guard let root = json as? [Any], let segments = root.first as? [Any] else { completion(nil); return }
            var output = ""
            for segment in segments {
                if let parts = segment as? [Any], let piece = parts.first as? String {
                    output += piece
                }
            }
            completion(output.isEmpty ? nil : output)
        }
    }

    private func translateWithMyMemory(text: String, completion: @escaping (String?) -> Void) {
        var components = URLComponents(string: "https://api.mymemory.translated.net/get")
        components?.queryItems = [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "langpair", value: "autodetect|zh-CN")
        ]
        guard let url = components?.url else { completion(nil); return }
        requestJSON(url: url, headers: ["User-Agent": userAgent], timeout: 6) { json, _ in
            guard let root = json as? [String: Any],
                  let responseData = root["responseData"] as? [String: Any],
                  let translated = responseData["translatedText"] as? String else {
                completion(nil)
                return
            }
            let cleaned = Self.decodeHTMLEntities(translated)
            completion(cleaned.isEmpty ? nil : cleaned)
        }
    }

    // MARK: - Cache

    private func cacheFileURL(key: String) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let directory = caches.appendingPathComponent("MiniLyricLyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(stableHash(key) + ".json")
    }

    private func stableHash(_ text: String) -> String {
        var hash: UInt64 = 1469598103934665603
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1099511628211
        }
        return String(hash, radix: 16)
    }

    private func loadDiskCache(key: String) -> LyricFetchResult? {
        guard let url = cacheFileURL(key: key), let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode(CachedLyrics.self, from: data) else { return nil }
        return LyricFetchResult(
            lines: cached.lines,
            source: cached.source,
            isWordByWord: cached.isWordByWord,
            hasTranslation: cached.hasTranslation,
            translationSource: cached.translationSource ?? .none
        )
    }

    private func saveDiskCache(_ result: LyricFetchResult, key: String) {
        guard let url = cacheFileURL(key: key) else { return }
        let payload = CachedLyrics(
            lines: result.lines,
            source: result.source,
            isWordByWord: result.isWordByWord,
            hasTranslation: result.hasTranslation,
            translationSource: result.translationSource
        )
        if let data = try? JSONEncoder().encode(payload) {
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - Networking helpers

    private func requestJSON(
        url: URL,
        headers: [String: String],
        method: String = "GET",
        body: String? = nil,
        timeout: TimeInterval = 4,
        completion: @escaping (Any?, Error?) -> Void
    ) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        if let body = body {
            request.httpBody = body.data(using: .utf8)
        }
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        URLSession.shared.dataTask(with: request) { data, _, error in
            var parsed: Any?
            if let data = data {
                parsed = try? JSONSerialization.jsonObject(with: data)
            }
            DispatchQueue.main.async {
                completion(parsed, error)
            }
        }.resume()
    }

    private func asDouble(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private func asInt64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let string = value as? String { return Int64(string) }
        return nil
    }
}
