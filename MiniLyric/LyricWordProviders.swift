import Foundation
import Compression

private let wordProviderUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"

private func wordProviderFetchData(_ url: URL, headers: [String: String] = [:], timeout: TimeInterval = 4, completion: @escaping (Data?) -> Void) {
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.timeoutInterval = timeout
    request.setValue(wordProviderUserAgent, forHTTPHeaderField: "User-Agent")
    for (key, value) in headers {
        request.setValue(value, forHTTPHeaderField: key)
    }
    URLSession.shared.dataTask(with: request) { data, _, _ in
        DispatchQueue.main.async {
            completion(data)
        }
    }.resume()
}

private final class TTMLParserDelegate: NSObject, XMLParserDelegate {
    struct PendingLine {
        var begin: String
        var end: String
        var words: [LyricWord]
        var translationParts: String
        var plainText: String
    }

    var lines: [LyricLine] = []
    private var currentLine: PendingLine?
    private var currentWordBegin: String?
    private var currentWordEnd: String?
    private var currentWordText: String = ""
    private var inWord = false
    private var inTranslation = false
    private var translationText: String = ""
    private var bgDepth = 0

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let name = elementName.lowercased()
        if name == "p" {
            currentLine = PendingLine(
                begin: attributeDict["begin"] ?? "",
                end: attributeDict["end"] ?? "",
                words: [],
                translationParts: "",
                plainText: ""
            )
            return
        }
        guard name == "span", currentLine != nil else { return }
        let role = attributeDict["ttm:role"] ?? attributeDict["role"] ?? ""
        if role == "x-bg" {
            bgDepth += 1
            return
        }
        if bgDepth > 0 { return }
        if role == "x-translation" {
            inTranslation = true
            translationText = ""
            return
        }
        currentWordBegin = attributeDict["begin"]
        currentWordEnd = attributeDict["end"]
        currentWordText = ""
        inWord = true
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if bgDepth > 0 { return }
        if inTranslation {
            translationText += string
            return
        }
        if inWord {
            currentWordText += string
            return
        }
        if currentLine != nil {
            currentLine?.plainText += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.lowercased()
        if name == "span" {
            if bgDepth > 0 {
                bgDepth -= 1
                return
            }
            if inTranslation {
                inTranslation = false
                currentLine?.translationParts += translationText
                translationText = ""
                return
            }
            if inWord {
                inWord = false
                let text = currentWordText
                if let begin = currentWordBegin, let end = currentWordEnd,
                   let start = AMLLTTMLProvider.parseTimestamp(begin),
                   let stop = AMLLTTMLProvider.parseTimestamp(end) {
                    let duration = max(stop - start, 0.01)
                    let word = LyricWord(text: text, startTime: start, duration: duration)
                    currentLine?.words.append(word)
                } else if !text.isEmpty {
                    currentLine?.plainText += text
                }
                currentWordText = ""
                currentWordBegin = nil
                currentWordEnd = nil
            }
            return
        }
        if name == "p" {
            guard let pending = currentLine else { return }
            currentLine = nil
            guard let start = AMLLTTMLProvider.parseTimestamp(pending.begin) else { return }
            let end = AMLLTTMLProvider.parseTimestamp(pending.end) ?? (start + 5.0)
            let joinedWords = pending.words.map { $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            let plain = pending.plainText.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalText = joinedWords.isEmpty ? plain : joinedWords
            guard !finalText.isEmpty else { return }
            let trans = pending.translationParts.trimmingCharacters(in: .whitespacesAndNewlines)
            lines.append(LyricLine(
                startTime: start,
                endTime: max(end, start + 0.1),
                text: finalText,
                translation: trans.isEmpty ? nil : trans,
                words: pending.words.isEmpty ? nil : pending.words
            ))
        }
    }
}

enum AMLLTTMLProvider {
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"

    static func parseTimestamp(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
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
        var urls: [URL] = []
        if let ncmID = ncmID {
            if let cdnURL = URL(string: "https://cdn.jsdelivr.net/gh/Steve-xmh/amll-ttml-db@main/ncm-lyrics/\(ncmID).ttml") {
                urls.append(cdnURL)
            }
            if let rawURL = URL(string: "https://raw.githubusercontent.com/Steve-xmh/amll-ttml-db/main/ncm-lyrics/\(ncmID).ttml") {
                urls.append(rawURL)
            }
        }
        if let qqID = qqID, !qqID.isEmpty {
            if let cdnURL = URL(string: "https://cdn.jsdelivr.net/gh/Steve-xmh/amll-ttml-db@main/qq-lyrics/\(qqID).ttml") {
                urls.append(cdnURL)
            }
            if let rawURL = URL(string: "https://raw.githubusercontent.com/Steve-xmh/amll-ttml-db/main/qq-lyrics/\(qqID).ttml") {
                urls.append(rawURL)
            }
        }
        guard !urls.isEmpty else {
            completion(nil)
            return
        }
        tryNextURL(urls, index: 0, completion: completion)
    }

