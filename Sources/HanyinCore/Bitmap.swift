import Foundation
import AppKit
import CoreGraphics
import CoreText
import ImageIO
import CoreImage

/// 8-bit grayscale bitmap used for local rendering before 1-bit conversion and CPCL `EG` encoding.
public struct MonoBitmap {
    public let width: Int
    public let height: Int
    public var gray: [UInt8] // 0 = black .. 255 = white

    public init(width: Int, height: Int, white: Bool = true) {
        self.width = width
        self.height = height
        self.gray = [UInt8](repeating: white ? 255 : 0, count: width * height)
    }

    /// CPCL `EG` payload (ASCII hex): `1` = black dot, `0` = white dot, MSB = leftmost pixel.
    /// Uses Floyd–Steinberg dithering by default, or a fixed `threshold` (0–255) when provided.
    public func egHexData(threshold: Double? = nil) -> [UInt8] {
        let wb = (width + 7) / 8
        var packed = [UInt8](repeating: 0, count: wb * height)
        var work = gray.map { Double($0) }
        let digits = Array("0123456789ABCDEF".utf8)
        var hex = [UInt8]()
        hex.reserveCapacity(wb * height * 2)

        for y in 0..<height {
            for x in 0..<width {
                let idx = y * width + x
                let old = work[idx]
                let isBlack = old < (threshold ?? 128.0)
                if isBlack { packed[y * wb + x / 8] |= (0x80 >> UInt8(x % 8)) }
                if threshold == nil {
                    let err = old - (isBlack ? 0.0 : 255.0)
                    if x + 1 < width { work[idx + 1] += err * 7.0 / 16.0 }
                    if y + 1 < height {
                        if x > 0 { work[idx + width - 1] += err * 3.0 / 16.0 }
                        work[idx + width] += err * 5.0 / 16.0
                        if x + 1 < width { work[idx + width + 1] += err * 1.0 / 16.0 }
                    }
                }
            }
        }
        for b in packed {
            hex.append(digits[Int(b >> 4)])
            hex.append(digits[Int(b & 0x0F)])
        }
        return hex
    }

    /// Appends unprinted white dot rows so CPCL page `height` physically advances paper by these rows.
    public func extendedByBlankRows(_ extra: Int) -> MonoBitmap {
        guard extra > 0 else { return self }
        var m = MonoBitmap(width: width, height: height + extra)
        m.gray = gray + [UInt8](repeating: 255, count: width * extra)
        return m
    }

    /// Encoded PNG bytes of this bitmap.
    public func pngData() -> Data? {
        let cs = CGColorSpaceCreateDeviceGray()
        var copy = gray
        guard let ctx = CGContext(
            data: &copy, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width, space: cs,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let img = ctx.makeImage(),
              let out = CFDataCreateMutable(kCFAllocatorDefault, 0),
              let dest = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, img, nil)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    public func savePNG(path: String) {
        guard let data = pngData() else { return }
        try? data.write(to: URL(fileURLWithPath: path))
    }

    /// Bounding box (in dot coordinates) of pixels darker than `maxGray` within `rows` (default: all);
    /// `nil` when nothing is inked.
    public func inkBounds(maxGray: UInt8 = 128, rows: Range<Int>? = nil) -> (minX: Int, maxX: Int, minY: Int, maxY: Int)? {
        let rows = rows ?? 0..<height
        var minX = width, maxX = -1, minY = height, maxY = -1
        for y in rows {
            let row = y * width
            for x in 0..<width where gray[row + x] < maxGray {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                maxY = y
            }
        }
        return maxX < 0 ? nil : (minX, maxX, minY, maxY)
    }
}

func withGrayCanvas(width w: Int, height h: Int, _ draw: (CGContext) -> Void) -> MonoBitmap {
    let cs = CGColorSpaceCreateDeviceGray()
    let ctx = CGContext(
        data: nil, width: w, height: h,
        bitsPerComponent: 8, bytesPerRow: w, space: cs,
        bitmapInfo: CGImageAlphaInfo.none.rawValue
    )!
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    // Flip to top-down user coordinates (y = 0 at top).
    ctx.translateBy(x: 0, y: CGFloat(h))
    ctx.scaleBy(x: 1, y: -1)
    ctx.interpolationQuality = .high
    ctx.setStrokeColor(CGColor(gray: 0, alpha: 1))
    ctx.setFillColor(CGColor(gray: 0, alpha: 1))
    draw(ctx)
    var bmp = MonoBitmap(width: w, height: h)
    bmp.gray = [UInt8](UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: w * h))
    return bmp
}

