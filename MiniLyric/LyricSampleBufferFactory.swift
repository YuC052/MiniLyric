import UIKit
import AVFoundation
import CoreMedia
import CoreVideo
import CoreImage

struct LyricLayoutResult {
    let mainText: String
    let translation: String?
    let nextText: String?
    let canvasSize: CGSize
    let horizontalPadding: CGFloat
    let verticalPadding: CGFloat
    let maxWidth: CGFloat
    let maxContentHeight: CGFloat
    let mainFont: UIFont
    let mainFontSize: CGFloat
    let transFont: UIFont
    let transFontSize: CGFloat
    let nextFont: UIFont
    let nextFontSize: CGFloat
    let mainLayoutManager: NSLayoutManager
    let mainTextContainer: NSTextContainer
    let mainHeight: CGFloat
    let transHeight: CGFloat
    let nextHeight: CGFloat
    let mainOriginY: CGFloat
    let transOriginY: CGFloat
    let nextOriginY: CGFloat
    let totalHeight: CGFloat
    let showNextLine: Bool
    let hasTranslation: Bool
}

enum LyricSampleBufferFactory {
    static let canvasWidth = 680
    static let canvasHeight = 240

    static func makeSampleBuffer(text: String) -> CMSampleBuffer? {
        let line = LyricLine(startTime: 0, endTime: 5, text: text, translation: nil, words: nil)
        return makeSampleBuffer(currentLine: line, nextLine: nil, progress: 1.0, translation: nil, transition: 1.0, background: nil)
    }

    static func makeSampleBuffer(
        currentLine: LyricLine?,
        nextLine: LyricLine?,
        progress: Double,
        translation: String?,
        transition: CGFloat,
        background: CGImage?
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
        } else {
            displayText = "MiniLyric 渲染正常 · 等待歌词..."
        }

        let trimmedTranslation = translation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayTranslation: String? = trimmedTranslation.isEmpty ? nil : trimmedTranslation
        let displayNext: String? = nextTextRaw.isEmpty ? nil : nextTextRaw

        let layout = computeAdaptiveLayout(
            mainText: displayText,
            translation: displayTranslation,
            nextText: displayNext,
            canvasSize: CGSize(width: width, height: height)
        )

        let clampedProgress = min(max(progress, 0.0), 1.0)
        let clampedTransition = min(max(transition, 0.0), 1.0)

        context.saveGState()
        context.translateBy(x: 0, y: (1.0 - clampedTransition) * 14.0)
        context.setAlpha(0.2 + 0.8 * clampedTransition)

        let origin = CGPoint(x: layout.horizontalPadding, y: layout.mainOriginY)
        let brightLM = layout.mainLayoutManager
        brightLM.ensureLayout(for: layout.mainTextContainer)
        let fullGlyphRange = brightLM.glyphRange(for: layout.mainTextContainer)

        let dimLayout = makeTextLayout(
            text: displayText,
            fontSize: layout.mainFontSize,
            weight: .bold,
            color: UIColor.white.withAlphaComponent(0.35),
            maxWidth: layout.maxWidth,
            maxLines: 0
        )
        let dimLM = dimLayout.layoutManager
        let dimContainer = dimLayout.container
        dimLM.ensureLayout(for: dimContainer)
        if fullGlyphRange.length > 0 {
            dimLM.drawGlyphs(forGlyphRange: dimLM.glyphRange(for: dimContainer), at: origin)
        }

        let utf16Length = (displayText as NSString).length
        let sweepChars = Double(utf16Length) * clampedProgress

