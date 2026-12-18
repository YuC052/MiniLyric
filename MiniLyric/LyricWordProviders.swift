import Foundation
import Compression

private let wordProviderUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"

private func wordProviderFetchData(
    _ url: URL,
    headers: [String: String] = [:],
    timeout: TimeInterval = 4,
    completion: @escaping (Data?, Int) -> Void
) {
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.timeoutInterval = timeout
    request.setValue(wordProviderUserAgent, forHTTPHeaderField: "User-Agent")
    for (key, value) in headers {
        request.setValue(value, forHTTPHeaderField: key)
    }
    URLSession.shared.dataTask(with: request) { data, response, _ in
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        DispatchQueue.main.async {
            completion(data, status)
        }
    }.resume()
}

private final class TTMLParserDelegate: NSObject, XMLParserDelegate {
    struct PendingLine {
        var begin: String
        var end: String
        var words: [LyricWord]
        var translationsByLang: [String: String]
        var translationOrder: [String]
        var plainText: String
    }

    var lines: [LyricLine] = []
    private var currentLine: PendingLine?
    private var currentWordBegin: String?
    private var currentWordEnd: String?
    private var currentWordText: String = ""
    private var wordDepth = 0
    private var translationDepth = 0
    private var currentTranslationLang: String = ""
    private var currentTranslationText: String = ""
    private var skipDepth = 0
    private var pendingInterSpanText: String = ""
    private var pendingLeadingText: String = ""