func ctFont(_ name: String, _ size: CGFloat) -> CTFont {
    CTFontCreateWithName(name as CFString, size, nil)
}

func attributedLine(_ text: String, font: CTFont) -> NSAttributedString {
    NSAttributedString(string: text, attributes: [
        kCTFontAttributeName as NSAttributedString.Key: font,
        kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(gray: 0, alpha: 1),
    ])
}

/// Simulates a resident bitmap font for previews: every glyph is drawn inside its fixed cell
/// (`font.cjk` / `font.ascii` wide, `font.height` tall) so the preview shares the print layout.
/// CJK uses PingFang, ASCII uses a monospace face that fits the half-width cell.
func drawNativeText(_ text: String, font: CPCL.NativeFont, x: CGFloat, y: CGFloat, in ctx: CGContext) {
    var cellX = x
    for sc in text.unicodeScalars {
        let doubleByte = String(sc).gbkData().count > 1
        let cellW = CGFloat(doubleByte ? font.cjk : font.ascii)
        if sc != " " {
            let size = CGFloat(font.height) * (doubleByte ? 0.92 : 0.75)
            let face = doubleByte ? "PingFangSC-Regular" : "Menlo"
            drawLine(String(sc), font: ctFont(face, size), in: ctx, x: cellX, baseline: y + (CGFloat(font.height) + 0.72 * size) / 2)
        }
        cellX += cellW
    }
}

/// Draw one line with its baseline `baseline` dots below the top edge of the (top-down) canvas.
func drawLine(_ text: String, font: CTFont, in ctx: CGContext, x: CGFloat, baseline: CGFloat) {
    let line = CTLineCreateWithAttributedString(attributedLine(text, font: font))
    ctx.saveGState()
    ctx.translateBy(x: x, y: baseline)
    ctx.scaleBy(x: 1, y: -1)
    ctx.textPosition = .zero
    CTLineDraw(line, ctx)
    ctx.restoreGState()
}

func drawText(_ text: String, in ctx: CGContext, x: CGFloat, yBaselineFromTop: CGFloat, size: CGFloat, bold: Bool = false) {
    drawLine(text, font: ctFont(bold ? "PingFangSC-Semibold" : "PingFangSC-Regular", size), in: ctx, x: x, baseline: yBaselineFromTop)
}

func measureText(_ text: String, size: CGFloat, bold: Bool = false) -> CGFloat {
    let font = CTFontCreateWithName((bold ? "PingFangSC-Semibold" : "PingFangSC-Regular") as CFString, size, nil)
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [kCTFontAttributeName as NSAttributedString.Key: font]))
    // Use bounding rect width (includes overhang) so wrapping doesn't underestimate glyph advance.
    return CTLineGetBoundsWithOptions(line, .useOpticalBounds).width
}

func wrapText(_ text: String, maxWidth: CGFloat, size: CGFloat) -> [String] {
    var lines: [String] = []
    for para in text.components(separatedBy: "\n") {
        if para.isEmpty { lines.append(""); continue }
        var cur = ""
        for ch in para {
            let cand = cur + String(ch)
            if measureText(cand, size: size) > maxWidth && !cur.isEmpty {
                lines.append(cur)
                cur = String(ch)
            } else {
                cur = cand
            }
        }
        if !cur.isEmpty { lines.append(cur) }
    }
    return lines.isEmpty ? [""] : lines
}

func generateQR(_ string: String, size: CGFloat) -> CGImage? {
    guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
    filter.setValue(string.data(using: .utf8), forKey: "inputMessage")
    filter.setValue("M", forKey: "inputCorrectionLevel")
    guard let ci = filter.outputImage else { return nil }
    let scale = size / ci.extent.width
    let scaled = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    return CIContext(options: nil).createCGImage(scaled, from: scaled.extent)
}

func drawImageUnflipped(_ img: CGImage, in ctx: CGContext, rect: CGRect) {
    let scale = min(rect.width / CGFloat(img.width), rect.height / CGFloat(img.height))
    let dw = CGFloat(img.width) * scale
    let dh = CGFloat(img.height) * scale
    ctx.saveGState()
    ctx.translateBy(x: rect.minX, y: rect.midY - dh / 2)
    ctx.scaleBy(x: 1, y: -1)
    ctx.draw(img, in: CGRect(x: 0, y: -dh, width: dw, height: dh))
    ctx.restoreGState()
}

func drawImageFile(_ path: String, in ctx: CGContext, rect: CGRect) {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return }
    drawImageUnflipped(img, in: ctx, rect: rect)
}
