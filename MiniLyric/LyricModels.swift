import Foundation

enum LyricSyncMode: String, Codable {
    case wordByWord
    case lineOnly
}

struct LyricWord: Equatable, Codable {
    let text: String
    let startTime: TimeInterval
    let duration: TimeInterval

    var endTime: TimeInterval { startTime + duration }
}

struct LyricLine: Equatable, Codable {
    let startTime: TimeInterval
    var endTime: TimeInterval
    let text: String
    var translation: String?
    let words: [LyricWord]?

    // Delay the start of the sweep only. Return to the original clock by the last word.
    func sweepTime(_ time: TimeInterval, delayMS: Int) -> TimeInterval {
        guard delayMS > 0, let words = words, words.count > 1,
              let first = words.first, let last = words.last else { return time }
        let start = first.startTime
        let span = min(2.0, last.startTime - start)
        guard span > 0, time >= start, time < start + span else { return time }
        let delay = min(Double(delayMS) / 1000, span * 0.25)
        if time < start + delay { return start.nextDown }
        return start + (time - start - delay) * span / (span - delay)
    }

    var syncMode: LyricSyncMode {
        if let words = words, !words.isEmpty { return .wordByWord }
        return .lineOnly
    }
}

enum TranslationSource: String, Codable {
    case human
    case hybrid
    case machine
    case none
}

enum LyricTextNormalizer {
    static func sanitizeSpacing(_ text: String) -> String {
        var result = text
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{3000}", with: " ")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        while result.contains("  ") {
            result = result.replacingOccurrences(of: "  ", with: " ")
        }
        return result
    }

    static func cleanLineText(_ text: String) -> String {
        return sanitizeSpacing(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Normalizes words and produces a guaranteed-matching line text (`words.map(\.text).joined() == text`).
    static func normalizeWordsAndText(_ rawWords: [LyricWord], fallbackText: String) -> (text: String, words: [LyricWord]?) {
        guard !rawWords.isEmpty else {
            return (cleanLineText(fallbackText), nil)
        }

        var normalized: [LyricWord] = []
        var prevEndedWithSpace = true // strips leading whitespace

        for word in rawWords {
            let sanitized = sanitizeSpacing(word.text)
            guard !sanitized.isEmpty else { continue }

            var piece = sanitized
            if prevEndedWithSpace && piece.hasPrefix(" ") {
                piece = String(piece.drop(while: { $0 == " " }))
            }
            guard !piece.isEmpty else { continue }

            let start = max(0, word.startTime)
            let duration = max(0, word.duration)
            normalized.append(LyricWord(text: piece, startTime: start, duration: duration))
            prevEndedWithSpace = piece.hasSuffix(" ")
        }

        // Trim trailing spaces from boundary words
        while let last = normalized.last {
            let trimmed = last.text.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
            if trimmed.isEmpty {
                normalized.removeLast()
            } else if trimmed != last.text {
                normalized[normalized.count - 1] = LyricWord(text: trimmed, startTime: last.startTime, duration: last.duration)
                break
            } else {
                break
            }
        }

        let joined = normalized.map { $0.text }.joined()
        if joined.isEmpty {
            return (cleanLineText(fallbackText), nil)
        }
        return (joined, normalized)
    }
}

enum LyricLanguageDetector {
    private static let metadataRegex: NSRegularExpression? = {
        let pattern = #"^(?:作词|作曲|编曲|制作人?|词|曲|词曲|演唱|歌手|原唱|混音|母带|录音|和声|吉他|贝斯|鼓|监制|出品|发行|策划|翻译|鸣谢|版权|统筹|Lyrics?\s*by|Composed\s*by|Written\s*by|Produced\s*by|Arranged\s*by|Mixed\s*by|Mastered\s*by|Vocals?|Composer|Lyricist|Producer|Arranger|Translation|Trans)\s*[:：]"#
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()

    static func isMetadataLine(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if trimmed.hasPrefix("//") { return true }
        if trimmed == "纯音乐，请欣赏" || trimmed == "纯音乐" || trimmed.lowercased() == "instrumental" {
            return true
        }
        if let regex = metadataRegex {
            let nsRange = NSRange(trimmed.startIndex..., in: trimmed)
            if regex.firstMatch(in: trimmed, range: nsRange) != nil {
                return true
            }
        }
        return false
    }

    static func kanaCount(_ text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if (value >= 0x3040 && value <= 0x309F) || (value >= 0x30A0 && value <= 0x30FF) {
                count += 1
            }
        }
        return count
    }

    static func hangulCount(_ text: String) -> Int {
        var count = 0
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value >= 0xAC00 && value <= 0xD7AF {
                count += 1
            }
        }
        return count
    }

    static func isChinese(_ text: String) -> Bool {
        if kanaCount(text) >= 3 { return false }
        if hangulCount(text) >= 3 { return false }

        var cjkCount = 0
        var letterCount = 0
        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value >= 0x4E00 && value <= 0x9FFF {
                cjkCount += 1
                letterCount += 1
            } else if CharacterSet.letters.contains(scalar) {
                letterCount += 1
            }
        }
        guard letterCount > 0 else { return false }
        return Double(cjkCount) / Double(letterCount) > 0.35
    }

    static func isChinese(lines: [LyricLine]) -> Bool {
        let contentLines = lines.filter { !isMetadataLine($0.text) }
        let sample = (contentLines.isEmpty ? lines : contentLines).map { $0.text }.joined(separator: " ")
        return isChinese(sample)
    }

    static func detectSourceLanguage(lines: [LyricLine]) -> String {
        let contentLines = lines.filter { !isMetadataLine($0.text) }
        let sample = (contentLines.isEmpty ? lines : contentLines).map { $0.text }.joined(separator: " ")
        if kanaCount(sample) >= 5 { return "ja" }
        if hangulCount(sample) >= 5 { return "ko" }

        var latinCount = 0
        var totalLetters = 0
        for scalar in sample.unicodeScalars {
            if CharacterSet.letters.contains(scalar) {
                totalLetters += 1
                if (scalar.value >= 0x0041 && scalar.value <= 0x007A) || (scalar.value >= 0x00C0 && scalar.value <= 0x024F) {
                    latinCount += 1
                }
            }
        }
        if totalLetters > 0 && Double(latinCount) / Double(totalLetters) >= 0.7 {
            return "en"
        }
        return "auto"
    }
}

