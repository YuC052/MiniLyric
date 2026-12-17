import UIKit
import AVFoundation
import CoreMedia
import CoreVideo

enum LyricSampleBufferFactory {
    static func makeSampleBuffer(text: String) -> CMSampleBuffer? {
        return makeSampleBuffer(current: text, next: "")
    }

    static func makeSampleBuffer(current: String, next: String) -> CMSampleBuffer? {
        let width = 600
        let height = 150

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

        UIColor(red: 0.12, green: 0.12, blue: 0.16, alpha: 1.0).setFill()
        UIRectFill(CGRect(x: 0, y: 0, width: width, height: height))

        let trimmedCurrent = current.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNext = next.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayCurrent: String
        if trimmedCurrent.isEmpty {
            displayCurrent = trimmedNext.isEmpty ? "MiniLyric 渲染正常 · 等待歌词..." : "♪"
        } else {
            displayCurrent = trimmedCurrent
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail

        func fittedFont(_ text: String, maxSize: CGFloat, minSize: CGFloat, weight: UIFont.Weight) -> UIFont {
            let maxWidth = CGFloat(width - 40)
            var size = maxSize
            while size > minSize {
                let font = UIFont.systemFont(ofSize: size, weight: weight)
                let textWidth = (text as NSString).size(withAttributes: [.font: font]).width
                if textWidth <= maxWidth {
                    return font
                }
                size -= 2
            }
            return UIFont.systemFont(ofSize: minSize, weight: weight)
        }

        func drawCentered(_ attributed: NSAttributedString, in rect: CGRect) {
            let bound = attributed.boundingRect(
                with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            )
            let drawHeight = min(rect.height, ceil(bound.height))
            let drawRect = CGRect(
                x: rect.minX,
                y: rect.midY - drawHeight / 2.0,
                width: rect.width,
                height: drawHeight
            )
            attributed.draw(in: drawRect)
        }

        let hasNext = !trimmedNext.isEmpty
        let currentFont = fittedFont(displayCurrent, maxSize: hasNext ? 34 : 40, minSize: 18, weight: .semibold)
        let currentAttributes: [NSAttributedString.Key: Any] = [
            .font: currentFont,
            .foregroundColor: UIColor.white,
            .paragraphStyle: paragraph
        ]
        let currentAttributed = NSAttributedString(string: displayCurrent, attributes: currentAttributes)

        if hasNext {
            let upperRect = CGRect(x: 20, y: 14, width: CGFloat(width - 40), height: 72)
            let lowerRect = CGRect(x: 20, y: 90, width: CGFloat(width - 40), height: 46)
            drawCentered(currentAttributed, in: upperRect)

            let nextFont = fittedFont(trimmedNext, maxSize: 22, minSize: 12, weight: .medium)
            let nextAttributes: [NSAttributedString.Key: Any] = [
                .font: nextFont,
                .foregroundColor: UIColor(white: 0.68, alpha: 1.0),
                .paragraphStyle: paragraph
            ]
            let nextAttributed = NSAttributedString(string: trimmedNext, attributes: nextAttributes)
            drawCentered(nextAttributed, in: lowerRect)
        } else {
            drawCentered(currentAttributed, in: CGRect(x: 20, y: 0, width: CGFloat(width - 40), height: CGFloat(height)))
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

        print("[PiP-Verify] frame rendered hasIOSurface=\(CVPixelBufferGetIOSurface(buffer) != nil) textLen=\(displayCurrent.count) nextLen=\(trimmedNext.count)")
        return sb
    }
}
