import UIKit
import AVFoundation
import CoreMedia
import CoreVideo
import CoreImage

final class MeasuredTextBlock {
    let textStorage: NSTextStorage
    let layoutManager: NSLayoutManager
    let textContainer: NSTextContainer
    let size: CGSize

    init(attributedString: NSAttributedString, maxWidth: CGFloat, maxLineCount: Int = 0) {
        self.textStorage = NSTextStorage(attributedString: attributedString)
        self.layoutManager = NSLayoutManager()
        self.textContainer = NSTextContainer(size: CGSize(width: maxWidth, height: .greatestFiniteMagnitude))
        self.textContainer.lineFragmentPadding = 0
        self.textContainer.maximumNumberOfLines = maxLineCount
        self.textContainer.lineBreakMode = maxLineCount > 0 ? .byTruncatingTail : .byWordWrapping

        self.layoutManager.addTextContainer(self.textContainer)
        self.textStorage.addLayoutManager(self.layoutManager)
        self.layoutManager.ensureLayout(for: self.textContainer)

        let usedRect = self.layoutManager.usedRect(for: self.textContainer)
        self.size = CGSize(width: ceil(usedRect.width), height: ceil(usedRect.height))
    }
}

struct LyricLayoutResult {
    let mainText: String
    let translation: String?
    let nextText: String?
    let canvasSize: CGSize
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let maxWidth: CGFloat
    let maxContentHeight: CGFloat
    let lineSpacing: CGFloat
    let mainMaxLineCount: Int
    let mainFont: UIFont
    let mainFontSize: CGFloat
    let transFont: UIFont
    let transFontSize: CGFloat
    let nextFont: UIFont
    let nextFontSize: CGFloat
    let mainBlock: MeasuredTextBlock
    let transBlock: MeasuredTextBlock?
    let nextBlock: MeasuredTextBlock?
    let mainHeight: CGFloat
    let transHeight: CGFloat
    let nextHeight: CGFloat
    let mainOriginY: CGFloat
    let transOriginY: CGFloat
    let nextOriginY: CGFloat
    let totalHeight: CGFloat
    let showNextLine: Bool
    let hasTranslation: Bool

    var mainLayoutManager: NSLayoutManager { mainBlock.layoutManager }
    var mainTextContainer: NSTextContainer { mainBlock.textContainer }
}

enum LyricSampleBufferFactory {
    static let canvasWidth = 680
    static let canvasHeight = 240

    static func makeSampleBuffer(text: String) -> CMSampleBuffer? {
        let line = LyricLine(startTime: 0, endTime: 5, text: text, translation: nil, words: nil)
        return makeSampleBuffer(
            currentLine: line,
            nextLine: nil,
            progress: 1.0,
            translation: nil,
            previousLine: nil,
            rawT: 1.0,
            isSequentialAdvance: true,
            background: nil
        )
    }