    private static func tryNextURL(_ urls: [URL], index: Int, completion: @escaping (LyricFetchResult?) -> Void) {
        guard index < urls.count else {
            completion(nil)
            return
        }
        wordProviderFetchData(urls[index], headers: ["Referer": "https://music.163.com/"]) { data in
            if let data = data, let xml = String(data: data, encoding: .utf8) {
                let cleaned = parseTTML(xml).filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if !cleaned.isEmpty {
                    let hasTranslation = cleaned.contains { !($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                    let hasWords = cleaned.contains { ($0.words?.isEmpty == false) }
                    completion(LyricFetchResult(lines: cleaned, source: "AMLL", isWordByWord: hasWords, hasTranslation: hasTranslation))
                    return
                }
            }
            tryNextURL(urls, index: index + 1, completion: completion)
        }
    }
}

enum KugouLyricProvider {
    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"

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
        let query = [title, artist].filter { !$0.isEmpty }.joined(separator: " ")
        let durationMs = max(0, Int(duration * 1000.0))
        var components = URLComponents(string: "https://krcs.kugou.com/search")
        components?.queryItems = [
            URLQueryItem(name: "ver", value: "1"),
            URLQueryItem(name: "man", value: "yes"),
            URLQueryItem(name: "client", value: "mobi"),
            URLQueryItem(name: "keyword", value: query),
            URLQueryItem(name: "duration", value: String(durationMs))
        ]
        guard let url = components?.url else {
            completion(nil)
            return
        }
        wordProviderFetchData(url, headers: ["Referer": "https://www.kugou.com/"]) { data in
            guard let data = data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let candidates = json["candidates"] as? [[String: Any]],
                  !candidates.isEmpty else {
                completion(nil)
                return
            }
            var bestID: String?
            var bestAccessKey: String?
            var bestScore = -Double.greatestFiniteMagnitude
            for candidate in candidates {
                guard let candidateID = stringValue(candidate["id"]),
                      let accessKey = candidate["accesskey"] as? String else { continue }
                let name = (candidate["songname"] as? String) ?? (candidate["name"] as? String) ?? ""
                let singer = (candidate["singername"] as? String) ?? (candidate["singer"] as? String) ?? ""
                let rawDuration = doubleValue(candidate["duration"])
                var candidateDuration: TimeInterval? = nil
                if let rawDuration = rawDuration, rawDuration > 0 {
                    candidateDuration = rawDuration > 1000 ? rawDuration / 1000.0 : rawDuration
                }
                let score = TrackQueryNormalizer.score(
                    title: name,
                    artist: singer,
                    duration: candidateDuration,
                    wantedTitle: title,
                    wantedArtist: artist,
                    wantedDuration: duration
                )
                if score > bestScore {
                    bestScore = score
                    bestID = candidateID
                    bestAccessKey = accessKey
                }
            }
            guard let selectedID = bestID, let selectedKey = bestAccessKey else {
                completion(nil)
                return
            }
            fetchKRC(id: selectedID, accessKey: selectedKey, completion: completion)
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
        wordProviderFetchData(url, headers: ["Referer": "https://www.kugou.com/"]) { data in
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
        guard !bytes.isEmpty else { return nil }
        let key: [UInt8] = [
            0x40, 0x47, 0x61, 0x77, 0x5E, 0x32, 0x74, 0x47,
            0x51, 0x36, 0x31, 0x2D, 0xCE, 0xD2, 0x6E, 0x69
        ]
        for index in bytes.indices {
            bytes[index] ^= key[index % key.count]
        }
        guard bytes.count > 6 else { return nil }
        let payload: [UInt8]
        if (bytes[0] & 0x0F) == 0x08 {
            payload = Array(bytes.dropFirst(2).dropLast(4))
        } else {
            payload = bytes
        }
        guard let inflated = inflateZlib(Data(payload)) else { return nil }
        return String(data: inflated, encoding: .utf8)
    }

    private static func inflateZlib(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let input = [UInt8](data)
        let capacities = [256 * 1024, 1024 * 1024, 4 * 1024 * 1024, 16 * 1024 * 1024]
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
            if decodedSize > 0 {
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
                                if let strings = item["lyricContent"] as? [String] {
                                    translations = strings
                                } else if let anyArray = item["lyricContent"] as? [Any] {
                                    translations = anyArray.compactMap { $0 as? String }
                                }
                                break
                            }
                        }
                    }
                }
            }
        }

        guard let headerRegex = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\]"#),
              let wordRegex = try? NSRegularExpression(pattern: #"<(\d+),(\d+),(\d+)>([^<]*)"#) else {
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

            let wordMatches = wordRegex.matches(in: trimmed, range: fullRange)
            var words: [LyricWord] = []
            for match in wordMatches {
                guard let offsetMs = doubleValueFromSubstring(ns.substring(with: match.range(at: 1))),
                      let wordDurMs = doubleValueFromSubstring(ns.substring(with: match.range(at: 2))) else { continue }
                let text = ns.substring(with: match.range(at: 4))
                if text.isEmpty { continue }
                words.append(LyricWord(
                    text: text,
                    startTime: (lineStartMs + offsetMs) / 1000.0,
                    duration: wordDurMs / 1000.0
                ))
            }

            let joinedWords = words.map { $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            let text: String
            if !joinedWords.isEmpty {
                text = joinedWords
            } else {
                let restStart = header.range.location + header.range.length
                if restStart < ns.length {
                    text = ns.substring(with: NSRange(location: restStart, length: ns.length - restStart)).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    text = ""
                }
            }
            guard !text.isEmpty else { continue }

            var translation: String? = nil
            if lyricIndex < translations.count {
                let candidate = translations[lyricIndex].trimmingCharacters(in: .whitespacesAndNewlines)
                if !candidate.isEmpty && !candidate.hasPrefix("//") {
                    translation = candidate
                }
            }
            lyricIndex += 1

            let start = lineStartMs / 1000.0
            let end = lineDurMs > 0 ? start + lineDurMs / 1000.0 : start + 5.0
            result.append(LyricLine(
                startTime: start,
                endTime: end,
                text: text,
                translation: translation,
                words: words.isEmpty ? nil : words
            ))
        }
        return result.sorted { $0.startTime < $1.startTime }
    }

    private static func doubleValueFromSubstring(_ string: String) -> Double? {
        return Double(string)
    }
}
