import Foundation
import CoreGraphics
import CoreText

/// Circular postmark following China Post's standard date stamp (YZ/T 0184—2022): place name along
/// the upper arc, `YYYY.MM.DD.HH` in the middle, office name and stamp number along the lower arc,
/// every glyph pointing at the centre or away from it. Rendered as one 1-bit bitmap region — the
/// glyphs are rotated individually, which resident fonts cannot do. Chinese is set in 长仿宋
/// (STFangsong stretched taller than wide), digits in a condensed bold face like the steel stamps;
/// binarization favours ink so the thin strokes stay continuous at 203 dpi.
public struct Postmark: Equatable {
    /// 24 mm at 203 dpi (the standard allows 25 ± 1 mm).
    public static let diameter = 192
    public static let defaultRegion = "中国邮政"
    public static let defaultOffice = "泰达MSD"
    public static let defaultSerial = "1"
    public static let maxRegionLength = 6
    public static let maxOfficeLength = 5
    public static let maxSerialLength = 3

    /// Upper arc: the postal administration / place name.
    public var region: String
    /// Lower arc: office name (a real post office), followed by the stamp number.
    public var office: String
    public var serial: String
    public var date: Date

    public init(region: String = defaultRegion, office: String = defaultOffice, serial: String = defaultSerial, date: Date) {
        self.region = region
        self.office = office
        self.serial = serial
        self.date = date
    }

