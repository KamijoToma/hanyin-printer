import Foundation
import CoreGraphics
import ImageIO
import Darwin
import HanyinCore

// MARK: - Clean CLI argument parser

struct ParsedArgs {
    var values: [String: String] = [:]
    var multi: [String: [String]] = [:]
    var flags: Set<String> = []
    var positionals: [String] = []

    static let valueFlags: Set<String> = [
        "--name", "--width", "--port", "--tail-feed", "--tear-feed",
        "--text", "--image", "--copies", "--threshold", "--preview", "--font",
        "--host", "--api-port", "--to", "--max-chars", "--rate", "--daily", "--daily-ip", "--archive", "--cors",
        "--postmark-region", "--postmark-office",
    ]
    static let multiFlags: Set<String> = ["--native"]
    static let boolFlags: Set<String> = ["--label-paper", "--preview-only", "--help", "-h", "--demo", "--no-print", "--no-postmark"]

    init(_ raw: [String]) {
        var i = 0
        var afterDashDash = false
        while i < raw.count {
            let a = raw[i]
            if afterDashDash {
                positionals.append(a)
            } else if a == "--" {
                afterDashDash = true
            } else if Self.valueFlags.contains(a), i + 1 < raw.count {
                values[String(a.dropFirst(2))] = raw[i + 1]
                i += 1
            } else if Self.multiFlags.contains(a), i + 1 < raw.count {
                multi[String(a.dropFirst(2)), default: []].append(raw[i + 1])
                i += 1
            } else if Self.boolFlags.contains(a) {
                flags.insert(a)
            } else {
                positionals.append(a)
            }
            i += 1
        }
    }

    func str(_ key: String, _ fallback: String? = nil) -> String? { values[key] ?? fallback }
    func int(_ key: String, _ fallback: Int) -> Int { values[key].flatMap(Int.init) ?? fallback }
    func flag(_ name: String) -> Bool { flags.contains(name) }
}

func printUsage() {
    print("""
    汉印 HM-A300 / HM-A300E 蓝牙热敏打印机驱动 (CPCL over BLE，支持原生中文流式日志)

    构建后可在项目根目录使用 ./hanyin：

    1) 常驻流式打印服务（蓝牙常驻连接，多次提交接在同一卷纸上连续打印）
      ./hanyin serve [--port 19100] [--name HM-A300] [--tail-feed 0] [--tear-feed 94] [--label-paper]
         --tail-feed <点>   每条日志后额外正送纸点数 (默认 0 = 紧凑连续流；设为 tear 值即每次打完可撕)
         --tear-feed <点>   tear 命令默认送纸点数 (默认 94)

    2) 提交任务到运行中的服务（默认走原生 GBK 点阵中文，单条 <0.2s）
      ./hanyin send "第一条日志"
      ./hanyin send '{"text":"大字号标题","font":4,"timestamp":false}'
      ./hanyin send '{"image":"/path/pic.png","width":576}'
      tail -f app.log | ./hanyin pipe      实时逐行转发 stdin（状态输出到 stderr，不污染管道）

    3) 送纸与撕纸（把藏在打印头与蓝边之间的纸正送出来，绝不回退）
      ./hanyin tear [点数]       默认使用 tear_feed（94 点）
      ./hanyin feed <点数>       正送纸指定点数
      ./hanyin send '{"set_tear_feed":94}'
      ./hanyin send '{"set_tail_feed":0}'

    4) 单次直连打印图像 / 图文混排（服务未运行时；服务占用蓝牙时优先用 send）
      ./hanyin demo [--preview out.png] [--preview-only]
      ./hanyin print --text "你好" [--image a.png] [--width 576] [--copies 1] [--preview out.png]
      ./hanyin print --image a.png [--threshold 128]
         --preview-only      只在本地渲染保存 PNG，不连接打印机
         --label-paper       标签纸模式 (使用 FORM 定位缝隙)，默认连续收据纸模式

    5) 单页刻度校准（校准打印头到撕纸口/蓝边的距离）
      ./hanyin calibrate
         打印 1..12 编号刻度并停在页尾；随后正对撕纸口拍照（不要撕纸），运行：
         python3 tools/calibrate_photo.py 照片.HEIC --tick-band X0 X1 --ks 1,2,...

    6) 网友来信 API（经典英文抬头信排版；前端独立，默认只绑本机回环，用 tailscale funnel 暴露）
      ./hanyin letter [--api-port 8080] [--to 你的名字] [--max-chars 500]
                      [--rate 60] [--daily 50] [--daily-ip 3] [--archive letters] [--cors *] [--no-print]
                      [--postmark-region 中国邮政] [--postmark-office 泰达MSD] [--no-postmark]
         --api-port <端口>  API 监听端口 (默认 8080)；--host 默认 127.0.0.1
         --to <名字>       接收人默认值 (默认 "你")
         --rate <秒>       同一访客两封信的最小间隔 (默认 60)
         --daily <封>      全天最多打印 (默认 50)；--daily-ip <封> 每人每天最多 (默认 3)
         --no-print        试运行：不连打印机、不打印，只做校验/限流/存档 (无需蓝牙权限)
         --postmark-region <地名>  邮戳上环地名 (默认 "中国邮政"，最多 6 字)
         --postmark-office <局所>  邮戳下环局所名 (默认 "泰达MSD"，最多 5 字)；--no-postmark 不盖章
         版式全部使用打印机原生点阵字体 (font 7/4/3，GB18030)；只有邮戳是位图
         每封信结尾自动送纸 tear_feed 点，打完即可撕下。对外：tailscale funnel --bg 8080

    通用选项:
      --name <前缀>   蓝牙名称前缀 (默认自动匹配 HM-A300 / HPRT / A300E)
      --width <dots>  打印宽度点数 (默认 576，适配 80mm 纸卷的 72mm 可打印宽度)
      --port <port>   本机服务端口 (默认 19100)
    """)
}