    private static func isPureFormattingIndent(_ text: String) -> Bool {
        guard text.contains("\n") || text.contains("\r") else { return false }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func flushInterSpanTextBeforeWord() {
        guard !pendingInterSpanText.isEmpty else { return }
        let chunk = pendingInterSpanText
        pendingInterSpanText = ""
        if Self.isPureFormattingIndent(chunk) { return }
        let normalized = LyricTextNormalizer.sanitizeSpacing(chunk)
        guard !normalized.isEmpty else { return }

        if let lastWord = currentLine?.words.last {
            currentLine?.words.append(LyricWord(text: normalized, startTime: lastWord.endTime, duration: 0.0))
        } else {
            pendingLeadingText += normalized
        }
    }

    private static func pickBestTranslation(from map: [String: String], order: [String]) -> String? {
        let preferredPrefixes = ["zh-hans", "zh-cn", "zh-sg", "zh", "zh-hant", "zh-tw", "zh-hk"]
        for prefix in preferredPrefixes {
            for lang in order {
                if lang == prefix || lang.hasPrefix(prefix + "-") {
                    let text = LyricTextNormalizer.cleanLineText(map[lang] ?? "")
                    if !text.isEmpty { return text }
                }
            }
        }
        if let untagged = map[""] {
            let text = LyricTextNormalizer.cleanLineText(untagged)
            if !text.isEmpty { return text }
        }
        for lang in order {
            let text = LyricTextNormalizer.cleanLineText(map[lang] ?? "")
            if !text.isEmpty && LyricLanguageDetector.isChinese(text) {
                return text
            }
        }
        for lang in order {
            let text = LyricTextNormalizer.cleanLineText(map[lang] ?? "")
            if !text.isEmpty { return text }
        }
        return nil
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let name = elementName.lowercased()
        if name == "p" {
            currentLine = PendingLine(
                begin: attributeDict["begin"] ?? "",
                end: attributeDict["end"] ?? "",
                words: [],
                translationsByLang: [:],
                translationOrder: [],
                plainText: ""
            )
            wordDepth = 0
            translationDepth = 0
            skipDepth = 0
            pendingInterSpanText = ""
            pendingLeadingText = ""
            return
        }
        guard name == "span", currentLine != nil else { return }

        if skipDepth > 0 {
            skipDepth += 1
            return
        }
        if translationDepth > 0 {
            translationDepth += 1
            return
        }
        if wordDepth > 0 {
            wordDepth += 1
            return
        }

        let role = (attributeDict["ttm:role"] ?? attributeDict["role"] ?? "").lowercased()
        if role == "x-bg" || role == "x-roman" || role == "x-transliteration" {
            pendingInterSpanText = ""
            skipDepth = 1
            return
        }
        if role == "x-translation" {
            pendingInterSpanText = ""
            translationDepth = 1
            currentTranslationLang = (attributeDict["xml:lang"] ?? attributeDict["lang"] ?? "").lowercased()
            currentTranslationText = ""
            return
        }

        flushInterSpanTextBeforeWord()
        currentWordBegin = attributeDict["begin"]
        currentWordEnd = attributeDict["end"]
        currentWordText = ""
        wordDepth = 1
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if skipDepth > 0 { return }
        if translationDepth > 0 {
            currentTranslationText += string
            return
        }
        if wordDepth > 0 {
            currentWordText += string
            return
        }
        if currentLine != nil {
            pendingInterSpanText += string
            currentLine?.plainText += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.lowercased()
        if name == "span" {
            if skipDepth > 0 {
                skipDepth -= 1
                return
            }
            if translationDepth > 0 {
                translationDepth -= 1
                if translationDepth == 0 {
                    let lang = currentTranslationLang
                    let cleaned = LyricTextNormalizer.cleanLineText(currentTranslationText)
                    if !cleaned.isEmpty {
                        if currentLine?.translationsByLang[lang] == nil {
                            currentLine?.translationOrder.append(lang)
                            currentLine?.translationsByLang[lang] = cleaned
                        } else {
                            currentLine?.translationsByLang[lang] = (currentLine?.translationsByLang[lang] ?? "") + " " + cleaned
                        }
                    }
                    currentTranslationText = ""
                    currentTranslationLang = ""
                }
                return
            }
            if wordDepth > 0 {
                wordDepth -= 1
                if wordDepth == 0 {
                    let text = currentWordText
                    if let begin = currentWordBegin, let end = currentWordEnd,
                       let start = AMLLTTMLProvider.parseTimestamp(begin),
                       let stop = AMLLTTMLProvider.parseTimestamp(end) {
                        if !pendingLeadingText.isEmpty {
                            currentLine?.words.append(LyricWord(text: pendingLeadingText, startTime: start, duration: 0.0))
                            pendingLeadingText = ""
                        }
                        let duration = max(stop - start, 0.01)
                        currentLine?.words.append(LyricWord(text: text, startTime: start, duration: duration))
                    } else if !text.isEmpty {
                        pendingInterSpanText += text
                        currentLine?.plainText += text
                    }
                    currentWordText = ""
                    currentWordBegin = nil
                    currentWordEnd = nil
                }
            }
            return
        }

        if name == "p" {
            guard var pending = currentLine else { return }
            if !pendingInterSpanText.isEmpty && !Self.isPureFormattingIndent(pendingInterSpanText) {
                let trailing = LyricTextNormalizer.sanitizeSpacing(pendingInterSpanText)
                if !trailing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, let lastWord = pending.words.last {
                    pending.words.append(LyricWord(text: trailing, startTime: lastWord.endTime, duration: 0.0))
                }
            }
            currentLine = nil
            pendingInterSpanText = ""
            pendingLeadingText = ""
            skipDepth = 0
            translationDepth = 0
            wordDepth = 0

            let normalized = LyricTextNormalizer.normalizeWordsAndText(pending.words, fallbackText: pending.plainText)
            guard !normalized.text.isEmpty else { return }

            let derivedStart = AMLLTTMLProvider.parseTimestamp(pending.begin) ?? normalized.words?.first?.startTime
            guard let start = derivedStart else { return }
            var end = AMLLTTMLProvider.parseTimestamp(pending.end) ?? normalized.words?.last?.endTime ?? (start + 5.0)
            if let lastWordEnd = normalized.words?.last?.endTime, lastWordEnd > end {
                end = lastWordEnd
            }

            let trans = Self.pickBestTranslation(from: pending.translationsByLang, order: pending.translationOrder)
            lines.append(LyricLine(
                startTime: start,
                endTime: max(end, start + 0.1),
                text: normalized.text,
                translation: trans,
                words: normalized.words
            ))
        }
    }
}

enum AMLLTTMLProvider {
    static func parseTimestamp(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasSuffix("ms"), let ms = Double(trimmed.dropLast(2)) {
            return ms / 1000.0
        }
        if trimmed.hasSuffix("s") && !trimmed.contains(":"), let sec = Double(trimmed.dropLast()) {
            return sec
        }
        let parts = trimmed.split(separator: ":").map { String($0) }
        switch parts.count {
        case 3:
            guard let hours = Double(parts[0]), let minutes = Double(parts[1]), let seconds = Double(parts[2]) else { return nil }
            return hours * 3600.0 + minutes * 60.0 + seconds
        case 2:
            guard let minutes = Double(parts[0]), let seconds = Double(parts[1]) else { return nil }
            return minutes * 60.0 + seconds
        case 1:
            return Double(parts[0])
        default:
            return nil
        }
    }

    static func parseTTML(_ xml: String) -> [LyricLine] {
        guard let data = xml.data(using: .utf8) else { return [] }
        let delegate = TTMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.lines.sorted { $0.startTime < $1.startTime }
    }

    static func fetchTTML(ncmID: Int64?, qqID: String?, completion: @escaping (LyricFetchResult?) -> Void) {
        let ncmIDs = ncmID.map { [$0] } ?? []
        let qqIDs = (qqID.map { $0.isEmpty ? [] : [$0] }) ?? []
        fetchTTML(ncmIDs: ncmIDs, qqIDs: qqIDs, completion: completion)
    }

    static func fetchTTML(ncmIDs: [Int64], qqIDs: [String], completion: @escaping (LyricFetchResult?) -> Void) {
        var cdnEntries: [(cdn: URL, raw: URL)] = []
        for id in ncmIDs.prefix(3) {
            if let cdn = URL(string: "https://cdn.jsdelivr.net/gh/Steve-xmh/amll-ttml-db@main/ncm-lyrics/\(id).ttml"),
               let raw = URL(string: "https://raw.githubusercontent.com/Steve-xmh/amll-ttml-db/main/ncm-lyrics/\(id).ttml") {
                cdnEntries.append((cdn, raw))
            }
        }
        for mid in qqIDs.prefix(2) where !mid.isEmpty {
            if let cdn = URL(string: "https://cdn.jsdelivr.net/gh/Steve-xmh/amll-ttml-db@main/qq-lyrics/\(mid).ttml"),
               let raw = URL(string: "https://raw.githubusercontent.com/Steve-xmh/amll-ttml-db/main/qq-lyrics/\(mid).ttml") {
                cdnEntries.append((cdn, raw))
            }
        }
        guard !cdnEntries.isEmpty else {
            completion(nil)
            return
        }

        let group = DispatchGroup()
        let lock = NSLock()
        var results: [(order: Int, result: LyricFetchResult)] = []
        var networkFailedRawURLs: [URL] = []

        for (idx, entry) in cdnEntries.enumerated() {
            group.enter()
            wordProviderFetchData(entry.cdn, timeout: 3.5) { data, status in
                if status == 200, let data = data, let result = parseTTMLResult(data) {
                    lock.lock()
                    results.append((idx, result))
                    lock.unlock()
                } else if status == -1 || status >= 500 || status == 403 {
                    lock.lock()
                    networkFailedRawURLs.append(entry.raw)
                    lock.unlock()
                }
                group.leave()
            }
        }

        group.notify(queue: .main) {
            if let best = selectBestAMLLResult(results) {
                completion(best)
                return
            }
            guard !networkFailedRawURLs.isEmpty else {
                completion(nil)
                return
            }
            let rawGroup = DispatchGroup()
            var rawResults: [(order: Int, result: LyricFetchResult)] = []
            for (idx, rawURL) in networkFailedRawURLs.prefix(2).enumerated() {
                rawGroup.enter()
                wordProviderFetchData(rawURL, timeout: 3.5) { data, status in
                    if status == 200, let data = data, let result = parseTTMLResult(data) {
                        lock.lock()
                        rawResults.append((idx, result))
                        lock.unlock()
                    }
                    rawGroup.leave()
                }
            }
            rawGroup.notify(queue: .main) {
                completion(selectBestAMLLResult(rawResults))
            }
        }
    }

    private static func parseTTMLResult(_ data: Data) -> LyricFetchResult? {
        guard let xml = String(data: data, encoding: .utf8), xml.contains("<tt") || xml.contains("<p") else {
            return nil
        }
        let cleaned = parseTTML(xml).filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !cleaned.isEmpty else { return nil }
        let hasTranslation = cleaned.contains { !($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let hasWords = cleaned.contains { ($0.words?.isEmpty == false) }
        return LyricFetchResult(lines: cleaned, source: "AMLL", isWordByWord: hasWords, hasTranslation: hasTranslation)
    }

    private static func selectBestAMLLResult(_ items: [(order: Int, result: LyricFetchResult)]) -> LyricFetchResult? {
        guard !items.isEmpty else { return nil }
        return items.sorted { lhs, rhs in
            let lScore = (lhs.result.isWordByWord ? 4 : 0) + (lhs.result.hasTranslation ? 2 : 0)
            let rScore = (rhs.result.isWordByWord ? 4 : 0) + (rhs.result.hasTranslation ? 2 : 0)
            if lScore != rScore { return lScore > rScore }
            return lhs.order < rhs.order
        }.first?.result
    }
}

enum KugouLyricProvider {
    private struct Candidate {
        let id: String
        let accessKey: String
        let score: Double
    }

    private static func stringValue(_ any: Any?) -> String? {
        if let string = any as? String { return string }
        if let number = any as? NSNumber { return number.stringValue }
        return nil
    }

    private static func doubleValue(_ any: Any?) -> Double? {
        if let number = any as? NSNumber { return number.doubleValue }
        if let string = any as? String { return Double(string) }
        return nil
    }

    static func fetch(title: String, artist: String, duration: TimeInterval, completion: @escaping (LyricFetchResult?) -> Void) {
        let queries = TrackQueryNormalizer.searchQueries(title: title, artist: artist)
        var keywords: [String] = []
        var seen: Set<String> = []
        for q in queries {
            let formatted = q.artist.isEmpty ? q.title : "\(q.artist) - \(q.title)"
            let lower = formatted.lowercased()
            if seen.insert(lower).inserted {
                keywords.append(formatted)
            }
        }
        searchNextKeyword(keywords, index: 0, wantedTitle: title, wantedArtist: artist, duration: duration) { candidates in
            if !candidates.isEmpty {
                tryDownloadCandidates(candidates, index: 0, bestWithoutTrans: nil, completion: completion)
                return
            }
            searchBySongHash(title: title, artist: artist, duration: duration) { hashCandidates in
                tryDownloadCandidates(hashCandidates, index: 0, bestWithoutTrans: nil, completion: completion)
            }
        }
    }

    private static func searchNextKeyword(
        _ keywords: [String],
        index: Int,
        wantedTitle: String,
        wantedArtist: String,
        duration: TimeInterval,
        completion: @escaping ([Candidate]) -> Void
    ) {
        guard index < keywords.count else {
            completion([])
            return
        }
        let durationMs = max(0, Int(duration * 1000.0))
        var components = URLComponents(string: "https://lyrics.kugou.com/search")
        var items = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "keyword", value: keywords[index])
        ]
        if durationMs > 0 {
            items.append(URLQueryItem(name: "duration", value: String(durationMs)))
        }
        components?.queryItems = items
        guard let url = components?.url else {
            searchNextKeyword(keywords, index: index + 1, wantedTitle: wantedTitle, wantedArtist: wantedArtist, duration: duration, completion: completion)
            return
        }

        wordProviderFetchData(url, timeout: 4) { data, _ in
            let scored = scoreCandidates(from: data, wantedTitle: wantedTitle, wantedArtist: wantedArtist, duration: duration)
            if !scored.isEmpty {
                completion(scored)
            } else {
                searchNextKeyword(keywords, index: index + 1, wantedTitle: wantedTitle, wantedArtist: wantedArtist, duration: duration, completion: completion)
            }
        }
    }

    private static func searchBySongHash(
        title: String,
        artist: String,
        duration: TimeInterval,
        completion: @escaping ([Candidate]) -> Void
    ) {
        let keyword = [TrackQueryNormalizer.baseTitle(title), TrackQueryNormalizer.primaryArtist(artist)]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        var components = URLComponents(string: "https://mobilecdn.kugou.com/api/v3/search/song")
        components?.queryItems = [
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "keyword", value: keyword),
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "pagesize", value: "6")
        ]
        guard let url = components?.url else {
            completion([])
            return
        }

        wordProviderFetchData(url, timeout: 4) { data, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rootData = json["data"] as? [String: Any],
                  let infos = rootData["info"] as? [[String: Any]],
                  !infos.isEmpty else {
                completion([])
                return
            }

            var bestHash: String?
            var bestScore = -Double.greatestFiniteMagnitude
            var bestDurMs = max(0, Int(duration * 1000.0))
            for item in infos {
                guard let hash = stringValue(item["hash"]), !hash.isEmpty else { continue }
                let songName = (item["songname"] as? String) ?? (item["songname_original"] as? String) ?? ""
                let singerName = (item["singername"] as? String) ?? ""
                let dur = doubleValue(item["duration"])
                let score = TrackQueryNormalizer.score(
                    title: songName,
                    artist: singerName,
                    duration: dur,
                    wantedTitle: title,
                    wantedArtist: artist,
                    wantedDuration: duration
                )
                if score > bestScore {
                    bestScore = score
                    bestHash = hash
                    if let d = dur, d > 0 { bestDurMs = Int(d * 1000.0) }
                }
            }

            guard let hash = bestHash, bestScore >= TrackQueryNormalizer.minimumAcceptableScore else {
                completion([])
                return
            }

            var lrcComponents = URLComponents(string: "https://lyrics.kugou.com/search")
            lrcComponents?.queryItems = [
                URLQueryItem(name: "ver", value: "1"),
                URLQueryItem(name: "man", value: "yes"),
                URLQueryItem(name: "client", value: "pc"),
                URLQueryItem(name: "hash", value: hash),
                URLQueryItem(name: "duration", value: String(bestDurMs))
            ]
            guard let lrcURL = lrcComponents?.url else {
                completion([])
                return
            }
            wordProviderFetchData(lrcURL, timeout: 4) { lrcData, _ in
                completion(scoreCandidates(from: lrcData, wantedTitle: title, wantedArtist: artist, duration: duration))
            }
        }
    }

