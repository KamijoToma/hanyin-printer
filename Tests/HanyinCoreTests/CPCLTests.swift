import XCTest
@testable import HanyinCore

final class CPCLTests: XCTestCase {
    private func utf8String(_ data: Data) -> String {
        // Lossy decoding keeps ASCII headers readable even when GBK payloads are non-UTF8.
        String(decoding: data, as: UTF8.self)
    }

    /// Extract raw byte payloads of every `TEXT ...` command inside a job (handles non-UTF8 GBK bytes).
    private func extractTextPayloads(_ data: Data) -> [[UInt8]] {
        let sep = Data([0x0D, 0x0A])
        var payloads: [[UInt8]] = []
        var rest = data
        while let r = rest.range(of: sep) {
            let line = rest.subdata(in: 0..<r.lowerBound)
            rest = rest.subdata(in: r.upperBound..<rest.count)
            if line.starts(with: Data("TEXT ".utf8)) {
                // Split into at most 6 space-separated parts: TEXT, font, rot, x, y, payload
                var parts: [Data] = []
                var current = Data()
                for b in line {
                    if b == 0x20 && parts.count < 5 {
                        parts.append(current)
                        current = Data()
                    } else {
                        current.append(b)
                    }
                }
                parts.append(current)
                if parts.count == 6 {
                    payloads.append([UInt8](parts[5]))
                }
            }
        }
        return payloads
    }

    func testGBKEncodingUsesGB18030Constant() {
        // Regression: wrong constant 0x0630 returns nil Data and produces blank prints.
        let hex = String("中文".gbkData().map { String(format: "%02x", $0) }.joined())
        XCTAssertEqual(hex, "d6d0cec4")
        XCTAssertEqual("ABC".gbkData(), Data("ABC".utf8))
    }

    func testContinuousOmitsFORMButLabelModeKeepsIt() {
        let bmp = MonoBitmap(width: 576, height: 64)
        let cont = CPCL.stripJob(packedBMP: bmp, continuous: true)
        let sCont = utf8String(cont)
        XCTAssertTrue(sCont.contains("PRESENT-AT 0 0\r\n"))
        XCTAssertTrue(sCont.hasSuffix("PRINT\r\n"))
        XCTAssertFalse(sCont.contains("FORM"))

        let label = CPCL.stripJob(packedBMP: bmp, continuous: false)
        let sLabel = utf8String(label)
        XCTAssertTrue(sLabel.hasSuffix("FORM\r\nPRINT\r\n"))
    }

    func testTailFeedAddsRealBlankRowsToBitmapHeight() {
        let bmp = MonoBitmap(width: 576, height: 64)
        let job = utf8String(CPCL.stripJob(packedBMP: bmp, continuous: true, tailFeed: 32))
        // Height becomes 64 + 32 = 96, and EG header height matches job height.
        XCTAssertTrue(job.contains("! 0 200 200 96 1\r\n"))
        XCTAssertTrue(job.contains("EG 72 96 0 0 "))
    }

    func testFeedJobUsesRealEGWhiteRows() {
        let job = utf8String(CPCL.feedJob(dots: 94, continuous: true))
        XCTAssertTrue(job.contains("! 0 200 200 94 1\r\n"))
        XCTAssertTrue(job.contains("EG 1 94 0 0 "))
        XCTAssertFalse(job.contains("FORM"))
        // Extract hex body between "EG 1 94 0 0 " and "\r\n"
        guard let start = job.range(of: "EG 1 94 0 0 ")?.upperBound,
              let end = job.range(of: "\r\n", range: start..<job.endIndex)?.lowerBound else {
            return XCTFail("missing EG payload bounds")
        }
        let hexBody = String(job[start..<end])
        XCTAssertEqual(hexBody.count, 94 * 2)
        XCTAssertTrue(hexBody.allSatisfy { $0 == "0" })
    }

    func testNativeLogJobEncodesChineseAndFills80mmWidth() {
        // Font 7 CJK advance is 24 dots, maxW for width 576 is 576 - 18 - 24 = 534 dots.
        // 22 CJK chars = 528 dots -> must fit on one single line (previously wrapped early).
        let line22 = String(repeating: "汉", count: 22)
        let job22 = CPCL.nativeLogJob(text: line22, font: 7, timestamp: false, width: 576, continuous: true)
        let payloads22 = extractTextPayloads(job22)
        XCTAssertEqual(payloads22.count, 1, "22 Chinese chars should fit on one line on 80mm roll")
        XCTAssertEqual(payloads22[0], Array(line22.gbkData()))
        XCTAssertTrue(utf8String(job22).contains("COUNTRY CHINA\r\n"))

        // 24 CJK chars = 576 dots > 534 -> must wrap to 2 lines.
        let line24 = String(repeating: "汉", count: 24)
        let payloads24 = extractTextPayloads(CPCL.nativeLogJob(text: line24, font: 7, timestamp: false, width: 576))
        XCTAssertEqual(payloads24.count, 2)
    }

    func testKinsokuKeepsClosingPunctuationOffLineStart() {
        // Build line that nearly fills width and then ends with "。" so naive wrap would orphan "。".
        // 22 chars * 24 = 528; add another char + "。" triggers wrap right before "。" depending on layout.
        let body = String(repeating: "测", count: 22) + "试字测试。"
        let job = CPCL.nativeLogJob(text: body, font: 7, timestamp: false, width: 576)
        let payloads = extractTextPayloads(job)
        XCTAssertFalse(payloads.isEmpty)
        var joined = [UInt8]()
        for p in payloads {
            XCTAssertFalse(p.isEmpty)
            // GBK for "。" starts with 0xA1
            XCTAssertFalse(p.first == 0xA1 && p.count >= 2 && p[1] == 0xA3, "punctuation '。' must not start a new line")
            joined.append(contentsOf: p)
        }
        XCTAssertEqual(Data(joined), body.gbkData(), "joined line payloads must equal full original text")
    }

    func testCalibrationJobGeometry() {
        let job = utf8String(CPCL.calibrationJob(continuous: true))
        XCTAssertTrue(job.contains("! 0 200 200 968 1\r\n"))
        XCTAssertTrue(job.contains("LINE 20 80 150 80 4\r\n"))
        XCTAssertTrue(job.contains("LINE 20 880 150 880 4\r\n"))
        XCTAssertTrue(job.contains("12-END"))
        XCTAssertTrue(job.hasSuffix("PRINT\r\n"))
        XCTAssertFalse(job.contains("FORM"))
    }

    func testDataFromHexAndStatusDecode() {
        XCTAssertEqual(CPCL.dataFromHex("1b 63 30 00"), Data([0x1B, 0x63, 0x30, 0x00]))
        XCTAssertEqual(HPRTPrinter.describeStatus(Data([0xCC, 0x00, 0x00])), "正常/空闲 (0xCC00)")
        XCTAssertNil(HPRTPrinter.describeStatus(Data([0x01, 0x07])))
    }

    func testDemoLabelRenderOffline() {
        let (job, bmp) = CPCL.demoLabel(width: 576, height: 420)
        XCTAssertEqual(bmp.width, 576)
        XCTAssertEqual(bmp.height, 420)
        XCTAssertGreaterThan(job.count, 10000)
        XCTAssertTrue(utf8String(job.suffix(20)).contains("PRINT"))
    }
}
