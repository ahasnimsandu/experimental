// btprobe.swift — reverse-engineer the realme Buds Air 5 debug surface.
// Dumps SDP records (service names, RFCOMM channels) and probes RFCOMM ch12.
import IOBluetooth
import Foundation

let targetAddr = "08-12-87-A1-89-8F"

func pumpUntil(_ cond: () -> Bool, timeout: TimeInterval) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    return cond()
}

func describeElement(_ e: IOBluetoothSDPDataElement?, indent: String) {
    guard let e = e else { print(indent + "<nil>"); return }
    let td = Int(e.getTypeDescriptor())
    switch td {
    case kBluetoothSDPDataElementTypeDataElementSequence, kBluetoothSDPDataElementTypeDataElementAlternative:
        print(indent + "seq[\(e.getSize())]")
        if let arr = e.getArrayValue() {
            for item in arr {
                if let sub = item as? IOBluetoothSDPDataElement {
                    describeElement(sub, indent: indent + "  ")
                } else {
                    print(indent + "  \(item)")
                }
            }
        }
    case kBluetoothSDPDataElementTypeUUID:
        if let u = e.getUUIDValue() {
            let bytes = u.map { String(format: "%02X", $0) }.joined()
            print(indent + "uuid 0x\(bytes)")
        }
    case kBluetoothSDPDataElementTypeString:
        print(indent + "text '\(e.getStringValue() ?? "?")'")
    case kBluetoothSDPDataElementTypeUnsignedInt, kBluetoothSDPDataElementTypeSignedInt:
        print(indent + "uint \(e.getNumberValue() ?? 0)")
    default:
        if let d = e.getDataValue() {
            let hex = d.map { String(format: "%02X", $0) }.joined()
            print(indent + "data[\(d.count)] \(hex.prefix(96))")
        } else {
            print(indent + "type=\(td) size=\(e.getSize())")
        }
    }
}

func dumpService(_ svc: IOBluetoothSDPServiceRecord, index: Int) {
    let name = svc.getServiceName() ?? "?"
    var rfcomm: BluetoothRFCOMMChannelID = 0
    let rc = svc.getRFCOMMChannelID(&rfcomm)
    let isSerial = svc.matchesUUID16(UInt16(truncatingIfNeeded: kBluetoothSDPUUID16ServiceClassSerialPort.rawValue))
    print("[svc \(index)] name='\(name)' rfcommCh=\(rc == 0 ? String(rfcomm) : "n/a") isSerialPortUUID=\(isSerial)")

    for (aid, label) in [(UInt16(0x0001), "ServiceClassIDList"),
                         (UInt16(0x0003), "ProtocolDescriptorList"),
                         (UInt16(0x0009), "ProfileDescriptorList"),
                         (UInt16(0x0100), "ServiceName"),
                         (UInt16(0x0101), "ServiceDescription"),
                         (UInt16(0x0200), "attr_0x0200")] {
        if let el = svc.getAttributeDataElement(aid) {
            print("    [\(label)]")
            describeElement(el, indent: "      ")
        }
    }
}

var sdpDone = false

final class Probe: NSObject, IOBluetoothRFCOMMChannelDelegate {
    var openDone = false
    var openOK = false
    var closed = false
    var rxCount = 0

    func rfcommChannelOpenComplete(_ channel: IOBluetoothRFCOMMChannel, status: IOReturn) {
        print("[rfcomm] open complete status=0x\(String(UInt32(bitPattern: status), radix: 16)) \(status == 0 ? "OK" : "FAIL")")
        openOK = (status == 0); openDone = true
        if openOK {
            var ping: [UInt8] = [0x0D, 0x0A]
            let rc = ping.withUnsafeMutableBytes { ptr in
                channel.writeSync(ptr.baseAddress!, length: UInt16(ptr.count))
            }
            print("[rfcomm] sent CRLF ping, rc=0x\(String(UInt32(bitPattern: rc), radix: 16))")
        }
    }

    func rfcommChannelData(_ channel: IOBluetoothRFCOMMChannel, data: UnsafeMutableRawPointer, length: Int) {
        rxCount += 1
        let d = Data(bytes: data, count: length)
        let hex = d.map { String(format: "%02X", $0) }.joined(separator: " ")
        let asc = String(data: d, encoding: .ascii)?.replacingOccurrences(of: "\0", with: "·") ?? "<bin>"
        print("[rfcomm] RX \(length)B: \(hex.prefix(240))")
        print("         ascii: \(asc.prefix(240))")
    }

    func rfcommChannelClosed(_ channel: IOBluetoothRFCOMMChannel) {
        print("[rfcomm] channel closed")
        closed = true
    }
}

print("=== btprobe: realme Buds Air 5 (\(targetAddr)) ===")
guard let device = IOBluetoothDevice(addressString: targetAddr) else {
    print("FATAL: device object not found"); exit(1)
}
print("name='\(device.name ?? "?")' connected=\(device.isConnected()) addr=\(device.addressString ?? "?")")

print("\n--- SDP query ---")
let rc = device.performSDPQuery({ (dev: IOBluetoothDevice?, status: IOReturn) in
    print("[sdp] complete status=0x\(String(UInt32(bitPattern: status), radix: 16))")
    defer { sdpDone = true }
    guard let dev = dev else { print("[sdp] nil device"); return }
    guard let services = dev.services as? [IOBluetoothSDPServiceRecord], !services.isEmpty else {
        print("[sdp] no services"); return
    }
    for (i, svc) in services.enumerated() {
        dumpService(svc, index: i)
    }
})
print("[sdp] kicked rc=0x\(String(UInt32(bitPattern: rc), radix: 16))")
_ = pumpUntil({ sdpDone }, timeout: 10)
if !sdpDone { print("[sdp] TIMEOUT") }

print("\n--- RFCOMM open (ch12) ---")
let probe = Probe()
var chan: IOBluetoothRFCOMMChannel?
let openRC = device.openRFCOMMChannelSync(&chan, withChannelID: 12, delegate: probe)
print("[rfcomm] openRFCOMMChannelSync rc=0x\(String(UInt32(bitPattern: openRC), radix: 16))")
if openRC == 0 {
    _ = pumpUntil({ probe.openDone }, timeout: 5)
    if probe.openOK {
        print("[rfcomm] listening 5s for unsolicited data…")
        _ = pumpUntil({ probe.closed }, timeout: 5)
        if !probe.closed {
            chan?.close()
            print("[rfcomm] closed by us")
        }
        print("[rfcomm] total RX events: \(probe.rxCount)")
    }
} else {
    print("[rfcomm] ch12 refused")
}
print("=== btprobe done ===")
