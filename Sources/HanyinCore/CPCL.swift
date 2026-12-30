import Foundation
import CoreGraphics
import ImageIO

/// CPCL command builders for HPRT HM-A300 / HM-A300E printers.
///
/// Key protocol notes verified on HM-A300E hardware:
/// - `PRESENT-AT 0 0` in every job header disables firmware "present forward then rewind next job".
/// - Continuous (receipt/journal) jobs end with `PRINT` only: `FORM` triggers page-top alignment feed.
/// - `POSTFEED` is ignored by this firmware; forward feed is done by adding real rows to page height / `EG`.
/// - Native Chinese `TEXT` requires `COUNTRY CHINA` and GB18030 (GBK) bytes (`String.gbkData()`).
public enum CPCL {
    /// ESC c '0' <type>: `0` = continuous paper, `1` = label paper (from SDK `cpclPaperTypeWithType:`).
    public static func paperType(_ type: UInt8) -> Data { Data([0x1B, 0x63, 0x30, type]) }

    /// Job terminator: receipt/continuous mode omits `FORM`; label-paper mode keeps `FORM` for gap seeking.
    public static func terminator(_ continuous: Bool) -> Data {
        continuous ? Data("PRINT\r\n".utf8) : Data("FORM\r\nPRINT\r\n".utf8)
    }

    /// Resident bitmap fonts of HM-A300E (`COUNTRY CHINA` + GB18030): fixed per-glyph advances and cell
    /// heights measured on hardware (SDK font table).
    public struct NativeFont: Equatable {
        public let id: Int
        /// Advance of a double-byte (CJK / full-width) glyph.
        public let cjk: Int
        /// Advance of an ASCII glyph.
        public let ascii: Int
        /// Cell height.
        public let height: Int

        public init(id: Int, cjk: Int, ascii: Int, height: Int) {
            self.id = id
            self.cjk = cjk
            self.ascii = ascii
            self.height = height
        }

        /// `font 7`: CJK 24×24 / ASCII 12×24 — the default text font.
        public static let regular = NativeFont(id: 7, cjk: 24, ascii: 12, height: 24)
        /// `font 4`: CJK 32×32 / ASCII 16×32 — headings.
        public static let large = NativeFont(id: 4, cjk: 32, ascii: 16, height: 32)
        /// `font 3`: CJK 20×20 / ASCII 10×20 — small print.
        public static let small = NativeFont(id: 3, cjk: 20, ascii: 10, height: 20)

        /// Printed width of `s` in dots.
        public func advance(_ s: String) -> Int {
            s.unicodeScalars.reduce(0) { $0 + (String($1).gbkData().count > 1 ? cjk : ascii) }
        }
    }

    /// Closing punctuation that must never start a line (CJK kinsoku + ASCII).
    public static let noLineStart: Set<String> = Set("。，、；：？！）】》」』,.;:!?)]}%".map { String($0) })

    /// Line breaking for a fixed-advance resident font: CJK glyphs break anywhere (closing punctuation
    /// never starts a line), Latin words stay whole unless longer than `maxW`, a break replaces the space.
    public static func wrapNative(_ text: String, font: NativeFont, maxW: Int) -> [String] {
        var lines: [String] = []
        for para in text.components(separatedBy: "\n") {
            var cur = "", curW = 0
            func flush() {
                lines.append(cur.replacingOccurrences(of: " +$", with: "", options: .regularExpression))
                cur = ""
                curW = 0
            }
            // Tokens: one CJK glyph, one space, or a run of ASCII non-space characters (a word).
            var tokens: [String] = []
            var word = ""
            for sc in para.unicodeScalars {
                if sc == " " {
                    if !word.isEmpty { tokens.append(word); word = "" }
                    tokens.append(" ")
                } else if sc.value < 0x80 {
                    word.unicodeScalars.append(sc)
                } else {
                    if !word.isEmpty { tokens.append(word); word = "" }
                    tokens.append(String(sc))
                }
            }
            if !word.isEmpty { tokens.append(word) }

            for t in tokens {
                let w = font.advance(t)
                if curW + w > maxW, !cur.isEmpty {
                    if t == " " { flush(); continue }
                    if let first = t.unicodeScalars.first, noLineStart.contains(String(first)) {
                        cur += t
                        flush()
                        continue
                    }
                    flush()
                }
                if w > maxW {
                    // A word longer than a whole line: fall back to glyph-level splitting.
                    for sc in t.unicodeScalars {
                        let a = font.advance(String(sc))
                        if curW + a > maxW, !cur.isEmpty { flush() }
                        cur.unicodeScalars.append(sc)
                        curW += a
                    }
                    continue
                }
                cur += t
                curW += w
            }
            if !cur.isEmpty || lines.isEmpty { flush() }
        }
        return lines
    }