    private static let stampDate: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyy.MM.DD.HH"
        return df
    }()

    /// `YYYY.MM.DD.HH` in the owner's local time.
    public var dateText: String { Self.stampDate.string(from: date) }

    // Geometry in dots (8 dots/mm), tuned against measurements on real 2024 stamps (see
    // tools/postmark_compare.py): ring stroke ≈ 1.7 dots (the inked line is thinner than the standard's
    // 0.5 mm cut), character bands on ≈ 75 % of the ring radius, a 4-character arc spanning ≈ 95°,
    // date digits ≈ 16 % of the diameter tall. The real stamps' 1.75-dot digit strokes are below what
    // this printer reproduces reliably (1-dot stems of squeezed light faces break up depending on
    // sub-pixel placement), so the digits use a condensed bold face and come out heavier.
    private static let ringWidth: CGFloat = 2
    private static let glyphWidth: CGFloat = 23
    /// Height/width ratio that turns FangSong into the stamp's 长仿宋.
    private static let fangsongStretch: CGFloat = 1.33
    private static let tracking: CGFloat = 7
    /// Gap between the ring and the text bands.
    private static let bandGap: CGFloat = 7
    private static let dateCapHeight: CGFloat = 31
    private static let dateLineWidth = CGFloat(diameter) * 0.72
    private static let serialCapHeight: CGFloat = 26
    private static let digitFace = "DINCondensed-Bold"
    /// Gray below this becomes ink; high enough that 1-dot strokes do not break up.
    private static let inkThreshold: UInt8 = 190

    private static func fangSong() -> CTFont {
        var stretch = CGAffineTransform(scaleX: 1, y: fangsongStretch)
        return CTFontCreateWithName("STFangsong" as CFString, glyphWidth, &stretch)
    }

    /// Condensed bold digits with the given cap height, squeezed horizontally by `squeeze`.
    private static func digitFont(capHeight: CGFloat, squeeze: CGFloat) -> CTFont {
        let probe = CTFontCreateWithName(digitFace as CFString, 100, nil)
        let size = capHeight / CGFloat(CTFontGetCapHeight(probe)) * 100
        var transform = CGAffineTransform(scaleX: squeeze, y: 1)
        return CTFontCreateWithName(digitFace as CFString, size, &transform)
    }

    private static func lineWidth(_ s: String, font: CTFont) -> CGFloat {
        CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(attributedLine(s, font: font)), nil, nil, nil))
    }

    public func bitmap() -> MonoBitmap {
        let d = Self.diameter
        let c = CGFloat(d) / 2
        let ringRadius = c - Self.ringWidth / 2 - 0.5
        let inner = ringRadius - Self.ringWidth / 2
        let glyphHeight = Self.glyphWidth * Self.fangsongStretch
        let bandRadius = inner - glyphHeight / 2 - Self.bandGap
        let fang = Self.fangSong()
        // Digits are squeezed so the date line is `dateLineWidth` wide; the serial shares the proportions.
        let squeeze = Self.dateLineWidth / Self.lineWidth(dateText, font: Self.digitFont(capHeight: Self.dateCapHeight, squeeze: 1))
        let dateFont = Self.digitFont(capHeight: Self.dateCapHeight, squeeze: squeeze)
        let serialFont = Self.digitFont(capHeight: Self.serialCapHeight, squeeze: squeeze)
        let upper = region.map { (glyph: String($0), advance: Self.glyphWidth + Self.tracking, font: fang, cjk: true) }
        // Latin letters in the office name (MSD) are cut in the same condensed face as the digits.
        let lower = office.map { ch -> (glyph: String, advance: CGFloat, font: CTFont, cjk: Bool) in
            let glyph = String(ch)
            return String(ch).gbkData().count == 2
                ? (glyph, Self.glyphWidth + Self.tracking, fang, true)
                : (glyph, Self.lineWidth(glyph, font: serialFont) + Self.tracking, serialFont, false)
        }
        let lowerAll = lower + [(glyph: serial, advance: Self.lineWidth(serial, font: serialFont) + Self.tracking, font: serialFont, cjk: false)]
        let gray = withGrayCanvas(width: d, height: d) { ctx in
            ctx.setLineWidth(Self.ringWidth)
            ctx.strokeEllipse(in: CGRect(x: c - ringRadius, y: c - ringRadius, width: 2 * ringRadius, height: 2 * ringRadius))
            Self.drawArc(upper, radius: bandRadius, centreAngle: 0, clockwise: true, topsOutward: true, centre: c, in: ctx)
            drawCentred(dateText, font: dateFont, cjk: false, at: CGPoint(x: c, y: c), in: ctx)
            Self.drawArc(lowerAll, radius: bandRadius, centreAngle: .pi, clockwise: false, topsOutward: false, centre: c, in: ctx)
        }
        var bmp = gray
        bmp.gray = gray.gray.map { $0 < Self.inkThreshold ? 0 : 255 }
        return bmp
    }

    /// Lays `items` along the arc of `radius` centred on `centreAngle` (clockwise from 12 o'clock),
    /// reading clockwise or counter-clockwise; each glyph is rotated so its top points away from the
    /// centre (`topsOutward`) or toward it.
    private static func drawArc(
        _ items: [(glyph: String, advance: CGFloat, font: CTFont, cjk: Bool)],
        radius: CGFloat, centreAngle: CGFloat, clockwise: Bool, topsOutward: Bool, centre c: CGFloat, in ctx: CGContext
    ) {
        let total = items.reduce(0) { $0 + $1.advance } / radius
        var theta = centreAngle + (clockwise ? -1 : 1) * total / 2
        let direction: CGFloat = clockwise ? 1 : -1
        for item in items {
            theta += direction * item.advance / 2 / radius
            ctx.saveGState()
            ctx.translateBy(x: c + radius * sin(theta), y: c - radius * cos(theta))
            ctx.rotate(by: topsOutward ? theta : theta + .pi)
            drawCentred(item.glyph, font: item.font, cjk: item.cjk, at: .zero, in: ctx)
            ctx.restoreGState()
            theta += direction * item.advance / 2 / radius
        }
    }
}

/// Draws `text` with the centre of its em box (CJK) or of its cap-height box (digits, whose ink is
/// all above the baseline) at `center`.
private func drawCentred(_ text: String, font: CTFont, cjk: Bool, at center: CGPoint, in ctx: CGContext) {
    let line = CTLineCreateWithAttributedString(attributedLine(text, font: font))
    var ascent: CGFloat = 0, descent: CGFloat = 0
    let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
    let baseline = cjk ? center.y + (ascent - descent) / 2 : center.y + CGFloat(CTFontGetCapHeight(font)) / 2
    drawLine(text, font: font, in: ctx, x: center.x - width / 2, baseline: baseline)
}



