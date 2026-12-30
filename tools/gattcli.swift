// gattcli.swift — probe the realme Buds Air 5 vendor GATT services (FE2C + 08A4).
// Enables notify on all characteristics, writes probes to each writable char, logs every response.
import CoreBluetooth
import Foundation

func ts() -> String {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f.string(from: Date())
}

final class Gatt: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var central: CBCentralManager!
    var peripheral: CBPeripheral?
    var ready = false
    var done = false
    var writable: [CBCharacteristic] = []
    var notifying: [CBCharacteristic] = []
    var pendingReads = 0
    var step = 0
    var queue: [(CBCharacteristic, Data)] = []
    var queueIdx = 0
    var listenEnd: Date?
    var pendingServices = 0

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            central.scanForPeripherals(withServices: nil, options: nil)
        } else {
            print("[gatt] BT not powered (\(central.state.rawValue))"); done = true
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        if name.contains("realme Buds Air 5"), self.peripheral == nil {
            self.peripheral = peripheral
            central.stopScan()
            peripheral.delegate = self
            central.connect(peripheral, options: nil)
            print("[gatt] connecting to \(name)…")
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        print("[gatt] connected, discovering…")
        peripheral.discoverServices([CBUUID(string: "FE2C"), CBUUID(string: "08A4")])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        print("[gatt] connect failed: \(error?.localizedDescription ?? "?")"); done = true
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svcs = peripheral.services else { print("[gatt] no services"); done = true; return }
        pendingServices = svcs.count
        for s in svcs { peripheral.discoverCharacteristics(nil, for: s) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let cs = service.characteristics else { return }
        for c in cs {
            var props: [String] = []
            if c.properties.contains(.read) { props.append("R") }
            if c.properties.contains(.write) { props.append("W") }
            if c.properties.contains(.writeWithoutResponse) { props.append("w") }
            if c.properties.contains(.notify) { props.append("N") }
            if c.properties.contains(.indicate) { props.append("I") }
            print("[map] \(service.uuid.uuidString)-\(c.uuid.uuidString) [\(props.joined())]")
            if c.properties.contains(.notify) || c.properties.contains(.indicate) {
                peripheral.setNotifyValue(true, for: c)
            }
            if c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse) {
                writable.append(c)
            }
            if c.properties.contains(.read) { peripheral.readValue(for: c) }
        }
        if pendingServices > 0 { pendingServices -= 1 }
        if pendingServices == 0 { startQueue() }
    }

    func startQueue() {
        guard queue.isEmpty else { return }
        let hex: (String) -> Data? = { s in
            let clean = s.replacingOccurrences(of: " ", with: "")
            var d = Data(); var i = clean.startIndex
            while i < clean.endIndex {
                let j = clean.index(i, offsetBy: 2, limitedBy: clean.endIndex) ?? clean.endIndex
                if let v = UInt8(clean[i..<j], radix: 16) { d.append(v) } else { return nil }
                i = j
            }
            return d
        }
        // find chars by suffix
        func find(_ suffix: String) -> CBCharacteristic? {
            writable.first { $0.uuid.uuidString.lowercased().contains(suffix.lowercased()) }
        }
        // probes: explicit (char, payload) list — determinism tests on 1235 first
        func D(_ suffix: String, _ hexStr: String) {
            if let c = find(suffix), let d = hex(hexStr) { queue.append((c, d)) }
        }
        D("1234", "AA 01 00 00")          // silent channel baseline
        D("1235", "AA 01 00 00")          // reply expected
        D("1235", "AA 01 00 00")          // determinism: same request again
        D("1235", "AA 00")                // different request
        D("1235", "AA 00")                // determinism for AA 00
        D("1235", "AA 01 01 00")          // vary arg
        D("1235", "AA 02 FF 00")          // vary len+arg
        D("1235", "AA 06 00 00 03 02 00 04 00")  // hello-mirror
        D("1236", "AA 01 00 00")          // other silent channel
        if let c = find("1235") { queue.append((c, Data("AT\r\n".utf8))) }
        if let c = find("0003") { queue.append((c, Data("AT\r\n".utf8))) }
        print("[gatt] probe queue: \(queue.count) writes, sending with 1.2s gaps…")
        sendNext()
    }

    func sendNext() {
        guard queueIdx < queue.count else {
            print("[gatt] queue done — re-reading 0001, listening 6s for notifications…")
            if let c = writable.first(where: { $0.uuid.uuidString.contains("0001") }) {
                peripheral?.readValue(for: c)
            }
            listenEnd = Date().addingTimeInterval(6)
            return
        }
        let (c, d) = queue[queueIdx]; queueIdx += 1
        let hex = d.map { String(format: "%02X", $0) }.joined(separator: " ")
        let label = String(c.uuid.uuidString.prefix(8))
        print("[\(ts())] TX \(label) \(d.count)B: \(hex.prefix(120))\(d.count > 60 ? "…" : "")")
        peripheral?.writeValue(d, for: c, type: .withResponse)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.sendNext() }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let e = error { print("[\(ts())] WRITE-ERR \(characteristic.uuid.uuidString.prefix(8)): \(e.localizedDescription)") }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let e = error { print("[notify] err \(characteristic.uuid.uuidString.prefix(8)): \(e.localizedDescription)") }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let e = error { print("[\(ts())] READ-ERR \(characteristic.uuid.uuidString.prefix(8)): \(e.localizedDescription)"); return }
        guard let v = characteristic.value else { return }
        let hex = v.map { String(format: "%02X", $0) }.joined(separator: " ")
        let asc = String(data: v, encoding: .ascii)?.replacingOccurrences(of: "\0", with: "·") ?? ""
        print("[\(ts())] RX \(characteristic.uuid.uuidString.prefix(8)) \(v.count)B: \(hex.prefix(400))\(v.count > 200 ? "…" : "")")
        if !asc.isEmpty && asc.rangeOfCharacter(from: .alphanumerics) != nil {
            print("             ascii: \(asc.prefix(200))")
        }
    }
}

let g = Gatt()
g.central = CBCentralManager(delegate: g, queue: .main)
let hardEnd = Date().addingTimeInterval(45)
while Date() < hardEnd && !g.done {
    if let end = g.listenEnd, Date() >= end { break }
    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
}
if let c = g.central, let p = g.peripheral { c.cancelPeripheralConnection(p) }
print("=== gattcli done ===")
exit(0)
