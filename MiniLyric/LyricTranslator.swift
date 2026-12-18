import Foundation

final class LyricTranslator {
    static let shared = LyricTranslator()

    private let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 16_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.0 Mobile/15E148 Safari/604.1"
    private let stateLock = NSLock()
    private var googleCooldownUntil: Date = .distantPast
    private let maxConcurrentRequests = 3
    private let maxBatchBytes = 360
    private let maxBatchLines = 6

    func translateMissingLines(_ input: [LyricLine], completion: @escaping ([LyricLine]) -> Void) {
        var lines = input
        let targetIndices = lines.indices.filter { idx in
            let text = LyricTextNormalizer.cleanLineText(lines[idx].text)
            let trans = LyricTextNormalizer.cleanLineText(lines[idx].translation ?? "")
            return !text.isEmpty
                && trans.isEmpty
                && !LyricLanguageDetector.isMetadataLine(text)
                && !LyricLanguageDetector.isChinese(text)
        }
        guard !targetIndices.isEmpty else {
            DispatchQueue.main.async { completion(lines) }
            return
        }

        let sourceLang = LyricLanguageDetector.detectSourceLanguage(lines: lines)

        // Deduplicate repeated lines (e.g. chorus) to minimize network traffic
        var uniqueTexts: [String] = []
        var textToIndices: [String: [Int]] = [:]
        for idx in targetIndices {
            let cleaned = LyricTextNormalizer.cleanLineText(lines[idx].text)
            if textToIndices[cleaned] == nil {
                uniqueTexts.append(cleaned)
                textToIndices[cleaned] = [idx]
            } else {
                textToIndices[cleaned]?.append(idx)
            }
        }

        let batches = buildBatches(uniqueTexts)
        var translatedMap: [String: String] = [:]
        let mapLock = NSLock()
        let group = DispatchGroup()

        var nextBatchIndex = 0
        let queueLock = NSLock()

        func scheduleNext() {
            queueLock.lock()
            let currentIdx = nextBatchIndex
            if currentIdx >= batches.count {
                queueLock.unlock()
                return
            }
            nextBatchIndex += 1
            queueLock.unlock()

            let batch = batches[currentIdx]
            translateBatchWithBisection(batch, sourceLang: sourceLang) { results in
                mapLock.lock()
                for (i, sourceText) in batch.enumerated() where i < results.count {
                    let val = LyricTextNormalizer.cleanLineText(results[i])
                    if !val.isEmpty {
                        translatedMap[sourceText] = val
                    }
                }
                mapLock.unlock()
                group.leave()
                scheduleNext()
            }
        }

        let initialWorkers = min(maxConcurrentRequests, batches.count)
        for _ in 0..<batches.count {
            group.enter()
        }
        for _ in 0..<initialWorkers {
            scheduleNext()
        }

        group.notify(queue: .main) {
            for (sourceText, indices) in textToIndices {
                guard let translated = translatedMap[sourceText], !translated.isEmpty else { continue }
                for idx in indices {
                    lines[idx].translation = translated
                }
            }
            completion(lines)
        }
    }

    private func buildBatches(_ texts: [String]) -> [[String]] {
        var batches: [[String]] = []
        var current: [String] = []
        var currentBytes = 0

        for text in texts {
            let itemBytes = text.utf8.count
            if !current.isEmpty && (current.count >= maxBatchLines || currentBytes + 1 + itemBytes > maxBatchBytes) {
                batches.append(current)
                current = []
                currentBytes = 0
            }
            current.append(text)
            currentBytes += (current.count == 1 ? itemBytes : itemBytes + 1)
            if currentBytes >= maxBatchBytes {
                batches.append(current)
                current = []
                currentBytes = 0
            }
        }
        if !current.isEmpty {
            batches.append(current)
        }
        return batches
    }

