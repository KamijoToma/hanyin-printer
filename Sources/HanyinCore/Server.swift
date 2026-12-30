import Foundation
import Network
import Darwin

/// Persistent streaming print server: holds one BLE connection and listens on loopback TCP (`127.0.0.1`).
/// Line-delimited protocol: each line is plain text (native CPCL Chinese log) or a JSON object.
/// Serial `jobQueue` ensures concurrent clients never interleave bytes on the printer.
public final class PrintServer {
    public let printer: HPRTPrinter
    public let jobQueue = DispatchQueue(label: "com.hanyin.printer.jobs")
    public let port: UInt16
    public var listener: NWListener?
    public let widthDots: Int
    public var continuous: Bool
    public var tailFeedDots: Int
    public var tearFeedDots: Int

    public init(
        port: UInt16 = 19100, namePrefix: String? = nil, widthDots: Int = 576,
        continuous: Bool = true, tailFeedDots: Int = 0, tearFeedDots: Int = 94
    ) {
        self.port = port
        self.printer = HPRTPrinter(namePrefix: namePrefix, continuousPaper: continuous)
        self.widthDots = widthDots
        self.continuous = continuous
        self.tailFeedDots = tailFeedDots
        self.tearFeedDots = tearFeedDots
    }

    /// Starts the BLE connection, the loopback TCP listener and the exit signal handlers; returns immediately.
    public func start() {
        jobQueue.async { _ = self.printer.connectAndWait(timeout: 30) }
        let params = NWParameters.tcp
        // Bind loopback only: never expose an unauthenticated raw-print port to the LAN.
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: NWEndpoint.Host("127.0.0.1"),
            port: NWEndpoint.Port(rawValue: port)!
        )
        do {
            listener = try NWListener(using: params)
        } catch {
            print("监听端口失败: \(error)")
            exit(1)
        }

        installExitHandlers { [weak self] in self?.printer.disconnect() }
        listener?.newConnectionHandler = { [weak self] conn in self?.handleConnection(conn) }
        listener?.start(queue: DispatchQueue(label: "com.hanyin.printer.net"))
        print("[服务] 流式打印服务已启动: tcp://127.0.0.1:\(port) (仅本机回环, 连续纸模式=\(continuous), tail_feed=\(tailFeedDots), tear_feed=\(tearFeedDots))")
        fflush(stdout)
    }

    /// `start()` followed by the blocking main run loop.
    public func run() -> Never {
        start()
        dispatchMain()
    }

    func handleConnection(_ conn: NWConnection) {
        let connQueue = DispatchQueue(label: "com.hanyin.printer.conn")
        conn.start(queue: connQueue)
        var buffer = Data()

        func pump() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let d = data, !d.isEmpty {
                    buffer.append(d)
                    while let nl = buffer.firstIndex(of: 0x0A) {
                        let lineData = buffer.subdata(in: 0..<nl)
                        buffer.removeSubrange(0...nl)
                        let s = String(data: lineData, encoding: .utf8)?
                            .trimmingCharacters(in: CharacterSet(charactersIn: "\r")) ?? ""
                        if !s.isEmpty {
                            self.processLine(s) { reply in
                                conn.send(content: Data((reply + "\n").utf8), completion: .contentProcessed { _ in })
                            }
                        }
                    }
                }
                if error != nil {
                    conn.cancel()
                    return
                }
                if isComplete {
                    if !buffer.isEmpty {
                        let s = String(data: buffer, encoding: .utf8) ?? ""
                        buffer.removeAll()
                        self.processLine(s) { reply in
                            conn.send(content: Data((reply + "\n").utf8), completion: .contentProcessed { _ in conn.cancel() })
                        }
                        return
                    }
                    conn.cancel()
                    return
                }
                pump()
            }
        }
        pump()
    }

    public func processLine(_ line: String, reply: @escaping (String) -> Void) {
        jobQueue.async {
            guard self.printer.connected else {
                reply("ERR printer not connected")
                return
            }
            var job: Data?
            var desc = ""
            var jobTailFeed = self.tailFeedDots

            if line.hasPrefix("{"), let jd = line.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: jd) as? [String: Any] {
                if let v = obj["set_tear_feed"] as? Int {
                    self.tearFeedDots = max(0, v)
                    reply("OK tear_feed=\(self.tearFeedDots)")
                    return
                }
                if let v = obj["set_tail_feed"] as? Int {
                    self.tailFeedDots = max(0, v)
                    reply("OK tail_feed=\(self.tailFeedDots)")
                    return
                }
                if let tf = obj["tail_feed"] as? Int { jobTailFeed = max(0, tf) }

                if obj["tear"] as? Bool == true {
                    let dots = obj["dots"] as? Int ?? self.tearFeedDots
                    job = CPCL.feedJob(dots: dots, continuous: self.continuous, width: self.widthDots)
                    desc = "tear-feed \(dots) dots"
                } else if let hex = obj["cpcl_hex"] as? String {
                    let d = CPCL.dataFromHex(hex)
                    job = d
                    desc = "raw-cpcl \(d.count)B"
                } else if let dots = obj["feed"] as? Int {
                    job = CPCL.feedJob(dots: dots, continuous: self.continuous, width: self.widthDots)
                    desc = "feed \(dots) dots"
                } else if let imgPath = obj["image"] as? String {
                    let w = obj["width"] as? Int ?? self.widthDots
                    let th = obj["threshold"] as? Double
                    if let (d, bmp) = CPCL.imageJob(path: imgPath, width: w, threshold: th, continuous: self.continuous, tailFeed: jobTailFeed) {
                        job = d
                        desc = "image \(bmp.width)x\(bmp.height) \(d.count)B"
                    }
                } else if let txt = obj["text"] as? String {
                    if obj["raster"] as? Bool == true {
                        let fs = (obj["font_size"] as? Double).map { CGFloat($0) } ?? 23
                        let (d, _) = CPCL.logBlock(
                            text: txt, width: self.widthDots, fontSize: fs,
                            timestamp: obj["timestamp"] as? Bool ?? true,
                            tailFeed: jobTailFeed, continuous: self.continuous
                        )
                        job = d
                    } else {
                        let font = obj["font"] as? Int ?? 7
                        job = CPCL.nativeLogJob(
                            text: txt, font: font,
                            timestamp: obj["timestamp"] as? Bool ?? true,
                            width: self.widthDots, tailFeed: jobTailFeed, continuous: self.continuous
                        )
                    }
                    desc = "text \(txt.count) chars"
                }
            } else {
                job = CPCL.nativeLogJob(text: line, font: 7, timestamp: true, width: self.widthDots, tailFeed: jobTailFeed, continuous: self.continuous)
                desc = "log \(line.count) chars"
            }

            guard let data = job else {
                reply("ERR unsupported request")
                return
            }
            self.send(data, desc: desc, reply: reply)
        }
    }

    /// Queues one already-rendered CPCL job (in-process callers such as the letter site).
    public func processJob(_ data: Data, desc: String, reply: @escaping (String) -> Void) {
        jobQueue.async { self.send(data, desc: desc, reply: reply) }
    }

    /// Writes one job to the printer through the serial queue. Reply is `OK …` / `ERR …`.
    private func send(_ data: Data, desc: String, reply: @escaping (String) -> Void) {
        guard printer.connected else {
            reply("ERR printer not connected")
            return
        }
        let t0 = Date()
        let ok = printer.write(data, withResponse: true)
        let dt = Date().timeIntervalSince(t0)
        if ok {
            print("[打印] \(desc) -> \(data.count)B, \(String(format: "%.2f", dt))s")
            fflush(stdout)
            reply("OK \(desc)")
        } else {
            reply("ERR write failed")
        }
    }
}

