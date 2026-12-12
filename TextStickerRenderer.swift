import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct RGBAColor: Equatable, Hashable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = min(max(red, 0), 1)
        self.green = min(max(green, 0), 1)
        self.blue = min(max(blue, 0), 1)
        self.alpha = min(max(alpha, 0), 1)
    }

    init(hex: UInt32, alpha: Double = 1.0) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            alpha: alpha
        )
    }

    init(nsColor: NSColor) {
        let converted = nsColor.usingColorSpace(.sRGB) ?? nsColor
        self.init(
            red: Double(converted.redComponent),
            green: Double(converted.greenComponent),
            blue: Double(converted.blueComponent),
            alpha: Double(converted.alphaComponent)
        )
    }

    var cgColor: CGColor {
        CGColor(
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            components: [CGFloat(red), CGFloat(green), CGFloat(blue), CGFloat(alpha)]
        ) ?? CGColor(red: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: CGFloat(alpha))
    }

    var nsColor: NSColor {
        NSColor(srgbRed: CGFloat(red), green: CGFloat(green), blue: CGFloat(blue), alpha: CGFloat(alpha))
    }

    func isClose(to other: RGBAColor, tolerance: Double = 0.015) -> Bool {
        abs(red - other.red) <= tolerance
            && abs(green - other.green) <= tolerance
            && abs(blue - other.blue) <= tolerance
            && abs(alpha - other.alpha) <= tolerance
    }
}

enum TextStickerFontStyle: String, CaseIterable, Identifiable, Sendable {
    case sans = "Sans"
    case rounded = "Rounded"
    case condensed = "Impact"
    case serif = "Serif"

    var id: String { rawValue }

    func makeFont(size: CGFloat) -> CTFont {
        let nsFont: NSFont
        switch self {
        case .sans:
            nsFont = NSFont.systemFont(ofSize: size, weight: .heavy)
        case .rounded:
            let base = NSFont.systemFont(ofSize: size, weight: .heavy)
            if let desc = base.fontDescriptor.withDesign(.rounded),
               let rounded = NSFont(descriptor: desc, size: size) {
                nsFont = rounded
            } else {
                nsFont = base
            }
        case .condensed:
            nsFont = NSFont.systemFont(ofSize: size, weight: .black, width: .condensed)
        case .serif:
            let base = NSFont.systemFont(ofSize: size, weight: .bold)
            if let desc = base.fontDescriptor.withDesign(.serif),
               let serif = NSFont(descriptor: desc, size: size) {
                nsFont = serif
            } else if let georgia = NSFont(name: "Georgia-Bold", size: size) {
                nsFont = georgia
            } else {
                nsFont = base
            }
        }
        return nsFont as CTFont
    }
}

struct TextStickerSpec: Equatable, Sendable {
    var text: String
    var fontStyle: TextStickerFontStyle = .sans
    var textColor: RGBAColor = RGBAColor(hex: 0xEF4444)
    var outlineColor: RGBAColor? = RGBAColor(hex: 0x0A0A0A)
    /// Outline radius as a fraction of font size (0.0 = none, ~0.075 = medium sticker outline).
    var outlineScale: Double = 0.08
}

struct RenderedTextSticker {
    let cgImage: CGImage
    let nsImage: NSImage
    let pngData: Data
    let pixelSize: CGSize
}

enum TextStickerRenderer {
    static let defaultMaxPixelDimension: CGFloat = 900

