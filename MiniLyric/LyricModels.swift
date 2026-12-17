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

    var syncMode: LyricSyncMode {
        if let words = words, !words.isEmpty { return .wordByWord }
        return .lineOnly
    }
}

enum TranslationSource: String, Codable {
    case human
    case machine
    case none
}

enum LyricLanguageDetector {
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
}

enum TrackQueryNormalizer {
    static func cleanTitle(_ title: String) -> String {
        var result = title.replacingOccurrences(of: "\u{3000}", with: " ")
        let patterns = [
            #"\s*-\s*(Single|EP)\s*$"#,
            #"\s*[\(\（\[【]\s*(feat\.?|ft\.?|featuring)\b[^\)\）\]】]*[\)\）\]】]\s*$"#,
            #"\s*[\(\（\[【]\s*Remaster(?:ed)?[^\)\）\]】]*[\)\）\]】]\s*$"#,
            #"\s*[\(\（\[【]\s*TV\s*Size[^\)\）\]】]*[\)\）\]】]\s*$"#,
            #"\s*[\(\（\[【]\s*Instrumental[^\)\）\]】]*[\)\）\]】]\s*$"#,
            #"\s*\[Official[^\]]*\]\s*$"#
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
        return result
    }

    static func normalizedForCompare(_ text: String) -> String {
        let allowed = CharacterSet.alphanumerics
        return String(text.lowercased().unicodeScalars.filter { allowed.contains($0) })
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

    static func score(title: String, artist: String, duration: TimeInterval?, wantedTitle: String, wantedArtist: String, wantedDuration: TimeInterval) -> Double {
        let candidateTitle = normalizedForCompare(cleanTitle(title))
        let candidateArtist = normalizedForCompare(artist)
        let targetTitle = normalizedForCompare(cleanTitle(wantedTitle))
        let targetArtist = normalizedForCompare(wantedArtist)

        var value = similarity(candidateTitle, targetTitle) * 2.0
        value += similarity(candidateArtist, targetArtist) * 1.0
        if wantedDuration > 0, let candidateDuration = duration, candidateDuration > 0 {
            let diff = abs(candidateDuration - wantedDuration)
            if diff <= 6.0 {
                value += 1.5 - diff * 0.1
            } else {
                value += max(0.0, 0.8 - (diff - 6.0) / 20.0)
            }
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
              let enhancedRegex = try? NSRegularExpression(pattern: #"<[^>]*>"#) else {
            return []
        }

        var entries: [(time: TimeInterval, text: String)] = []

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
                entries.append((time, cleanedText))
            }
        }

        entries.sort { $0.time < $1.time }
        var lines: [LyricLine] = []
        for index in entries.indices {
            let start = entries[index].time
            var end: TimeInterval
            if index + 1 < entries.count && entries[index + 1].time > start {
                end = entries[index + 1].time
            } else {
                end = start + 5.0
            }
            if end <= start { end = start + 5.0 }
            lines.append(LyricLine(startTime: start, endTime: end, text: entries[index].text, translation: nil, words: nil))
        }
        return lines
    }

    static func attachTranslations(to lines: inout [LyricLine], from translationLRC: String, tolerance: TimeInterval = 0.8) {
        let translationLines = parseLRC(translationLRC).filter {
            let trimmed = $0.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && !trimmed.hasPrefix("//")
        }
        guard !translationLines.isEmpty else { return }
        for index in lines.indices where lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines).count > 0 {
            let targetTime = lines[index].startTime
            if let best = translationLines.min(by: { abs($0.startTime - targetTime) < abs($1.startTime - targetTime) }),
               abs(best.startTime - targetTime) <= tolerance {
                lines[index].translation = best.text
            }
        }
    }

    static func mergeTranslations(from source: [LyricLine], to target: inout [LyricLine], tolerance: TimeInterval = 0.8) {
        let translated = source.filter { !($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !translated.isEmpty else { return }
        for index in target.indices where (target[index].translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let targetTime = target[index].startTime
            if let best = translated.min(by: { abs($0.startTime - targetTime) < abs($1.startTime - targetTime) }),
               abs(best.startTime - targetTime) <= tolerance,
               let text = best.translation, !text.isEmpty {
                target[index].translation = text
            }
        }
    }
}

enum YRCParser {
    static func parse(_ yrc: String) -> [LyricLine] {
        guard let headerRegex = try? NSRegularExpression(pattern: #"^\[(\d+),(\d+)\]"#),
              let wordRegex = try? NSRegularExpression(pattern: #"\((\d+),(\d+),(\d+)\)([^\(]*)"#) else {
            return []
        }

        var lines: [LyricLine] = []
        for rawLine in yrc.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            if line.hasPrefix("{") { continue }
            let ns = line as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            guard let header = headerRegex.firstMatch(in: line, range: fullRange),
                  let startMs = Double(ns.substring(with: header.range(at: 1))),
                  let durationMs = Double(ns.substring(with: header.range(at: 2))) else { continue }

            let wordMatches = wordRegex.matches(in: line, range: fullRange)
            var words: [LyricWord] = []
            for match in wordMatches {
                guard let start = Double(ns.substring(with: match.range(at: 1))),
                      let duration = Double(ns.substring(with: match.range(at: 2))) else { continue }
                let text = ns.substring(with: match.range(at: 4)).replacingOccurrences(of: "\r", with: "")
                if text.isEmpty { continue }
                words.append(LyricWord(text: text, startTime: start / 1000.0, duration: duration / 1000.0))
            }

            let lineText = words.map { $0.text }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !lineText.isEmpty else { continue }
            let start = startMs / 1000.0
            let end = durationMs > 0 ? start + durationMs / 1000.0 : start
            lines.append(LyricLine(startTime: start, endTime: end, text: lineText, translation: nil, words: words.isEmpty ? nil : words))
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
