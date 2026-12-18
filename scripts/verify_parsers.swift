import Foundation

@main
enum VerifyParsers {
    static func expect(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    static func main() {
        // 1. TTML inter-span spacing + x-bg / x-roman non-leakage + multi-lang translation priority
        let sampleTTML = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <body><div>
            <p begin="00:01.000" end="00:05.000">
              <span begin="00:01.000" end="00:01.500">And</span> <span begin="00:01.500" end="00:02.000">you&apos;ve</span> <span begin="00:02.000" end="00:02.500">still</span> <span begin="00:02.500" end="00:03.000">got</span> <span begin="00:03.000" end="00:03.500">it</span>
              <span ttm:role="x-bg"><span begin="00:03.500" end="00:04.000">(ooh)</span></span>
              <span ttm:role="x-roman">and youve still got it</span>
              <span ttm:role="x-translation" xml:lang="ja">まだ持っている</span>
              <span ttm:role="x-translation" xml:lang="zh-Hans">而你至今仍把它留在抽屉里</span>
            </p>
            <p begin="00:06.000" end="00:09.000"><span begin="00:06.000" end="00:06.500">Hel</span><span begin="00:06.500" end="00:07.000">lo</span> <span begin="00:07.000" end="00:08.000">world</span>!</p>
          </div></body>
        </tt>
        """
        let ttmlLines = AMLLTTMLProvider.parseTTML(sampleTTML)
        expect(ttmlLines.count == 2, "TTML should parse 2 lines, got \(ttmlLines.count)")
        expect(ttmlLines[0].text == "And you've still got it", "TTML line 0 text mismatch: '\(ttmlLines[0].text)'")
        expect(ttmlLines[0].words?.map { $0.text }.joined() == ttmlLines[0].text, "TTML line 0 words/text invariant broken")
        expect(ttmlLines[0].translation == "而你至今仍把它留在抽屉里", "TTML line 0 translation mismatch: '\(ttmlLines[0].translation ?? "nil")'")
        expect(ttmlLines[1].text == "Hello world!", "TTML syllable join + punctuation mismatch: '\(ttmlLines[1].text)'")
        expect(ttmlLines[1].words?.map { $0.text }.joined() == ttmlLines[1].text, "TTML line 1 words/text invariant broken")

        // 2. YRC literal parentheses preservation + spacing invariant
        let sampleYRC = "[1000,3000](1000,500,0)Hello (1500,500,0)(yeah) (2000,1000,0)world"
        let yrcLines = YRCParser.parse(sampleYRC)
        expect(yrcLines.count == 1, "YRC should parse 1 line")
        expect(yrcLines[0].text == "Hello (yeah) world", "YRC literal parens mismatch: '\(yrcLines[0].text)'")
        expect(yrcLines[0].words?.map { $0.text }.joined() == yrcLines[0].text, "YRC words/text invariant broken")

        // 3. KRC nested [[String]] translation + index alignment across empty/credit lines
        let langPayload = #"{"content":[{"type":1,"lyricContent":[[""],["第一句翻译"],[""],["第二句翻译"]]}]}"#
        let langB64 = Data(langPayload.utf8).base64EncodedString()
        let sampleKRC = """
        [language:\(langB64)]
        [0,2000]<0,500,0>Artist - Title
        [5000,3000]<0,500,0>First <500,500,0>line
        [9000,1000]<0,500,0>
        [10000,3000]<0,500,0>Second <500,500,0>line
        """
        let krcLines = KugouLyricProvider.parseKRC(sampleKRC)
        expect(krcLines.count == 2, "KRC should skip credit & empty lines, got \(krcLines.count)")
        expect(krcLines[0].text == "First line" && krcLines[0].translation == "第一句翻译", "KRC line 0 mismatch: '\(krcLines[0].text)' / '\(krcLines[0].translation ?? "nil")'")
        expect(krcLines[1].text == "Second line" && krcLines[1].translation == "第二句翻译", "KRC line 1 mismatch: '\(krcLines[1].text)' / '\(krcLines[1].translation ?? "nil")'")

        // 4. TrackQueryNormalizer: (feat. Broiler) [Broiler Remix] & studio vs live penalty
        let cleanShots = TrackQueryNormalizer.cleanTitle("Shots (feat. Broiler) [Broiler Remix]")
        expect(cleanShots == "Shots [Broiler Remix]", "cleanTitle mismatch: '\(cleanShots)'")
        let baseShots = TrackQueryNormalizer.baseTitle("Shots (feat. Broiler) [Broiler Remix]")
        expect(baseShots == "Shots", "baseTitle mismatch: '\(baseShots)'")
        let studioScore = TrackQueryNormalizer.score(title: "Thunder", artist: "Imagine Dragons", duration: 187, wantedTitle: "Thunder", wantedArtist: "Imagine Dragons", wantedDuration: 187)
        let liveScore = TrackQueryNormalizer.score(title: "Thunder (Live in Vegas)", artist: "Imagine Dragons", duration: 215, wantedTitle: "Thunder", wantedArtist: "Imagine Dragons", wantedDuration: 187)
        expect(studioScore > liveScore + 1.5, "Studio score (\(studioScore)) should beat Live score (\(liveScore))")

        // 5. LRCUtility: bilingual merge + multi-clause long-line translation joining
        let bilingualLRC = """
        [00:10.00]I'm beginning to feel like a Rap God, Rap God, all my people from the front to the back nod
        [00:10.00]我开始觉得自己像说唱之神，所有人都从前排到后排跟着点头
        [00:15.00]Now who thinks their arms are long enough to slap box
        """
        let parsedBilingual = LRCUtility.parseLRC(bilingualLRC)
        expect(parsedBilingual.count == 2, "Bilingual LRC should merge same-timestamp lines, got \(parsedBilingual.count)")
        expect(parsedBilingual[0].translation == "我开始觉得自己像说唱之神，所有人都从前排到后排跟着点头", "Bilingual translation mismatch")

        // Multi-clause translation attachment
        var longLines = [
            LyricLine(startTime: 10.0, endTime: 16.0, text: "Very long English sentence part one and part two", translation: nil, words: nil),
            LyricLine(startTime: 16.0, endTime: 20.0, text: "Next short line", translation: nil, words: nil)
        ]
        let splitTrans = """
        [00:10.00]很长的英文句子前半段
        [00:12.80]以及后半段
        [00:16.00]下一句短歌词
        """
        LRCUtility.attachTranslations(to: &longLines, from: splitTrans)
        expect(longLines[0].translation == "很长的英文句子前半段 以及后半段", "Multi-clause join mismatch: '\(longLines[0].translation ?? "nil")'")
        expect(longLines[1].translation == "下一句短歌词", "Next line trans mismatch: '\(longLines[1].translation ?? "nil")'")

        // 6. LyricLanguageDetector metadata exclusion & entity decoding
        expect(LyricLanguageDetector.isMetadataLine("作词 : Taylor Swift"), "Metadata credit should be detected")
        expect(!LyricLanguageDetector.isChinese(lines: [
            LyricLine(startTime: 0, endTime: 2, text: "作词 : Taylor Swift", translation: nil, words: nil),
            LyricLine(startTime: 2, endTime: 4, text: "作曲 : Taylor Swift", translation: nil, words: nil),
            LyricLine(startTime: 4, endTime: 8, text: "And you've still got it in your drawer even now", translation: nil, words: nil)
        ]), "English song with Chinese credits must NOT be classified as Chinese")
        expect(LyricTranslator.decodeHTMLEntities("you&#39;ve &amp; &#x2019;ok&#8217;") == "you've & ’ok’", "HTML entity decoding failed")

        var catalog = RecordingNames(titles: ["Morning"], artists: ["歌手"], albums: ["Sky"], duration: 230)
        let row: [String: Any] = ["trackId": 42, "trackTimeMillis": 229990, "trackName": "아침", "artistName": "Singer"]
        catalog.add(row, storeID: "41")
        expect(catalog.titles.count == 1, "Reject unrelated Apple ID")
        catalog.add(row, storeID: "42")
        let original = catalog.rank(title: "아침", aliases: [], artist: "Singer", album: "Sky", seconds: 229.99)
        let alternate = catalog.rank(title: "Morning", aliases: [], artist: "Singer", album: "Other", seconds: 232)
        expect(original > alternate && original > 7, "Localized album recording")
        expect(catalog.rank(title: "Morning (Live)", aliases: [], artist: "Singer", album: "Sky", seconds: 230) < 0, "Reject live")
        func fixture(_ offset: Double, endDelta: Double = 0) -> [LyricLine] {
            ["一起走", "看星空", "等日出", "向前走"].enumerated().map { i, text in
                let t = Double(i * 4 + 10)
                let first = LyricWord(text: String(text.prefix(2)), startTime: t + offset, duration: 1 - offset)
                let last = LyricWord(text: String(text.suffix(1)), startTime: t + 1, duration: 1 + endDelta)
                return LyricLine(startTime: t + offset, endTime: t + 2 + endDelta, text: text, translation: nil, words: [first, last])
            }
        }
        let baseline = LyricFetchResult(lines: fixture(0), source: "Sample", isWordByWord: true, hasTranslation: false)
        let aligned = AutoSync.calibrate(baseline, peers: [fixture(0.14), fixture(0.16)])
        expect(abs(aligned.lines[0].words![0].startTime - 10.15) < 0.001, "Onset consensus")
        expect(aligned.lines[0].words!.last == baseline.lines[0].words!.last, "Stable ending")
        expect(AutoSync.calibrate(baseline, peers: [fixture(0.2, endDelta: 0.4)]).lines == baseline.lines, "Different recording")
        expect(AutoSync.calibrate(baseline, peers: [fixture(-0.2), fixture(0.2)]).lines == baseline.lines, "Conflicting clocks")
        expect(AutoSync.calibrate(baseline, peers: []).lines == baseline.lines, "Single source")
        expect(abs(AutoSync.calibrate(baseline, peers: [fixture(0.16)]).lines[0].words![0].startTime - 10.08) < 0.001, "Conservative two-source shift")
        let timing = LyricLine(startTime: 30.26, endTime: 32.06, text: "测试", translation: nil,
            words: [LyricWord(text: "测", startTime: 30.26, duration: 1.16),
                    LyricWord(text: "试", startTime: 31.42, duration: 0.64)])
        expect(timing.sweepTime(30.35, delayMS: 150) < 30.26, "Onset gate")
        expect(timing.sweepTime(31.42, delayMS: 150) == 31.42, "Last word unchanged")
        expect(timing.sweepTime(30.35, delayMS: 0) == 30.35, "No default shift")
        expect(TrackQueryNormalizer.normalizedForCompare("王傑") == TrackQueryNormalizer.normalizedForCompare("王杰"), "Traditional artist")
        for (text, lang) in [("ひらがなのテスト", "ja"), ("오늘도 함께 걸어요", "ko"), ("Walking together", "en")] {
            let sample = LyricLine(startTime: 0, endTime: 2, text: text, translation: nil, words: nil)
            expect(LyricLanguageDetector.detectSourceLanguage(lines: [sample]) == lang, "Language " + lang)
        }
        expect(LyricLanguageDetector.isChinese("今天一起去散步"), "Chinese detection")
        expect(TrackQueryNormalizer.score(title: "Song (JPN Ver.)", artist: "Artist", duration: 230,
            wantedTitle: "Song (Korean Ver.)", wantedArtist: "Artist", wantedDuration: 230) < TrackQueryNormalizer.minimumAcceptableScore, "Language mismatch")
        print("ALL_PARSER_TESTS_PASSED")
    }
}