    static func makeAttributedText(
        _ text: String,
        fontSize: CGFloat,
        weight: UIFont.Weight,
        color: UIColor,
        maxLineCount: Int,
        lineSpacing: CGFloat = 2
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = maxLineCount > 0 ? .byTruncatingTail : .byWordWrapping
        paragraph.lineSpacing = lineSpacing
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: weight),
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ]
        return NSAttributedString(string: text, attributes: attributes)
    }

    static func makeBlock(
        _ text: String,
        fontSize: CGFloat,
        weight: UIFont.Weight,
        color: UIColor,
        maxWidth: CGFloat,
        maxLineCount: Int,
        lineSpacing: CGFloat = 2
    ) -> MeasuredTextBlock {
        let attributed = makeAttributedText(
            text,
            fontSize: fontSize,
            weight: weight,
            color: color,
            maxLineCount: maxLineCount,
            lineSpacing: lineSpacing
        )
        return MeasuredTextBlock(attributedString: attributed, maxWidth: maxWidth, maxLineCount: maxLineCount)
    }

    static func makeSampleBuffer(
        currentLine: LyricLine?,
        nextLine: LyricLine?,
        progress: Double,
        wordSweepCharPosition: Double? = nil,
        translation: String?,
        previousLine: LyricLine? = nil,
        rawT: CGFloat = 1.0,
        isSequentialAdvance: Bool = true,
        background: CGImage?,
        placeholderText: String? = nil
    ) -> CMSampleBuffer? {
        let width = canvasWidth
        let height = canvasHeight

        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let buffer = pixelBuffer else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue
            | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1.0, y: -1.0)

        UIGraphicsPushContext(context)
        defer { UIGraphicsPopContext() }

        let fullRect = CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height))
        if let background = background {
            UIImage(cgImage: background).draw(in: fullRect)
        } else {
            let fallbackColors = [
                UIColor(red: 0.09, green: 0.11, blue: 0.16, alpha: 1.0).cgColor,
                UIColor(red: 0.14, green: 0.10, blue: 0.22, alpha: 1.0).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: colorSpace, colors: fallbackColors, locations: [0.0, 1.0]) {
                context.drawLinearGradient(
                    gradient,
                    start: CGPoint(x: 0, y: 0),
                    end: CGPoint(x: CGFloat(width), y: CGFloat(height)),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            } else {
                UIColor(red: 0.12, green: 0.12, blue: 0.16, alpha: 1.0).setFill()
                UIRectFill(fullRect)
            }
        }

        let trimmedCurrent = currentLine?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let nextTextRaw = nextLine?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayText: String
        if !trimmedCurrent.isEmpty {
            displayText = trimmedCurrent
        } else if nextLine != nil || !nextTextRaw.isEmpty {
            displayText = "♪ 前奏"
        } else if let placeholder = placeholderText, !placeholder.isEmpty {
            displayText = placeholder
        } else {
            displayText = "MiniLyric · 等待歌词..."
        }

        let trimmedTranslation = translation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayTranslation: String? = trimmedTranslation.isEmpty ? nil : trimmedTranslation
        let displayNext: String? = nextTextRaw.isEmpty ? nil : nextTextRaw

        let canvasSize = CGSize(width: width, height: height)
        let layout = computeAdaptiveLayout(
            mainText: displayText,
            translation: displayTranslation,
            nextText: displayNext,
            canvasSize: canvasSize
        )

        let clampedProgress = min(max(progress, 0.0), 1.0)
        let clampedRawT = min(max(rawT, 0.0), 1.0)
        let eased = CGFloat(1.0 - pow(1.0 - Double(clampedRawT), 3.0))

        var outOffsetY: CGFloat = 0
        var outAlpha: CGFloat = 0
        var inOffsetY: CGFloat = 0
        var inScale: CGFloat = 1.0
        var inAlpha: CGFloat = 1.0
        var transOffsetY: CGFloat = 0
        var transAlpha: CGFloat = 1.0
        var nextOffsetY: CGFloat = 0
        var nextAlpha: CGFloat = 1.0

        if clampedRawT >= 1.0 {
            outOffsetY = 0
            outAlpha = 0
            inOffsetY = 0
            inScale = 1.0
            inAlpha = 1.0
            transOffsetY = 0
            transAlpha = 1.0
            nextOffsetY = 0
            nextAlpha = 1.0
        } else if isSequentialAdvance {
            outOffsetY = -eased * 42.0
            outAlpha = max(0.0, 1.0 - eased * 1.45)
            inOffsetY = (1.0 - eased) * 40.0
            inScale = 0.88 + 0.12 * eased
            inAlpha = 0.35 + 0.65 * eased
            transOffsetY = (1.0 - eased) * 26.0
            let transT = min(max((clampedRawT - 0.14) / 0.86, 0.0), 1.0)
            transAlpha = transT * transT * (3.0 - 2.0 * transT)
            nextOffsetY = (1.0 - eased) * 20.0
            nextAlpha = eased
        } else {
            outOffsetY = 0
            outAlpha = max(0.0, 1.0 - eased)
            inOffsetY = 0
            inScale = 1.0
            inAlpha = eased
            transOffsetY = 0
            transAlpha = eased
            nextOffsetY = 0
            nextAlpha = eased
        }

        // 1. Previous line gracefully exits using its own adaptive layout to avoid size jumps/overlaps
        if clampedRawT < 1.0, let previousLine = previousLine, outAlpha > 0.001 {
            let previousMainText = previousLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !previousMainText.isEmpty, let context = UIGraphicsGetCurrentContext() {
                let prevTrans = previousLine.translation?.trimmingCharacters(in: .whitespacesAndNewlines)
                let prevLayout = computeAdaptiveLayout(
                    mainText: previousMainText,
                    translation: (prevTrans?.isEmpty == false) ? prevTrans : nil,
                    nextText: nil,
                    canvasSize: canvasSize
                )
                context.saveGState()
                context.translateBy(x: 0, y: outOffsetY)
                context.setAlpha(outAlpha)
                prevLayout.mainBlock.layoutManager.drawGlyphs(
                    forGlyphRange: prevLayout.mainBlock.layoutManager.glyphRange(for: prevLayout.mainBlock.textContainer),
                    at: CGPoint(x: prevLayout.horizontalPadding, y: prevLayout.mainOriginY)
                )
                if let prevTransBlock = prevLayout.transBlock, prevLayout.hasTranslation {
                    prevTransBlock.layoutManager.drawGlyphs(
                        forGlyphRange: prevTransBlock.layoutManager.glyphRange(for: prevTransBlock.textContainer),
                        at: CGPoint(x: prevLayout.horizontalPadding, y: prevLayout.transOriginY)
                    )
                }
                context.restoreGState()
            }
        }

        // 2. New main lyric: wordByWord uses dim base + offscreen highlight; lineOnly uses Scheme A full white
        let hasWordTiming = !(currentLine?.words?.isEmpty ?? true)
        let mainOrigin = CGPoint(x: layout.horizontalPadding, y: layout.mainOriginY)
        let mainAnchor = CGPoint(x: layout.horizontalPadding, y: layout.mainOriginY + layout.mainHeight / 2.0)

        if let context = UIGraphicsGetCurrentContext() {
            context.saveGState()
            context.setAlpha(inAlpha)
            context.translateBy(x: mainAnchor.x, y: mainAnchor.y + inOffsetY)
            context.scaleBy(x: inScale, y: inScale)
            context.translateBy(x: -mainAnchor.x, y: -mainAnchor.y)

            if hasWordTiming {
                let dimBlock = makeBlock(
                    displayText,
                    fontSize: layout.mainFontSize,
                    weight: .bold,
                    color: UIColor.white.withAlphaComponent(0.36),
                    maxWidth: layout.maxWidth,
                    maxLineCount: layout.mainMaxLineCount,
                    lineSpacing: layout.lineSpacing
                )
                dimBlock.layoutManager.drawGlyphs(
                    forGlyphRange: dimBlock.layoutManager.glyphRange(for: dimBlock.textContainer),
                    at: mainOrigin
                )

                let totalChars = Double((displayText as NSString).length)
                let sweepPosition: Double
                if let provided = wordSweepCharPosition {
                    sweepPosition = provided
                } else {
                    sweepPosition = totalChars * clampedProgress
                }
                if sweepPosition > 0.0, let highlightImage = makeHighlightImage(layout: layout, sweepCharPosition: sweepPosition) {
                    highlightImage.draw(at: CGPoint(x: mainOrigin.x - 8.0, y: mainOrigin.y - 8.0))
                }
            } else {
                // Scheme A: ordinary line-only LRC lights up the whole line immediately
                let mainBlock = layout.mainBlock
                context.setShadow(offset: .zero, blur: 6, color: UIColor.white.withAlphaComponent(0.30).cgColor)
                mainBlock.layoutManager.drawGlyphs(
                    forGlyphRange: mainBlock.layoutManager.glyphRange(for: mainBlock.textContainer),
                    at: mainOrigin
                )
                context.setShadow(offset: .zero, blur: 0, color: nil)
            }

            context.restoreGState()
        }

        // 3. Translation: completely independent drawing
        if let transBlock = layout.transBlock, layout.hasTranslation {
            drawBlockIndependently(transBlock, at: CGPoint(x: layout.horizontalPadding, y: layout.transOriginY), alpha: transAlpha, offsetY: transOffsetY)
        }

        // 4. Next line preview: completely independent drawing
        if layout.showNextLine, let nextBlock = layout.nextBlock {
            drawBlockIndependently(nextBlock, at: CGPoint(x: layout.horizontalPadding, y: layout.nextOriginY), alpha: nextAlpha, offsetY: nextOffsetY)
        }

        var formatDesc: CMVideoFormatDescription?
        let descStatus = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescriptionOut: &formatDesc
        )
        guard descStatus == noErr, let formatDescription = formatDesc else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid
        )

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sb = sampleBuffer else { return nil }

        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0,
           let rawDict = CFArrayGetValueAtIndex(attachments, 0) {
            let dict = Unmanaged<CFMutableDictionary>.fromOpaque(rawDict).takeUnretainedValue()
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }

        return sb
    }

    private static func drawBlockIndependently(_ block: MeasuredTextBlock, at point: CGPoint, alpha: CGFloat, offsetY: CGFloat) {
        guard alpha > 0.001 else { return }
        guard let context = UIGraphicsGetCurrentContext() else { return }
        context.saveGState()
        context.translateBy(x: 0, y: offsetY)
        context.setAlpha(alpha)
        block.layoutManager.drawGlyphs(
            forGlyphRange: block.layoutManager.glyphRange(for: block.textContainer),
            at: point
        )
        context.restoreGState()
    }

    private static func makeHighlightImage(layout: LyricLayoutResult, sweepCharPosition: Double) -> UIImage? {
        let block = layout.mainBlock
        let padding: CGFloat = 8.0
        let imageSize = CGSize(width: block.size.width + padding * 2.0, height: block.size.height + padding * 2.0)
        guard imageSize.width > 1.0, imageSize.height > 1.0 else { return nil }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: imageSize, format: format)

        return renderer.image { rendererContext in
            let context = rendererContext.cgContext
            let layoutManager = block.layoutManager
            let container = block.textContainer
            layoutManager.ensureLayout(for: container)
            let totalGlyphs = layoutManager.numberOfGlyphs
            guard totalGlyphs > 0 else { return }
            let glyphRangeAll = layoutManager.glyphRange(for: container)
            let origin = CGPoint(x: padding, y: padding)
            let utf16Length = block.textStorage.length
            let sweepChars = min(max(sweepCharPosition, 0.0), Double(utf16Length))

            layoutManager.enumerateLineFragments(forGlyphRange: glyphRangeAll) { _, lineUsedRect, _, glyphRange, _ in
                guard glyphRange.length > 0 else { return }
                let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
                let lineStartChar = charRange.location
                let lineEndChar = charRange.location + charRange.length
                let lineRect = lineUsedRect.offsetBy(dx: origin.x, dy: origin.y)

                if sweepChars >= Double(lineEndChar) {
                    context.saveGState()
                    context.setShadow(offset: .zero, blur: 6, color: UIColor.white.withAlphaComponent(0.35).cgColor)
                    layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: origin)
                    context.restoreGState()
                } else if sweepChars > Double(lineStartChar), charRange.length > 0 {
                    let rawLocal = Int(floor(sweepChars)) - lineStartChar
                    let localChar = max(0, min(charRange.length - 1, rawLocal))
                    let charIndex = min(max(0, lineStartChar + localChar), max(0, utf16Length - 1))
                    let rawGlyph = layoutManager.glyphIndexForCharacter(at: charIndex)
                    let minGlyph = glyphRange.location
                    let maxGlyph = min(totalGlyphs - 1, glyphRange.location + glyphRange.length - 1)
                    guard minGlyph <= maxGlyph else { return }
                    let glyphAt = max(minGlyph, min(maxGlyph, rawGlyph))
                    let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphAt, length: 1), in: container)
                    let fractional = CGFloat(sweepChars - floor(sweepChars))
                    let sweepX: CGFloat
                    if glyphRect.width > 0.01 {
                        sweepX = origin.x + glyphRect.minX + glyphRect.width * fractional
                    } else if glyphRect.minX > 0.01 {
                        sweepX = origin.x + glyphRect.minX
                    } else {
                        // Trailing space or zero-width glyph at line end
                        sweepX = lineRect.maxX
                    }

                    context.saveGState()
                    context.clip(to: lineRect.insetBy(dx: -8, dy: -8))
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                    context.setShadow(offset: .zero, blur: 6, color: UIColor.white.withAlphaComponent(0.35).cgColor)
                    layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: origin)
                    context.setShadow(offset: .zero, blur: 0, color: nil)
                    context.setBlendMode(.destinationIn)

                    let feather: CGFloat = 20.0
                    let startPoint = CGPoint(x: sweepX - feather * 0.6, y: lineRect.minY)
                    let endPoint = CGPoint(x: sweepX + feather * 0.4, y: lineRect.minY)
                    let featherColors = [
                        UIColor.white.cgColor,
                        UIColor.white.withAlphaComponent(0.0).cgColor
                    ] as CFArray
                    if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: featherColors, locations: [0.0, 1.0]) {
                        context.drawLinearGradient(
                            gradient,
                            start: startPoint,
                            end: endPoint,
                            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                        )
                    }
                    context.endTransparencyLayer()
                    context.restoreGState()
                }
            }
        }
    }

    static func computeWordSweepCharPosition(words: [LyricWord], currentTime: TimeInterval) -> Double {
        var charOffset = 0.0
        var totalChars = 0.0
        for word in words {
            totalChars += Double(word.text.utf16.count)
        }
        for word in words {
            let chars = Double(word.text.utf16.count)
            if currentTime < word.startTime {
                return charOffset
            }
            if word.duration <= 0.001 {
                charOffset += chars
                continue
            }
            if currentTime < word.endTime {
                let duration = max(word.duration, 0.01)
                let fraction = min(max((currentTime - word.startTime) / duration, 0.0), 1.0)
                return charOffset + fraction * chars
            }
            charOffset += chars
        }
        return totalChars
    }

    static func computeAdaptiveLayout(
        mainText: String,
        translation: String?,
        nextText: String?,
        canvasSize: CGSize = CGSize(width: canvasWidth, height: canvasHeight)
    ) -> LyricLayoutResult {
        let horizontalPadding: CGFloat = 24
        let maxWidth = max(1, canvasSize.width - horizontalPadding * 2)

        let trimmedTrans = translation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasTranslation = !trimmedTrans.isEmpty
        let trimmedNext = nextText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var showNextLine = !trimmedNext.isEmpty

        func measureTotal(
            mainSize: CGFloat,
            transSize: CGFloat,
            nextSize: CGFloat,
            lineSpacing: CGFloat,
            gapMainToTrans: CGFloat,
            gapToNext: CGFloat,
            includeNext: Bool
        ) -> CGFloat {
            let mainH = makeBlock(mainText, fontSize: mainSize, weight: .bold, color: .white, maxWidth: maxWidth, maxLineCount: 0, lineSpacing: lineSpacing).size.height
            let transH = hasTranslation
                ? makeBlock(trimmedTrans, fontSize: transSize, weight: .medium, color: .white, maxWidth: maxWidth, maxLineCount: 0, lineSpacing: lineSpacing).size.height
                : 0
            let nextH = includeNext
                ? makeBlock(trimmedNext, fontSize: nextSize, weight: .semibold, color: .white, maxWidth: maxWidth, maxLineCount: 1, lineSpacing: lineSpacing).size.height
                : 0
            return mainH
                + (hasTranslation ? gapMainToTrans + transH : 0)
                + (includeNext ? gapToNext + nextH : 0)
        }

        var chosenSize: CGFloat = 48
        var chosenTransSize: CGFloat = 30
        var chosenLineSpacing: CGFloat = 2
        var verticalPadding: CGFloat = 16
        var gapMainToTrans: CGFloat = 8
        var gapToNext: CGFloat = 16
        var found = false

        // Pass 1: Fit main + translation + next line preview
        var candidate: CGFloat = 48
        while candidate >= 30 {
            let transSize = max(12, (candidate * 0.62).rounded())
            let nextSize = max(12, (candidate * 0.54).rounded())
            let gapT = max(6, (candidate * 0.18).rounded())
            let gapN = max(12, (candidate * 0.36).rounded())
            let maxH = max(1, canvasSize.height - verticalPadding * 2)
            if measureTotal(mainSize: candidate, transSize: transSize, nextSize: nextSize, lineSpacing: 2, gapMainToTrans: gapT, gapToNext: gapN, includeNext: showNextLine) <= maxH {
                chosenSize = candidate
                chosenTransSize = transSize
                chosenLineSpacing = 2
                gapMainToTrans = gapT
                gapToNext = gapN
                found = true
                break
            }
            candidate -= 2
        }

        // Pass 2: Hide next line preview, shrink down to 14pt main / 11pt translation with tighter spacing
        if !found {
            showNextLine = false
            candidate = 36
            while candidate >= 14 {
                let compact = candidate <= 18
                let vPad: CGFloat = compact ? 10 : 14
                let lSpace: CGFloat = compact ? 1 : 2
                let transSize = max(11, (candidate * 0.64).rounded())
                let gapT: CGFloat = compact ? 4 : max(6, (candidate * 0.18).rounded())
                let maxH = max(1, canvasSize.height - vPad * 2)
                if measureTotal(mainSize: candidate, transSize: transSize, nextSize: 12, lineSpacing: lSpace, gapMainToTrans: gapT, gapToNext: 0, includeNext: false) <= maxH {
                    chosenSize = candidate
                    chosenTransSize = transSize
                    chosenLineSpacing = lSpace
                    verticalPadding = vPad
                    gapMainToTrans = gapT
                    found = true
                    break
                }
                candidate -= 2
            }
        }

        var mainMaxLines = 0
        var transMaxLines = 0

        // Pass 3: Hard overflow guard for extreme marathon lines (guarantees translation never clips off-canvas)
        if !found {
            showNextLine = false
            chosenSize = 14
            chosenTransSize = 11
            chosenLineSpacing = 1
            verticalPadding = 8
            gapMainToTrans = 4
            let maxH = max(1, canvasSize.height - verticalPadding * 2)

            if hasTranslation {
                let singleMainLineH = max(16, makeBlock("Ag", fontSize: chosenSize, weight: .bold, color: .white, maxWidth: maxWidth, maxLineCount: 1, lineSpacing: chosenLineSpacing).size.height)
                let fullTransH = makeBlock(trimmedTrans, fontSize: chosenTransSize, weight: .medium, color: .white, maxWidth: maxWidth, maxLineCount: 0, lineSpacing: chosenLineSpacing).size.height
                let cappedTransBlock = makeBlock(trimmedTrans, fontSize: chosenTransSize, weight: .medium, color: .white, maxWidth: maxWidth, maxLineCount: 4, lineSpacing: chosenLineSpacing)
                let reservedTransH: CGFloat
                if fullTransH <= maxH * 0.45 {
                    reservedTransH = fullTransH
                    transMaxLines = 0
                } else {
                    reservedTransH = min(cappedTransBlock.size.height, maxH * 0.45)
                    transMaxLines = 4
                }
                let remainingForMain = max(singleMainLineH, maxH - gapMainToTrans - reservedTransH)
                mainMaxLines = max(2, Int(floor(remainingForMain / (singleMainLineH + chosenLineSpacing))))
            } else {
                let singleMainLineH = max(16, makeBlock("Ag", fontSize: chosenSize, weight: .bold, color: .white, maxWidth: maxWidth, maxLineCount: 1, lineSpacing: chosenLineSpacing).size.height)
                mainMaxLines = max(3, Int(floor(maxH / (singleMainLineH + chosenLineSpacing))))
            }
        }

        let maxContentHeight = max(1, canvasSize.height - verticalPadding * 2)
        let mainFontSize = chosenSize
        let transFontSize = chosenTransSize
        let nextFontSize = max(12, (mainFontSize * 0.54).rounded())
        let mainFont = UIFont.systemFont(ofSize: mainFontSize, weight: .bold)
        let transFont = UIFont.systemFont(ofSize: transFontSize, weight: .medium)
        let nextFont = UIFont.systemFont(ofSize: nextFontSize, weight: .semibold)

        let mainBlock = makeBlock(
            mainText,
            fontSize: mainFontSize,
            weight: .bold,
            color: .white,
            maxWidth: maxWidth,
            maxLineCount: mainMaxLines,
            lineSpacing: chosenLineSpacing
        )
        let transBlock: MeasuredTextBlock? = hasTranslation
            ? makeBlock(
                trimmedTrans,
                fontSize: transFontSize,
                weight: .medium,
                color: UIColor.white.withAlphaComponent(0.76),
                maxWidth: maxWidth,
                maxLineCount: transMaxLines,
                lineSpacing: chosenLineSpacing
            )
            : nil
        let nextBlock: MeasuredTextBlock? = showNextLine
            ? makeBlock(
                trimmedNext,
                fontSize: nextFontSize,
                weight: .semibold,
                color: UIColor.white.withAlphaComponent(0.28),
                maxWidth: maxWidth,
                maxLineCount: 1,
                lineSpacing: chosenLineSpacing
            )
            : nil

        let mainHeight = mainBlock.size.height
        let transHeight = transBlock?.size.height ?? 0
        let nextHeight = nextBlock?.size.height ?? 0

        let totalHeight = mainHeight
            + (hasTranslation ? gapMainToTrans + transHeight : 0)
            + (showNextLine ? gapToNext + nextHeight : 0)
        let idealStartY = floor((canvasSize.height - totalHeight) / 2.0)
        let mainOriginY = max(verticalPadding, idealStartY)
        let transOriginY = min(
            canvasSize.height - verticalPadding - transHeight,
            mainOriginY + mainHeight + gapMainToTrans
        )
        let nextBaseY = hasTranslation ? transOriginY + transHeight : mainOriginY + mainHeight
        let nextOriginY = nextBaseY + gapToNext

        return LyricLayoutResult(
            mainText: mainText,
            translation: hasTranslation ? trimmedTrans : nil,
            nextText: showNextLine ? trimmedNext : nil,
            canvasSize: canvasSize,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding,
            maxWidth: maxWidth,
            maxContentHeight: maxContentHeight,
            lineSpacing: chosenLineSpacing,
            mainMaxLineCount: mainMaxLines,
            mainFont: mainFont,
            mainFontSize: mainFontSize,
            transFont: transFont,
            transFontSize: transFontSize,
            nextFont: nextFont,
            nextFontSize: nextFontSize,
            mainBlock: mainBlock,
            transBlock: transBlock,
            nextBlock: nextBlock,
            mainHeight: mainHeight,
            transHeight: transHeight,
            nextHeight: nextHeight,
            mainOriginY: mainOriginY,
            transOriginY: transOriginY,
            nextOriginY: nextOriginY,
            totalHeight: totalHeight,
            showNextLine: showNextLine,
            hasTranslation: hasTranslation
        )
    }

    static func makeBackgroundImage(from artwork: UIImage?) -> CGImage? {
        guard let artwork = artwork, artwork.size.width > 0, artwork.size.height > 0 else { return nil }

        let baseSize = CGSize(width: 120, height: 120)
        let baseFormat = UIGraphicsImageRendererFormat()
        baseFormat.scale = 1.0
        baseFormat.opaque = true
        let baseRenderer = UIGraphicsImageRenderer(size: baseSize, format: baseFormat)
        let baseImage = baseRenderer.image { _ in
            let scale = max(baseSize.width / artwork.size.width, baseSize.height / artwork.size.height)
            let drawSize = CGSize(width: artwork.size.width * scale, height: artwork.size.height * scale)
            let drawOrigin = CGPoint(x: (baseSize.width - drawSize.width) / 2.0, y: (baseSize.height - drawSize.height) / 2.0)
            artwork.draw(in: CGRect(origin: drawOrigin, size: drawSize))
        }

        guard let inputImage = CIImage(image: baseImage) else { return nil }
        let blurred = inputImage
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 22.0])
            .cropped(to: inputImage.extent)
        let ciContext = CIContext(options: nil)
        guard let blurredCG = ciContext.createCGImage(blurred, from: inputImage.extent) else { return nil }

        let canvasSize = CGSize(width: canvasWidth, height: canvasHeight)
        let outFormat = UIGraphicsImageRendererFormat()
        outFormat.scale = 1.0
        outFormat.opaque = true
        let outRenderer = UIGraphicsImageRenderer(size: canvasSize, format: outFormat)
        let outImage = outRenderer.image { rendererContext in
            let cg = rendererContext.cgContext
            let coverScale = max(canvasSize.width / CGFloat(blurredCG.width), canvasSize.height / CGFloat(blurredCG.height))
            let drawSize = CGSize(width: CGFloat(blurredCG.width) * coverScale, height: CGFloat(blurredCG.height) * coverScale)
            let drawOrigin = CGPoint(x: (canvasSize.width - drawSize.width) / 2.0, y: (canvasSize.height - drawSize.height) / 2.0)
            cg.interpolationQuality = .high
            cg.draw(blurredCG, in: CGRect(origin: drawOrigin, size: drawSize))

            let maskColors = [
                UIColor(red: 18.0 / 255.0, green: 20.0 / 255.0, blue: 24.0 / 255.0, alpha: 0.58).cgColor,
                UIColor(red: 10.0 / 255.0, green: 12.0 / 255.0, blue: 16.0 / 255.0, alpha: 0.78).cgColor
            ] as CFArray
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: maskColors, locations: [0.0, 1.0]) {
                cg.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: 0, y: canvasSize.height),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            }
        }
        return outImage.cgImage
    }
}
