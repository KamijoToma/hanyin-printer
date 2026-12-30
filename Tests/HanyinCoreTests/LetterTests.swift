import XCTest
@testable import HanyinCore

final class LetterTests: XCTestCase {
    /// 2027-01-15 08:00 UTC: January 15, 2027 in every time zone.
    private let sampleDate = Date(timeIntervalSince1970: 1_800_000_000)

    private func texts(_ layout: LetterLayout) -> [(font: CPCL.NativeFont, x: Int, y: Int, s: String)] {
        layout.elements.compactMap { e in
            if case let .text(font, x, y, s) = e { return (font, x, y, s) }
            return nil
        }
    }

    private func rules(_ layout: LetterLayout) -> [LetterLayout.Element] {
        layout.elements.filter { if case .rule = $0 { return true }; return false }
    }

    // MARK: - Normalization / validation

    func testNormalizeAppliesDefaultsAndCleansInput() {
        let r = Letter.normalize(from: "  \u{07}张 三 ", to: nil, body: "  第一行 \r\n\r\n\r\n\r\n第二行\u{00}  ",
                                 defaultTo: "主人", maxBody: 500)
        guard case let .success(l) = r else { return XCTFail("expected success") }
        XCTAssertEqual(l.from, "张 三")
        XCTAssertEqual(l.to, "主人")
        XCTAssertEqual(l.body, "第一行\n\n第二行")

        guard case let .success(anon) = Letter.normalize(from: "", to: "", body: "见字如面", defaultTo: "主人", maxBody: 500) else {
            return XCTFail("expected success")
        }
        XCTAssertEqual(anon.from, "匿名网友")
        XCTAssertEqual(anon.to, "主人")
    }

    func testNormalizeRejectsInvalidLetters() {
        func err(_ from: String?, _ to: String?, _ body: String?) -> Letter.ValidationError? {
            if case let .failure(e) = Letter.normalize(from: from, to: to, body: body, defaultTo: "你", maxBody: 10) { return e }
            return nil
        }
        XCTAssertEqual(err(nil, nil, "   \n "), .bodyEmpty)
        XCTAssertEqual(err(nil, nil, "一二三四五六七八九十十一"), .bodyTooLong(max: 10))
        XCTAssertEqual(err(String(repeating: "名", count: 17), nil, "a"), .senderTooLong)
        XCTAssertEqual(err(nil, String(repeating: "收", count: 17), "a"), .recipientTooLong)
        XCTAssertNil(err(String(repeating: "名", count: 16), String(repeating: "收", count: 16), "一二三四五六七八九十"))
    }

    func testCharactersOutsideResidentFontsAreDropped() {
        // Emoji and non-GBK symbols have no resident glyph; GBK symbols and digits stay.
        let r = Letter.normalize(from: "🌟星星", to: "sky",
                                 body: "好☀️ 出来散步吧！🚶‍♂️见字如面😊 1️⃣ ①② 谢谢",
                                 defaultTo: "你", maxBody: 500)
        guard case let .success(l) = r else { return XCTFail("expected success") }
        XCTAssertEqual(l.from, "星星")
        XCTAssertEqual(l.body, "好 出来散步吧！见字如面 1 ①② 谢谢")
    }

    func testLenientModeTruncatesInsteadOfFailing() {
        let r = Letter.normalize(from: nil, to: nil, body: String(repeating: "长", count: 30),
                                 defaultTo: "你", maxBody: 10, lenient: true)
        guard case let .success(l) = r else { return XCTFail("expected success") }
        XCTAssertEqual(l.body.count, 10)
        XCTAssertFalse(l.body.isEmpty)
    }

    // MARK: - Native line breaking

