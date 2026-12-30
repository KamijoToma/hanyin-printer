import Foundation
import Network
import Darwin

/// Minimal HTTP/1.1 request: enough for the JSON API (GET / POST / OPTIONS with Content-Length bodies).
public struct HTTPRequest {
    public static let maxHeaderBytes = 16_384
    public static let maxBodyBytes = 16_384

    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data
    public let remoteAddress: String

    public enum ParseResult { case incomplete, malformed(String), complete(HTTPRequest) }

    /// Parses one request out of a receive buffer; `incomplete` means more bytes are needed.
    public static func parse(_ buf: Data, remoteAddress: String) -> ParseResult {
        guard let headerEnd = buf.range(of: Data("\r\n\r\n".utf8)) else {
            return buf.count > maxHeaderBytes ? .malformed("request headers too large") : .incomplete
        }
        let headText = String(decoding: buf.subdata(in: buf.startIndex..<headerEnd.lowerBound), as: UTF8.self)
        var headLines = headText.components(separatedBy: "\r\n")
        let requestLine = headLines.removeFirst().split(separator: " ", omittingEmptySubsequences: true)
        guard requestLine.count == 3 else { return .malformed("malformed request line") }
        var headers: [String: String] = [:]
        for line in headLines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[String(line[..<colon]).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        if headers["transfer-encoding"] != nil { return .malformed("chunked bodies are not supported") }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        guard length >= 0, length <= maxBodyBytes else { return .malformed("request body too large") }
        let bodyStart = headerEnd.upperBound
        guard buf.endIndex - bodyStart >= length else { return .incomplete }
        let target = String(requestLine[1])
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"
        return .complete(HTTPRequest(
            method: String(requestLine[0]), path: path, headers: headers,
            body: buf.subdata(in: bodyStart..<(bodyStart + length)), remoteAddress: remoteAddress
        ))
    }

    /// Visitor IP for rate limiting. Behind Tailscale Funnel every connection comes from the local
    /// proxy, which injects the client address, so the proxy headers win over the peer address.
    /// Spoofing is ruled out by binding to loopback (the proxy is the only reachable path).
    public var clientIP: String {
        if let cf = headers["cf-connecting-ip"], !cf.isEmpty { return cf }
        if let first = headers["x-forwarded-for"]?.split(separator: ",").first {
            return first.trimmingCharacters(in: .whitespaces)
        }
        return remoteAddress
    }
}

/// HTTP/1.1 response serialized as one buffer; every response closes the connection.
public struct HTTPResponse {
    public let status: Int
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, headers: [String: String], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }

    static let reasons: [Int: String] = [
        200: "OK", 202: "Accepted", 204: "No Content", 400: "Bad Request", 404: "Not Found",
        405: "Method Not Allowed", 413: "Payload Too Large", 429: "Too Many Requests",
    ]

    public static func text(_ status: Int, _ s: String) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(s.utf8))
    }

    public static func png(_ data: Data) -> HTTPResponse {
        HTTPResponse(status: 200, headers: ["Content-Type": "image/png", "Cache-Control": "no-store"], body: data)
    }

    public static func json(_ obj: [String: Any], status: Int = 200) -> HTTPResponse {
        let body = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json; charset=utf-8", "Cache-Control": "no-store"], body: body)
    }

    /// CORS headers let a separately hosted static frontend call the API directly from the browser.
    public func serialized(corsOrigin: String) -> Data {
        var head = "HTTP/1.1 \(status) \(HTTPResponse.reasons[status] ?? "OK")\r\n"
        for (k, v) in headers.sorted(by: { $0.key < $1.key }) { head += "\(k): \(v)\r\n" }
        head += "Access-Control-Allow-Origin: \(corsOrigin)\r\n"
        head += "Access-Control-Allow-Methods: GET, POST, OPTIONS\r\n"
        head += "Access-Control-Allow-Headers: Content-Type\r\n"
        head += "Access-Control-Max-Age: 86400\r\n"
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}