    private func translateBatchWithBisection(_ batch: [String], sourceLang: String, completion: @escaping ([String]) -> Void) {
        guard !batch.isEmpty else {
            completion([])
            return
        }
        if batch.count == 1 {
            translateSingleLine(batch[0], sourceLang: sourceLang) { translated in
                completion([translated ?? ""])
            }
            return
        }

        let joined = batch.map { $0.replacingOccurrences(of: "\n", with: " ") }.joined(separator: "\n")
        requestTranslation(text: joined, sourceLang: sourceLang) { [weak self] translated in
            guard let self = self else {
                completion(Array(repeating: "", count: batch.count))
                return
            }
            if let translated = translated {
                let parts = translated
                    .replacingOccurrences(of: "\r\n", with: "\n")
                    .replacingOccurrences(of: "\r", with: "\n")
                    .components(separatedBy: "\n")
                    .map { LyricTextNormalizer.cleanLineText($0) }
                    .filter { !$0.isEmpty }
                if parts.count == batch.count {
                    completion(parts)
                    return
                }
            }
            // Mismatched line count or failure: bisect recursively down to single lines
            let mid = batch.count / 2
            let left = Array(batch[0..<mid])
            let right = Array(batch[mid..<batch.count])
            self.translateBatchWithBisection(left, sourceLang: sourceLang) { leftResults in
                self.translateBatchWithBisection(right, sourceLang: sourceLang) { rightResults in
                    completion(leftResults + rightResults)
                }
            }
        }
    }