    func testWrapNativeKeepsWordsAndKinsoku() {
        let font = CPCL.NativeFont.regular
        let cjk = String(repeating: "测", count: 40) + "。"
        let lines = CPCL.wrapNative(cjk, font: font, maxW: 516)
        XCTAssertGreaterThan(lines.count, 1)
        XCTAssertFalse(lines.dropFirst().contains { $0.hasPrefix("。") })
        XCTAssertEqual(lines.joined(), cjk)
        // A line exactly full of CJK followed by "。": closing punctuation hangs on the full line instead of starting a new one.
        XCTAssertEqual(CPCL.wrapNative(String(repeating: "测", count: 21) + "。", font: font, maxW: 516).count, 1)

        let sentence = "The quick brown fox jumps over the lazy dog again and again"
        let en = CPCL.wrapNative(sentence, font: font, maxW: 516)
        XCTAssertGreaterThan(en.count, 1)
        XCTAssertEqual(en.joined(separator: " "), sentence, "breaks replace spaces, words stay whole")
        for line in en { XCTAssertLessThanOrEqual(font.advance(line), 516) }

        let longWord = String(repeating: "a", count: 60)
        let split = CPCL.wrapNative(longWord, font: font, maxW: 516)
        XCTAssertEqual(split.count, 2, "a word longer than a line is split by glyph")
        XCTAssertEqual(split.joined(), longWord)
        for line in split { XCTAssertLessThanOrEqual(font.advance(line), 516) }

        XCTAssertEqual(CPCL.wrapNative("", font: font, maxW: 516), [""])
        XCTAssertEqual(CPCL.wrapNative("一\n二", font: font, maxW: 516), ["一", "二"])
        XCTAssertEqual(font.advance("致 sky"), 24 + 12 + 36)
    }

    // MARK: - Layout

    func testLayoutUsesResidentFontsInClassicHeaderLayout() {
        let letter = Letter(id: 42, from: "张三", to: "李四", body: "见字如面。", date: sampleDate)
        let layout = letter.layout()
        let t = texts(layout)

        // Header row: number at the left margin, English date flush right, both font 7.
        let header = t.filter { $0.y == 20 }
        XCTAssertEqual(header.map(\.s), ["No. 0042", "January 15, 2027"])
        XCTAssertEqual(header.map(\.font), [.regular, .regular])
        XCTAssertEqual(header[0].x, 30)
        XCTAssertEqual(header[1].x + header[1].font.advance(header[1].s), 546)

        // Sender: 32-dot font, top-left. Recipient: right-aligned beneath.
        let sender = try! XCTUnwrap(t.first { $0.y == 66 })
        XCTAssertEqual(sender.s, "张三")
        XCTAssertEqual(sender.font, .large)
        XCTAssertEqual(sender.x, 30)
        let recipient = try! XCTUnwrap(t.first { $0.y == 106 })
        XCTAssertEqual(recipient.s, "致 李四")
        XCTAssertEqual(recipient.font, .regular)
        XCTAssertEqual(recipient.x + recipient.font.advance(recipient.s), 546)

        // Body, right-aligned signature, centred footnote.
        XCTAssertEqual(t.first { $0.y == 156 }?.s, "见字如面。")
        let signature = try! XCTUnwrap(t.first { $0.s == "—— 张三" })
        XCTAssertEqual(signature.x + signature.font.advance(signature.s), 546)
        let footnote = try! XCTUnwrap(t.first { $0.s == Letter.footerText })
        XCTAssertEqual(footnote.font, .regular, "footnote uses the 24-dot body font")
        XCTAssertEqual(footnote.x, (576 - footnote.font.advance(footnote.s)) / 2)

        // Rules: two solid header rules and a dashed rule above the footnote.
        XCTAssertTrue(rules(layout).contains(.rule(x0: 30, x1: 546, y: 54, width: 2)))
        XCTAssertTrue(rules(layout).contains(.rule(x0: 30, x1: 546, y: 142, width: 2)))
        let dashes = rules(layout).filter { $0 != .rule(x0: 30, x1: 546, y: 54, width: 2) && $0 != .rule(x0: 30, x1: 546, y: 142, width: 2) }
        XCTAssertEqual(dashes.count, 65)
        guard case let .rule(_, _, dashY, _) = dashes[0] else { return XCTFail("dashed rule expected") }
        XCTAssertGreaterThan(dashY, signature.y)

        for item in t {
            XCTAssertGreaterThanOrEqual(item.x, 30)
            XCTAssertLessThanOrEqual(item.x + item.font.advance(item.s), 546)
        }
        XCTAssertGreaterThan(layout.height, 250)
    }