        if fullGlyphRange.length > 0 {
            brightLM.enumerateLineFragments(forGlyphRange: fullGlyphRange) { _, lineUsedRect, _, glyphRange, _ in
                let charRange = brightLM.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
                let lineStartChar = charRange.location
                let lineEndChar = charRange.location + charRange.length
                let lineRect = lineUsedRect.offsetBy(dx: origin.x, dy: origin.y)

                if sweepChars >= Double(lineEndChar) {
                    context.saveGState()
                    context.setShadow(offset: .zero, blur: 6, color: UIColor.white.withAlphaComponent(0.35).cgColor)
                    brightLM.drawGlyphs(forGlyphRange: glyphRange, at: origin)
                    context.restoreGState()
                } else if sweepChars > Double(lineStartChar) && charRange.length > 0 {
                    let rawLocal = Int(floor(sweepChars)) - lineStartChar
                    let localChar = max(0, min(charRange.length - 1, rawLocal))
                    let glyphAt = dimLM.glyphIndexForCharacter(at: lineStartChar + localChar)
                    let glyphRect = dimLM.boundingRect(forGlyphRange: NSRange(location: glyphAt, length: 1), in: dimContainer)
                    let fractional = CGFloat(sweepChars - floor(sweepChars))
                    let sweepX = origin.x + glyphRect.minX + glyphRect.width * fractional

                    context.saveGState()
                    context.clip(to: lineRect.insetBy(dx: -8, dy: -8))
                    context.beginTransparencyLayer(auxiliaryInfo: nil)
                    context.setShadow(offset: .zero, blur: 6, color: UIColor.white.withAlphaComponent(0.35).cgColor)
                    brightLM.drawGlyphs(forGlyphRange: glyphRange, at: origin)
                    context.setShadow(offset: .zero, blur: 0, color: nil)
                    context.setBlendMode(.destinationIn)

                    let feather: CGFloat = 22
                    let startPoint = CGPoint(x: sweepX - feather * 0.6, y: lineRect.minY)
                    let endPoint = CGPoint(x: sweepX + feather * 0.4, y: lineRect.minY)
                    let featherColors = [
                        UIColor.white.cgColor,
                        UIColor.white.withAlphaComponent(0.0).cgColor
                    ] as CFArray
                    if let gradient = CGGradient(colorsSpace: colorSpace, colors: featherColors, locations: [0.0, 1.0]) {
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

        if let translationText = displayTranslation {
            let transParagraph = NSMutableParagraphStyle()
            transParagraph.alignment = .left
            transParagraph.lineBreakMode = .byWordWrapping
            transParagraph.lineSpacing = 2
            let transAttributes: [NSAttributedString.Key: Any] = [
                .font: layout.transFont,
                .foregroundColor: UIColor.white.withAlphaComponent(0.72),
                .paragraphStyle: transParagraph
            ]
            let transRect = CGRect(
                x: layout.horizontalPadding,
                y: layout.transOriginY,
                width: layout.maxWidth,
                height: layout.transHeight + 2
            )
            NSAttributedString(string: translationText, attributes: transAttributes).draw(
                with: transRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            )
        }

        if layout.showNextLine, let nextText = displayNext {
            let nextParagraph = NSMutableParagraphStyle()
            nextParagraph.alignment = .left
            nextParagraph.lineBreakMode = .byTruncatingTail
            let nextAttributes: [NSAttributedString.Key: Any] = [
                .font: layout.nextFont,
                .foregroundColor: UIColor.white.withAlphaComponent(0.24),
                .paragraphStyle: nextParagraph
            ]
            let nextRect = CGRect(
                x: layout.horizontalPadding,
                y: layout.nextOriginY,
                width: layout.maxWidth,
                height: layout.nextHeight + 2
            )
            (nextText as NSString).draw(in: nextRect, withAttributes: nextAttributes)
        }

        context.restoreGState()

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

    static func makeTextLayout(
        text: String,
        fontSize: CGFloat,
        weight: UIFont.Weight,
        color: UIColor,
        maxWidth: CGFloat,
        maxLines: Int
    ) -> (storage: NSTextStorage, layoutManager: NSLayoutManager, container: NSTextContainer, height: CGFloat) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = maxLines == 1 ? .byTruncatingTail : .byWordWrapping
        paragraph.lineSpacing = 2
        let attributes: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: fontSize, weight: weight),
            .foregroundColor: color,
            .paragraphStyle: paragraph
        ]
        let storage = NSTextStorage(attributedString: NSAttributedString(string: text, attributes: attributes))
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: maxWidth, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        if maxLines > 0 {
            container.maximumNumberOfLines = maxLines
            container.lineBreakMode = .byTruncatingTail
        } else {
            container.maximumNumberOfLines = 0
            container.lineBreakMode = .byWordWrapping
        }
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        layoutManager.ensureLayout(for: container)
        let usedRect = layoutManager.usedRect(for: container)
        return (storage, layoutManager, container, ceil(usedRect.height))
    }

    static func computeAdaptiveLayout(
        mainText: String,
        translation: String?,
        nextText: String?,
        canvasSize: CGSize = CGSize(width: canvasWidth, height: canvasHeight)
    ) -> LyricLayoutResult {
        let horizontalPadding: CGFloat = 26
        let verticalPadding: CGFloat = 16
        let maxWidth = max(1, canvasSize.width - horizontalPadding * 2)
        let maxContentHeight = max(1, canvasSize.height - verticalPadding * 2)

        let trimmedTrans = translation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasTranslation = !trimmedTrans.isEmpty
        let trimmedNext = nextText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var showNextLine = !trimmedNext.isEmpty

        func mainHeightForSize(_ size: CGFloat) -> CGFloat {
            return makeTextLayout(text: mainText, fontSize: size, weight: .bold, color: .white, maxWidth: maxWidth, maxLines: 0).height
        }
        func transHeightForMainSize(_ size: CGFloat) -> CGFloat {
            guard hasTranslation else { return 0 }
            let transSize = max(12, (size * 0.62).rounded())
            return makeTextLayout(text: trimmedTrans, fontSize: transSize, weight: .medium, color: .white, maxWidth: maxWidth, maxLines: 0).height
        }
        func nextHeightForMainSize(_ size: CGFloat) -> CGFloat {
            guard showNextLine else { return 0 }
            let nextSize = max(12, (size * 0.54).rounded())
            return makeTextLayout(text: trimmedNext, fontSize: nextSize, weight: .semibold, color: .white, maxWidth: maxWidth, maxLines: 1).height
        }
        func totalHeightForMainSize(_ size: CGFloat) -> CGFloat {
            let mainHeight = mainHeightForSize(size)
            let transHeight = transHeightForMainSize(size)
            let nextHeight = nextHeightForMainSize(size)
            let gapMainToTrans = max(6, (size * 0.18).rounded())
            let gapToNext = max(12, (size * 0.36).rounded())
            return mainHeight
                + (hasTranslation ? gapMainToTrans + transHeight : 0)
                + (showNextLine ? gapToNext + nextHeight : 0)
        }

        var chosenSize: CGFloat = 48
        var found = false
        var candidate: CGFloat = 48
        while candidate >= 32 {
            if totalHeightForMainSize(candidate) <= maxContentHeight {
                chosenSize = candidate
                found = true
                break
            }
            candidate -= 2
        }

        if !found {
            showNextLine = false
            candidate = 36
            while candidate >= 18 {
                if totalHeightForMainSize(candidate) <= maxContentHeight {
                    chosenSize = candidate
                    found = true
                    break
                }
                candidate -= 2
            }
            if !found {
                chosenSize = 18
            }
        }

        let mainFontSize = chosenSize
        let transFontSize = max(12, (mainFontSize * 0.62).rounded())
        let nextFontSize = max(12, (mainFontSize * 0.54).rounded())
        let mainFont = UIFont.systemFont(ofSize: mainFontSize, weight: .bold)
        let transFont = UIFont.systemFont(ofSize: transFontSize, weight: .medium)
        let nextFont = UIFont.systemFont(ofSize: nextFontSize, weight: .semibold)
        let gapMainToTrans = max(6, (mainFontSize * 0.18).rounded())
        let gapToNext = max(12, (mainFontSize * 0.36).rounded())

        let mainLayout = makeTextLayout(text: mainText, fontSize: mainFontSize, weight: .bold, color: .white, maxWidth: maxWidth, maxLines: 0)
        let mainHeight = mainLayout.height
        let transHeight = hasTranslation
            ? makeTextLayout(text: trimmedTrans, fontSize: transFontSize, weight: .medium, color: .white, maxWidth: maxWidth, maxLines: 0).height
            : 0
        let nextHeight = showNextLine
            ? makeTextLayout(text: trimmedNext, fontSize: nextFontSize, weight: .semibold, color: .white, maxWidth: maxWidth, maxLines: 1).height
            : 0

        let totalHeight = mainHeight
            + (hasTranslation ? gapMainToTrans + transHeight : 0)
            + (showNextLine ? gapToNext + nextHeight : 0)
        let idealStartY = floor((canvasSize.height - totalHeight) / 2.0)
        let mainOriginY = max(verticalPadding, idealStartY)
        let transOriginY = mainOriginY + mainHeight + gapMainToTrans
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
            mainFont: mainFont,
            mainFontSize: mainFontSize,
            transFont: transFont,
            transFontSize: transFontSize,
            nextFont: nextFont,
            nextFontSize: nextFontSize,
            mainLayoutManager: mainLayout.layoutManager,
            mainTextContainer: mainLayout.container,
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