    /// `TEXT <font> 0 <x> <y> <gbk>` command line.
    public static func text(_ s: String, font: NativeFont, x: Int, y: Int) -> Data {
        var out = Data("TEXT \(font.id) 0 \(x) \(y) ".utf8)
        out.append(s.gbkData())
        out.append(Data("\r\n".utf8))
        return out
    }

    /// Horizontal `LINE` command of `width` dots.
    public static func rule(x0: Int, x1: Int, y: Int, width: Int = 1) -> Data {
        Data("LINE \(x0) \(y) \(x1) \(y) \(max(1, width))\r\n".utf8)
    }

    /// Parse hex string into bytes (ignores whitespace).
    public static func dataFromHex(_ hex: String) -> Data {
        let clean = hex.filter { !$0.isWhitespace }
        var out = Data()
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2, limitedBy: clean.endIndex) ?? clean.endIndex
            if let b = UInt8(clean[idx..<next], radix: 16) { out.append(b) }
            idx = next
        }
        return out
    }

    static func egBlock(_ bmp: MonoBitmap, x: Int = 0, y: Int = 0, threshold: Double? = nil) -> Data {
        let wb = (bmp.width + 7) / 8
        var out = Data("EG \(wb) \(bmp.height) \(x) \(y) ".utf8)
        out.append(contentsOf: bmp.egHexData(threshold: threshold))
        out.append(Data("\r\n".utf8))
        return out
    }

    /// Continuous/receipt strip job from a rendered bitmap, with optional white tail rows for extra feed.
    public static func stripJob(
        packedBMP bmp: MonoBitmap, copies: Int = 1, continuous: Bool = true,
        contrast: Int? = nil, threshold: Double? = nil, tailFeed: Int = 0
    ) -> Data {
        var out = Data()
        if continuous { out.append(paperType(0)) }
        let jobBmp = bmp.extendedByBlankRows(max(0, tailFeed))
        out.append(Data("! 0 200 200 \(jobBmp.height) \(max(1, copies))\r\n".utf8))
        out.append(Data("PAGE-WIDTH \(bmp.width)\r\nSPEED 3\r\nPRESENT-AT 0 0\r\n".utf8))
        if let c = contrast { out.append(Data("CONTRAST \(c)\r\n".utf8)) }
        out.append(egBlock(jobBmp, threshold: threshold))
        out.append(terminator(continuous))
        return out
    }

    /// Pure forward paper feed of `dots` dot rows via a real 1-byte-wide all-white `EG` bitmap of height `dots`.
    /// Using real `EG` rows (not an empty non-EG label) guarantees exact dot-row feed on HM-A300E.
    public static func feedJob(dots: Int, continuous: Bool = true, width: Int = 576) -> Data {
        var out = Data()
        if continuous { out.append(paperType(0)) }
        let n = max(1, dots)
        out.append(Data("! 0 200 200 \(n) 1\r\nPAGE-WIDTH \(width)\r\nSPEED 4\r\nPRESENT-AT 0 0\r\nEG 1 \(n) 0 0 ".utf8))
        out.append(Data(repeating: 0x30, count: n * 2)) // 0x30 = ASCII '0' -> every byte is hex 0x00 (white)
        out.append(Data("\r\n".utf8))
        out.append(terminator(continuous))
        return out
    }

    /// Native CPCL Chinese log block: `COUNTRY CHINA` + GB18030 bytes, inline timestamp prefix,
    /// measured font advances and kinsoku rules so lines fill an 80 mm roll without collisions or orphan punctuation.
    public static func nativeLogJob(
        text: String, font: Int = 7, timestamp: Bool = true,
        width: Int = 576, tailFeed: Int = 0, continuous: Bool = true
    ) -> Data {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        let full = timestamp ? "[\(df.string(from: Date()))] \(text)" : text

        // Advances measured on hardware (SDK font table: font 7 CJK 24x24/ASCII 12x24, font 4 CJK 32x32/ASCII 16x32, font 3 CJK 20x20).
        let cjkAdv: Int
        let ascAdv: Int
        let lineStep: Int
        switch font {
        case 4: cjkAdv = 32; ascAdv = 16; lineStep = 46
        case 3: cjkAdv = 20; ascAdv = 10; lineStep = 34
        default: cjkAdv = 24; ascAdv = 12; lineStep = 38
        }
        let xMargin = 18
        // Max printable width of HM-A300E is 576 dots (72 mm). Keep ~24 dots (~3 mm) safety margin on the right.
        let rightSafetyDots = 24
        let maxW = max(120, width - xMargin - rightSafetyDots)

        let lines = wrapNative(full, font: NativeFont(id: font, cjk: cjkAdv, ascii: ascAdv, height: lineStep), maxW: maxW)

        let topPad = 12, bottomPad = 12
        var h = topPad + lines.count * lineStep + bottomPad + max(0, tailFeed)
        h = (h + 7) & ~7

        var job = Data()
        if continuous { job.append(paperType(0)) }
        job.append(Data("! 0 200 200 \(h) 1\r\nPAGE-WIDTH \(width)\r\nCOUNTRY CHINA\r\nSPEED 4\r\nPRESENT-AT 0 0\r\n".utf8))
        for (i, line) in lines.enumerated() {
            job.append(Data("TEXT \(font) 0 \(xMargin) \(topPad + i * lineStep) ".utf8))
            job.append(line.gbkData())
            job.append(Data("\r\n".utf8))
        }
        job.append(terminator(continuous))
        return job
    }

    /// Bitmap-rendered log block (custom fonts via PingFang SC) for `"raster": true` requests.
    public static func logBlock(
        text: String, width: Int = 576, fontSize: CGFloat = 23,
        timestamp: Bool = true, threshold: Double? = nil,
        tailFeed: Int = 0, continuous: Bool = true
    ) -> (Data, MonoBitmap) {
        let margin = 14
        let maxTextW = CGFloat(width - margin * 2) * 0.92
        let wrapped = wrapText(text, maxWidth: maxTextW, size: fontSize)
        let lineH = Int(fontSize * 1.5)
        let topPad = 12, bottomPad = 12, tsH = 24
        var totalH = topPad + wrapped.count * lineH + bottomPad + (timestamp ? tsH : 0)
        totalH = (totalH + 7) & ~7

        let bmp = withGrayCanvas(width: width, height: totalH) { ctx in
            var y: CGFloat = CGFloat(topPad)
            if timestamp {
                let df = DateFormatter(); df.dateFormat = "MM-dd HH:mm:ss"
                drawText("[\(df.string(from: Date()))]", in: ctx, x: CGFloat(margin), yBaselineFromTop: y + 17, size: 17)
                y += CGFloat(tsH)
            }
            for line in wrapped {
                drawText(line, in: ctx, x: CGFloat(margin), yBaselineFromTop: y + fontSize, size: fontSize)
                y += CGFloat(lineH)
            }
        }
        let job = stripJob(packedBMP: bmp, continuous: continuous, threshold: threshold, tailFeed: tailFeed)
        return (job, bmp)
    }

    /// Image file scaled to width, dithered to 1-bit `EG` bitmap.
    public static func imageJob(
        path: String, width: Int = 576, maxHeight: Int? = nil,
        threshold: Double? = nil, continuous: Bool = true, tailFeed: Int = 0
    ) -> (Data, MonoBitmap)? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let targetW = min(width, 576)
        let scaledH = Int((Double(img.height) / Double(img.width)) * Double(targetW))
        let targetH = maxHeight.map { min(scaledH, $0) } ?? scaledH
        guard targetH > 0 else { return nil }
        let bmp = withGrayCanvas(width: targetW, height: targetH) { ctx in
            ctx.saveGState()
            ctx.translateBy(x: 0, y: CGFloat(targetH))
            ctx.scaleBy(x: 1, y: -1)
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            ctx.restoreGState()
        }
        return (stripJob(packedBMP: bmp, continuous: continuous, threshold: threshold, tailFeed: tailFeed), bmp)
    }

    /// Combined text + image continuous label (used by `print --text ... --image ...`).
    public static func mixedLabelJob(
        text: String?, imagePath: String?, width: Int = 576, continuous: Bool = true
    ) -> (Data, MonoBitmap)? {
        let w = min(width, 576)
        let wrapped = wrapText(text ?? "", maxWidth: CGFloat(w - 32) * 0.92, size: 26)
        let textH = (text != nil && !text!.isEmpty) ? (wrapped.count * 40 + 28) : 0

        var imgCG: CGImage? = nil
        var imgH = 0
        if let path = imagePath {
            guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
                  let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
            imgCG = cg
            imgH = min(Int(Double(cg.height) / Double(cg.width) * Double(w)), 900)
        }

        let totalH = max(80, textH + imgH + 24)
        let bmp = withGrayCanvas(width: w, height: totalH) { ctx in
            for (i, line) in wrapped.enumerated() where text != nil {
                drawText(line, in: ctx, x: 16, yBaselineFromTop: CGFloat(36 + i * 40), size: 26, bold: true)
            }
            if let cg = imgCG {
                drawImageUnflipped(cg, in: ctx, rect: CGRect(x: 0, y: textH + 8, width: w, height: imgH))
            }
        }
        return (stripJob(packedBMP: bmp, continuous: continuous), bmp)
    }

    /// Built-in demo label with Chinese/English text, sine wave, geometric graphics and QR code.
    public static func demoLabel(
        text: String? = nil, imagePath: String? = nil,
        width: Int = 576, height: Int = 420, continuous: Bool = true
    ) -> (Data, MonoBitmap) {
        let bmp = withGrayCanvas(width: width, height: height) { ctx in
            ctx.setLineWidth(4)
            ctx.stroke(CGRect(x: 6, y: 6, width: width - 12, height: height - 12))

            drawText("汉印 A300E · 自定义图文混排", in: ctx, x: 24, yBaselineFromTop: 50, size: 32, bold: true)
            drawText("HPRT CPCL · BLE 直驱 · 自定义图像测试", in: ctx, x: 24, yBaselineFromTop: 86, size: 21)
            ctx.setLineWidth(2)
            ctx.stroke(CGRect(x: 20, y: 100, width: width - 40, height: 2))

            let boxY: CGFloat = 114
            ctx.setLineWidth(3)
            ctx.stroke(CGRect(x: 22, y: boxY, width: CGFloat(width) - 44, height: 150))

            ctx.setLineWidth(2.5)
            ctx.beginPath()
            for i in 0...260 {
                let x = 118.0 + Double(i)
                let y = Double(boxY) + 76.0 + sin(Double(i) * 0.06) * 48.0
                if i == 0 { ctx.move(to: CGPoint(x: x, y: y)) } else { ctx.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.strokePath()

            for r in 0..<7 {
                for c in 0..<3 where (r + c) % 2 == 0 {
                    ctx.fill(CGRect(x: 32 + c * 22, y: Int(boxY) + 12 + r * 18, width: 22, height: 18))
                }
            }

            if let path = imagePath {
                drawImageFile(path, in: ctx, rect: CGRect(x: 108, y: boxY + 6, width: 150, height: 138))
            } else {
                ctx.setLineWidth(4)
                ctx.strokeEllipse(in: CGRect(x: 136, y: Int(boxY) + 42, width: 66, height: 66))
            }

            if let qr = generateQR("HM-A300E CPCL custom image+text demo", size: 128) {
                drawImageUnflipped(qr, in: ctx, rect: CGRect(x: CGFloat(width - 166), y: boxY + 10, width: 128, height: 128))
            }

            drawText(text ?? "汉印打印机连接成功！支持流式连续打印。", in: ctx, x: 24, yBaselineFromTop: 304, size: 25, bold: true)
            let df = DateFormatter(); df.dateFormat = "HH:mm:ss"
            drawText("时间 \(df.string(from: Date()))  |  576 dots (72mm)  |  EG bitmap", in: ctx, x: 24, yBaselineFromTop: 344, size: 18)
            drawText("下一次打印将直接接在这条小纸条下方继续出纸", in: ctx, x: 24, yBaselineFromTop: 376, size: 18)
        }
        return (stripJob(packedBMP: bmp, continuous: continuous), bmp)
    }

    /// Self-contained single-page calibration tick strip for one-photo head-to-lip measurement.
    ///
    /// Prints ticks `k = 1..11` (`LINE` at `y = 80k`, thickness 4 -> center dot `80k + 1.5`) plus a `12-END` band
    /// and page height `968` (exact page end sits at the print head when printing stops).
    /// With blue-lip pixel `y_lip` and local fit `y_px = a + b*k` over near-lip flat ticks:
    /// `D_dots = 968 - (80 * ((y_lip - a) / b) + 1.5)`.
    public static func calibrationJob(continuous: Bool = true) -> Data {
        let H = 968
        var job = Data()
        if continuous { job.append(paperType(0)) }
        job.append(Data("! 0 200 200 \(H) 1\r\nPAGE-WIDTH 576\r\nSPEED 4\r\nPRESENT-AT 0 0\r\n".utf8))
        job.append(Data("LINE 30 0 30 \(H) 2\r\n".utf8))
        for k in 1...12 {
            let y = k * 80
            if k == 12 {
                job.append(Data("LINE 20 \(y) 556 \(y) 8\r\n".utf8))
                job.append(Data("TEXT 7 0 170 \(y - 12) 12-END\r\n".utf8))
            } else {
                job.append(Data("LINE 20 \(y) 150 \(y) 4\r\n".utf8))
                job.append(Data("TEXT 5 0 175 \(y - 16) \(k)\r\n".utf8))
            }
        }
        job.append(terminator(continuous))
        return job
    }
}
