// blescan.swift — scan for the realme Buds Air 5 over BLE, dump advertisement + full GATT map.
// Goal: find vendor OTA/DFU/config services (the path the companion app uses).
import CoreBluetooth
import Foundation

let targetName = "realme Buds Air 5"
let targetMACPrefix: [UInt8] = [0x08, 0x12, 0x87, 0xA1, 0x89, 0x8F]

final class Scanner: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    var central: CBCentralManager!
    var found: CBPeripheral?
    var done = false
    var connected = false
    var servicesDone = false
    var svcCount = 0
    var charCount = 0

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        print("[cb] state=\(central.state.rawValue) \(central.state == .poweredOn ? "ON" : "not ON")")
        if central.state == .poweredOn {
            central.scanForPeripherals(withServices: nil, options: [
                CBCentralManagerScanOptionAllowDuplicatesKey: true
            ])
            print("[cb] scanning 15s for '\(targetName)' / MAC \(targetMACPrefix.map { String(format: "%02X", $0) }.joined(separator: ":"))…")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "?"
        let mfr = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data
        let svcUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID]
        let txPow = advertisementData[CBAdvertisementDataTxPowerLevelKey]

        var mfrHex = ""
        var macMatch = false
        if let m = mfr {
            mfrHex = m.map { String(format: "%02X", $0) }.joined(separator: " ")
            // MAC often sits at the start or end of manufacturer data
            let bytes = [UInt8](m)
            if bytes.count >= 6 {
                for off in 0...(bytes.count - 6) {
                    if Array(bytes[off..<off + 6]) == targetMACPrefix { macMatch = true; break }
                }
            }
        }
        let interesting = name.localizedCaseInsensitiveContains("realme") || macMatch
        if interesting {
            print("[adv] name='\(name)' id=\(peripheral.identifier.uuidString) rssi=\(RSSI)")
            print("      mfrData: \(mfrHex.isEmpty ? "-": mfrHex)")
            print("      svcUUIDs: \(svcUUIDs?.map { $0.uuidString }.joined(separator: ", ") ?? "-") txPower: \(txPow ?? "-")")
        }
        if found == nil && interesting {
            found = peripheral
            central.stopScan()
            peripheral.delegate = self
            print("[cb] connecting…")
            central.connect(peripheral, options: nil)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        print("[cb] CONNECTED to \(peripheral.name ?? "?") — discovering services…")
        connected = true
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        print("[cb] connect failed: \(error?.localizedDescription ?? "?")")
        done = true
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error { print("[gatt] services error: \(error)"); done = true; return }
        guard let services = peripheral.services, !services.isEmpty else {
            print("[gatt] NO services"); done = true; return
        }
        svcCount = services.count
        print("[gatt] \(services.count) services discovered:")
        for s in services {
            print("  SVC \(s.uuid.uuidString)\(s.isPrimary ? " (primary)" : "")")
            peripheral.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics else { return }
        for c in chars {
            charCount += 1
            var props: [String] = []
            if c.properties.contains(.read) { props.append("read") }
            if c.properties.contains(.write) { props.append("write") }
            if c.properties.contains(.writeWithoutResponse) { props.append("writeNoRsp") }
            if c.properties.contains(.notify) { props.append("notify") }
            if c.properties.contains(.indicate) { props.append("indicate") }
            if c.properties.contains(.broadcast) { props.append("bcast") }
            print("    CH \(c.uuid.uuidString) [\(props.joined(separator: "|"))] \(c.description == "" ? "" : "")")
            if c.properties.contains(.read) {
                peripheral.readValue(for: c)
            }
        }
        svcCount -= 1
        if svcCount <= 0 && !servicesDone {
            servicesDone = true
            // give read callbacks a moment
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                print("[gatt] map complete: \(self.charCount) characteristics")
                self.done = true
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            print("      read \(characteristic.uuid.uuidString) error: \(error.localizedDescription)")
            return
        }
        if let v = characteristic.value {
            let hex = v.map { String(format: "%02X", $0) }.joined(separator: " ")
            let asc = String(data: v, encoding: .ascii)?.replacingOccurrences(of: "\0", with: "·") ?? ""
            print("      READ \(characteristic.uuid.uuidString) \(v.count)B: \(hex.prefix(300))")
            if !asc.isEmpty { print("           ascii: \(asc.prefix(200))") }
        }
    }
}

let s = Scanner()
s.central = CBCentralManager(delegate: s, queue: .main)
let end = Date().addingTimeInterval(30)
while Date() < end && !s.done {
    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
}
if let c = s.central, let p = s.found, s.connected { c.cancelPeripheralConnection(p) }
print("=== blescan done (connected=\(s.connected) services+chars dumped) ===")
exit(0)
