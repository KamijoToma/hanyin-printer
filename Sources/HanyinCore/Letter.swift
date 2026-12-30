import Foundation

/// One letter written on the web page and printed in classic English header layout:
/// sender top-left, recipient right-aligned beneath it, then the message.
public struct Letter: Codable, Equatable {
    public var id: Int
    public var from: String
    public var to: String
    public var body: String
    public var date: Date
    /// Postmark texts chosen by the sender; `nil` falls back to the server's defaults.
    public var postmarkRegion: String?
    public var postmarkOffice: String?
    public var postmarkSerial: String?

    public init(
        id: Int, from: String, to: String, body: String, date: Date = Date(),
        postmarkRegion: String? = nil, postmarkOffice: String? = nil, postmarkSerial: String? = nil
    ) {
        self.id = id
        self.from = from
        self.to = to
        self.body = body
        self.date = date
        self.postmarkRegion = postmarkRegion
        self.postmarkOffice = postmarkOffice
        self.postmarkSerial = postmarkSerial
    }

    public static let maxNameLength = 16

    public enum ValidationError: Error, Equatable {
        case senderTooLong
        case recipientTooLong
        case bodyEmpty
        case bodyTooLong(max: Int)
        case postmarkRegionTooLong(max: Int)
        case postmarkOfficeTooLong(max: Int)
        case postmarkSerialInvalid

        public var message: String {
            switch self {
            case .senderTooLong: return "发送人最多 \(Letter.maxNameLength) 个字"
            case .recipientTooLong: return "接收人最多 \(Letter.maxNameLength) 个字"
            case .bodyEmpty: return "信件内容不能为空"
            case .bodyTooLong(let max): return "信件内容最多 \(max) 个字"
            case .postmarkRegionTooLong(let max): return "邮戳地名最多 \(max) 个字"
            case .postmarkOfficeTooLong(let max): return "邮戳局所名最多 \(max) 个字"
            case .postmarkSerialInvalid: return "邮戳序号只能是 1–\(Postmark.maxSerialLength) 位字母或数字"
            }
        }
    }

    /// Printable by the resident fonts: visible ASCII or a GBK double-byte character. Everything else
    /// (emoji, rare Unicode, symbols outside GBK) would encode as 4-byte GB18030 the printer cannot
    /// render, so it is dropped before layout.
    static func nativePrintable(_ s: Unicode.Scalar) -> Bool {
        if s.value < 0x80 { return s >= " " && s != "\u{7F}" }
        return String(s).gbkData().count == 2
    }