    private static func scoreCandidates(
        from data: Data?,
        wantedTitle: String,
        wantedArtist: String,
        duration: TimeInterval
    ) -> [Candidate] {
        guard let data = data,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = json["candidates"] as? [[String: Any]],
              !candidates.isEmpty else {
            return []
        }

        var scored: [Candidate] = []
        var seen: Set<String> = []
        for candidate in candidates {
            guard let candidateID = stringValue(candidate["id"]),
                  let accessKey = candidate["accesskey"] as? String,
                  !candidateID.isEmpty, !accessKey.isEmpty else { continue }
            guard seen.insert(candidateID).inserted else { continue }

            let name = (candidate["song"] as? String)
                ?? (candidate["songname"] as? String)
                ?? (candidate["name"] as? String)
                ?? ""
            let singer = (candidate["singer"] as? String)
                ?? (candidate["singername"] as? String)
                ?? ""
            let rawDuration = doubleValue(candidate["duration"])
            var candidateDuration: TimeInterval? = nil
            if let rawDuration = rawDuration, rawDuration > 0 {
                candidateDuration = rawDuration > 1000 ? rawDuration / 1000.0 : rawDuration
            }

            var score = TrackQueryNormalizer.score(
                title: name,
                artist: singer,
                duration: candidateDuration,
                wantedTitle: wantedTitle,
                wantedArtist: wantedArtist,
                wantedDuration: duration
            )
            let krctype = Int(doubleValue(candidate["krctype"]) ?? 0)
            if krctype == 2 { score += 0.2 }
            if let trans = candidate["trans"] as? String, !trans.isEmpty { score += 0.15 }

            if score >= TrackQueryNormalizer.minimumAcceptableScore {
                scored.append(Candidate(id: candidateID, accessKey: accessKey, score: score))
            }
        }
        return scored.sorted { $0.score > $1.score }.prefix(3).map { $0 }
    }