/// Rate limits for a public print endpoint. Clock-injected and free of side effects so the rules are
/// unit-testable; "daily" means the local calendar day (the owner's paper budget).
public struct RateLimiter {
    public struct Limits: Equatable {
        /// Minimum seconds between two letters from the same visitor.
        public var perIPInterval: TimeInterval
        /// Minimum seconds between any two letters (anti-flood; jobs print serially anyway).
        public var globalInterval: TimeInterval
        /// Letters per day, everyone together.
        public var dailyTotal: Int
        /// Letters per day from one visitor.
        public var dailyPerIP: Int

        public init(perIPInterval: TimeInterval, globalInterval: TimeInterval, dailyTotal: Int, dailyPerIP: Int) {
            self.perIPInterval = perIPInterval
            self.globalInterval = globalInterval
            self.dailyTotal = dailyTotal
            self.dailyPerIP = dailyPerIP
        }
    }

    public struct Denial: Equatable {
        /// Reader-facing message (Chinese, shown by the frontend as-is).
        public let message: String
        public let retryAfter: Int
    }

    public let limits: Limits
    private let calendar: Calendar
    /// (visitor ip, time) of every accepted letter today. Seeded entries carry no ip.
    private(set) var stamps: [(ip: String, date: Date)]

    /// `seed` counts toward the global daily total only (archived letters from before a restart).
    public init(limits: Limits, calendar: Calendar = .current, seed: [Date] = []) {
        self.limits = limits
        self.calendar = calendar
        self.stamps = seed.map { ("", $0) }
    }

    /// Letters accepted today so far.
    public func countToday(now: Date) -> Int {
        let start = calendar.dateInterval(of: .day, for: now)!.start
        return stamps.filter { $0.date >= start && $0.date <= now }.count
    }

    /// Whether `ip` may submit at `now`; returns the denial (message + seconds to wait) otherwise.
    public func check(ip: String, now: Date) -> Denial? {
        let day = calendar.dateInterval(of: .day, for: now)!
        let today = stamps.filter { $0.date >= day.start && $0.date <= now }
        let mine = today.filter { $0.ip == ip }
        func deny(_ message: String, until: Date) -> Denial {
            Denial(message: message, retryAfter: max(1, Int(ceil(until.timeIntervalSince(now)))))
        }
        if today.count >= limits.dailyTotal {
            return deny("今天的信已经打印满 \(limits.dailyTotal) 封啦，明天再来吧", until: day.end)
        }
        if mine.count >= limits.dailyPerIP {
            return deny("你今天已经寄了 \(limits.dailyPerIP) 封啦，明天再来吧", until: day.end)
        }
        if let last = mine.last, now.timeIntervalSince(last.date) < limits.perIPInterval {
            return deny("寄得太快啦，\(Int(ceil(limits.perIPInterval - now.timeIntervalSince(last.date)))) 秒后再写下一封吧",
                        until: last.date.addingTimeInterval(limits.perIPInterval))
        }
        if let last = today.last, now.timeIntervalSince(last.date) < limits.globalInterval {
            return deny("刚刚有人寄出了一封信，稍等几秒再寄", until: last.date.addingTimeInterval(limits.globalInterval))
        }
        return nil
    }

    /// Records an accepted letter and prunes stamps from previous days.
    public mutating func record(ip: String, now: Date) {
        let start = calendar.dateInterval(of: .day, for: now)!.start
        stamps.removeAll { $0.date < start }
        stamps.append((ip, now))
    }
}

/// "Letter box" JSON API: visitors write a letter, the server renders it in classic English header
/// layout and hands the job to the local `PrintServer` (same process, serial queue).
///
/// Guard rails for a public endpoint: field length limits, per-visitor and global rate limits, a daily
/// paper budget, and an on-disk archive (`NNNN.json` + `NNNN.png`) that keeps the numbering and the
/// day's quota across restarts. While the printer is offline, letters wait in `pending` and print
/// as soon as BLE reconnects.
public final class LetterServer {
    public struct Config {
        /// Bind address. Loopback by default: expose it through `tailscale funnel --bg <port>`.
        public var host = "127.0.0.1"
        public var port: UInt16 = 8080
        public var defaultTo = "你"
        public var maxBodyChars = 500
        public var limits = RateLimiter.Limits(perIPInterval: 60, globalInterval: 3, dailyTotal: 50, dailyPerIP: 3)
        public var archiveDir = "letters"
        public var tearFeedDots = 94
        public var continuous = true
        public var corsOrigin = "*"
        /// Postmark texts (upper arc place name, lower-left office); `nil` office prints no postmark.
        public var postmarkRegion = Postmark.defaultRegion
        public var postmarkOffice: String? = Postmark.defaultOffice