    func testLongSenderFallsBackToRegularFont() {
        let layout = Letter(id: 1, from: String(repeating: "名", count: 17), to: "你", body: "一").layout()
        XCTAssertEqual(texts(layout).first { $0.y == 66 }?.font, .regular)
    }

    func testParagraphBreaksAddSpacing() {
        let layout = Letter(id: 1, from: "a", to: "b", body: "一\n\n二\n三").layout()
        let signatureY = texts(layout).first { $0.s == "—— a" }!.y
        let ys = texts(layout).filter { $0.y >= 156 && $0.y < signatureY }.map(\.y)
        // "一" at 156; blank line (+16) and new paragraph (+16) before "二"; new paragraph (+16) before "三".
        XCTAssertEqual(ys, [156, 224, 276])
    }

    func testPreviewOfEmptyLetterShowsPlaceholder() {
        let letter = Letter(id: 1, from: "匿名网友", to: "你", body: "")
        XCTAssertEqual(texts(letter.layout(preview: true)).first { $0.y == 156 }?.s, Letter.placeholder)
        XCTAssertNil(texts(letter.layout()).first { $0.y == 156 })
    }

    func testLongLetterGrowsAndStaysWithinMargins() {
        let body = String(repeating: "一二三四五", count: 40) + "\n\n" + String(repeating: "abc def ", count: 20)
        let letter = Letter(id: 3, from: "张三", to: "李四", body: body)
        let layout = letter.layout()
        XCTAssertGreaterThan(layout.height, 700)
        XCTAssertEqual(layout.height, letter.render().height)
        for item in texts(layout) { XCTAssertLessThanOrEqual(item.x + item.font.advance(item.s), 546) }
    }

    // MARK: - Print job and preview

    func testPrintJobIsResidentFontTextWithTearFeed() {
        let letter = Letter(id: 42, from: "张三", to: "李四", body: "见字如面。", date: sampleDate)
        let layout = letter.layout()
        let job = Letter.printJob(layout, continuous: true, tearFeed: 94)
        let s = String(decoding: job, as: UTF8.self)
        XCTAssertTrue(s.contains("! 0 200 200 \((layout.height + 94 + 7) & ~7) 1\r\nPAGE-WIDTH 576\r\nCOUNTRY CHINA\r\n"))
        XCTAssertTrue(s.contains("TEXT 7 0 30 20 No. 0042\r\n"))
        XCTAssertTrue(s.contains("LINE 30 54 546 54 2\r\n"))
        XCTAssertTrue(s.contains("TEXT 4 0 30 66 "), "sender prints in the 32-dot font")
        XCTAssertNotNil(job.range(of: "致 李四".gbkData()), "CJK payload is GB18030")
        XCTAssertFalse(s.contains("EG "), "no bitmap: resident fonts only")
        XCTAssertTrue(s.hasSuffix("PRINT\r\n"))
        XCTAssertFalse(s.contains("FORM"))
        XCTAssertLessThan(job.count, 4_000, "a letter is a few KB, not a ~100 KB bitmap")
    }

    func testPreviewSimulatesLayoutInOneBit() {
        let letter = Letter(id: 42, from: "张三", to: "李四", body: "见字如面。", date: sampleDate)
        let bmp = letter.render()
        XCTAssertEqual(bmp.width, 576)
        XCTAssertEqual(bmp.height, letter.layout().height)
        XCTAssertTrue(Set(bmp.gray).isSubset(of: [0, 255]), "preview is 1-bit like the print")

        let header = try! XCTUnwrap(bmp.inkBounds(rows: 20..<44))
        XCTAssertLessThan(header.minX, 32)
        XCTAssertGreaterThan(header.maxX, 540)
        XCTAssertLessThan(try! XCTUnwrap(bmp.inkBounds(rows: 66..<98)).minX, 32, "sender top-left")
        let recipient = try! XCTUnwrap(bmp.inkBounds(rows: 106..<130))
        XCTAssertGreaterThan(recipient.minX, 250)
        XCTAssertGreaterThan(recipient.maxX, 540)
        XCTAssertLessThan(try! XCTUnwrap(bmp.inkBounds(rows: 156..<180)).minX, 32, "body at the left margin")
        XCTAssertEqual(bmp.gray[54 * 576 + 300], 0, "header rule is solid across the width")
        XCTAssertEqual(bmp.gray[54 * 576 + 560], 255)
    }