    private func translateSingleLine(_ line: String, sourceLang: String, completion: @escaping (String?) -> Void) {
        let cleaned = LyricTextNormalizer.cleanLineText(line)
        guard !cleaned.isEmpty else {
            completion(nil)
            return
        }
        if cleaned.utf8.count <= maxBatchBytes {
            requestTranslation(text: cleaned, sourceLang: sourceLang) { translated in
                guard let translated = translated else {
                    completion(nil)
                    return
                }
                let merged = LyricTextNormalizer.cleanLineText(translated.replacingOccurrences(of: "\n", with: " "))
                completion(merged.isEmpty ? nil : merged)
            }
            return
        }

        // Ultra-long single line (> 360 UTF-8 bytes): split at natural clause boundaries
        let chunks = splitLongLine(cleaned, maxBytes: maxBatchBytes)
        var outputs = Array(repeating: "", count: chunks.count)
        let group = DispatchGroup()
        let lock = NSLock()
        for (idx, chunk) in chunks.enumerated() {
            group.enter()
            requestTranslation(text: chunk, sourceLang: sourceLang) { translated in
                if let translated = translated {
                    let merged = LyricTextNormalizer.cleanLineText(translated.replacingOccurrences(of: "\n", with: " "))
                    lock.lock()
                    outputs[idx] = merged
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let combined = outputs.filter { !$0.isEmpty }.joined(separator: " ")
            completion(combined.isEmpty ? nil : combined)
        }
    }

    private func splitLongLine(_ text: String, maxBytes: Int) -> [String] {
        var chunks: [String] = []
        var remaining = text
        while remaining.utf8.count > maxBytes {
            var splitIndex = remaining.startIndex
            var lastPunctuation: String.Index?
            var lastSpace: String.Index?
            var byteCount = 0

            var idx = remaining.startIndex
            while idx < remaining.endIndex {
                let ch = remaining[idx]
                let chBytes = String(ch).utf8.count
                if byteCount + chBytes > maxBytes { break }
                byteCount += chBytes
                let nextIdx = remaining.index(after: idx)
                splitIndex = nextIdx
                if ",;，；。!?.—-".contains(ch) {
                    lastPunctuation = nextIdx
                } else if ch == " " {
                    lastSpace = nextIdx
                }
                idx = nextIdx
            }

            let cut = lastPunctuation ?? lastSpace ?? splitIndex
            if cut == remaining.startIndex {
                let forced = remaining.index(after: remaining.startIndex)
                chunks.append(String(remaining[..<forced]))
                remaining = String(remaining[forced...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                let piece = String(remaining[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !piece.isEmpty { chunks.append(piece) }
                remaining = String(remaining[cut...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        if !remaining.isEmpty {
            chunks.append(remaining)
        }
        return chunks
    }

    private func isGoogleInCooldown() -> Bool {
        stateLock.lock()
        let inCooldown = Date() < googleCooldownUntil
        stateLock.unlock()
        return inCooldown
    }

    private func markGoogleFailed() {
        stateLock.lock()
        googleCooldownUntil = Date().addingTimeInterval(300)
        stateLock.unlock()
    }

    private func requestTranslation(text: String, sourceLang: String, completion: @escaping (String?) -> Void) {
        if isGoogleInCooldown() {
            translateWithMyMemory(text: text, sourceLang: sourceLang, completion: completion)
            return
        }
        translateWithGoogle(text: text, sourceLang: sourceLang) { [weak self] result, networkFailed in
            guard let self = self else {
                completion(nil)
                return
            }
            if let result = result, !result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                completion(result)
                return
            }
            if networkFailed {
                self.markGoogleFailed()
            }
            self.translateWithMyMemory(text: text, sourceLang: sourceLang, completion: completion)
        }
    }

    private func translateWithGoogle(text: String, sourceLang: String, completion: @escaping (String?, Bool) -> Void) {
        guard let url = URL(string: "https://translate.googleapis.com/translate_a/single?client=gtx&sl=\(sourceLang)&tl=zh-CN&dt=t") else {
            completion(nil, false)
            return
        }
        var bodyComponents = URLComponents()
        bodyComponents.queryItems = [URLQueryItem(name: "q", value: text)]
        let body = bodyComponents.percentEncodedQuery ?? ""

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 4.0
        request.httpBody = body.data(using: .utf8)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")

        URLSession.shared.dataTask(with: request) { data, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            if error != nil || status < 200 || status >= 300 {
                DispatchQueue.main.async { completion(nil, error != nil || status == -1) }
                return
            }
            guard let data = data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [Any],
                  let segments = root.first as? [Any] else {
                DispatchQueue.main.async { completion(nil, false) }
                return
            }
            var output = ""
            for segment in segments {
                if let parts = segment as? [Any], let piece = parts.first as? String {
                    output += piece
                }
            }
            DispatchQueue.main.async {
                completion(output.isEmpty ? nil : output, false)
            }
        }.resume()
    }

    private func translateWithMyMemory(text: String, sourceLang: String, completion: @escaping (String?) -> Void) {
        let pairSource = (sourceLang == "auto" || sourceLang.isEmpty) ? "en" : sourceLang
        var components = URLComponents(string: "https://api.mymemory.translated.net/get")
        components?.queryItems = [
            URLQueryItem(name: "q", value: text),
            URLQueryItem(name: "langpair", value: "\(pairSource)|zh-CN")
        ]
        guard let url = components?.url else {
            completion(nil)
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 6.0
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        URLSession.shared.dataTask(with: request) { data, response, _ in
            let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard httpStatus == 200,
                  let data = data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let apiStatus: Int
            if let num = root["responseStatus"] as? NSNumber {
                apiStatus = num.intValue
            } else if let str = root["responseStatus"] as? String, let parsed = Int(str) {
                apiStatus = parsed
            } else {
                apiStatus = 200
            }
            guard apiStatus == 200,
                  let responseData = root["responseData"] as? [String: Any],
                  let translated = responseData["translatedText"] as? String else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let upper = translated.uppercased()
            if upper.contains("QUERY LENGTH LIMIT EXCEEDED")
                || upper.contains("MYMEMORY WARNING")
                || upper.contains("PLEASE SELECT TWO DISTINCT LANGUAGES")
                || upper.contains("INVALID LANGUAGE PAIR") {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let decoded = Self.decodeHTMLEntities(translated)
            DispatchQueue.main.async {
                completion(decoded.isEmpty ? nil : decoded)
            }
        }.resume()
    }

    static func decodeHTMLEntities(_ text: String) -> String {
        var result = text
        let replacements = [
            ("&apos;", "'"),
            ("&#39;", "'"),
            ("&#039;", "'"),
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
        // Decode remaining numeric entities (e.g. &#8217; or &#x2019;)
        if result.contains("&#"),
           let regex = try? NSRegularExpression(pattern: #"&#(?:x([0-9A-Fa-f]+)|(\d+));"#) {
            let ns = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
            for match in matches.reversed() {
                var codePoint: UInt32?
                if match.range(at: 1).location != NSNotFound {
                    codePoint = UInt32(ns.substring(with: match.range(at: 1)), radix: 16)
                } else if match.range(at: 2).location != NSNotFound {
                    codePoint = UInt32(ns.substring(with: match.range(at: 2)), radix: 10)
                }
                if let cp = codePoint, let scalar = UnicodeScalar(cp) {
                    result = (result as NSString).replacingCharacters(in: match.range, with: String(scalar))
                }
            }
        }
        return result
    }
}
