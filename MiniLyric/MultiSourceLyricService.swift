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

    private final class FetchContext {
        private let lock = NSLock()
        private var netEaseCache: [Int64: LyricFetchResult?] = [:]
        private var qqCache: [String: LyricFetchResult?] = [:]
        var kugouResult: LyricFetchResult?

        func cachedNetEase(for id: Int64) -> (hit: Bool, value: LyricFetchResult?) {
            lock.lock()
            defer { lock.unlock() }
            if let existing = netEaseCache[id] {
                return (true, existing)
            }
            return (false, nil)
        }

        func storeNetEase(_ value: LyricFetchResult?, for id: Int64) {
            lock.lock()
            netEaseCache[id] = value
            lock.unlock()
        }

        func cachedQQ(for mid: String) -> (hit: Bool, value: LyricFetchResult?) {
            lock.lock()
            defer { lock.unlock() }
            if let existing = qqCache[mid] {
                return (true, existing)
            }
            return (false, nil)
        }

        func storeQQ(_ value: LyricFetchResult?, for mid: String) {
            lock.lock()
            qqCache[mid] = value
            lock.unlock()
        }

        func allCachedNetEaseResults() -> [LyricFetchResult] {
            lock.lock()
            defer { lock.unlock() }
            return netEaseCache.values.compactMap { $0 }
        }

        func allCachedQQResults() -> [LyricFetchResult] {
            lock.lock()
            defer { lock.unlock() }
            return qqCache.values.compactMap { $0 }
        }
    }

    private var memoryCache: [String: LyricFetchResult] = [:]
    private let cacheLock = NSLock()
    private let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"
    private let lrclibUserAgent = "MiniLyric-iOS/1.0 (https://github.com/YuC052/MiniLyric)"

    func fetchLyrics(
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval,
        storeID: String = "",
        forceRefresh: Bool = false,
        onUpdate: @escaping (LyricFetchResult) -> Void
    ) {
        let roundedDuration = duration > 0 ? Int(duration.rounded()) : 0
        let key = "v4.0_\(storeID)|\(album.lowercased())|\(artist.lowercased())|\(title.lowercased())|\(roundedDuration)"

        if forceRefresh {
            cacheLock.lock()
            memoryCache.removeValue(forKey: key)
            cacheLock.unlock()
            removeDiskCache(key: key)
        } else {
            cacheLock.lock()
            let memHit = memoryCache[key]
            cacheLock.unlock()
            if let cached = memHit, !cached.lines.isEmpty {
                deliverCached(cached, key: key, onUpdate: onUpdate)
                return
            }
            if let disk = loadDiskCache(key: key), !disk.lines.isEmpty {
                cacheLock.lock()
                memoryCache[key] = disk
                cacheLock.unlock()
                deliverCached(disk, key: key, onUpdate: onUpdate)
                return
            }
        }

        let context = FetchContext()
        let searchGroup = DispatchGroup()
        var ncmIDs: [Int64] = []
        var qqMids: [String] = []

        searchGroup.enter()
        lookupNames(title: title, artist: artist, album: album, duration: duration, storeID: storeID) { names in
            self.findNetEaseCandidates(names: names) { ids in
                ncmIDs = ids
                searchGroup.leave()
            }
        }

        searchGroup.enter()
        findQQCandidates(title: title, artist: artist, duration: duration) { mids in
            qqMids = mids
            searchGroup.leave()
        }

        searchGroup.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            self.resolveWordSource(
                title: title,
                artist: artist,
                duration: duration,
                ncmIDs: ncmIDs,
                qqMids: qqMids,
                context: context
            ) { [weak self] wordResult in
                guard let self = self else { return }
                if let wordResult = wordResult {
                    self.supplementTranslations(
                        result: wordResult,
                        ncmIDs: ncmIDs,
                        qqMids: qqMids,
                        context: context
                    ) { finalResult in
                        self.finalize(result: finalResult, key: key, onUpdate: onUpdate)
                    }
                    return
                }
                self.resolveLineFallback(
                    title: title,
                    artist: artist,
                    album: album,
                    duration: duration,
                    ncmIDs: ncmIDs,
                    qqMids: qqMids,
                    context: context
                ) { [weak self] lineResult in
                    guard let self = self else { return }
                    if let lineResult = lineResult {
                        self.supplementTranslations(
                            result: lineResult,
                            ncmIDs: ncmIDs,
                            qqMids: qqMids,
                            context: context
                        ) { finalResult in
                            self.finalize(result: finalResult, key: key, onUpdate: onUpdate)
                        }
                    } else {
                        self.finalize(
                            result: LyricFetchResult(lines: [], source: "None", isWordByWord: false, hasTranslation: false),
                            key: key,
                            onUpdate: onUpdate
                        )
                    }
                }
            }
        }
    }

    // MARK: - Word-by-word resolution (parallel AMLL + NetEase YRC + Kugou KRC)

    private func resolveWordSource(
        title: String,
        artist: String,
        duration: TimeInterval,
        ncmIDs: [Int64],
        qqMids: [String],
        context: FetchContext,
        completion: @escaping (LyricFetchResult?) -> Void
    ) {
        let group = DispatchGroup()
        let lock = NSLock()
        var amllResult: LyricFetchResult?
        var netEaseYRCResult: LyricFetchResult?
        var kugouResult: LyricFetchResult?

        if !ncmIDs.isEmpty || !qqMids.isEmpty {
            group.enter()
            AMLLTTMLProvider.fetchTTML(ncmIDs: ncmIDs, qqIDs: qqMids) { res in
                lock.lock()
                if let res = res, res.isWordByWord {
                    amllResult = res
                }
                lock.unlock()
                group.leave()
            }
        }

        if !ncmIDs.isEmpty {
            group.enter()
            fetchBestNetEaseYRC(ids: Array(ncmIDs.prefix(4)), context: context) { res in
                lock.lock()
                netEaseYRCResult = res
                lock.unlock()
                group.leave()
            }
        }

        group.enter()
        KugouLyricProvider.fetch(title: title, artist: artist, duration: duration) { res in
            lock.lock()
            context.kugouResult = res
            if let res = res, res.isWordByWord {
                kugouResult = res
            }
            lock.unlock()
            group.leave()
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self else {
                completion(nil)
                return
            }
            let candidates: [(priority: Int, result: LyricFetchResult)] = [
                amllResult.map { (3, $0) },
                netEaseYRCResult.map { (2, $0) },
                kugouResult.map { (1, $0) }
            ].compactMap { $0 }

            guard !candidates.isEmpty else {
                completion(nil)
                return
            }

            let reference = ncmIDs.first.flatMap { context.cachedNetEase(for: $0).value }
            let eligible = candidates.filter { c in
                guard let ref = reference, ref.lines.count >= 5 else { return true }
                return AutoSync.compatible(ref.lines, c.result.lines)
            }
            let ranked = eligible.map { c in
                (result: c.result, score: AutoSync.quality(c.result.lines) * 4 + Double(c.priority) * 0.25
                    + self.translationCoverage(lines: c.result.lines) * 0.1)
            }.sorted { $0.score > $1.score }
            guard let best = ranked.first else { completion(nil); return }
            let peers = ranked.dropFirst().map { $0.result.lines }
            DispatchQueue.global(qos: .userInitiated).async {
                let adjusted = AutoSync.calibrate(best.result, peers: peers)
                DispatchQueue.main.async { completion(adjusted) }
            }
        }
    }

    private func fetchBestNetEaseYRC(ids: [Int64], context: FetchContext, completion: @escaping (LyricFetchResult?) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var results: [(order: Int, result: LyricFetchResult)] = []

        for (idx, id) in ids.enumerated() {
            group.enter()
            fetchNetEaseLyricCached(songID: id, context: context) { res in
                if let res = res, res.isWordByWord {
                    lock.lock()
                    results.append((idx, res))
                    lock.unlock()
                }
                group.leave()
            }
        }

        group.notify(queue: .main) { [weak self] in
            guard let self = self, !results.isEmpty else {
                completion(nil)
                return
            }
            let best = results.sorted { lhs, rhs in
                let lCov = self.translationCoverage(lines: lhs.result.lines)
                let rCov = self.translationCoverage(lines: rhs.result.lines)
                let lHasTrans = lCov >= 0.4
                let rHasTrans = rCov >= 0.4
                if lhs.order == 0 || rhs.order == 0 { return lhs.order < rhs.order }
                if lHasTrans != rHasTrans { return lHasTrans }
                if abs(lCov - rCov) > 0.25 { return lCov > rCov }
                return lhs.order < rhs.order
            }.first?.result
            completion(best)
        }
    }

    // MARK: - Line-only fallback

    private func resolveLineFallback(
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval,
        ncmIDs: [Int64],
        qqMids: [String],
        context: FetchContext,
        completion: @escaping (LyricFetchResult?) -> Void
    ) {
        // 1. Check already-fetched NetEase LRC results first (zero extra network)
        let cachedNCM = ncmIDs.compactMap { context.cachedNetEase(for: $0).value }
        if let bestNCM = cachedNCM.first(where: { !$0.lines.isEmpty }) {
            completion(bestNCM)
            return
        }

        let tryLRCLIB: () -> Void = { [weak self] in
            self?.fetchLRCLIB(title: title, artist: artist, album: album, duration: duration, completion: completion)
        }

        let tryQQ: () -> Void = { [weak self] in
            guard let self = self, !qqMids.isEmpty else {
                tryLRCLIB()
                return
            }
            self.fetchFirstValidQQ(mids: Array(qqMids.prefix(3)), index: 0, context: context) { qq in
                if let qq = qq, !qq.lines.isEmpty {
                    completion(qq)
                } else {
                    tryLRCLIB()
                }
            }
        }

        if let firstNCM = ncmIDs.first {
            fetchNetEaseLyricCached(songID: firstNCM, context: context) { netease in
                if let netease = netease, !netease.lines.isEmpty {
                    completion(netease)
                } else {
                    tryQQ()
                }
            }
        } else {
            tryQQ()
        }
    }

    private func fetchFirstValidQQ(mids: [String], index: Int, context: FetchContext, completion: @escaping (LyricFetchResult?) -> Void) {
        guard index < mids.count else {
            completion(nil)
            return
        }
        fetchQQLyricCached(songMid: mids[index], context: context) { [weak self] res in
            if let res = res, !res.lines.isEmpty {
                completion(res)
            } else {
                self?.fetchFirstValidQQ(mids: mids, index: index + 1, context: context, completion: completion)
            }
        }
    }

    // MARK: - Cross-provider human translation supplementation

    private func supplementTranslations(
        result: LyricFetchResult,
        ncmIDs: [Int64],
        qqMids: [String],
        context: FetchContext,
        completion: @escaping (LyricFetchResult) -> Void
    ) {
        var lines = result.lines
        if lines.isEmpty || LyricLanguageDetector.isChinese(lines: lines) || translationCoverage(lines: lines) >= 0.85 {
            completion(result)
            return
        }

        // First merge from any already-cached in-memory provider results (zero extra latency)
        for ncm in context.allCachedNetEaseResults() where ncm.hasTranslation {
            LRCUtility.mergeTranslations(from: ncm.lines, to: &lines)
        }
        if let kugou = context.kugouResult, kugou.hasTranslation {
            LRCUtility.mergeTranslations(from: kugou.lines, to: &lines)
        }
        for qq in context.allCachedQQResults() where qq.hasTranslation {
            LRCUtility.mergeTranslations(from: qq.lines, to: &lines)
        }

        let buildResult: () -> LyricFetchResult = {
            let hasTranslation = lines.contains { !LyricTextNormalizer.cleanLineText($0.translation ?? "").isEmpty }
            let hasWords = lines.contains { ($0.words?.isEmpty == false) }
            return LyricFetchResult(lines: lines, source: result.source, isWordByWord: hasWords, hasTranslation: hasTranslation, translationSource: .none)
        }

        if translationCoverage(lines: lines) >= 0.85 {
            completion(buildResult())
            return
        }

        // Fetch QQ & remaining NetEase translations in parallel if still incomplete
        let group = DispatchGroup()
        let lock = NSLock()
        var extraSources: [[LyricLine]] = []

        for mid in qqMids.prefix(2) {
            if !context.cachedQQ(for: mid).hit {
                group.enter()
                fetchQQLyricCached(songMid: mid, context: context) { qq in
                    if let qq = qq, qq.hasTranslation {
                        lock.lock()
                        extraSources.append(qq.lines)
                        lock.unlock()
                    }
                    group.leave()
                }
            }
        }

        for id in ncmIDs.prefix(2) {
            if !context.cachedNetEase(for: id).hit {
                group.enter()
                fetchNetEaseLyricCached(songID: id, context: context) { ncm in
                    if let ncm = ncm, ncm.hasTranslation {
                        lock.lock()
                        extraSources.append(ncm.lines)
                        lock.unlock()
                    }
                    group.leave()
                }
            }
        }

        group.notify(queue: .main) {
            for sourceLines in extraSources {
                LRCUtility.mergeTranslations(from: sourceLines, to: &lines)
            }
            completion(buildResult())
        }
    }

    // MARK: - Finalize, language detection, hybrid gap-fill & cache

    private func translationCoverage(lines: [LyricLine]) -> Double {
        let contentLines = lines.filter {
            let t = LyricTextNormalizer.cleanLineText($0.text)
            return !t.isEmpty && !LyricLanguageDetector.isMetadataLine(t)
        }
        guard !contentLines.isEmpty else { return 0 }
        let translatedCount = contentLines.filter {
            !LyricTextNormalizer.cleanLineText($0.translation ?? "").isEmpty
        }.count
        return Double(translatedCount) / Double(contentLines.count)
    }

    private func missingTranslatableCount(lines: [LyricLine]) -> Int {
        return lines.filter { line in
            let text = LyricTextNormalizer.cleanLineText(line.text)
            let trans = LyricTextNormalizer.cleanLineText(line.translation ?? "")
            return !text.isEmpty
                && trans.isEmpty
                && !LyricLanguageDetector.isMetadataLine(text)
                && !LyricLanguageDetector.isChinese(text)
        }.count
    }

    private func deliverCached(_ cached: LyricFetchResult, key: String, onUpdate: @escaping (LyricFetchResult) -> Void) {
        let isChinese = LyricLanguageDetector.isChinese(lines: cached.lines)
        let missing = isChinese ? 0 : missingTranslatableCount(lines: cached.lines)
        if cached.lines.isEmpty || isChinese || missing == 0 {
            DispatchQueue.main.async { onUpdate(cached) }
            return
        }
        let baseSource = cached.source.replacingOccurrences(of: "+AutoTrans", with: "")
        let base = LyricFetchResult(
            lines: cached.lines,
            source: baseSource,
            isWordByWord: cached.isWordByWord,
            hasTranslation: cached.hasTranslation,
            translationSource: cached.translationSource
        )
        finalize(result: base, key: key, onUpdate: onUpdate)
    }

    private func finalize(result: LyricFetchResult, key: String, onUpdate: @escaping (LyricFetchResult) -> Void) {
        var lines = result.lines
        let isChinese = LyricLanguageDetector.isChinese(lines: lines)
        if isChinese {
            for index in lines.indices {
                lines[index].translation = nil
            }
        }

        let initialCoverage = isChinese ? 0 : translationCoverage(lines: lines)
        let missingCount = isChinese ? 0 : missingTranslatableCount(lines: lines)
        let hasHuman = initialCoverage >= 0.3
        let hasTranslation = lines.contains { !LyricTextNormalizer.cleanLineText($0.translation ?? "").isEmpty }
        let isWordByWord = lines.contains { ($0.words?.isEmpty == false) }

        let resolved = LyricFetchResult(
            lines: lines,
            source: result.source,
            isWordByWord: isWordByWord,
            hasTranslation: hasTranslation,
            translationSource: hasHuman ? .human : .none
        )
        let needsGapFill = !isChinese && !lines.isEmpty && missingCount > 0

        let wordLineCount = lines.filter { ($0.words?.isEmpty == false) }.count
        print("[PiP-V3.0] source=\(resolved.source) lines=\(lines.count) wordLines=\(wordLineCount) humanCov=\(String(format: "%.0f%%", initialCoverage * 100)) missing=\(missingCount) isChinese=\(isChinese)")

        // Never cache empty results so transient network errors do not poison future lookups
        if !lines.isEmpty {
            saveDiskCache(resolved, key: key)
            cacheLock.lock()
            memoryCache[key] = resolved
            cacheLock.unlock()
        }
        DispatchQueue.main.async { onUpdate(resolved) }

        guard needsGapFill else { return }
        LyricTranslator.shared.translateMissingLines(lines) { [weak self] translatedLines in
            guard let self = self else { return }
            let updatedHasTranslation = translatedLines.contains { !LyricTextNormalizer.cleanLineText($0.translation ?? "").isEmpty }
            let newMissing = self.missingTranslatableCount(lines: translatedLines)
            let filledAny = newMissing < missingCount

            let finalTransSource: TranslationSource
            if !updatedHasTranslation {
                finalTransSource = .none
            } else if hasHuman && filledAny {
                finalTransSource = .hybrid
            } else if hasHuman {
                finalTransSource = .human
            } else {
                finalTransSource = .machine
            }

            let updatedSource = filledAny && !resolved.source.contains("+AutoTrans")
                ? resolved.source + "+AutoTrans"
                : resolved.source

            let updated = LyricFetchResult(
                lines: translatedLines,
                source: updatedSource,
                isWordByWord: resolved.isWordByWord,
                hasTranslation: updatedHasTranslation,
                translationSource: finalTransSource
            )
            self.saveDiskCache(updated, key: key)
            self.cacheLock.lock()
            self.memoryCache[key] = updated
            self.cacheLock.unlock()
            DispatchQueue.main.async { onUpdate(updated) }
        }
    }

    // MARK: - NetEase (multi-candidate search + lyric v1)

    private func lookupNames(title: String, artist: String, album: String, duration: Double,
                             storeID: String, completion: @escaping (RecordingNames) -> Void) {
        var names = RecordingNames(titles: [title], artists: [artist], albums: [album], duration: duration)
        guard let id = UInt64(storeID), id > 0 else { completion(names); return }
        let group = DispatchGroup()
        for region in ["us", "kr", "jp", "cn"] {
            guard let url = URL(string: "https://itunes.apple.com/lookup?id=\(id)&country=\(region)") else { continue }
            group.enter()
            requestJSON(url: url, headers: [:], timeout: 2) { json, _ in
                // requestJSON delivers on the main queue.
                if let rows = (json as? [String: Any])?["results"] as? [[String: Any]] {
                    for row in rows { names.add(row, storeID: storeID) }
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { completion(names) }
    }

    private func findNetEaseCandidates(names: RecordingNames, completion: @escaping ([Int64]) -> Void) {
        var queries = TrackQueryNormalizer.searchQueries(title: names.titles[0], artist: names.artists[0])
            .map { [$0.title, $0.artist].filter { !$0.isEmpty }.joined(separator: " ") }
        let latin = names.artists.first { !$0.isEmpty && $0.allSatisfy { $0.isASCII } } ?? names.artists[0]
        for t in names.titles.reversed() {
            let q = t + " " + latin
            if !queries.contains(q) { queries.insert(q, at: min(1, queries.count)) }
        }
        searchNetEaseLadder(queries: Array(queries.prefix(6)), index: 0, names: names, collected: [:], completion: completion)
    }

    private func searchNetEaseLadder(
        queries: [String],
        index: Int,
        names: RecordingNames,
        collected: [Int64: Double],
        completion: @escaping ([Int64]) -> Void
    ) {
        let sorted = collected
            .filter { $0.value >= TrackQueryNormalizer.minimumAcceptableScore }
            .sorted { $0.value > $1.value }
        if let best = sorted.first, best.value >= 7 { completion([best.key]); return }
        if index >= queries.count || (index >= names.titles.count && (sorted.first?.value ?? 0) >= 5.6) {
            completion(sorted.prefix(5).map { $0.key })
            return
        }

        searchNetEase(query: queries[index]) { [weak self] songs in
            guard let self = self else {
                completion(sorted.prefix(5).map { $0.key })
                return
            }
            var updated = collected
            for song in songs {
                guard let songID = self.asInt64(song["id"]) else { continue }
                let name = song["name"] as? String ?? ""
                let artistList = (song["artists"] as? [[String: Any]]) ?? (song["ar"] as? [[String: Any]]) ?? []
                let artists = artistList.compactMap { $0["name"] as? String }.joined(separator: " ")
                let durationMs = self.asDouble(song["dt"]) ?? self.asDouble(song["duration"]) ?? 0
                var candidateDuration: TimeInterval? = nil
                if durationMs > 0 {
                    candidateDuration = durationMs > 100 ? durationMs / 1000.0 : durationMs
                }
                let album = (song["al"] ?? song["album"]) as? [String: Any]
                let aliases = ["alias", "alia", "tns", "transNames"].flatMap { song[$0] as? [String] ?? [] }
                let score = names.rank(title: name, aliases: aliases, artist: artists,
                                       album: album?["name"] as? String ?? "", seconds: candidateDuration ?? 0)
                if score > (updated[songID] ?? -Double.greatestFiniteMagnitude) {
                    updated[songID] = score
                }
            }
            self.searchNetEaseLadder(
                queries: queries,
                index: index + 1,
                names: names,
                collected: updated,
                completion: completion
            )
        }
    }

    private func searchNetEase(query: String, completion: @escaping ([[String: Any]]) -> Void) {
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "s", value: query),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "12"),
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
                URLQueryItem(name: "limit", value: "12")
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

    private func requestNetEaseLyricV1JSON(songID: Int64, completion: @escaping ([String: Any]?) -> Void) {
        let query = "id=\(songID)&cp=false&tv=0&lv=0&rv=0&kv=0&yv=0&ytv=0&yrv=0"
        let headers = [
            "User-Agent": userAgent,
            "Referer": "https://music.163.com/",
            "Cookie": "appver=1.5.0.75771;"
        ]
        let primaryURL = URL(string: "https://interface3.music.163.com/api/song/lyric/v1?\(query)")
        let fallbackURL = URL(string: "https://music.163.com/api/song/lyric/v1?\(query)")

        let tryFallback: () -> Void = { [weak self] in
            guard let self = self, let url = fallbackURL else {
                completion(nil)
                return
            }
            self.requestJSON(url: url, headers: headers) { json, _ in
                completion(json as? [String: Any])
            }
        }

        guard let url = primaryURL else {
            tryFallback()
            return
        }
        requestJSON(url: url, headers: headers) { json, _ in
            if let root = json as? [String: Any], root["yrc"] != nil || root["lrc"] != nil {
                completion(root)
            } else {
                tryFallback()
            }
        }
    }

    private func fetchNetEaseLyricCached(songID: Int64, context: FetchContext, completion: @escaping (LyricFetchResult?) -> Void) {
        let cached = context.cachedNetEase(for: songID)
        if cached.hit {
            completion(cached.value)
            return
        }
        fetchNetEaseLyric(songID: songID) { result in
            context.storeNetEase(result, for: songID)
            completion(result)
        }
    }

    private func fetchNetEaseLyric(songID: Int64, completion: @escaping (LyricFetchResult?) -> Void) {
        requestNetEaseLyricV1JSON(songID: songID) { root in
            guard let root = root else {
                completion(nil)
                return
            }
            let yrc = ((root["yrc"] as? [String: Any])?["lyric"] as? String) ?? ""
            let lrc = ((root["lrc"] as? [String: Any])?["lyric"] as? String) ?? ""
            let ytlrc = ((root["ytlrc"] as? [String: Any])?["lyric"] as? String) ?? ""
            let tlyric = ((root["tlyric"] as? [String: Any])?["lyric"] as? String) ?? ""

            var lines: [LyricLine] = []
            var source = ""
            var isWordByWord = false
            if !yrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let parsed = YRCParser.parse(yrc)
                if !parsed.isEmpty {
                    lines = parsed
                    source = "NetEase-YRC"
                    isWordByWord = parsed.contains { ($0.words?.isEmpty == false) }
                }
            }
            if lines.isEmpty && !lrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines = LRCUtility.parseLRC(lrc).filter { !LyricTextNormalizer.cleanLineText($0.text).isEmpty }
                source = "NetEase-LRC"
                isWordByWord = lines.contains { ($0.words?.isEmpty == false) }
            }
            guard !lines.isEmpty else {
                completion(nil)
                return
            }

            // Pair ytlrc with YRC and tlyric with LRC first, then cross-supplement any remaining gaps
            let primaryTrans = isWordByWord
                ? (!ytlrc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? ytlrc : tlyric)
                : (!tlyric.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? tlyric : ytlrc)
            let secondaryTrans = isWordByWord ? tlyric : ytlrc

            if !primaryTrans.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                LRCUtility.attachTranslations(to: &lines, from: primaryTrans)
            }
            if secondaryTrans != primaryTrans && !secondaryTrans.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                LRCUtility.attachTranslations(to: &lines, from: secondaryTrans)
            }

            let hasTranslation = lines.contains { !LyricTextNormalizer.cleanLineText($0.translation ?? "").isEmpty }
            completion(LyricFetchResult(lines: lines, source: source, isWordByWord: isWordByWord, hasTranslation: hasTranslation))
        }
    }

    // MARK: - QQ Music (multi-candidate search + lyric)

    private func findQQCandidates(title: String, artist: String, duration: TimeInterval, completion: @escaping ([String]) -> Void) {
        let queries = TrackQueryNormalizer.searchQueries(title: title, artist: artist)
            .map { [$0.title, $0.artist].filter { !$0.isEmpty }.joined(separator: " ") }
        searchQQLadder(queries: queries, index: 0, wantedTitle: title, wantedArtist: artist, duration: duration, collected: [:], completion: completion)
    }

    private func searchQQLadder(
        queries: [String],
        index: Int,
        wantedTitle: String,
        wantedArtist: String,
        duration: TimeInterval,
        collected: [String: Double],
        completion: @escaping ([String]) -> Void
    ) {
        let sorted = collected
            .filter { $0.value >= TrackQueryNormalizer.minimumAcceptableScore }
            .sorted { $0.value > $1.value }
        if index >= queries.count || (sorted.count >= 2 && (sorted.first?.value ?? 0) >= 3.8) {
            completion(sorted.prefix(3).map { $0.key })
            return
        }

        var components = URLComponents(string: "https://c.y.qq.com/soso/fcgi-bin/client_search_cp")
        components?.queryItems = [
            URLQueryItem(name: "w", value: queries[index]),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "p", value: "1"),
            URLQueryItem(name: "n", value: "10"),
            URLQueryItem(name: "cr", value: "1"),
            URLQueryItem(name: "new_json", value: "1")
        ]
        guard let url = components?.url else {
            searchQQLadder(queries: queries, index: index + 1, wantedTitle: wantedTitle, wantedArtist: wantedArtist, duration: duration, collected: collected, completion: completion)
            return
        }

        requestJSON(url: url, headers: ["User-Agent": userAgent, "Referer": "https://y.qq.com/"]) { [weak self] json, _ in
            guard let self = self else {
                completion(sorted.prefix(3).map { $0.key })
                return
            }
            var updated = collected
            if let root = json as? [String: Any],
               let data = root["data"] as? [String: Any],
               let songRoot = data["song"] as? [String: Any],
               let list = songRoot["list"] as? [[String: Any]] {
                for item in list {
                    let mid = (item["mid"] as? String) ?? (item["songmid"] as? String) ?? ""
                    guard !mid.isEmpty else { continue }
                    let name = (item["name"] as? String) ?? (item["title"] as? String) ?? ""
                    let singerList = item["singer"] as? [[String: Any]] ?? []
                    let singers = singerList.compactMap { $0["name"] as? String }.joined(separator: " ")
                    let interval = self.asDouble(item["interval"])
                    let score = TrackQueryNormalizer.score(
                        title: name,
                        artist: singers,
                        duration: interval,
                        wantedTitle: wantedTitle,
                        wantedArtist: wantedArtist,
                        wantedDuration: duration
                    )
                    if score > (updated[mid] ?? -Double.greatestFiniteMagnitude) {
                        updated[mid] = score
                    }
                }
            }
            self.searchQQLadder(
                queries: queries,
                index: index + 1,
                wantedTitle: wantedTitle,
                wantedArtist: wantedArtist,
                duration: duration,
                collected: updated,
                completion: completion
            )
        }
    }

    private func fetchQQLyricCached(songMid: String, context: FetchContext, completion: @escaping (LyricFetchResult?) -> Void) {
        let cached = context.cachedQQ(for: songMid)
        if cached.hit {
            completion(cached.value)
            return
        }
        fetchQQLyric(songMid: songMid) { result in
            context.storeQQ(result, for: songMid)
            completion(result)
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
            var lines = LRCUtility.parseLRC(lyricText).filter { !LyricTextNormalizer.cleanLineText($0.text).isEmpty }
            guard !lines.isEmpty else { completion(nil); return }
            if !transText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                LRCUtility.attachTranslations(to: &lines, from: transText)
            }
            let hasWords = lines.contains { ($0.words?.isEmpty == false) }
            let hasTranslation = lines.contains { !LyricTextNormalizer.cleanLineText($0.translation ?? "").isEmpty }
            completion(LyricFetchResult(lines: lines, source: "QQ", isWordByWord: hasWords, hasTranslation: hasTranslation))
        }
    }

    private func decodeQQText(_ raw: String) -> String {
        let compact = raw.components(separatedBy: .whitespacesAndNewlines).joined()
        if let data = Data(base64Encoded: compact, options: .ignoreUnknownCharacters),
           let decoded = String(data: data, encoding: .utf8) {
            return LyricTranslator.decodeHTMLEntities(decoded)
        }
        return LyricTranslator.decodeHTMLEntities(raw)
    }

    // MARK: - LRCLIB fallback

    private func fetchLRCLIB(title: String, artist: String, album: String, duration: TimeInterval, completion: @escaping (LyricFetchResult?) -> Void) {
        let cleanedTitle = TrackQueryNormalizer.cleanTitle(title)
        let primaryArtist = TrackQueryNormalizer.primaryArtist(artist)
        var query = [
            URLQueryItem(name: "track_name", value: cleanedTitle),
            URLQueryItem(name: "artist_name", value: primaryArtist)
        ]
        if !album.isEmpty { query.append(URLQueryItem(name: "album_name", value: album)) }
        if duration > 0 { query.append(URLQueryItem(name: "duration", value: String(Int(duration.rounded())))) }
        guard let getURL = makeURL(path: "/api/get", query: query) else { completion(nil); return }

        requestJSON(url: getURL, headers: ["User-Agent": lrclibUserAgent]) { [weak self] json, _ in
            guard let self = self else { return }
            if let root = json as? [String: Any],
               let synced = root["syncedLyrics"] as? String,
               !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let lines = LRCUtility.parseLRC(synced).filter { !LyricTextNormalizer.cleanLineText($0.text).isEmpty }
                if !lines.isEmpty {
                    let hasWords = lines.contains { ($0.words?.isEmpty == false) }
                    let hasTrans = lines.contains { !LyricTextNormalizer.cleanLineText($0.translation ?? "").isEmpty }
                    completion(LyricFetchResult(lines: lines, source: "LRCLIB", isWordByWord: hasWords, hasTranslation: hasTrans))
                    return
                }
            }
            self.fetchLRCLIBSearch(title: title, artist: artist, duration: duration, completion: completion)
        }
    }

    private func fetchLRCLIBSearch(title: String, artist: String, duration: TimeInterval, completion: @escaping (LyricFetchResult?) -> Void) {
        let baseTitle = TrackQueryNormalizer.baseTitle(title)
        let primaryArtist = TrackQueryNormalizer.primaryArtist(artist)
        let query = [
            URLQueryItem(name: "track_name", value: baseTitle),
            URLQueryItem(name: "artist_name", value: primaryArtist)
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
                let score = TrackQueryNormalizer.score(
                    title: name,
                    artist: singer,
                    duration: trackDuration,
                    wantedTitle: title,
                    wantedArtist: artist,
                    wantedDuration: duration
                )
                if score > bestScore {
                    bestScore = score
                    bestSynced = synced
                }
            }
            guard let synced = bestSynced, bestScore >= TrackQueryNormalizer.minimumAcceptableScore else {
                completion(nil)
                return
            }
            let lines = LRCUtility.parseLRC(synced).filter { !LyricTextNormalizer.cleanLineText($0.text).isEmpty }
            guard !lines.isEmpty else { completion(nil); return }
            let hasWords = lines.contains { ($0.words?.isEmpty == false) }
            let hasTrans = lines.contains { !LyricTextNormalizer.cleanLineText($0.translation ?? "").isEmpty }
            completion(LyricFetchResult(lines: lines, source: "LRCLIB", isWordByWord: hasWords, hasTranslation: hasTrans))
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

    private func removeDiskCache(key: String) {
        guard let url = cacheFileURL(key: key) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func loadDiskCache(key: String) -> LyricFetchResult? {
        guard let url = cacheFileURL(key: key),
              let data = try? Data(contentsOf: url),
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
        guard !result.lines.isEmpty, let url = cacheFileURL(key: key) else { return }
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