    static func render(_ spec: TextStickerSpec, maxPixelDimension: CGFloat = defaultMaxPixelDimension) -> RenderedTextSticker? {
        let normalized = normalizeText(spec.text)
        guard !normalized.isEmpty else { return nil }

        let refFontSize: CGFloat = 180
        let ctFont = spec.fontStyle.makeFont(size: refFontSize)
        let lines = buildWrappedLines(from: normalized, font: ctFont, maxLineWidth: refFontSize * 11.0)
        guard !lines.isEmpty else { return nil }

        let lineSpacing = ceil(refFontSize * 1.08)
        let vectorPath = CGMutablePath()
        var colorRuns: [(run: CTRun, origin: CGPoint)] = []
        var colorBounds = CGRect.null

        for (index, line) in lines.enumerated() {
            let typographicWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let lineOrigin = CGPoint(x: -typographicWidth / 2.0, y: -CGFloat(index) * lineSpacing)

            guard let runs = CTLineGetGlyphRuns(line) as? [CTRun] else { continue }
            for run in runs {
                let glyphCount = CTRunGetGlyphCount(run)
                guard glyphCount > 0 else { continue }
                let attrs = CTRunGetAttributes(run) as NSDictionary
                let runFont = (attrs[kCTFontAttributeName as String] as! CTFont?) ?? ctFont
                let traits = CTFontGetSymbolicTraits(runFont)

                var glyphs = [CGGlyph](repeating: 0, count: glyphCount)
                var positions = [CGPoint](repeating: .zero, count: glyphCount)
                CTRunGetGlyphs(run, CFRange(location: 0, length: glyphCount), &glyphs)
                CTRunGetPositions(run, CFRange(location: 0, length: glyphCount), &positions)

                if traits.contains(.traitColorGlyphs) {
                    colorRuns.append((run: run, origin: lineOrigin))
                    var rects = [CGRect](repeating: .zero, count: glyphCount)
                    CTFontGetBoundingRectsForGlyphs(runFont, .default, &glyphs, &rects, glyphCount)
                    for i in 0..<glyphCount {
                        let r = rects[i].offsetBy(dx: lineOrigin.x + positions[i].x,
                                                  dy: lineOrigin.y + positions[i].y)
                        if !r.isEmpty {
                            colorBounds = colorBounds.union(r)
                        }
                    }
                    continue
                }

                for i in 0..<glyphCount {
                    guard let glyphPath = CTFontCreatePathForGlyph(runFont, glyphs[i], nil) else {
                        continue
                    }
                    var transform = CGAffineTransform(
                        translationX: lineOrigin.x + positions[i].x,
                        y: lineOrigin.y + positions[i].y
                    )
                    if let moved = glyphPath.copy(using: &transform) {
                        vectorPath.addPath(moved)
                    }
                }
            }
        }

        let vectorBounds = vectorPath.isEmpty ? CGRect.null : vectorPath.boundingBoxOfPath
        let inkBounds = vectorBounds.union(colorBounds)
        guard !inkBounds.isNull, !inkBounds.isEmpty, inkBounds.width > 0, inkBounds.height > 0 else {
            return nil
        }

        let hasOutline = spec.outlineColor != nil && spec.outlineScale > 0.001 && !vectorPath.isEmpty
        let outlineRadius = hasOutline ? CGFloat(spec.outlineScale) * refFontSize : 0
        let safetyMargin = ceil(refFontSize * 0.07)
        let outset = outlineRadius + safetyMargin
        let contentRect = inkBounds.insetBy(dx: -outset, dy: -outset)

        let longest = max(contentRect.width, contentRect.height)
        // Keep short 1-2 letter words large and crisp without blowing up to an oversized block.
        let maxUpscale = (420.0 / refFontSize) * (maxPixelDimension / defaultMaxPixelDimension)
        let targetScale = min(maxPixelDimension / longest, maxUpscale)

        let maxDim = Int(floor(maxPixelDimension))
        let pixelWidth = min(maxDim, max(2, Int(round(contentRect.width * targetScale))))
        let pixelHeight = min(maxDim, max(2, Int(round(contentRect.height * targetScale))))
        let scale = min(CGFloat(pixelWidth) / contentRect.width, CGFloat(pixelHeight) / contentRect.height)

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.clear(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldSmoothFonts(false)

        // Center contentRect inside the integer pixel dimensions.
        let renderedWidth = contentRect.width * scale
        let renderedHeight = contentRect.height * scale
        let padX = (CGFloat(pixelWidth) - renderedWidth) / 2.0
        let padY = (CGFloat(pixelHeight) - renderedHeight) / 2.0

        ctx.translateBy(x: padX, y: padY)
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: -contentRect.minX, y: -contentRect.minY)

        // Pass 1: Outer outline drawn behind all glyph fills so outlines fuse cleanly without biting into adjacent letters.
        if hasOutline, let outlineColor = spec.outlineColor {
            ctx.saveGState()
            ctx.addPath(vectorPath)
            ctx.setStrokeColor(outlineColor.cgColor)
            ctx.setLineWidth(outlineRadius * 2.0)
            ctx.setLineJoin(.round)
            ctx.setLineCap(.round)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Pass 2: Crisp solid text fill on top.
        if !vectorPath.isEmpty {
            ctx.saveGState()
            ctx.addPath(vectorPath)
            ctx.setFillColor(spec.textColor.cgColor)
            ctx.fillPath()
            ctx.restoreGState()
        }

        // Pass 3: Color emoji runs (drawn intact without corrupting color bitmaps).
        if !colorRuns.isEmpty {
            ctx.saveGState()
            ctx.textMatrix = .identity
            for item in colorRuns {
                ctx.textPosition = item.origin
                CTRunDraw(item.run, ctx, CFRange(location: 0, length: 0))
            }
            ctx.restoreGState()
        }

        guard let cgImage = ctx.makeImage(),
              let pngData = encodePNG(cgImage) else {
            return nil
        }

        let size = CGSize(width: pixelWidth, height: pixelHeight)
        let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: pixelWidth, height: pixelHeight))
        return RenderedTextSticker(cgImage: cgImage, nsImage: nsImage, pngData: pngData, pixelSize: size)
    }

    private static func normalizeText(_ raw: String) -> String {
        raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func buildWrappedLines(from text: String, font: CTFont, maxLineWidth: CGFloat) -> [CTLine] {
        let paragraphs = text.components(separatedBy: "\n")
        var result: [CTLine] = []
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ]

        for paragraph in paragraphs {
            let trimmedLine = paragraph.trimmingCharacters(in: .whitespaces)
            if trimmedLine.isEmpty {
                // Preserve intentional blank lines with a zero-width placeholder line.
                result.append(CTLineCreateWithAttributedString(NSAttributedString(string: " ", attributes: attributes)))
                continue
            }

            let attrString = NSAttributedString(string: trimmedLine, attributes: attributes)
            let typesetter = CTTypesetterCreateWithAttributedString(attrString)
            let totalLength = attrString.length
            var start = 0
            while start < totalLength {
                let count = CTTypesetterSuggestLineBreak(typesetter, start, Double(maxLineWidth))
                let safeCount = max(1, count)
                let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: safeCount))
                result.append(line)
                start += safeCount
            }
        }
        return result
    }

    private static func encodePNG(_ image: CGImage) -> Data? {
        guard let output = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