/// Keeps the exit signal sources alive: a resumed dispatch source that loses its last reference is
/// cancelled, and with SIG_IGN already set the process would become unkillable by SIGINT/SIGTERM.
private var exitSources: [DispatchSourceSignal] = []

/// SIGINT / SIGTERM run `cleanup` once, then exit cleanly.
public func installExitHandlers(_ cleanup: @escaping () -> Void) {
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    exitSources = [SIGINT, SIGTERM].map { s in
        let src = DispatchSource.makeSignalSource(signal: s, queue: .main)
        src.setEventHandler {
            cleanup()
            exit(0)
        }
        src.resume()
        return src
    }
}

/// Line-oriented TCP client for talking to a local `PrintServer` (supports persistent reuse for `pipe`).
public final class ServerClient {
    public let host: String
    public let port: UInt16
    private var fd: Int32 = -1
    private var readBuffer = Data()

    public init(host: String = "127.0.0.1", port: UInt16 = 19100) {
        self.host = host
        self.port = port
    }

    public func close() {
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        readBuffer.removeAll()
    }

    private func openSocket() -> Bool {
        if fd >= 0 { return true }
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        // Keep the socket unbuffered at TCP level for small interactive log lines.
        var yes: Int32 = 1
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(host)
        let r = withUnsafePointer(to: &addr) { p -> Int32 in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(s, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if r != 0 {
            Darwin.close(s)
            return false
        }
        fd = s
        readBuffer.removeAll()
        return true
    }

    /// Sends one protocol line and waits for its single-line reply.
    /// Returns `nil` if the server is unreachable / connection failed (caller can fall back to direct BLE).
    public func request(_ payload: String) -> String? {
        for attempt in 0..<2 {
            guard openSocket() else { return nil }
            let bytes = Array((payload + "\n").utf8)
            var writeFailed = false
            bytes.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                    if n <= 0 { writeFailed = true; break }
                    sent += n
                }
            }
            if writeFailed {
                close()
                continue
            }
            // Read until newline delimiter.
            while true {
                if let nl = readBuffer.firstIndex(of: 0x0A) {
                    let lineData = readBuffer.subdata(in: 0..<nl)
                    readBuffer.removeSubrange(0...nl)
                    let s = String(data: lineData, encoding: .utf8)?
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\r")) ?? ""
                    return s
                }
                var chunk = [UInt8](repeating: 0, count: 4096)
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n <= 0 {
                    close()
                    if attempt == 0 { break } // retry once on a fresh connection
                    return nil
                }
                readBuffer.append(contentsOf: chunk[0..<n])
            }
        }
        return nil
    }
}