        public init() {}
    }

    /// `nil` print server = dry run: letters are limited, archived and previewed, nothing is printed.
    private let printServer: PrintServer?
    private let config: Config
    private let netQueue = DispatchQueue(label: "com.hanyin.letter.net", qos: .userInitiated)
    private let stateQueue = DispatchQueue(label: "com.hanyin.letter.state")
    private var listener: NWListener?

    // Guarded by stateQueue.
    private var nextID: Int
    private var limiter: RateLimiter
    private var pending: [(letterID: Int, job: Data, desc: String)] = []
    private var printedCount = 0

    public init(printServer: PrintServer?, config: Config) {
        self.printServer = printServer
        self.config = config
        self.nextID = Self.highestArchivedID(in: config.archiveDir) + 1
        self.limiter = RateLimiter(limits: config.limits, seed: Self.archivedDates(in: config.archiveDir))
    }

    public func run() -> Never {
        if let ps = printServer {
            ps.start()
        } else {
            installExitHandlers {}
        }
        startHTTP()
        dispatchMain()
    }

    // MARK: HTTP plumbing

    private func startHTTP() {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let port = NWEndpoint.Port(rawValue: config.port)!
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(config.host), port: port)
        do {
            listener = try NWListener(using: params)
        } catch {
            print("监听 API 端口失败: \(error)")
            exit(1)
        }
        listener?.newConnectionHandler = { [weak self] conn in self?.handleConnection(conn) }
        listener?.stateUpdateHandler = { [config, printServer] state in
            if case let .failed(error) = state {
                print("[来信] API 服务错误: \(error)")
                exit(1)
            }
            guard case .ready = state else { return }
            if config.host == "127.0.0.1" || config.host == "::1" || config.host == "localhost" {
                print("[来信] API 已启动: http://\(config.host):\(config.port)  (仅本机回环，对外暴露: tailscale funnel --bg \(config.port))")
            } else {
                print("[来信] API 已启动: 端口 \(config.port) (host=\(config.host))")
                for line in Self.lanAddresses() where !line.hasPrefix("utun") { print("[来信]   http://\(line):\(config.port)") }
            }
            print("[来信]   模式: \(printServer == nil ? "试运行 (--no-print)，不会真正打印" : "打印服务 tcp://127.0.0.1:\(printServer!.port)")")
            print("[来信]   收件人: \(config.defaultTo)  正文上限: \(config.maxBodyChars) 字  限额: 每人 \(config.limits.dailyPerIP) 封/天 (间隔 \(Int(config.limits.perIPInterval))s), 全天 \(config.limits.dailyTotal) 封")
            print("[来信]   存档: \(URL(fileURLWithPath: config.archiveDir).path)  CORS: \(config.corsOrigin)")
            print("[来信]   邮戳: \(config.postmarkOffice.map { "\(config.postmarkRegion) / \($0)" } ?? "关闭")")
            fflush(stdout)
        }
        listener?.start(queue: netQueue)

        let timer = DispatchSource.makeTimerSource(queue: stateQueue)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.flushPending() }
        timer.resume()
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: netQueue)
        var buffer = Data()
        var remote = ""
        if case let .hostPort(host, _) = conn.endpoint { remote = "\(host)" }

        func pump() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let d = data { buffer.append(d) }
                switch HTTPRequest.parse(buffer, remoteAddress: remote) {
                case .complete(let req):
                    self.route(req) { self.respond(conn, $0) }
                case .malformed(let reason):
                    self.respond(conn, .text(400, reason))
                case .incomplete:
                    if error != nil || isComplete { conn.cancel() } else { pump() }
                }
            }
        }
        pump()
    }

    private func respond(_ conn: NWConnection, _ response: HTTPResponse) {
        conn.send(content: response.serialized(corsOrigin: config.corsOrigin), completion: .contentProcessed { _ in conn.cancel() })
    }

    // MARK: Routing

    private func route(_ req: HTTPRequest, completion: @escaping (HTTPResponse) -> Void) {
        if req.method == "OPTIONS" { return completion(HTTPResponse(status: 204, headers: [:], body: Data())) }
        let known = [
            "/api/letter": "POST", "/api/preview": "POST", "/api/status": "GET", "/healthz": "GET",
            "/": "GET", "/llms.txt": "GET", "/openapi.json": "GET",
        ]
        guard let method = known[req.path] else { return completion(.json(["ok": false, "error": "not found"], status: 404)) }
        guard req.method == method else {
            return completion(.json(["ok": false, "error": "\(req.path) 只接受 \(method)"], status: 405))
        }
        switch req.path {
        case "/", "/llms.txt":
            let docs = Self.agentDocs(baseURL: baseURL(for: req), config: config)
            completion(HTTPResponse(status: 200, headers: ["Content-Type": "text/markdown; charset=utf-8", "Cache-Control": "no-store"], body: Data(docs.utf8)))
        case "/openapi.json":
            completion(.json(Self.openAPIDocument(baseURL: baseURL(for: req), config: config)))
        case "/healthz":
            completion(.json(["ok": true]))
        case "/api/status":
            completion(.json(status()))
        case "/api/preview":
            completion(handlePreview(req))
        default:
            handleSubmit(req, completion: completion)
        }
    }

    private func status() -> [String: Any] {
        stateQueue.sync {
            [
                "printer": printServer?.printer.connected ?? false,
                "dry_run": printServer == nil,
                "printed": printedCount,
                "queued": pending.count,
                "to": config.defaultTo,
                "max_chars": config.maxBodyChars,
                "limits": [
                    "rate_seconds": Int(config.limits.perIPInterval),
                    "daily": config.limits.dailyTotal,
                    "daily_ip": config.limits.dailyPerIP,
                ],
                "today": limiter.countToday(now: Date()),
                "postmark": config.postmarkOffice == nil
                    ? false as Any
                    : ["region": config.postmarkRegion, "office": config.postmarkOffice!, "serial": Postmark.defaultSerial] as Any,
                "docs": "/llms.txt",
                "openapi": "/openapi.json",
            ]
        }
    }

    /// Public base URL as seen by the caller: behind Tailscale Funnel the proxy headers carry the
    /// public host and scheme; locally that is the loopback address.
    private func baseURL(for req: HTTPRequest) -> String {
        let host = req.headers["x-forwarded-host"] ?? req.headers["host"] ?? "127.0.0.1:\(config.port)"
        var scheme = req.headers["x-forwarded-proto"] ?? "http"
        if scheme == "http", host.hasSuffix(".ts.net") { scheme = "https" }
        return "\(scheme)://\(host)"
    }

    private static func postmarkFields(_ obj: [String: Any]) -> (region: String?, office: String?, serial: String?) {
        let pm = obj["postmark"] as? [String: Any] ?? [:]
        return (pm["region"] as? String, pm["office"] as? String, pm["serial"] as? String)
    }

    // MARK: Agent-facing documentation

    /// Self-contained instructions for AI agents: what this service is, how to send a letter, the
    /// limits and the etiquette. Served at `/` and `/llms.txt`; a link to it is all an agent needs.
    static func agentDocs(baseURL: String, config: Config) -> String {
        let l = config.limits
        var lines = [
            "# hanyin 来信 · 给 Agent 的说明",
            "",
            "这个服务把文字变成一封**纸质信**并当场打印：你提交的文字按经典英文抬头信排版（左上发送人、右对齐的接收人、正文、署名，右上盖一枚中国邮政样式的邮戳），从一台热敏打印机打出来，交给「\(config.defaultTo)」。**提交即打印，无法撤回**——请像真正写信一样：简短、具体、有内容。",
            "",
            "Base URL: `\(baseURL)`",
            "",
            "## 寄信",
            "",
            "```",
            "POST \(baseURL)/api/letter",
            "Content-Type: application/json",
            "",
            "{",
            "  \"from\": \"署名（可选，≤\(Letter.maxNameLength) 字，留空 = 匿名网友）\",",
            "  \"to\": \"收件人（可选，≤\(Letter.maxNameLength) 字，留空 = \(config.defaultTo)）\",",
            "  \"body\": \"正文（必填，≤\(config.maxBodyChars) 字；换行分段，空行留白）\"",
        ]
        if config.postmarkOffice != nil {
            lines += [
                "  ,\"postmark\": {",
                "    \"region\": \"上环地名（可选，≤\(Postmark.maxRegionLength) 字，默认 \(config.postmarkRegion)）\",",
                "    \"office\": \"下环局所名（可选，≤\(Postmark.maxOfficeLength) 字，默认 \(config.postmarkOffice!)）\",",
                "    \"serial\": \"序号（可选，1–\(Postmark.maxSerialLength) 位字母或数字，默认 \(Postmark.defaultSerial)）\"",
                "  }",
            ]
        }
        lines += [
            "}",
            "```",
            "",
            "- 只能打印字库内的字符（中文、英文、数字、常用标点）；emoji 和 GBK 以外的字符会被自动剔除，不会报错。",
            "- 成功 `200`：`{\"ok\":true,\"id\":42,\"state\":\"printing\",\"letter\":{…}}`，`letter` 是服务端规范化后的内容。打印机离线时 `202` `state=queued`，恢复后按顺序补打。",
            "- `400`：`{\"ok\":false,\"error\":\"…\"}`，字段不合法，文案可直接展示。",
            "- `429`：`{\"ok\":false,\"error\":\"…\",\"retry_after\":N}`，触发限额，N 秒后再试。",
            "",
            "## 限额（按访客 IP）",
            "- 同一访客两封间隔 ≥ \(Int(l.perIPInterval)) 秒；每人每天 ≤ \(l.dailyPerIP) 封；全天合计 ≤ \(l.dailyTotal) 封。",
            "- 请勿重试轰炸。寄之前可以 `GET /api/status` 看 `today`、`printer` 和限额。",
            "",
            "## 其他端点",
            "- `GET /api/status` — 打印机在线、今日已寄、各项限额、默认收件人与邮戳默认值。",
            "- `POST /api/preview` — 与 `/api/letter` 相同的 JSON，返回将打印的效果图（`image/png`），可先预览再寄。",
            "- `GET /openapi.json` — OpenAPI 3 描述；`GET /llms.txt` — 本文档。",
            "",
            "## 排版提示",
            "正文 24 点字、每行约 21 个汉字，\(config.maxBodyChars) 字约 24 行。邮戳时间取提交时刻（服务端时区）。",
            "",
        ]
        return lines.joined(separator: "\n")
    }

    /// OpenAPI 3.0 description of the public API, served at `/openapi.json`.
    static func openAPIDocument(baseURL: String, config: Config) -> [String: Any] {
        let l = config.limits
        let letterSchema: [String: Any] = [
            "type": "object",
            "required": ["body"],
            "properties": [
                "from": ["type": "string", "maxLength": Letter.maxNameLength, "description": "署名；留空为「匿名网友」"],
                "to": ["type": "string", "maxLength": Letter.maxNameLength, "description": "收件人；留空为「\(config.defaultTo)」"],
                "body": ["type": "string", "maxLength": config.maxBodyChars, "description": "正文；换行分段。emoji 和 GBK 以外字符会被剔除"],
                "postmark": ["type": "object", "description": "邮戳文字；省略用服务端默认", "properties": [
                    "region": ["type": "string", "maxLength": Postmark.maxRegionLength, "description": "上环地名"],
                    "office": ["type": "string", "maxLength": Postmark.maxOfficeLength, "description": "下环局所名"],
                    "serial": ["type": "string", "maxLength": Postmark.maxSerialLength, "pattern": "^[A-Za-z0-9]*$", "description": "日戳序号"],
                ]],
            ],
        ]
        let letterResponse: [String: Any] = [
            "type": "object", "required": ["ok", "id", "state"],
            "properties": [
                "ok": ["type": "boolean"],
                "id": ["type": "integer", "description": "信件编号"],
                "state": ["type": "string", "enum": ["printing", "queued", "dry-run"]],
                "letter": ["type": "object", "properties": [
                    "from": ["type": "string"], "to": ["type": "string"], "body": ["type": "string"],
                    "date": ["type": "string", "format": "date-time"],
                    "postmark": ["type": "object", "properties": ["region": ["type": "string"], "office": ["type": "string"], "serial": ["type": "string"]]],
                ]],
            ],
        ]
        let errorResponse: [String: Any] = [
            "type": "object", "required": ["ok", "error"],
            "properties": [
                "ok": ["type": "boolean", "enum": [false]],
                "error": ["type": "string", "description": "可直接展示的中文说明"],
                "retry_after": ["type": "integer", "description": "429 时：建议等待的秒数"],
            ],
        ]
        func json(_ schema: [String: Any]) -> [String: Any] { ["application/json": ["schema": schema]] }
        return [
            "openapi": "3.0.3",
            "info": [
                "title": "hanyin 来信", "version": "1.0",
                "description": "把一段文字打印成一封纸质信（经典英文抬头信 + 中国邮政样式邮戳），交给 \(config.defaultTo)。Agent 说明见 /llms.txt。提交即打印，无法撤回。",
            ],
            "servers": [["url": baseURL]],
            "paths": [
                "/api/letter": ["post": [
                    "summary": "寄一封信（提交即打印）",
                    "requestBody": ["required": true, "content": json(letterSchema)],
                    "responses": [
                        "200": ["description": "已交给打印机", "content": json(letterResponse)],
                        "202": ["description": "打印机离线，已排队", "content": json(letterResponse)],
                        "400": ["description": "字段不合法", "content": json(errorResponse)],
                        "429": ["description": "触发限额", "content": json(errorResponse)],
                    ],
                ]],
                "/api/preview": ["post": [
                    "summary": "渲染将打印的效果图（宽松校验）",
                    "requestBody": ["required": true, "content": json(letterSchema)],
                    "responses": ["200": ["description": "PNG 预览", "content": ["image/png": ["schema": ["type": "string", "format": "binary"]]]]],
                ]],
                "/api/status": ["get": [
                    "summary": "打印机状态、今日已寄、限额",
                    "responses": ["200": ["description": "状态", "content": json(["type": "object"])]],
                ]],
                "/healthz": ["get": ["summary": "存活检查", "responses": ["200": ["description": "ok"]]]],
            ],
        ]
    }

    /// Simulates the native layout (same line breaks and positions as the print); lenient: over-long
    /// fields are truncated, an empty body shows a hint.
    private func handlePreview(_ req: HTTPRequest) -> HTTPResponse {
        let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] ?? [:]
        guard case let .success(letter) = Letter.normalize(
            from: obj["from"] as? String, to: obj["to"] as? String, body: obj["body"] as? String,
            postmark: Self.postmarkFields(obj),
            defaultTo: config.defaultTo, maxBody: config.maxBodyChars, lenient: true
        ) else { return .text(400, "bad request") }
        var preview = letter
        preview.id = stateQueue.sync { nextID }
        guard let png = preview.render(preview: true, postmark: postmark(for: preview)).pngData() else { return .text(500, "render failed") }
        return .png(png)
    }

    private func handleSubmit(_ req: HTTPRequest, completion: @escaping (HTTPResponse) -> Void) {
        guard let obj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] else {
            return completion(.json(["ok": false, "error": "请求体不是合法的 JSON 对象"], status: 400))
        }
        switch Letter.normalize(
            from: obj["from"] as? String, to: obj["to"] as? String, body: obj["body"] as? String,
            postmark: Self.postmarkFields(obj),
            defaultTo: config.defaultTo, maxBody: config.maxBodyChars
        ) {
        case .failure(let e):
            completion(.json(["ok": false, "error": e.message], status: 400))
        case .success(let letter):
            stateQueue.async { self.accept(letter, ip: req.clientIP, completion: completion) }
        }
    }

    /// The letter's own postmark texts where given, the server's defaults otherwise.
    private func postmark(for letter: Letter) -> Postmark? {
        guard let office = config.postmarkOffice else { return nil }
        return Postmark(
            region: letter.postmarkRegion ?? config.postmarkRegion,
            office: letter.postmarkOffice ?? office,
            serial: letter.postmarkSerial ?? Postmark.defaultSerial,
            date: letter.date
        )
    }

    /// Must run on stateQueue. Responds as soon as the job is on the serial print queue; the API reports
    /// what it knows — handed to the printer (`printing`) or waiting for it (`queued`) — and the write
    /// outcome lands in the log and `/api/status`.
    private func accept(_ input: Letter, ip: String, completion: @escaping (HTTPResponse) -> Void) {
        var letter = input
        let now = Date()
        if let denial = limiter.check(ip: ip, now: now) {
            return completion(.json(["ok": false, "error": denial.message, "retry_after": denial.retryAfter], status: 429))
        }
        letter.id = nextID
        letter.date = now
        nextID += 1
        limiter.record(ip: ip, now: now)
        archive(letter)

        func response(_ state: String, status: Int) -> HTTPResponse {
            var echo: [String: Any] = ["from": letter.from, "to": letter.to, "body": letter.body, "date": ISO8601DateFormatter().string(from: letter.date)]
            if let pm = postmark(for: letter) {
                echo["postmark"] = ["region": pm.region, "office": pm.office, "serial": pm.serial]
            }
            return .json(["ok": true, "id": letter.id, "state": state, "queued": pending.count, "letter": echo], status: status)
        }
        guard let ps = printServer else {
            print("[来信] #\(letter.id) \(letter.from) → \(letter.to) (\(letter.body.count) 字) [试运行，未打印]")
            fflush(stdout)
            return completion(response("dry-run", status: 200))
        }
        let job = Letter.printJob(letter.layout(postmark: postmark(for: letter)), continuous: config.continuous, tearFeed: config.tearFeedDots)
        let desc = "letter #\(letter.id) \(job.count)B"
        let id = letter.id
        ps.processJob(job, desc: desc) { reply in
            self.stateQueue.async { self.writeResult(id: id, job: job, desc: desc, reply: reply) }
        }
        let connected = ps.printer.connected
        return completion(response(connected ? "printing" : "queued", status: connected ? 200 : 202))
    }

    /// Must run on stateQueue. A letter the printer could not take waits for reconnection.
    private func writeResult(id: Int, job: Data, desc: String, reply: String) {
        if reply.hasPrefix("OK") {
            printedCount += 1
            return
        }
        pending.append((id, job, desc))
        print("[来信] #\(id) 打印机暂不可用 (\(reply))，已加入邮筒，共 \(pending.count) 封待打")
        fflush(stdout)
    }

    private func archive(_ letter: Letter) {
        let name = String(format: "%04d", letter.id)
        let dir = URL(fileURLWithPath: config.archiveDir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(letter) { try? data.write(to: dir.appendingPathComponent("\(name).json")) }
        letter.render(postmark: postmark(for: letter)).savePNG(path: dir.appendingPathComponent("\(name).png").path)
    }

    /// Re-sends queued letters in order while the printer is connected. Must run on stateQueue.
    private func flushPending() {
        guard let ps = printServer, !pending.isEmpty else { return }
        let item = pending.removeFirst()
        ps.processJob(item.job, desc: item.desc) { reply in
            self.stateQueue.async {
                if reply.hasPrefix("OK") {
                    self.printedCount += 1
                    print("[来信] 补打 #\(item.letterID) 完成，剩余 \(self.pending.count) 封")
                    fflush(stdout)
                    self.flushPending()
                } else {
                    self.pending.insert(item, at: 0)
                }
            }
        }
    }

    // MARK: Archive helpers

    static func highestArchivedID(in dir: String) -> Int {
        archivedLetterFiles(in: dir).reduce(0) { max($0, $1.id) }
    }

    /// Dates of every archived letter (the limiter counts only today's), so the daily quota survives a restart.
    static func archivedDates(in dir: String) -> [Date] {
        archivedLetterFiles(in: dir).compactMap { file -> Date? in
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: dir).appendingPathComponent(file.name)) else { return nil }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return (try? decoder.decode(Letter.self, from: data))?.date
        }
    }

    private static func archivedLetterFiles(in dir: String) -> [(id: Int, name: String)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.compactMap { name in
            guard name.hasSuffix(".json"), let n = Int(name.dropLast(5)) else { return nil }
            return (n, name)
        }
    }

    static func lanAddresses() -> [String] {
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return out }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let flags = Int32(cur.pointee.ifa_flags)
            if let addr = cur.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
               flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    out.append("\(String(cString: cur.pointee.ifa_name)) \(String(cString: host))")
                }
            }
            ptr = cur.pointee.ifa_next
        }
        return out
    }
}