    /// Keep line breaks (when `keepNewlines`) and native-printable characters; normalize line endings,
    /// trim trailing whitespace per line, collapse 3+ blank lines into one blank line.
    static func sanitized(_ s: String, keepNewlines: Bool) -> String {
        var out = ""
        var afterJoiner = false
        for scalar in s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").unicodeScalars {
            defer { afterJoiner = scalar == "\u{200D}" }
            // The glyph after a ZWJ belongs to a dropped emoji sequence (🚶‍♂️ → no orphan ♂).
            if afterJoiner { continue }
            if scalar == "\n" {
                if keepNewlines { out.unicodeScalars.append(scalar) }
            } else if nativePrintable(scalar) {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
            .components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: "[\\t ]+$", with: "", options: .regularExpression) }
            .joined(separator: "\n")
            .replacingOccurrences(of: "\\n{3,}", with: "\n\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func cleanName(_ s: String?) -> String {
        sanitized(s ?? "", keepNewlines: false)
            .replacingOccurrences(of: "[\\t ]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Validate and normalize raw request fields. `lenient` truncates over-long fields instead of
    /// failing (used for live previews while the sender is still typing).
    public static func normalize(
        from rawFrom: String?, to rawTo: String?, body rawBody: String?,
        postmark: (region: String?, office: String?, serial: String?) = (nil, nil, nil),
        defaultTo: String, maxBody: Int, lenient: Bool = false
    ) -> Result<Letter, ValidationError> {
        var from = cleanName(rawFrom)
        var to = cleanName(rawTo)
        var body = sanitized(rawBody ?? "", keepNewlines: true)
        if from.isEmpty { from = "匿名网友" }
        if to.isEmpty { to = defaultTo }
        if lenient {
            from = String(from.prefix(maxNameLength))
            to = String(to.prefix(maxNameLength))
            body = String(body.prefix(maxBody))
        } else {
            guard from.count <= maxNameLength else { return .failure(.senderTooLong) }
            guard to.count <= maxNameLength else { return .failure(.recipientTooLong) }
            guard !body.isEmpty else { return .failure(.bodyEmpty) }
            guard body.count <= maxBody else { return .failure(.bodyTooLong(max: maxBody)) }
        }

        // Postmark texts: single-line and printable, lengths bounded so the arcs stay inside the ring.
        var pmRegion = cleanName(postmark.region)
        var pmOffice = cleanName(postmark.office)
        let rawSerial = postmark.serial ?? ""
        let serialScalars = rawSerial.unicodeScalars.filter {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0)
        }
        if lenient {
            pmRegion = String(pmRegion.prefix(Postmark.maxRegionLength))
            pmOffice = String(pmOffice.prefix(Postmark.maxOfficeLength))
        } else {
            guard pmRegion.count <= Postmark.maxRegionLength else { return .failure(.postmarkRegionTooLong(max: Postmark.maxRegionLength)) }
            guard pmOffice.count <= Postmark.maxOfficeLength else { return .failure(.postmarkOfficeTooLong(max: Postmark.maxOfficeLength)) }
            guard serialScalars.count == rawSerial.count, serialScalars.count <= Postmark.maxSerialLength else { return .failure(.postmarkSerialInvalid) }
        }
        var serial = String(String.UnicodeScalarView(serialScalars))
        serial = String(serial.prefix(Postmark.maxSerialLength))
        return .success(Letter(
            id: 0, from: from, to: to, body: body,
            postmarkRegion: pmRegion.isEmpty ? nil : pmRegion,
            postmarkOffice: pmOffice.isEmpty ? nil : pmOffice,
            postmarkSerial: serial.isEmpty ? nil : serial
        ))
    }
}

/// A letter as printer geometry: every element is a resident-font `TEXT` or a horizontal `LINE`.
/// One layout drives both the CPCL job and the on-screen preview, so their line breaks and positions agree.
public struct LetterLayout: Equatable {
    public enum Element: Equatable {
        case text(CPCL.NativeFont, x: Int, y: Int, String)
        case rule(x0: Int, x1: Int, y: Int, width: Int)
        /// Postmark bitmap region (the one non-resident-font element).
        case postmark(Postmark, x: Int, y: Int)
    }

    public var elements: [Element] = []
    /// Content height in dots, before tear-off feed.
    public var height = 0

    public init() {}
}

// MARK: - Layout

public extension Letter {
    /// Printable width in dots (72 mm at 203 dpi) and side margins.
    static let paperWidth = 576
    static let margin = 30
    static let placeholder = "在这里写下你想说的话……"
    /// Footer line under the dashed rule.
    static let footerText = "一封来自互联网的信"

    private static let lineStep = 36
    private static let paragraphGap = 16

    private static let longDate: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US")
        df.dateFormat = "MMMM d, yyyy"
        return df
    }()

