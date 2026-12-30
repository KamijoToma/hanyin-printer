import Foundation
import CoreBluetooth

/// CoreBluetooth BLE client for HPRT HM-A300 / HM-A300E printers.
/// GATT profile: service `FF00`, write characteristic `FF02`, notifications `FF01` (data/status) and `FF03` (flow control).
/// All CoreBluetooth callbacks run on a dedicated serial queue so waiting on write semaphores never deadlocks callbacks.
public final class HPRTPrinter: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    public let bleQueue = DispatchQueue(label: "com.hanyin.printer.ble")
    public var central: CBCentralManager!
    public var peripheral: CBPeripheral?
    public var writeChar: CBCharacteristic?
    public var namePrefix: String?
    public var connected = false
    public var autoReconnect = true
    public var continuousPaperDefault: Bool
    public var verboseLog = true

    var writeSem = DispatchSemaphore(value: 0)
    var readySem = DispatchSemaphore(value: 0)
    var writeErrors = 0
    public private(set) var lastRx = Data()
    let rxLock = NSLock()

    public init(namePrefix: String? = nil, continuousPaper: Bool = true) {
        self.namePrefix = namePrefix
        self.continuousPaperDefault = continuousPaper
        super.init()
        central = CBCentralManager(delegate: self, queue: bleQueue)
    }

    /// Decode HPRT `0xCC` real-time status frame prefix (`CC <state> ...`).
    public static func describeStatus(_ data: Data) -> String? {
        guard data.count >= 2, data[0] == 0xCC else { return nil }
        switch data[1] {
        case 0x00: return "正常/空闲 (0xCC00)"
        case 0x01: return "状态 0xCC01 (忙/进纸中)"
        case 0x02: return "状态 0xCC02 (告警)"
        default: return String(format: "状态 0xCC%02X", data[1])
        }
    }

    public func connectAndWait(timeout: TimeInterval = 20) -> Bool {
        readySem = DispatchSemaphore(value: 0)
        bleQueue.async {
            if let p = self.peripheral, p.state == .connected, self.writeChar != nil {
                self.readySem.signal()
                return
            }
            self.central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
        let res = readySem.wait(timeout: .now() + timeout)
        return res == .success && connected
    }

    /// Write data with ATT write-response flow control; safe to call from any thread.
    public func write(_ data: Data, withResponse: Bool = true) -> Bool {
        guard let p = peripheral, let wc = writeChar, connected else { return false }
        let maxLen = min(512, max(20, p.maximumWriteValueLength(for: withResponse ? .withResponse : .withoutResponse)))
        var offset = 0
        while offset < data.count {
            if !connected { return false }
            let end = min(offset + maxLen, data.count)
            let chunk = data.subdata(in: offset..<end)
            let type: CBCharacteristicWriteType = withResponse ? .withResponse : .withoutResponse
            if !withResponse {
                while !p.canSendWriteWithoutResponse && connected {
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
            // Drain stray acknowledgements from connect-init ESC writes before waiting on this chunk.
            while writeSem.wait(timeout: .now()) == .success {}
            p.writeValue(chunk, for: wc, type: type)
            if withResponse {
                if writeSem.wait(timeout: .now() + 3.0) == .timedOut {
                    if verboseLog { print("[BLE] 写入超时 (offset=\(offset))，重试该分片") }
                    writeSem = DispatchSemaphore(value: 0)
                    p.writeValue(chunk, for: wc, type: type)
                    if writeSem.wait(timeout: .now() + 3.0) == .timedOut {
                        if verboseLog { print("[BLE] 重试仍超时，中止本次任务") }
                        return false
                    }
                }
            } else {
                Thread.sleep(forTimeInterval: 0.008)
            }
            offset = end
        }
        return true
    }

    public func disconnect() {
        autoReconnect = false
        bleQueue.async {
            if let p = self.peripheral { self.central.cancelPeripheralConnection(p) }
        }
    }

    // MARK: - CBCentralManagerDelegate

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if verboseLog { print("[BLE] 蓝牙状态: \(central.state.rawValue)") }
        if central.state == .poweredOn {
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
    }

    public func centralManager(_ central: CBCentralManager, didDiscover p: CBPeripheral, advertisementData adv: [String: Any], rssi RSSI: NSNumber) {
        let name = p.name ?? (adv[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        if name.isEmpty { return }
        let match: Bool
        if let np = namePrefix {
            match = name.hasPrefix(np)
        } else {
            let u = name.uppercased()
            match = u.contains("HM-A300") || u.contains("A300E") || u.hasPrefix("HPRT")
        }
        if match {
            if verboseLog { print("[BLE] 发现 \(name) RSSI=\(RSSI)，连接中...") }
            central.stopScan()
            peripheral = p
            p.delegate = self
            central.connect(p, options: nil)
        }
    }

    public func centralManager(_ central: CBCentralManager, didConnect p: CBPeripheral) {
        if verboseLog { print("[BLE] 已连接 \(p.name ?? "?")") }
        writeChar = nil
        connected = false
        p.discoverServices(nil)
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        handleDisconnect(p, error)
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        handleDisconnect(p, error)
    }

    private func handleDisconnect(_ p: CBPeripheral, _ err: Error?) {
        connected = false
        writeChar = nil
        writeSem.signal()
        guard autoReconnect else { return }
        if verboseLog { print("[BLE] 断开连接 (\(String(describing: err?.localizedDescription)))，1.5秒后重连...") }
        bleQueue.asyncAfter(deadline: .now() + 1.5) {
            guard self.autoReconnect else { return }
            if self.peripheral === p || self.peripheral == nil {
                if self.peripheral == nil {
                    self.central.scanForPeripherals(withServices: nil, options: nil)
                } else {
                    self.central.connect(p, options: nil)
                }
            }
        }
    }

    // MARK: - CBPeripheralDelegate

    public func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        for s in p.services ?? [] where s.uuid.uuidString.uppercased() == "FF00" {
            p.discoverCharacteristics(nil, for: s)
        }
    }

    public func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard service.uuid.uuidString.uppercased() == "FF00" else { return }
        for c in service.characteristics ?? [] {
            let u = c.uuid.uuidString.uppercased()
            if u == "FF02" { writeChar = c }
            if u == "FF01" || u == "FF03" { p.setNotifyValue(true, for: c) }
        }
        if writeChar == nil {
            writeChar = service.characteristics?.first(where: { $0.properties.contains(.write) })
        }
        if let wc = writeChar {
            connected = true
            // Only immediate ESC commands on connect (no utility PRINT job, which repositions paper).
            if continuousPaperDefault {
                p.writeValue(CPCL.paperType(0), for: wc, type: .withResponse)
            }
            // Enable real-time status callback: ESC ESC '1' 0x01
            p.writeValue(Data([0x1B, 0x1B, 0x31, 0x01]), for: wc, type: .withResponse)
            print("[BLE] 打印机就绪 (FF02 可写, MTU maxWrite=\(p.maximumWriteValueLength(for: .withResponse)))")
            fflush(stdout)
            readySem.signal()
        }
    }

    public func peripheral(_ p: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, !data.isEmpty else { return }
        rxLock.lock()
        lastRx.append(data)
        rxLock.unlock()
        let id = characteristic.uuid.uuidString.uppercased()
        if id != "FF03" {
            let hex = data.map { String(format: "%02x", $0) }.joined()
            let status = Self.describeStatus(data).map { " [\($0)]" } ?? ""
            print("[RX \(characteristic.uuid)] \(hex)\(status)")
            fflush(stdout)
        }
    }

    public func peripheral(_ p: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let e = error {
            writeErrors += 1
            print("[BLE] 写入回调错误: \(e.localizedDescription)")
        }
        writeSem.signal()
    }
}