let parsed = ParsedArgs(Array(CommandLine.arguments.dropFirst()))
if parsed.flag("--help") || parsed.flag("-h") || parsed.positionals.isEmpty {
    printUsage()
    exit(0)
}

let cmd = parsed.positionals[0]
let cmdArgs = Array(parsed.positionals.dropFirst())
let namePrefix = parsed.str("name")
let widthDots = parsed.int("width", 576)
let continuous = !parsed.flag("label-paper")
let port = UInt16(clamping: parsed.int("port", 19100))
let tailFeed = parsed.int("tail-feed", 0)
let tearFeed = parsed.int("tear-feed", 94)

func directRunJobs(_ jobs: [Data], tailWait: Double = 3.0) -> Bool {
    let printer = HPRTPrinter(namePrefix: namePrefix, continuousPaper: continuous)
    print("正在扫描并连接打印机...")
    guard printer.connectAndWait(timeout: 20) else {
        print("连接打印机失败（若常驻服务正在运行占用蓝牙，请改用 ./hanyin send 或先停止服务）。")
        return false
    }
    Thread.sleep(forTimeInterval: 0.4)
    var ok = true
    for j in jobs {
        if !printer.write(j, withResponse: true) { ok = false; break }
        Thread.sleep(forTimeInterval: 0.4)
    }
    Thread.sleep(forTimeInterval: tailWait)
    printer.disconnect()
    return ok
}