    // MARK: - Postmark

    func testPostmarkFollowsPostalDateStampLayout() {
        let pm = Postmark(region: "中国互联网", office: "云上邮局", serial: "1", date: sampleDate)
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour], from: sampleDate)
        XCTAssertEqual(pm.dateText, String(format: "%04d.%02d.%02d.%02d", comps.year!, comps.month!, comps.day!, comps.hour!),
                       "YZ/T 0184 date-time: YYYY.MM.DD.HH in local time")

        let bmp = pm.bitmap()
        XCTAssertEqual(bmp.width, Postmark.diameter)
        XCTAssertEqual(bmp.height, Postmark.diameter)
        XCTAssertTrue(Set(bmp.gray).isSubset(of: [0, 255]), "postmark is 1-bit")

        let d = Postmark.diameter, c = d / 2
        func px(_ x: Int, _ y: Int) -> UInt8 { bmp.gray[y * d + x] }
        for (x, y) in [(c, 1), (c, d - 2), (1, c), (d - 2, c)] { XCTAssertEqual(px(x, y), 0, "ring at (\(x), \(y))") }
        for (x, y) in [(c, 50), (c, d - 51), (8, c), (d - 9, c)] { XCTAssertEqual(px(x, y), 255, "clear inside the ring at (\(x), \(y))") }
        XCTAssertNotNil(bmp.inkBounds(rows: (c - 11)..<(c + 11)), "date row through the centre")
        XCTAssertNotNil(bmp.inkBounds(rows: (d - 36)..<(d - 5)), "office name and serial along the lower arc")
        XCTAssertNotNil(bmp.inkBounds(rows: 4..<36), "place name along the upper arc")
        for y in 116..<144 {
            for x in 80..<112 { XCTAssertEqual(px(x, y), 255, "empty between the date and the lower arc at (\(x), \(y))") }
        }
    }

    func testLayoutWithPostmarkPutsLetterheadLeftAndStampTopRight() {
        let pm = Postmark(region: "中国互联网", office: "云上邮局", serial: "1", date: sampleDate)
        let layout = Letter(id: 7, from: "张三", to: "李四", body: "见字如面。", date: sampleDate).layout(postmark: pm)
        XCTAssertEqual(layout.elements.first, .postmark(pm, x: 352, y: 12))
        let t = texts(layout)
        XCTAssertEqual(t.first { $0.y == 16 }?.s, "No. 0007")
        XCTAssertEqual(t.first { $0.y == 48 }?.font, .large, "sender fits beside the stamp in the 32-dot font")
        XCTAssertEqual(t.first { $0.y == 88 }?.s, "January 15, 2027", "English date follows the sender")
        let recipient = try! XCTUnwrap(t.first { $0.y == 220 })
        XCTAssertEqual(recipient.s, "致 李四")
        XCTAssertEqual(recipient.x + recipient.font.advance(recipient.s), 546)
        XCTAssertTrue(rules(layout).contains(.rule(x0: 30, x1: 546, y: 256, width: 2)))
        XCTAssertEqual(t.first { $0.y == 270 }?.s, "见字如面。")
        for item in t where item.y < 204 {
            XCTAssertLessThanOrEqual(item.x + item.font.advance(item.s), 336, "'\(item.s)' must not run into the stamp")
        }
    }

    func testLongSenderWrapsBesidePostmark() {
        let pm = Postmark(date: sampleDate)
        let long = String(repeating: "名", count: 16)
        let layout = Letter(id: 1, from: long, to: "你", body: "一", date: sampleDate).layout(postmark: pm)
        let senderLines = texts(layout).filter { $0.y >= 48 && $0.y < 120 && $0.font == .regular }
        XCTAssertEqual(senderLines.count, 2, "16 chars do not fit beside the stamp on one line")
        XCTAssertEqual(senderLines.map(\.s).joined(), long)
        for line in senderLines { XCTAssertLessThanOrEqual(30 + line.font.advance(line.s), 336) }
        XCTAssertEqual(texts(layout).first { $0.s == "January 15, 2027" }?.y, 120, "date follows the wrapped sender")
    }

    func testPrintJobEmbedsPostmarkAsBitmapRegion() {
        let layout = Letter(id: 1, from: "a", to: "b", body: "一").layout(postmark: Postmark(date: sampleDate))
        let job = String(decoding: Letter.printJob(layout, continuous: true, tearFeed: 94), as: UTF8.self)
        XCTAssertTrue(job.contains("EG 24 192 352 12 "), "192-dot stamp = 24 bytes wide at (352, 12)")
    }

    // MARK: - Postmark chosen by the sender / agent docs

    func testNormalizeAcceptsAndBoundsPostmarkTexts() {
        let ok = Letter.normalize(from: "a", to: "b", body: "一", postmark: (region: " 北京邮政🌟 ", office: "泰达MSD", serial: "2"), defaultTo: "你", maxBody: 10)
        guard case let .success(l) = ok else { return XCTFail("expected success") }
        XCTAssertEqual(l.postmarkRegion, "北京邮政", "trimmed, emoji dropped")
        XCTAssertEqual(l.postmarkOffice, "泰达MSD")
        XCTAssertEqual(l.postmarkSerial, "2")

        func err(_ pm: (region: String?, office: String?, serial: String?)) -> Letter.ValidationError? {
            if case let .failure(e) = Letter.normalize(from: nil, to: nil, body: "一", postmark: pm, defaultTo: "你", maxBody: 10) { return e }
            return nil
        }
        XCTAssertEqual(err((String(repeating: "名", count: 7), nil, nil)), .postmarkRegionTooLong(max: 6))
        XCTAssertEqual(err((nil, String(repeating: "所", count: 6), nil)), .postmarkOfficeTooLong(max: 5))
        XCTAssertEqual(err((nil, nil, "1234")), .postmarkSerialInvalid)
        XCTAssertEqual(err((nil, nil, "1号")), .postmarkSerialInvalid)
        XCTAssertNil(err((String(repeating: "名", count: 6), String(repeating: "所", count: 5), "A1")))

        let lenient = Letter.normalize(from: nil, to: nil, body: "一", postmark: (String(repeating: "名", count: 12), String(repeating: "所", count: 7), "x1-2"),
                                       defaultTo: "你", maxBody: 10, lenient: true)
        guard case let .success(t) = lenient else { return XCTFail("expected success") }
        XCTAssertEqual(t.postmarkRegion?.count, 6)
        XCTAssertEqual(t.postmarkOffice?.count, 5)
        XCTAssertEqual(t.postmarkSerial, "x12")

        guard case let .success(none) = Letter.normalize(from: nil, to: nil, body: "一", defaultTo: "你", maxBody: 10) else { return XCTFail() }
        XCTAssertNil(none.postmarkRegion)
        XCTAssertNil(none.postmarkOffice)
        XCTAssertNil(none.postmarkSerial)
    }

    func testLongestPostmarkTextsStayOffTheHorizontalAxis() {
        let pm = Postmark(region: String(repeating: "名", count: 6), office: String(repeating: "所", count: 5), serial: "12", date: sampleDate)
        let bmp = pm.bitmap()
        // 3 and 9 o'clock, between the date line (x 27–165) and the ring: the arcs may approach but not reach them.
        for y in 92..<100 {
            for x in Array(8..<26) + Array(167..<184) {
                XCTAssertEqual(bmp.gray[y * bmp.width + x], 255, "ink at (\(x), \(y)): the arc crossed the horizontal axis")
            }
        }
    }

    func testAgentDocsAndOpenAPIDescribeTheLiveConfig() {
        var config = LetterServer.Config()
        config.defaultTo = "sky"
        config.maxBodyChars = 300
        config.limits = .init(perIPInterval: 30, globalInterval: 3, dailyTotal: 20, dailyPerIP: 2)
        let docs = LetterServer.agentDocs(baseURL: "https://box.example.ts.net", config: config)
        XCTAssertTrue(docs.contains("POST https://box.example.ts.net/api/letter"))
        XCTAssertTrue(docs.contains("≤300 字"))
        XCTAssertTrue(docs.contains("间隔 ≥ 30 秒；每人每天 ≤ 2 封；全天合计 ≤ 20 封"))
        XCTAssertTrue(docs.contains(#""region": "上环地名（可选，≤6 字，默认 中国邮政）""#))
        XCTAssertTrue(docs.contains(#""office": "下环局所名（可选，≤5 字，默认 泰达MSD）""#))
        XCTAssertTrue(docs.contains("提交即打印，无法撤回"))
        config.postmarkOffice = nil
        XCTAssertFalse(LetterServer.agentDocs(baseURL: "http://x", config: config).contains("postmark"), "no postmark section when the stamp is off")

        let openapi = LetterServer.openAPIDocument(baseURL: "https://box.example.ts.net", config: config)
        let paths = try! XCTUnwrap(openapi["paths"] as? [String: Any])
        XCTAssertEqual(Set(paths.keys), ["/api/letter", "/api/preview", "/api/status", "/healthz"])
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: openapi, options: [.withoutEscapingSlashes]), as: UTF8.self)
        XCTAssertTrue(json.contains(#""maxLength":300"#))
        XCTAssertTrue(json.contains("https://box.example.ts.net"))
    }

    // MARK: - HTTP

    func testHTTPRequestParsing() {
        let raw = Data("POST /api/letter?x=1 HTTP/1.1\r\nHost: a.b\r\nX-Forwarded-For: 203.0.113.7, 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: 7\r\n\r\n{\"a\":1}".utf8)
        guard case let .complete(req) = HTTPRequest.parse(raw, remoteAddress: "127.0.0.1") else { return XCTFail("should parse") }
        XCTAssertEqual(req.method, "POST")
        XCTAssertEqual(req.path, "/api/letter")
        XCTAssertEqual(req.headers["content-type"], "application/json")
        XCTAssertEqual(req.body, Data("{\"a\":1}".utf8))
        XCTAssertEqual(req.clientIP, "203.0.113.7", "first X-Forwarded-For hop wins behind a proxy")

        guard case .incomplete = HTTPRequest.parse(raw.dropLast(3), remoteAddress: "x") else { return XCTFail("body not complete yet") }
        guard case .incomplete = HTTPRequest.parse(Data("GET / HTTP/1.1\r\n".utf8), remoteAddress: "x") else { return XCTFail("headers not complete yet") }
        guard case .malformed = HTTPRequest.parse(Data("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8), remoteAddress: "x") else { return XCTFail("chunked unsupported") }
        guard case .malformed = HTTPRequest.parse(Data("POST / HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n".utf8), remoteAddress: "x") else { return XCTFail("oversized body rejected") }

        let cf = Data("GET / HTTP/1.1\r\nCF-Connecting-IP: 198.51.100.9\r\n\r\n".utf8)
        guard case let .complete(cfReq) = HTTPRequest.parse(cf, remoteAddress: "127.0.0.1") else { return XCTFail() }
        XCTAssertEqual(cfReq.clientIP, "198.51.100.9")
        let plain = Data("GET /api/status HTTP/1.1\r\n\r\n".utf8)
        guard case let .complete(p) = HTTPRequest.parse(plain, remoteAddress: "10.0.0.3") else { return XCTFail() }
        XCTAssertEqual(p.clientIP, "10.0.0.3", "without proxy headers the peer address is used")
        XCTAssertEqual(p.body.count, 0)
    }

    func testHTTPResponseSerializesWithCORSAndLength() {
        let res = HTTPResponse.json(["ok": true], status: 202)
        let s = String(decoding: res.serialized(corsOrigin: "https://fe.example"), as: UTF8.self)
        XCTAssertTrue(s.hasPrefix("HTTP/1.1 202 Accepted\r\n"))
        XCTAssertTrue(s.contains("Access-Control-Allow-Origin: https://fe.example\r\n"))
        XCTAssertTrue(s.contains("Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"))
        XCTAssertTrue(s.contains("Content-Length: \(res.body.count)\r\n"))
        XCTAssertTrue(s.hasSuffix(String(decoding: res.body, as: UTF8.self)))
        let opts = HTTPResponse(status: 204, headers: [:], body: Data()).serialized(corsOrigin: "*")
        XCTAssertTrue(String(decoding: opts, as: UTF8.self).hasPrefix("HTTP/1.1 204 No Content\r\n"))
    }

    // MARK: - Rate limits

    func testRateLimiterEnforcesIntervals() {
        var l = RateLimiter(limits: .init(perIPInterval: 60, globalInterval: 3, dailyTotal: 50, dailyPerIP: 3))
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertNil(l.check(ip: "a", now: t0))
        l.record(ip: "a", now: t0)
        let sameVisitor = l.check(ip: "a", now: t0.addingTimeInterval(10))
        XCTAssertEqual(sameVisitor?.retryAfter, 50, "same visitor must wait the per-IP interval")
        XCTAssertEqual(sameVisitor?.message, "寄得太快啦，50 秒后再写下一封吧", "the visitor's own rule is reported before the global one")
        XCTAssertEqual(l.check(ip: "b", now: t0.addingTimeInterval(1))?.retryAfter, 2, "everyone shares the global interval")
        XCTAssertNil(l.check(ip: "b", now: t0.addingTimeInterval(3)))
        XCTAssertNil(l.check(ip: "a", now: t0.addingTimeInterval(60)))
    }

    func testRateLimiterDailyCaps() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC")!
        var l = RateLimiter(limits: .init(perIPInterval: 0, globalInterval: 0, dailyTotal: 3, dailyPerIP: 2), calendar: utc)
        let start = utc.dateInterval(of: .day, for: Date(timeIntervalSince1970: 1_800_000_000))!.start

        for i in 1...2 {
            XCTAssertNil(l.check(ip: "a", now: start.addingTimeInterval(Double(60 * i))))
            l.record(ip: "a", now: start.addingTimeInterval(Double(60 * i)))
        }
        XCTAssertEqual(l.check(ip: "a", now: start.addingTimeInterval(200))?.retryAfter, 86_200, "per-IP daily cap, waits for next day")
        XCTAssertNil(l.check(ip: "b", now: start.addingTimeInterval(200)))
        l.record(ip: "b", now: start.addingTimeInterval(200))
        XCTAssertEqual(l.check(ip: "b", now: start.addingTimeInterval(201))?.retryAfter, 86_199)
        XCTAssertNotNil(l.check(ip: "c", now: start.addingTimeInterval(202)), "global daily cap applies to new visitors too")
        XCTAssertEqual(l.countToday(now: start.addingTimeInterval(202)), 3)

        XCTAssertNil(l.check(ip: "a", now: start.addingTimeInterval(86_401)), "a new day resets the caps")
        XCTAssertEqual(l.countToday(now: start.addingTimeInterval(86_401)), 0)
    }

    func testSeededStampsCountOnlyTowardGlobalDaily() {
        var l = RateLimiter(limits: .init(perIPInterval: 0, globalInterval: 0, dailyTotal: 2, dailyPerIP: 2), seed: [Date()])
        XCTAssertNil(l.check(ip: "a", now: Date()), "archived letters carry no ip, so a visitor's own cap is untouched")
        l.record(ip: "a", now: Date())
        XCTAssertNotNil(l.check(ip: "b", now: Date()), "but they do count toward the global daily total")
        XCTAssertEqual(l.countToday(now: Date()), 2)
    }

    // MARK: - Archive

    func testArchiveKeepsNumberingAndDates() {
        let dir = NSTemporaryDirectory() + "/hanyin-test-\(UUID().uuidString)"
        try! FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let d = Date()
        try! enc.encode(Letter(id: 7, from: "a", to: "b", body: "c", date: d)).write(to: URL(fileURLWithPath: dir + "/0007.json"))
        try! enc.encode(Letter(id: 12, from: "a", to: "b", body: "c", date: d)).write(to: URL(fileURLWithPath: dir + "/0012.json"))
        try? Data().write(to: URL(fileURLWithPath: dir + "/0012.png"))
        XCTAssertEqual(LetterServer.highestArchivedID(in: dir), 12)
        XCTAssertEqual(LetterServer.archivedDates(in: dir).count, 2)
        XCTAssertEqual(LetterServer.highestArchivedID(in: dir + "/missing"), 0)
        XCTAssertEqual(LetterServer.archivedDates(in: dir + "/missing"), [])
    }
}