    /// Classic header layout in the printer's resident fonts (postmark bitmap aside). With an empty
    /// body, `preview` lays out a placeholder line.
    func layout(preview: Bool = false, postmark: Postmark? = nil) -> LetterLayout {
        let regular = CPCL.NativeFont.regular, large = CPCL.NativeFont.large
        let left = Self.margin, right = Self.paperWidth - Self.margin, maxW = right - left
        let text = body.isEmpty && preview ? Self.placeholder : body

        var result = LetterLayout()
        func put(_ s: String, _ font: CPCL.NativeFont, x: Int, y: Int) { result.elements.append(.text(font, x: x, y: y, s)) }
        func rightAligned(_ s: String, _ font: CPCL.NativeFont, y: Int) { put(s, font, x: right - font.advance(s), y: y) }
        func centered(_ s: String, _ font: CPCL.NativeFont, y: Int) { put(s, font, x: (Self.paperWidth - font.advance(s)) / 2, y: y) }
        func dashed(y: Int) {
            var x = left
            while x + 4 <= right {
                result.elements.append(.rule(x0: x, x1: x + 3, y: y, width: 2))
                x += 8
            }
        }

        var bodyY: Int
        if let pm = postmark {
            // Letterhead: number, sender and date on the left; postmark top-right; recipient right-aligned beneath it.
            let pmX = (right - Postmark.diameter) & ~7
            let pmY = 12
            result.elements.append(.postmark(pm, x: pmX, y: pmY))
            put(String(format: "No. %04d", id), regular, x: left, y: 16)
            let senderMaxW = pmX - 16 - left
            var y = 48
            if large.advance(from) <= senderMaxW {
                put(from, large, x: left, y: y)
                y += large.height + 8
            } else {
                for line in CPCL.wrapNative(from, font: regular, maxW: senderMaxW) {
                    put(line, regular, x: left, y: y)
                    y += Self.lineStep
                }
            }
            put(Self.longDate.string(from: date), regular, x: left, y: y)
            let recipientY = pmY + Postmark.diameter + 16
            rightAligned("致 \(to)", regular, y: recipientY)
            result.elements.append(.rule(x0: left, x1: right, y: recipientY + 36, width: 2))
            bodyY = recipientY + 50
        } else {
            // Header: letter number left, English date right, rule.
            put(String(format: "No. %04d", id), regular, x: left, y: 20)
            rightAligned(Self.longDate.string(from: date), regular, y: 20)
            result.elements.append(.rule(x0: left, x1: right, y: 54, width: 2))

            // Sender top-left (32-dot font while it fits on one line), recipient right-aligned beneath.
            put(from, large.advance(from) <= maxW ? large : regular, x: left, y: 66)
            rightAligned("致 \(to)", regular, y: 106)
            result.elements.append(.rule(x0: left, x1: right, y: 142, width: 2))
            bodyY = 156
        }

        // Body: each paragraph wrapped on its own; paragraph breaks and blank lines add spacing.
        var y = bodyY
        var firstLine = true
        for para in text.components(separatedBy: "\n") {
            var lineIndex = 0
            for line in CPCL.wrapNative(para, font: regular, maxW: maxW) {
                if line.isEmpty {
                    y += Self.paragraphGap
                    continue
                }
                if lineIndex == 0, !firstLine { y += Self.paragraphGap }
                firstLine = false
                lineIndex += 1
                put(line, regular, x: left, y: y)
                y += Self.lineStep
            }
        }

        // Signature right-aligned, dashed rule, centred footnote.
        y += 8
        rightAligned("—— \(from)", regular, y: y)
        y += regular.height + 20
        dashed(y: y)
        y += 12
        centered(Self.footerText, regular, y: y)
        y += regular.height + 16
        result.height = y
        return result
    }

    /// CPCL job in resident fonts (`COUNTRY CHINA` + GB18030 `TEXT`), padded with blank rows so the
    /// letter stops at the tear bar. A few hundred bytes instead of a ~100 KB bitmap.
    static func printJob(_ layout: LetterLayout, continuous: Bool, tearFeed: Int) -> Data {
        let h = (layout.height + max(0, tearFeed) + 7) & ~7
        var job = Data()
        if continuous { job.append(CPCL.paperType(0)) }
        job.append(Data("! 0 200 200 \(h) 1\r\nPAGE-WIDTH \(paperWidth)\r\nCOUNTRY CHINA\r\nSPEED 4\r\nPRESENT-AT 0 0\r\n".utf8))
        for element in layout.elements {
            switch element {
            case .text(let font, let x, let y, let s): job.append(CPCL.text(s, font: font, x: x, y: y))
            case .rule(let x0, let x1, let y, let width): job.append(CPCL.rule(x0: x0, x1: x1, y: y, width: width))
            case .postmark(let pm, let x, let y): job.append(CPCL.egBlock(pm.bitmap(), x: x, y: y, threshold: 128))
            }
        }
        job.append(CPCL.terminator(continuous))
        return job
    }

    /// 1-bit simulation of the layout for previews and the archive: glyphs are drawn in their fixed
    /// resident-font cells so positions match the print; glyph shapes approximate the printer's.
    func render(preview: Bool = false, postmark: Postmark? = nil) -> MonoBitmap {
        let layout = layout(preview: preview, postmark: postmark)
        var bmp = withGrayCanvas(width: Self.paperWidth, height: max(8, layout.height)) { ctx in
            for element in layout.elements {
                switch element {
                case .text(let font, let x, let y, let s):
                    drawNativeText(s, font: font, x: CGFloat(x), y: CGFloat(y), in: ctx)
                case .rule(let x0, let x1, let y, let width):
                    ctx.fill(CGRect(x: x0, y: y, width: x1 - x0 + 1, height: width))
                case .postmark:
                    break
                }
            }
        }
        bmp.gray = bmp.gray.map { $0 < 160 ? 0 : 255 }
        for element in layout.elements {
            guard case let .postmark(pm, x, y) = element else { continue }
            let stamp = pm.bitmap()
            for row in 0..<stamp.height {
                for col in 0..<stamp.width where stamp.gray[row * stamp.width + col] == 0 {
                    bmp.gray[(y + row) * Self.paperWidth + x + col] = 0
                }
            }
        }
        return bmp
    }
}