/// Stream raw stdin bytes line-by-line (unbuffered `read` so `tail -f` flushes immediately without waiting for EOF or 4KB).
func streamStdinLines(_ handle: (String) -> Void) {
    var pending = Data()
    var chunk = [UInt8](repeating: 0, count: 8192)
    while true {
        let n = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
        if n <= 0 {
            if !pending.isEmpty, let s = String(data: pending, encoding: .utf8) {
                handle(s.trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
            }
            break
        }
        pending.append(contentsOf: chunk[0..<n])
        while let nl = pending.firstIndex(of: 0x0A) {
            let lineData = pending.subdata(in: 0..<nl)
            pending.removeSubrange(0...nl)
            let s = String(data: lineData, encoding: .utf8) ?? ""
            handle(s.trimmingCharacters(in: CharacterSet(charactersIn: "\r")))
        }
    }
}

switch cmd {
case "serve":
    let server = PrintServer(
        port: port, namePrefix: namePrefix, widthDots: widthDots,
        continuous: continuous, tailFeedDots: tailFeed, tearFeedDots: tearFeed
    )
    server.run()

case "letter":
    var letterConfig = LetterServer.Config()
    letterConfig.host = parsed.str("host") ?? letterConfig.host
    letterConfig.port = UInt16(clamping: parsed.int("api-port", 8080))
    letterConfig.defaultTo = parsed.str("to") ?? letterConfig.defaultTo
    letterConfig.maxBodyChars = parsed.int("max-chars", letterConfig.maxBodyChars)
    letterConfig.limits = RateLimiter.Limits(
        perIPInterval: TimeInterval(parsed.int("rate", 60)),
        globalInterval: letterConfig.limits.globalInterval,
        dailyTotal: parsed.int("daily", letterConfig.limits.dailyTotal),
        dailyPerIP: parsed.int("daily-ip", letterConfig.limits.dailyPerIP)
    )
    letterConfig.archiveDir = parsed.str("archive") ?? letterConfig.archiveDir
    letterConfig.tearFeedDots = tearFeed
    letterConfig.continuous = continuous
    letterConfig.corsOrigin = parsed.str("cors") ?? letterConfig.corsOrigin
    letterConfig.postmarkRegion = parsed.str("postmark-region") ?? letterConfig.postmarkRegion
    if parsed.flag("--no-postmark") {
        letterConfig.postmarkOffice = nil
    } else if let office = parsed.str("postmark-office") {
        letterConfig.postmarkOffice = office
    }
    if let office = letterConfig.postmarkOffice, office.count > Postmark.maxOfficeLength {
        print("--postmark-office 最多 \(Postmark.maxOfficeLength) 个字，收到 \(office.count) 个")
        exit(2)
    }
    if letterConfig.postmarkRegion.count > Postmark.maxRegionLength {
        print("--postmark-region 最多 \(Postmark.maxRegionLength) 个字，收到 \(letterConfig.postmarkRegion.count) 个")
        exit(2)
    }
    let printServer: PrintServer? = parsed.flag("--no-print") ? nil : PrintServer(
        port: port, namePrefix: namePrefix, widthDots: widthDots,
        continuous: continuous, tailFeedDots: tailFeed, tearFeedDots: tearFeed
    )
    LetterServer(printServer: printServer, config: letterConfig).run()

case "send":
    let msg = cmdArgs.joined(separator: " ")
    guard !msg.isEmpty else {
        print("用法: ./hanyin send \"日志文本\" 或 ./hanyin send '{\"text\":\"...\"}'")
        exit(2)
    }
    let client = ServerClient(port: port)
    if let reply = client.request(msg) {
        print(reply)
        exit(reply.hasPrefix("OK") ? 0 : 1)
    } else {
        print("无法连接到打印服务 127.0.0.1:\(port)。请先运行: ./hanyin serve")
        exit(2)
    }

case "pipe":
    let client = ServerClient(port: port)
    var failed = false
    streamStdinLines { line in
        guard !line.isEmpty else { return }
        if let reply = client.request(line), reply.hasPrefix("OK") {
            // Keep stdout clean for pipeline chaining; quiet on success.
        } else {
            let msg = "发送失败（服务未运行或返回错误）: \(line.prefix(60))\n"
            FileHandle.standardError.write(msg.data(using: .utf8)!)
            failed = true
        }
    }
    client.close()
    exit(failed ? 1 : 0)

case "tear":
    let explicit = cmdArgs.first.flatMap(Int.init)
    var json = "{\"tear\":true}"
    if let d = explicit { json = "{\"tear\":true,\"dots\":\(d)}" }
    let client = ServerClient(port: port)
    if let reply = client.request(json) {
        print(reply)
        exit(reply.hasPrefix("OK") ? 0 : 1)
    }
    let d = explicit ?? tearFeed
    print("打印服务未运行，直接连接蓝牙送纸 \(d) 点...")
    let est = max(2.5, Double(d) / 8.0 / 30.0 + 1.5)
    let ok = directRunJobs([CPCL.feedJob(dots: d, continuous: continuous, width: widthDots)], tailWait: est)
    exit(ok ? 0 : 1)

case "feed":
    let dots = cmdArgs.first.flatMap(Int.init) ?? 120
    let client = ServerClient(port: port)
    if let reply = client.request("{\"feed\":\(dots)}") {
        print(reply)
        exit(reply.hasPrefix("OK") ? 0 : 1)
    }
    let est = max(2.5, Double(dots) / 8.0 / 30.0 + 1.5)
    let ok = directRunJobs([CPCL.feedJob(dots: dots, continuous: continuous, width: widthDots)], tailWait: est)
    exit(ok ? 0 : 1)

case "calibrate":
    let job = CPCL.calibrationJob(continuous: continuous)
    let hex = job.map { String(format: "%02x", $0) }.joined()
    let client = ServerClient(port: port)
    var sent = false
    if let reply = client.request("{\"cpcl_hex\":\"\(hex)\",\"tail_feed\":0}"), reply.hasPrefix("OK") {
        print("已通过常驻服务发送单页 1..12 校准刻度。")
        sent = true
    } else {
        sent = directRunJobs([job], tailWait: 6.0)
    }
    guard sent else { exit(1) }
    print("""
    校准尺正在走纸打印，完成后：
      1. 确认打印机面板「停止位置」为 0，不要撕纸，正对纸面与蓝挡条拍一张清晰照片；
      2. 运行工具计算精确参数：
         python3 tools/calibrate_photo.py 照片.HEIC --tick-band X0 X1 --ks 1,2,3,... --y-range Y0 Y1
         （也可以用 --auto 自动寻找刻度区域，或见 README 校准章节）
    """)
    exit(0)

case "demo", "print", "preview":
    var jobs: [Data] = []
    var previewBmp: MonoBitmap? = nil

    if cmd == "demo" || parsed.flag("--demo") {
        let (job, bmp) = CPCL.demoLabel(text: parsed.str("text"), imagePath: parsed.str("image"), width: min(widthDots, 576), continuous: continuous)
        jobs.append(job)
        previewBmp = bmp
    }

    if cmd == "print" || cmd == "preview" {
        let t = parsed.str("text")
        let img = parsed.str("image")
        let threshold = parsed.str("threshold").flatMap(Double.init)
        if let t, let img {
            guard let (d, bmp) = CPCL.mixedLabelJob(text: t, imagePath: img, width: widthDots, continuous: continuous) else {
                print("无法读取图片: \(img)")
                exit(3)
            }
            jobs.append(d)
            previewBmp = bmp
        } else if let img {
            guard let (d, bmp) = CPCL.imageJob(path: img, width: widthDots, threshold: threshold, continuous: continuous) else {
                print("无法读取图片: \(img)")
                exit(3)
            }
            jobs.append(d)
            previewBmp = bmp
        } else if let t {
            let (d, bmp) = CPCL.logBlock(text: t, width: widthDots, continuous: continuous)
            jobs.append(d)
            previewBmp = bmp
        }
        for n in parsed.multi["native"] ?? [] {
            jobs.append(CPCL.nativeLogJob(text: n, font: 7, timestamp: false, width: widthDots, continuous: continuous))
        }
        if jobs.isEmpty {
            let (d, bmp) = CPCL.logBlock(text: "自定义打印测试", width: widthDots, continuous: continuous)
            jobs.append(d)
            previewBmp = bmp
        }
    }

    if let path = parsed.str("preview") {
        previewBmp?.savePNG(path: path)
        print("预览图已保存: \(path)")
    }

    if parsed.flag("preview-only") || cmd == "preview" {
        if parsed.str("preview") == nil, let bmp = previewBmp {
            let defaultPath = "preview.png"
            bmp.savePNG(path: defaultPath)
            print("预览图已保存: \(defaultPath)")
        }
        exit(0)
    }

    var ok = true
    let printer = HPRTPrinter(namePrefix: namePrefix, continuousPaper: continuous)
    print("正在扫描并连接打印机...")
    guard printer.connectAndWait(timeout: 20) else {
        print("连接打印机失败（若常驻服务正在运行占用蓝牙，请改用 ./hanyin send 或先停止服务）。")
        exit(2)
    }
    for (i, job) in jobs.enumerated() {
        print("发送打印任务 \(i + 1)/\(jobs.count): \(job.count) 字节...")
        if !printer.write(job, withResponse: true) { ok = false; break }
        Thread.sleep(forTimeInterval: 0.5)
    }
    Thread.sleep(forTimeInterval: 1.5)
    printer.disconnect()
    print(ok ? "打印任务已发送完成。" : "打印发送失败。")
    exit(ok ? 0 : 1)

default:
    print("未知子命令: \(cmd)\n")
    printUsage()
    exit(1)
}
