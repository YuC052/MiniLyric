import UIKit
import AVFoundation
import CoreMedia
import CoreVideo
import CoreImage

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

        let margin: CGFloat = 28
        let contentWidth = CGFloat(width) - margin * 2
        let topY: CGFloat = 22
        let mainMaxHeight: CGFloat = 92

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

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .left
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.lineSpacing = 2

        func makeLayoutManager(text: String, color: UIColor) -> (NSTextStorage, NSLayoutManager, NSTextContainer) {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 32, weight: .bold),
                .foregroundColor: color,
                .paragraphStyle: paragraph
            ]
            let storage = NSTextStorage(attributedString: NSAttributedString(string: text, attributes: attributes))
            let layoutManager = NSLayoutManager()
            let container = NSTextContainer(size: CGSize(width: contentWidth, height: mainMaxHeight))
            container.lineFragmentPadding = 0
            container.maximumNumberOfLines = 2
            container.lineBreakMode = .byWordWrapping
            layoutManager.addTextContainer(container)
            storage.addLayoutManager(layoutManager)
            return (storage, layoutManager, container)
        }

        let dimLayout = makeLayoutManager(text: displayText, color: UIColor.white.withAlphaComponent(0.35))
        let brightLayout = makeLayoutManager(text: displayText, color: UIColor.white)
        let dimLM = dimLayout.1
        let brightLM = brightLayout.1
        let dimContainer = dimLayout.2

        let origin = CGPoint(x: margin, y: topY)
        let clampedProgress = min(max(progress, 0.0), 1.0)
        let clampedTransition = min(max(transition, 0.0), 1.0)

        context.saveGState()
        context.translateBy(x: 0, y: (1.0 - clampedTransition) * 14.0)
        context.setAlpha(0.2 + 0.8 * clampedTransition)

        let fullGlyphRange = dimLM.glyphRange(for: dimContainer)
        if fullGlyphRange.length > 0 {
            dimLM.drawGlyphs(forGlyphRange: fullGlyphRange, at: origin)
        }
        dimLM.ensureLayout(for: dimContainer)
        let usedRect = dimLM.usedRect(for: dimContainer)

        let utf16Length = (displayText as NSString).length
        let sweepChars = Double(utf16Length) * clampedProgress

        if fullGlyphRange.length > 0 {
            dimLM.enumerateLineFragments(forGlyphRange: fullGlyphRange) { _, lineUsedRect, _, glyphRange, _ in
                let charRange = dimLM.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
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

        if let translationText = translation?.trimmingCharacters(in: .whitespacesAndNewlines), !translationText.isEmpty {
            let translationY = origin.y + usedRect.height + 8
            let translationParagraph = NSMutableParagraphStyle()
            translationParagraph.alignment = .left
            translationParagraph.lineBreakMode = .byTruncatingTail
            let translationAttributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 20, weight: .medium),
                .foregroundColor: UIColor.white.withAlphaComponent(0.72),
                .paragraphStyle: translationParagraph
            ]
            (translationText as NSString).draw(
                in: CGRect(x: margin, y: translationY, width: contentWidth, height: 28),
                withAttributes: translationAttributes
            )
        }

        context.restoreGState()

        if !nextTextRaw.isEmpty {
            let nextParagraph = NSMutableParagraphStyle()
            nextParagraph.alignment = .left
            nextParagraph.lineBreakMode = .byTruncatingTail
            let nextAttributes: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 22, weight: .semibold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.24),
                .paragraphStyle: nextParagraph
            ]
            (nextTextRaw as NSString).draw(
                in: CGRect(x: margin, y: CGFloat(height) - 38, width: contentWidth, height: 28),
                withAttributes: nextAttributes
            )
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
