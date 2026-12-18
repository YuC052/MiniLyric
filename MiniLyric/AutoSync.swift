import Foundation

struct RecordingNames {
    var titles: [String]
    var artists: [String]
    var albums: [String]
    let duration: Double

    mutating func add(_ row: [String: Any], storeID: String) {
        guard (row["trackId"] as? NSNumber)?.stringValue == storeID,
              let ms = row["trackTimeMillis"] as? NSNumber,
              duration <= 0 || abs(ms.doubleValue / 1000 - duration) < 1.5 else { return }
        if let t = row["trackName"] as? String, !t.isEmpty, !titles.contains(t) { titles.append(t) }
        if let a = row["artistName"] as? String, !a.isEmpty, !artists.contains(a) { artists.append(a) }
        if let a = row["collectionName"] as? String, !a.isEmpty, !albums.contains(a) { albums.append(a) }
    }

    func rank(title: String, aliases: [String], artist: String, album: String, seconds: Double) -> Double {
        let norm = TrackQueryNormalizer.normalizedForCompare
        let ts = Set(titles.map(norm)).subtracting([""])
        let exact = ts.contains(norm(title))
        let alias = !ts.isDisjoint(with: aliases.map(norm))
        let sameAlbum = !norm(album).isEmpty && albums.map(norm).contains(norm(album))
        let sameArtist = !norm(artist).isEmpty && artists.map(norm).contains(norm(artist))
        let diff = duration > 0 && seconds > 0 ? abs(duration - seconds) : 999
        let wanted = titles.first { norm($0) == norm(title) } ?? titles[0]
        let performer = artists.first { norm($0) == norm(artist) } ?? artists[0]
        let base = TrackQueryNormalizer.score(title: title, artist: artist, duration: seconds,
            wantedTitle: wanted, wantedArtist: performer, wantedDuration: duration)
        // Alternate titles can bridge scripts, but never override explicit version conflicts.
        let version = TrackQueryNormalizer.versionCompatible(title, titles[0])
        guard version else { return -5 }
        if sameAlbum && diff < 0.65 && (sameArtist || exact || alias) && (exact || alias || diff < 0.10) {
            return 8 + (sameArtist ? 1 : 0) + (exact ? 1 : 0) - diff
        }
        if alias && sameArtist && diff < 1.5 { return 6 - diff * 0.4 }
        return base + (sameAlbum ? 0.8 : 0) + (diff < 0.4 ? 0.6 : 0)
    }
}

enum AutoSync {
    struct Anchor {
        let key: String
        let start: Double
        let end: Double?
        init(_ line: LyricLine) {
            key = TrackQueryNormalizer.normalizedForCompare(line.text)
            start = line.words?.first?.startTime ?? line.startTime
            end = line.words?.last?.endTime
        }
    }

    static func quality(_ lines: [LyricLine]) -> Double {
        let content = lines.filter { !LyricLanguageDetector.isMetadataLine($0.text) }
        var valid = 0
        for line in content {
            guard let w = line.words, w.count > 1, w.last!.endTime > w[0].startTime,
                  abs(w[0].startTime - line.startTime) < 1.5,
                  !zip(w, w.dropFirst()).contains(where: { $0.0.startTime > $0.1.startTime }) else { continue }
            valid += 1
        }
        return Double(valid) / Double(max(content.count, 1))
    }

    static func compatible(_ a: [LyricLine], _ b: [LyricLine]) -> Bool {
        let x = LyricLanguageDetector.detectSourceLanguage(lines: a)
        let y = LyricLanguageDetector.detectSourceLanguage(lines: b)
        return x == y || x == "auto" || y == "auto"
    }

    static func calibrate(_ base: LyricFetchResult, peers: [[LyricLine]]) -> LyricFetchResult {
        guard !peers.isEmpty else { return base }
        let anchors = base.lines.map(Anchor.init)
        var votes = Array(repeating: [Double](), count: anchors.count)
        for peer in peers where compatible(base.lines, peer) {
            let index = Dictionary(grouping: peer.map(Anchor.init), by: { $0.key })
            var matched = [(Int, Double)]()
            var unique = Set<String>()
            for (i, a) in anchors.enumerated() where a.key.count >= 3 {
                guard let end = a.end, let options = index[a.key] else { continue }
                let nearby = options.filter { abs($0.start - a.start) < 0.55 }
                guard nearby.count == 1, let other = nearby.first, let stop = other.end,
                      abs(stop - end) <= 0.16 else { continue }
                matched.append((i, other.start - a.start))
                unique.insert(a.key)
            }
            guard unique.count >= 3 else { continue }
            for (i, delta) in matched { votes[i].append(delta) }
        }

        var lines = base.lines
        var count = 0
        for i in lines.indices {
            let v = votes[i].sorted()
            guard let lo = v.first, let hi = v.last, hi - lo <= 0.10,
                  let w = lines[i].words, w.count > 1, let last = w.last else { continue }
            let start = w[0].startTime
            let span = min(2.0, last.startTime - start)
            guard span > 0.4 else { continue }
            // With only two sources move partway, and only if the chosen onset is early.
            let delta = (lo + hi) / 2
            guard abs(delta) >= 0.08, v.count > 1 || delta > 0 else { continue }
            let limit = min(0.25, span * 0.22)
            let shift = min(limit, max(-limit, delta * (v.count == 1 ? 0.5 : 1)))
            let old = lines[i]
            let newStart = min(old.startTime, start + shift)
            guard newStart >= 0, i == 0 || newStart >= lines[i-1].endTime - 0.05 else { continue }
            func adjusted(_ t: Double) -> Double {
                t + shift * max(0, 1 - (t - start) / span)
            }
            guard !zip(w, w.dropFirst()).contains(where: { $0.0.startTime > $0.1.startTime }) else { continue }
            let words = w.map { word -> LyricWord in
                let t = adjusted(word.startTime)
                return LyricWord(text: word.text, startTime: t, duration: max(0, adjusted(word.endTime) - t))
            }
            lines[i] = LyricLine(startTime: newStart, endTime: old.endTime, text: old.text,
                                 translation: old.translation, words: words)
            count += 1
        }
        guard count > 0 else { return base }
        return LyricFetchResult(lines: lines, source: base.source + " · 自动校准 \(count) 句",
            isWordByWord: base.isWordByWord, hasTranslation: base.hasTranslation, translationSource: base.translationSource)
    }
}