    private static func tryDownloadCandidates(
        _ candidates: [Candidate],
        index: Int,
        bestWithoutTrans: LyricFetchResult?,
        completion: @escaping (LyricFetchResult?) -> Void
    ) {
        guard index < candidates.count else {
            completion(bestWithoutTrans)
            return
        }
        let cand = candidates[index]
        fetchKRC(id: cand.id, accessKey: cand.accessKey) { result in
            if let result = result, result.isWordByWord {
                if result.hasTranslation {
                    completion(result)
                    return
                }
                let nextBest = bestWithoutTrans ?? result
                tryDownloadCandidates(candidates, index: index + 1, bestWithoutTrans: nextBest, completion: completion)
            } else {
                tryDownloadCandidates(candidates, index: index + 1, bestWithoutTrans: bestWithoutTrans, completion: completion)
            }
        }
    }

    private static func fetchKRC(id: String, accessKey: String, completion: @escaping (LyricFetchResult?) -> Void) {
        var components = URLComponents(string: "https://lyrics.kugou.com/download")
        components?.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "client", value: "pc"),
            URLQueryItem(name: "id", value: id),
            URLQueryItem(name: "accesskey", value: accessKey),
            URLQueryItem(name: "fmt", value: "krc"),
            URLQueryItem(name: "charset", value: "utf8")
        ]
        guard let url = components?.url else {
            completion(nil)
            return
        }
        wordProviderFetchData(url, timeout: 4) { data, _ in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let content = json["content"] as? String,
                  let plain = decryptKRC(base64: content) else {
                completion(nil)
                return
            }
            let cleaned = parseKRC(plain).filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            guard !cleaned.isEmpty else {
                completion(nil)
                return
            }
            let hasWords = cleaned.contains { ($0.words?.isEmpty == false) }
            let hasTranslation = cleaned.contains { !($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            completion(LyricFetchResult(lines: cleaned, source: "Kugou-KRC", isWordByWord: hasWords, hasTranslation: hasTranslation))
        }
    }

    static func decryptKRC(base64: String) -> String? {
        let compact = base64.components(separatedBy: .whitespacesAndNewlines).joined()
        guard let rawData = Data(base64Encoded: compact, options: .ignoreUnknownCharacters) else { return nil }
        var bytes = [UInt8](rawData)
        if bytes.count >= 4, bytes[0] == 0x6B, bytes[1] == 0x72, bytes[2] == 0x63, bytes[3] == 0x31 {
            bytes.removeFirst(4)
        }
        guard bytes.count > 6 else { return nil }
        let key: [UInt8] = [
            0x40, 0x47, 0x61, 0x77, 0x5E, 0x32, 0x74, 0x47,
            0x51, 0x36, 0x31, 0x2D, 0xCE, 0xD2, 0x6E, 0x69
        ]
        for index in bytes.indices {
            bytes[index] ^= key[index % key.count]
        }

        var candidates: [[UInt8]] = []
        if (bytes[0] & 0x0F) == 0x08 {
            let headerLen = (bytes[1] & 0x20) != 0 ? 6 : 2
            if bytes.count > headerLen + 4 {
                candidates.append(Array(bytes[headerLen..<(bytes.count - 4)]))
            }
            if bytes.count > headerLen {
                candidates.append(Array(bytes[headerLen..<bytes.count]))
            }
        }
        candidates.append(bytes)

        for payload in candidates {
            if let inflated = inflateZlib(Data(payload)),
               let text = String(data: inflated, encoding: .utf8),
               !text.isEmpty {
                return text
            }
        }
        return nil
    }

    private static func inflateZlib(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let input = [UInt8](data)
        let capacities = [256 * 1024, 1024 * 1024, 4 * 1024 * 1024]
        for capacity in capacities {
            var destination = [UInt8](repeating: 0, count: capacity)
            let decodedSize: Int = input.withUnsafeBufferPointer { sourceBuffer in
                destination.withUnsafeMutableBufferPointer { destinationBuffer in
                    guard let sourceAddress = sourceBuffer.baseAddress,
                          let destinationAddress = destinationBuffer.baseAddress else { return 0 }
                    return compression_decode_buffer(
                        destinationAddress,
                        capacity,
                        sourceAddress,
                        input.count,
                        nil,
                        COMPRESSION_ZLIB
                    )
                }
            }
            if decodedSize > 0 && decodedSize < capacity {
                return Data(destination.prefix(decodedSize))
            }
        }
        return nil
    }

    static func parseKRC(_ plain: String) -> [LyricLine] {
        let rawLines = plain.components(separatedBy: .newlines)
        var translations: [String] = []

        if let languageRegex = try? NSRegularExpression(pattern: #"^\[language:(.+)\]$"#) {
            for raw in rawLines {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let ns = trimmed as NSString
                let fullRange = NSRange(location: 0, length: ns.length)
                if let match = languageRegex.firstMatch(in: trimmed, range: fullRange) {
                    let encoded = ns.substring(with: match.range(at: 1)).components(separatedBy: .whitespacesAndNewlines).joined()
                    if let data = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters),
                       let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let content = json["content"] as? [[String: Any]] {
                        for item in content {
                            let typeValue = (item["type"] as? Int) ?? (item["type"] as? NSNumber)?.intValue ?? -1
                            if typeValue == 1 {
                                if let nested = item["lyricContent"] as? [[String]] {
                                    translations = nested.map { $0.joined().trimmingCharacters(in: .whitespacesAndNewlines) }
                                } else if let strings = item["lyricContent"] as? [String] {
                                    translations = strings.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                } else if let anyArray = item["lyricContent"] as? [Any] {
                                    translations = anyArray.map { entry in
                                        if let s = entry as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
                                        if let arr = entry as? [Any] {
                                            return arr.compactMap { $0 as? String }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
                                        }
                                        return ""
                                    }
                                }
                                break
                            }
                        }
                    }
                }
            }
        }

        guard let headerRegex = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\]"#),
              let wordRegex = try? NSRegularExpression(
                pattern: #"<(\d+),(\d+),(\d+)>(.*?)(?=<\d+,\d+,\d+>|$)"#,
                options: [.dotMatchesLineSeparators]
              ) else {
            return []
        }

        var result: [LyricLine] = []
        var lyricIndex = 0
        for raw in rawLines {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let ns = trimmed as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            guard let header = headerRegex.firstMatch(in: trimmed, range: fullRange),
                  let lineStartMs = doubleValueFromSubstring(ns.substring(with: header.range(at: 1))),
                  let lineDurMs = doubleValueFromSubstring(ns.substring(with: header.range(at: 2))) else {
                continue
            }

            // Capture translation index BEFORE skipping empty or intro metadata lines to prevent index drift
            let currentLineIdx = lyricIndex
            lyricIndex += 1

            let bodyStart = header.range.location + header.range.length
            let bodyRange = NSRange(location: bodyStart, length: max(0, ns.length - bodyStart))
            let wordMatches = wordRegex.matches(in: trimmed, range: bodyRange)
            var rawWords: [LyricWord] = []
            for match in wordMatches {
                guard let offsetMs = doubleValueFromSubstring(ns.substring(with: match.range(at: 1))),
                      let wordDurMs = doubleValueFromSubstring(ns.substring(with: match.range(at: 2))) else { continue }
                let text = ns.substring(with: match.range(at: 4))
                if text.isEmpty { continue }
                rawWords.append(LyricWord(
                    text: text,
                    startTime: (lineStartMs + offsetMs) / 1000.0,
                    duration: max(0, wordDurMs / 1000.0)
                ))
            }

            let fallbackText = bodyStart < ns.length ? ns.substring(with: bodyRange) : ""
            let normalized = LyricTextNormalizer.normalizeWordsAndText(rawWords, fallbackText: fallbackText)
            guard !normalized.text.isEmpty else { continue }

            var translation: String? = nil
            if currentLineIdx < translations.count {
                let candidate = LyricTextNormalizer.cleanLineText(translations[currentLineIdx])
                if !candidate.isEmpty && !LyricLanguageDetector.isMetadataLine(candidate) {
                    translation = candidate
                }
            }

            let start = lineStartMs / 1000.0
            // Skip early KRC intro banners/credits (e.g. "Song - Artist", "Lyrics by: ...")
            if start < 3.0 && translation == nil && (LyricLanguageDetector.isMetadataLine(normalized.text) || (currentLineIdx == 0 && normalized.text.contains(" - "))) {
                continue
            }

            var end = lineDurMs > 0 ? start + lineDurMs / 1000.0 : start + 5.0
            if let lastWordEnd = normalized.words?.last?.endTime, lastWordEnd > end {
                end = lastWordEnd
            }
            result.append(LyricLine(
                startTime: start,
                endTime: end,
                text: normalized.text,
                translation: translation,
                words: normalized.words
            ))
        }
        return result.sorted { $0.startTime < $1.startTime }
    }

    private static func doubleValueFromSubstring(_ string: String) -> Double? {
        return Double(string)
    }
}