enum TrackQueryNormalizer {
    private static let versionKeywords: [(tag: String, tokens: [String])] = [
        ("live", ["live", "现场", "巡演", "演唱会", "tour", "unplugged", "concert"]),
        ("remix", ["remix", "混音", "rework", "edit", "vip", "bootleg", "club mix"]),
        ("acoustic", ["acoustic", "不插电", "原声版", "木吉他"]),
        ("instrumental", ["instrumental", "伴奏", "纯音乐", "karaoke", "off vocal", "消音"]),
        ("cover", ["cover", "翻唱", "改编版", "tribute"]),
        ("speed", ["slowed", "sped up", "speed up", "nightcore", "降调", "升调", "变速"]),
        ("dj", ["dj版", "dj ", " dj", "串烧"]),
        ("ja", ["jpn ver", "japanese ver", "-jpn-", "日语版", "日語版", "日本語版"]),
        ("ko", ["korean ver", "kor ver", "-kr-", "韩语版", "韓語版", "한국어 버전"]),
        ("en", ["english ver", "eng ver", "英文版", "英语版"]),
        ("zh", ["chinese ver", "mandarin ver", "中文版", "国语版", "國語版"]),
        ("demo", ["demo", "小样"])
    ]

    static func cleanTitle(_ title: String) -> String {
        var result = LyricTextNormalizer.sanitizeSpacing(title)
        let patterns = [
            #"\s*-\s*(?:Single|EP|Deluxe(?:\s+Edition)?|Explicit)\s*$"#,
            #"\s*[\(\（\[【]\s*(?:feat\.?|ft\.?|featuring|with)\b[^\)\）\]】]*[\)\）\]】]"#,
            #"\s*[\(\（\[【]\s*(?:Remaster(?:ed)?|Taylor'?s\s+Version|From\s+The\s+Vault|Deluxe(?:\s+Edition)?|Explicit|Clean|Radio\s+Edit|Single\s+Version|Album\s+Version|Bonus\s+Track|TV\s*Size|Official[^\)\）\]】]*|Audio|Lyric\s+Video|Music\s+Video)[^\)\）\]】]*[\)\）\]】]"#,
            #"\s+(?:feat\.?|ft\.?|featuring)\s+[^-\(\[\（【]+"#
        ]

        var changed = true
        while changed {
            changed = false
            for pattern in patterns {
                guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
                let fullRange = NSRange(result.startIndex..., in: result)
                if let match = regex.firstMatch(in: result, range: fullRange) {
                    result = (result as NSString).replacingCharacters(in: match.range, with: "")
                    changed = true
                }
            }
            result = result.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result.isEmpty ? LyricTextNormalizer.cleanLineText(title) : result
    }

    static func baseTitle(_ title: String) -> String {
        var result = cleanTitle(title)
        let stripAllBrackets = #"\s*[\(\（\[【][^\)\）\]】]*[\)\）\]】]"#
        if let regex = try? NSRegularExpression(pattern: stripAllBrackets) {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
        }
        let stripTrailingDash = #"\s+-\s+(?:Remaster|Live|Acoustic|Remix|Recorded|From\s+The|Bonus|Single|Radio|Instrumental).*$"#
        if let regex = try? NSRegularExpression(pattern: stripTrailingDash, options: [.caseInsensitive]) {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
        }
        result = result.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? cleanTitle(title) : result
    }

    static func primaryArtist(_ artist: String) -> String {
        let cleaned = cleanTitle(artist)
        let separators = [",", "、", "/", "&", " feat.", " ft.", " featuring ", " x ", " × "]
        let lower = cleaned.lowercased()
        var bestEnd = cleaned.endIndex
        for sep in separators {
            if let range = lower.range(of: sep) {
                let offset = lower.distance(from: lower.startIndex, to: range.lowerBound)
                if let idx = cleaned.index(cleaned.startIndex, offsetBy: offset, limitedBy: cleaned.endIndex), idx < bestEnd {
                    bestEnd = idx
                }
            }
        }
        let first = String(cleaned[..<bestEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        return first.isEmpty ? cleaned : first
    }

    static func versionCompatible(_ candidate: String, _ target: String) -> Bool {
        let tags = extractVersionTags(candidate)
        let wanted = extractVersionTags(target)
        let versions: Set<String> = ["live", "instrumental", "speed", "remix", "cover"]
        if tags.intersection(versions) != wanted.intersection(versions) { return false }
        let languages: Set<String> = ["ko", "ja", "en", "zh"]
        return tags.isDisjoint(with: languages) || wanted.isDisjoint(with: languages) ||
            tags.intersection(languages) == wanted.intersection(languages)
    }

    static func searchQueries(title: String, artist: String) -> [(title: String, artist: String)] {
        let cleanedTitle = cleanTitle(title)
        let strippedTitle = baseTitle(title)
        let cleanedArtist = cleanTitle(artist)
        let mainArtist = primaryArtist(artist)

        let simplified = StringTransform("Traditional-Simplified")
        let candidates: [(String, String)] = [
            (cleanedTitle.applyingTransform(simplified, reverse: false) ?? cleanedTitle,
             mainArtist.applyingTransform(simplified, reverse: false) ?? mainArtist),
            (cleanedTitle, mainArtist),
            (strippedTitle, mainArtist),
            (cleanedTitle, cleanedArtist),
            (strippedTitle, "")
        ]
        var seen: Set<String> = []
        var unique: [(title: String, artist: String)] = []
        for (t, a) in candidates {
            let trimmedT = t.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedA = a.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedT.isEmpty else { continue }
            let key = "\(trimmedT.lowercased())|\(trimmedA.lowercased())"
            if seen.insert(key).inserted {
                unique.append((trimmedT, trimmedA))
            }
        }
        return unique
    }

    static func normalizedForCompare(_ text: String) -> String {
        let allowed = CharacterSet.alphanumerics
        let folded = text.precomposedStringWithCanonicalMapping.folding(options: [.widthInsensitive], locale: nil)
        let key = folded.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? folded
        return String(key.lowercased().unicodeScalars.filter { allowed.contains($0) })
    }

    static func similarity(_ a: String, _ b: String) -> Double {
        let left = Array(a)
        let right = Array(b)
        if left.isEmpty && right.isEmpty { return 1.0 }
        if left.isEmpty || right.isEmpty { return 0.0 }
        if a == b { return 1.0 }
        if a.contains(b) || b.contains(a) {
            let smaller = min(left.count, right.count)
            let larger = max(left.count, right.count)
            return 0.7 + 0.3 * Double(smaller) / Double(larger)
        }

        var previous = Array(0...right.count)
        var current = Array(repeating: 0, count: right.count + 1)
        for i in 1...left.count {
            current[0] = i
            for j in 1...right.count {
                let cost = left[i - 1] == right[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            previous = current
        }
        let distance = previous[right.count]
        return max(0.0, 1.0 - Double(distance) / Double(max(left.count, right.count)))
    }

    private static func extractVersionTags(_ text: String) -> Set<String> {
        let lower = " " + text.lowercased() + " "
        var tags: Set<String> = []
        for entry in versionKeywords {
            for token in entry.tokens {
                let boundary = token.allSatisfy { $0.isASCII && $0.isLetter }
                if boundary ? lower.range(of: "(?<![a-z])" + token + "(?![a-z])", options: .regularExpression) != nil : lower.contains(token) {
                    tags.insert(entry.tag)
                    break
                }
            }
        }
        return tags
    }

    static let minimumAcceptableScore: Double = 1.6

    static func score(title: String, artist: String, duration: TimeInterval?, wantedTitle: String, wantedArtist: String, wantedDuration: TimeInterval) -> Double {
        guard versionCompatible(title, wantedTitle) else { return -5 }
        let candCleanTitle = normalizedForCompare(cleanTitle(title))
        let candBaseTitle = normalizedForCompare(baseTitle(title))
        let targetCleanTitle = normalizedForCompare(cleanTitle(wantedTitle))
        let targetBaseTitle = normalizedForCompare(baseTitle(wantedTitle))

        let titleSim = max(
            similarity(candCleanTitle, targetCleanTitle),
            similarity(candBaseTitle, targetBaseTitle) * 0.96
        )
        if titleSim < 0.35 {
            return -5.0
        }

        let candFullArtist = normalizedForCompare(artist)
        let candMainArtist = normalizedForCompare(primaryArtist(artist))
        let targetFullArtist = normalizedForCompare(wantedArtist)
        let targetMainArtist = normalizedForCompare(primaryArtist(wantedArtist))
        let artistSim = max(
            similarity(candFullArtist, targetFullArtist),
            similarity(candMainArtist, targetMainArtist),
            similarity(candFullArtist, targetMainArtist) * 0.95,
            similarity(candMainArtist, targetFullArtist) * 0.95
        )

        if !targetMainArtist.isEmpty && !candMainArtist.isEmpty && artistSim < 0.25,
           candMainArtist.allSatisfy({ $0.isASCII }), targetMainArtist.allSatisfy({ $0.isASCII }) {
            return -5
        }
        if let d = duration, d > 0, wantedDuration > 0,
           abs(d - wantedDuration) > max(10, wantedDuration * 0.05) { return -5 }
        var value = titleSim * 2.2 + artistSim * 1.2

        if wantedDuration > 0, let candidateDuration = duration, candidateDuration > 0 {
            let diff = abs(candidateDuration - wantedDuration)
            if diff <= 3.0 {
                value += 1.8 - diff * 0.08
            } else if diff <= 6.0 {
                value += 1.4 - (diff - 3.0) * 0.12
            } else if diff <= 12.0 {
                value += 0.9 - (diff - 6.0) * 0.12
            } else if diff <= 20.0 {
                value -= (diff - 12.0) * 0.08
            } else {
                value -= min(3.5, 0.8 + (diff - 20.0) / 15.0)
            }
        }

        let languages = ["ja", "ko", "en", "zh"]
        let candTags = extractVersionTags(title)
        let targetTags = extractVersionTags(wantedTitle)
        if !candTags.intersection(languages).isEmpty && !targetTags.intersection(languages).isEmpty &&
            candTags.intersection(languages) != targetTags.intersection(languages) { return -5 }
        for tag in candTags where !targetTags.contains(tag) {
            value -= 1.8
        }
        for tag in targetTags {
            if candTags.contains(tag) {
                value += 0.8
            } else {
                value -= 0.7
            }
        }

        if !targetMainArtist.isEmpty && artistSim < 0.25 {
            value -= 1.5
        }
        return value
    }
}

enum LRCUtility {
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
              let enhancedWordRegex = try? NSRegularExpression(pattern: #"<(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?>([^<]*)"#),
              let stripEnhancedRegex = try? NSRegularExpression(pattern: #"<[^>]*>"#) else {
            return []
        }

        var entries: [(time: TimeInterval, text: String, words: [LyricWord]?)] = []

        for rawLine in lrc.components(separatedBy: .newlines) {
            let nsRange = NSRange(rawLine.startIndex..., in: rawLine)
            let matches = tagRegex.matches(in: rawLine, range: nsRange)
            guard let lastMatch = matches.last else { continue }

            let textStart = lastMatch.range.location + lastMatch.range.length
            let textRange = NSRange(location: textStart, length: nsRange.length - textStart)
            let rawText = (rawLine as NSString).substring(with: textRange)

            let parsedWords = parseEnhancedWords(rawText: rawText, regex: enhancedWordRegex, offset: offset)
            let textNSRange = NSRange(rawText.startIndex..., in: rawText)
            let stripped = stripEnhancedRegex.stringByReplacingMatches(in: rawText, range: textNSRange, withTemplate: "")
            let normalized = LyricTextNormalizer.normalizeWordsAndText(parsedWords ?? [], fallbackText: stripped)

            for match in matches {
                let time = parseTimeMatch(match, in: rawLine, offset: offset)
                entries.append((time, normalized.text, matches.count == 1 ? normalized.words : nil))
            }
        }

        entries.sort { $0.time < $1.time }

        // Merge bilingual entries sharing the same timestamp (<= 0.05s)
        var merged: [(time: TimeInterval, text: String, translation: String?, words: [LyricWord]?)] = []
        for entry in entries {
            if let lastIdx = merged.indices.last,
               abs(entry.time - merged[lastIdx].time) <= 0.05,
               !merged[lastIdx].text.isEmpty,
               !entry.text.isEmpty,
               merged[lastIdx].translation == nil,
               !LyricLanguageDetector.isMetadataLine(entry.text) {
                let prevIsCN = LyricLanguageDetector.isChinese(merged[lastIdx].text)
                let currIsCN = LyricLanguageDetector.isChinese(entry.text)
                if !prevIsCN && currIsCN {
                    merged[lastIdx].translation = entry.text
                    continue
                } else if prevIsCN && !currIsCN {
                    let prevText = merged[lastIdx].text
                    merged[lastIdx] = (entry.time, entry.text, prevText, entry.words ?? merged[lastIdx].words)
                    continue
                }
            }
            merged.append((entry.time, entry.text, nil, entry.words))
        }

        var lines: [LyricLine] = []
        for index in merged.indices {
            let start = merged[index].time
            var end: TimeInterval
            if index + 1 < merged.count && merged[index + 1].time > start {
                end = merged[index + 1].time
            } else {
                end = start + 5.0
            }
            if let lastWordEnd = merged[index].words?.last?.endTime, lastWordEnd > end {
                end = lastWordEnd
            }
            if end <= start { end = start + 5.0 }
            lines.append(LyricLine(
                startTime: start,
                endTime: end,
                text: merged[index].text,
                translation: merged[index].translation,
                words: merged[index].words
            ))
        }
        return lines
    }

    private static func parseTimeMatch(_ match: NSTextCheckingResult, in line: String, offset: TimeInterval) -> TimeInterval {
        guard let minuteRange = Range(match.range(at: 1), in: line),
              let secondRange = Range(match.range(at: 2), in: line) else { return 0 }
        let minutes = Double(line[minuteRange]) ?? 0
        let seconds = Double(line[secondRange]) ?? 0
        var fraction = 0.0
        if match.range(at: 3).location != NSNotFound,
           let fractionRange = Range(match.range(at: 3), in: line) {
            let fractionString = String(line[fractionRange])
            if let value = Double(fractionString) {
                fraction = value / pow(10.0, Double(fractionString.count))
            }
        }
        return max(0, minutes * 60.0 + seconds + fraction + offset)
    }

    private static func parseEnhancedWords(rawText: String, regex: NSRegularExpression, offset: TimeInterval) -> [LyricWord]? {
        let ns = rawText as NSString
        let matches = regex.matches(in: rawText, range: NSRange(location: 0, length: ns.length))
        guard matches.count >= 2 else { return nil }

        var rawItems: [(start: TimeInterval, text: String)] = []
        for match in matches {
            let start = parseTimeMatch(match, in: rawText, offset: offset)
            let text = ns.substring(with: match.range(at: 4))
            rawItems.append((start, text))
        }

        var words: [LyricWord] = []
        for i in rawItems.indices {
            let text = rawItems[i].text
            guard !text.isEmpty else { continue }
            let start = rawItems[i].start
            let duration: TimeInterval
            if i + 1 < rawItems.count {
                duration = max(0.02, rawItems[i + 1].start - start)
            } else {
                duration = 0.4
            }
            words.append(LyricWord(text: text, startTime: start, duration: duration))
        }
        return words.isEmpty ? nil : words
    }

    static func attachTranslations(to lines: inout [LyricLine], from translationLRC: String, tolerance: TimeInterval = 1.2) {
        let translationLines = parseLRC(translationLRC).filter {
            let trimmed = LyricTextNormalizer.cleanLineText($0.text)
            return !trimmed.isEmpty && !LyricLanguageDetector.isMetadataLine(trimmed)
        }
        guard !translationLines.isEmpty else { return }
        let sourceEntries = translationLines.map { (time: $0.startTime, text: LyricTextNormalizer.cleanLineText($0.text)) }
        alignAndApplyTranslations(entries: sourceEntries, to: &lines, tolerance: tolerance)
    }

    static func mergeTranslations(from source: [LyricLine], to target: inout [LyricLine], tolerance: TimeInterval = 1.2) {
        let entries: [(time: TimeInterval, text: String)] = source.compactMap { line in
            let trans = LyricTextNormalizer.cleanLineText(line.translation ?? "")
            guard !trans.isEmpty, !LyricLanguageDetector.isMetadataLine(trans) else { return nil }
            return (line.startTime, trans)
        }
        guard !entries.isEmpty else { return }
        alignAndApplyTranslations(entries: entries, to: &target, tolerance: tolerance)
    }

    private static func alignAndApplyTranslations(
        entries: [(time: TimeInterval, text: String)],
        to target: inout [LyricLine],
        tolerance: TimeInterval
    ) {
        let activeIndices = target.indices.filter {
            let t = LyricTextNormalizer.cleanLineText(target[$0].text)
            return !t.isEmpty && !LyricLanguageDetector.isMetadataLine(t)
        }
        guard !activeIndices.isEmpty else { return }

        // Check direct match ratio; estimate global median offset if sources have intro silence shift
        let directMatched = activeIndices.filter { idx in
            let t = target[idx].startTime
            return entries.contains { abs($0.time - t) <= 0.8 }
        }.count
        var globalOffset: TimeInterval = 0
        if Double(directMatched) / Double(activeIndices.count) < 0.5 {
            var deltas: [TimeInterval] = []
            for idx in activeIndices {
                let t = target[idx].startTime
                if let nearest = entries.min(by: { abs($0.time - t) < abs($1.time - t) }) {
                    let delta = nearest.time - t
                    if abs(delta) <= 2.5 {
                        deltas.append(delta)
                    }
                }
            }
            if deltas.count >= max(3, activeIndices.count / 4) {
                deltas.sort()
                let median = deltas[deltas.count / 2]
                let offsetMatched = activeIndices.filter { idx in
                    let t = target[idx].startTime
                    return entries.contains { abs(($0.time - median) - t) <= 0.8 }
                }.count
                if offsetMatched > directMatched + 2 {
                    globalOffset = median
                }
            }
        }

        let shiftedEntries = entries.map { (time: $0.time - globalOffset, text: $0.text) }

        // Assign each translation entry to its single closest target line within bounds
        var assignedByLine: [Int: [(time: TimeInterval, text: String)]] = [:]
        for entry in shiftedEntries {
            var bestIdx: Int?
            var bestDist = Double.greatestFiniteMagnitude
            for idx in activeIndices {
                let line = target[idx]
                let nextStart = idx + 1 < target.count ? target[idx + 1].startTime : line.endTime
                let lineSpanEnd = max(line.startTime + 0.5, min(line.endTime, nextStart))
                let distToStart = abs(entry.time - line.startTime)

                if distToStart <= tolerance && distToStart < bestDist {
                    bestDist = distToStart
                    bestIdx = idx
                } else if entry.time > line.startTime && entry.time < lineSpanEnd - 0.2 {
                    // Multi-clause long line: accept secondary clause strictly inside this line's span
                    let distToNext = nextStart - entry.time
                    if distToNext > 0.35 && distToStart < bestDist {
                        bestDist = distToStart
                        bestIdx = idx
                    }
                }
            }
            if let idx = bestIdx {
                assignedByLine[idx, default: []].append(entry)
            }
        }

        for idx in activeIndices {
            let existing = LyricTextNormalizer.cleanLineText(target[idx].translation ?? "")
            guard existing.isEmpty else { continue }
            guard let matched = assignedByLine[idx], !matched.isEmpty else { continue }
            let sorted = matched.sorted { $0.time < $1.time }
            var uniqueParts: [String] = []
            for part in sorted {
                if uniqueParts.last != part.text {
                    uniqueParts.append(part.text)
                }
            }
            let joined = uniqueParts.joined(separator: " ")
            if !joined.isEmpty {
                target[idx].translation = joined
            }
        }
    }
}

enum YRCParser {
    static func parse(_ yrc: String) -> [LyricLine] {
        guard let headerRegex = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\]"#),
              let wordRegex = try? NSRegularExpression(
                pattern: #"\((\d+),(\d+),(\d+)\)(.*?)(?=\(\d+,\d+,\d+\)|$)"#,
                options: [.dotMatchesLineSeparators]
              ) else {
            return []
        }

        var lines: [LyricLine] = []
        for rawLine in yrc.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("{") else { continue }
            let ns = line as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            guard let header = headerRegex.firstMatch(in: line, range: fullRange),
                  let startMs = Double(ns.substring(with: header.range(at: 1))),
                  let durationMs = Double(ns.substring(with: header.range(at: 2))) else { continue }

            let bodyStart = header.range.location + header.range.length
            let bodyRange = NSRange(location: bodyStart, length: max(0, ns.length - bodyStart))
            let wordMatches = wordRegex.matches(in: line, range: bodyRange)
            var rawWords: [LyricWord] = []
            for match in wordMatches {
                guard let start = Double(ns.substring(with: match.range(at: 1))),
                      let duration = Double(ns.substring(with: match.range(at: 2))) else { continue }
                let text = ns.substring(with: match.range(at: 4)).replacingOccurrences(of: "\r", with: "")
                if text.isEmpty { continue }
                rawWords.append(LyricWord(text: text, startTime: start / 1000.0, duration: max(0, duration / 1000.0)))
            }

            let normalized = LyricTextNormalizer.normalizeWordsAndText(rawWords, fallbackText: "")
            guard !normalized.text.isEmpty else { continue }
            let start = startMs / 1000.0
            var end = durationMs > 0 ? start + durationMs / 1000.0 : start
            if let lastWordEnd = normalized.words?.last?.endTime, lastWordEnd > end {
                end = lastWordEnd
            }
            lines.append(LyricLine(startTime: start, endTime: end, text: normalized.text, translation: nil, words: normalized.words))
        }

        lines.sort { $0.startTime < $1.startTime }
        for index in lines.indices {
            if lines[index].endTime <= lines[index].startTime {
                if index + 1 < lines.count {
                    lines[index].endTime = lines[index + 1].startTime
                } else {
                    lines[index].endTime = lines[index].startTime + 5.0
                }
            }
        }
        return lines
    }
}
