// ancctl.swift — vendor command tool for realme Buds Air 5 (OPPO/realme protocol).
//
// Frame format (matches realme-ancctl's encode_oppo_message exactly):
//   AA | (7+paylen) | 00 00 | cmdLo cmdHi | seq | lenLo lenHi | payload
// Responses carry code = request | 0x8000 (battery 0x0106 -> 0x8106, etc).
//
// Transports: RFCOMM channel 12 first (same channel as the status heartbeat),
// BLE service 08A4 (write 0003 / notify 0002) as fallback — both proven live.
//
// usage:
//   ancctl --battery                 read L/R/case battery
//   ancctl --fw                      read firmware version
//   ancctl --anc-read                read ANC mode
//   ancctl --anc nc-max              set ANC: off|trans|nc|nc-smart|nc-max|nc-deep|nc-moderate|nc-mild
//   ancctl --touch                   read touch/gesture config
//   ancctl --misc                    read misc config
//   ancctl --sub                     set subscription (enables status pushes)
//   ancctl --raw 0106 --payload ""   send arbitrary command
//   flags: --ble (force BLE)  --rfcomm (force RFCOMM)  --listen N (extra push watch)
import IOBluetooth
import CoreBluetooth
import Foundation

let targetAddr = "08-12-87-A1-89-8F"

// MARK: - Protocol

func encodeOPPO(_ cmd: Int, _ payload: [UInt8], seq: UInt8 = 0) -> Data {
    var d: [UInt8] = [0xAA,
                      UInt8(7 + payload.count),
                      0x00, 0x00,
                      UInt8(cmd & 0xFF), UInt8((cmd >> 8) & 0xFF),
                      seq,
                      UInt8(payload.count & 0xFF), UInt8((payload.count >> 8) & 0xFF)]
    d.append(contentsOf: payload)
    return Data(d)
}

struct Request {
    let name: String
    let cmd: Int
    let payload: [UInt8]
    var expect: Int { cmd | 0x8000 }
}

enum OPPO {
    static let batteryReq   = 0x0106
    static let firmwareGet  = 0x0105
    static let ancConfigReq = 0x010C
    static let ancConfigSet = 0x0404
    static let subscriptionSet = 0x0205
    static let miscConfigReq   = 0x010D
    static let touchConfigReq  = 0x0108
}

func ancSetPayload(_ mode: String) -> [UInt8]? {
    // Verified live on Buds Air 5 (2026-05): 0x0404 payload = [01 01 bitmap].
    // bitmap: 01=Off 02=NC 04=Transparency | level bits (inside NC): 10=deep 20=medium 40=light 80=smart
    // Level names include the NC bit so the mode doesn't revert after a lone level command.
    let m = mode.lowercased().replacingOccurrences(of: "_", with: "-")
    switch m {
    case "off", "normal", "none", "0":            return [0x01, 0x01, 0x01]
    case "nc", "on", "anc", "canc", "noise-cancellation": return [0x01, 0x01, 0x02]
    case "trans", "transparency", "transparent", "tp", "t": return [0x01, 0x01, 0x04]
    case "nc-deep", "deep":      return [0x01, 0x01, 0x12]   // NC | deep
    case "nc-medium", "medium":  return [0x01, 0x01, 0x22]   // NC | medium
    case "nc-light", "light":    return [0x01, 0x01, 0x42]   // NC | light
    case "nc-smart", "smart":    return [0x01, 0x01, 0x82]   // NC | smart (adaptive strength)
    default: return nil
    }
}

/// Reassembles AA-framed byte stream into complete frames.
final class FrameParser {
    private var buf: [UInt8] = []
    func feed(_ d: Data) -> [[UInt8]] {
        buf.append(contentsOf: d)
        var out: [[UInt8]] = []
        while buf.count >= 2 {
            if buf[0] != 0xAA { buf.removeFirst(); continue }
            let len = Int(buf[1])
            if buf.count < 2 + len { break }
            out.append(Array(buf[0..<(2 + len)]))
            buf.removeFirst(2 + len)
        }
        return out
    }
}

func frameCode(_ f: [UInt8]) -> Int {
    f.count >= 6 ? Int(f[4]) | (Int(f[5]) << 8) : -1
}

func hexOf<C: Collection>(_ b: C) -> String where C.Element == UInt8 {
    b.map { String(format: "%02X", $0) }.joined(separator: " ")
}

func describe(_ f: [UInt8]) -> String {
    let c = frameCode(f)
    let payload = f.count > 9 ? Array(f[9...]) : []
    switch c {
    case 0x8106:                                     // battery response: [flags][count] (type,level)*count
        guard payload.count >= 2 else { return "battery (empty)" }
        let count = Int(payload[1])
        var parts: [String] = []
        if payload.count == 2 + 2 * count {
            for i in 0..<count {
                let off = 2 + i * 2
                let t = payload[off], lvl = payload[off + 1]
                let name: String
                switch t { case 1: name = "L"; case 2: name = "R"; case 3: name = "Case"; default: continue }
                let pct = lvl <= 100 ? Int(lvl) : Int(lvl) * 10
                parts.append("\(name):\(pct)%")
            }
        } else {                                      // legacy (type,level,charge) triples
            var i = 0
            while i + 2 < payload.count {
                let t = payload[i], lvl = payload[i + 1], chg = payload[i + 2]
                let name: String
                switch t { case 1: name = "L"; case 2: name = "R"; case 3: name = "Case"; default: i += 1; continue }
                let pct = lvl <= 100 ? Int(lvl) : Int(lvl) * 10
                parts.append("\(name):\(pct)%\(chg != 0 ? "+" : "")")
                i += 3
            }
        }
        return parts.isEmpty ? "battery (raw \(hexOf(payload[...])))" : "battery  " + parts.joined(separator: "  ")
    case 0x810C:                                     // ANC config read: last byte = mode bitmap
        guard let last = payload.last else { return "anc-read (empty)" }
        let modeStr: String
        switch last {
        case 0x01: modeStr = "Off"
        case 0x02: modeStr = "Noise Cancellation"
        case 0x04: modeStr = "Transparency"
        case 0x08: modeStr = "0x08 (ancctl's 'NC' bit)"
        case 0x10: modeStr = "NC-Deep"
        case 0x20: modeStr = "NC-Medium"
        case 0x40: modeStr = "NC-Light"
        case 0x80: modeStr = "NC-Smart"
        default:   modeStr = String(format: "0x%02X", last)
        }
        return "anc-read  mode=\(modeStr)  (payload \(hexOf(payload[...])))"
    case 0x8109:                                     // wear report: [status][count](comp,bits)* bit1=wear
        guard payload.count >= 2 else { return "wear (empty)" }
        let count = Int(payload[1])
        var parts: [String] = []
        for i in 0..<count {
            let off = 2 + i * 2
            guard off + 1 < payload.count else { break }
            let comp = payload[off], bits = payload[off + 1]
            let name: String
            switch comp { case 1: name = "L"; case 2: name = "R"; case 3: name = "Case"; default: name = "?\(comp)" }
            parts.append("\(name)=0x\(String(format: "%02X", bits))\(bits & 0x01 != 0 ? "(worn)" : "")")
        }
        return "wear  " + parts.joined(separator: "  ")
    case 0x8404:                                     // ANC set ack
        let st = f.count > 9 ? f[9] : 0xFF
        return "anc-set   status=0x\(String(format: "%02X", st)) \(st == 0 ? "OK" : "FAIL")"
    case 0x8105:                                     // firmware response
        let asc = String(data: Data(payload), encoding: .ascii).map {
            $0.replacingOccurrences(of: "\0", with: "")
        } ?? ""
        return "firmware  \(hexOf(payload[...]))\(asc.isEmpty ? "" : "  ascii=\(asc)")"
    case 0x8205: return "subscription-ack  \(hexOf(payload[...]))"
    case 0x810D: return "misc-config  \(hexOf(payload[...]))"
    case 0x8108: return "touch-config  \(hexOf(payload[...]))"
    case 0x0204: return "status-push (subscription update)  \(hexOf(payload[...]))"
    case 0x050E: return "status-push (battery/status)  \(hexOf(payload[...]))"
    default:
        return String(format: "code=0x%04X  raw: ", c) + hexOf(f[...])
    }
}

func ts() -> String {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f.string(from: Date())
}

func pump(_ cond: () -> Bool, timeout: TimeInterval) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    return cond()
}

func hexToData(_ s: String) -> Data? {
    let clean = s.replacingOccurrences(of: " ", with: "")
        .replacingOccurrences(of: ":", with: "")
        .replacingOccurrences(of: "0x", with: "")
    guard clean.count % 2 == 0, !clean.isEmpty else { return clean.isEmpty ? Data() : nil }
    var d = Data(); var i = clean.startIndex
    while i < clean.endIndex {
        let j = clean.index(i, offsetBy: 2, limitedBy: clean.endIndex) ?? clean.endIndex
        guard let v = UInt8(clean[i..<j], radix: 16) else { return nil }
        d.append(v); i = j
    }
    return d
}

// MARK: - RFCOMM transport (channel 12)

final class RFCClient: NSObject, IOBluetoothRFCOMMChannelDelegate {
    var openDone = false, openOK = false, closed = false
    let parser = FrameParser()
    var onFrame: (([UInt8]) -> Void)?
    func rfcommChannelOpenComplete(_ channel: IOBluetoothRFCOMMChannel, status: IOReturn) {
        openOK = (status == 0); openDone = true
    }
    func rfcommChannelData(_ channel: IOBluetoothRFCOMMChannel, data: UnsafeMutableRawPointer, length: Int) {
        for f in parser.feed(Data(bytes: data, count: length)) { onFrame?(f) }
    }
    func rfcommChannelClosed(_ channel: IOBluetoothRFCOMMChannel) { closed = true }
}

var seqCounter: UInt8 = 0

func runRFCOMM(_ req: Request, listenExtra: TimeInterval) -> Bool {
    guard let device = IOBluetoothDevice(addressString: targetAddr), device.isConnected() else {
        print("[rfcomm] device not connected — run: blueutil --connect \(targetAddr.replacingOccurrences(of: "-", with: ":"))")
        return false
    }
    let client = RFCClient()
    var matched = false
    var got: [UInt8]?
    client.onFrame = { f in
        let hex = hexOf(f[...])
        print("[\(ts())] RX \(f.count)B: \(hex.prefix(240))\(f.count > 60 ? "…" : "")")
        print("             \(describe(f))")
        fflush(stdout)
        if frameCode(f) == req.expect { matched = true; got = f }
    }
    var chan: IOBluetoothRFCOMMChannel?
    var rc: IOReturn = 1
    for attempt in 0..<3 {                          // buds rate-limit rapid reopen
        chan = nil
        rc = device.openRFCOMMChannelSync(&chan, withChannelID: 12, delegate: client)
        if rc == 0 && chan != nil { break }
        print(String(format: "[rfcomm] open attempt %d failed rc=0x%X — retrying…", attempt + 1, UInt32(bitPattern: rc)))
        _ = pump({ false }, timeout: 2.0)
    }
    guard rc == 0, let channel = chan else {
        print(String(format: "[rfcomm] open failed rc=0x%X", UInt32(bitPattern: rc)))
        return false
    }
    _ = pump({ client.openDone }, timeout: 5)
    guard client.openOK else { print("[rfcomm] open-complete failed"); return false }
    _ = pump({ false }, timeout: 3.0)               // wait out the two hello frames

    let frame = encodeOPPO(req.cmd, req.payload, seq: seqCounter); seqCounter &+= 1
    print("[\(ts())] TX \(req.name) cmd=0x\(String(format: "%04X", req.cmd)) \(hexOf(frame[...]))")
    fflush(stdout)
    var buf = Array(frame)
    let wrc = buf.withUnsafeMutableBytes { ptr -> IOReturn in
        guard let base = ptr.baseAddress else { return 1 }
        return channel.writeSync(base, length: UInt16(ptr.count))
    }
    if wrc != 0 { print(String(format: "[rfcomm] write failed rc=0x%X", UInt32(bitPattern: wrc))) }

    let timeout = 4.0 + listenExtra
    let end = Date().addingTimeInterval(timeout)
    while Date() < end && !matched && !client.closed {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    if listenExtra > 0 && matched {
        let extraEnd = Date().addingTimeInterval(listenExtra)
        while Date() < extraEnd && !client.closed {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }
    if !client.closed { channel.close() }
    _ = pump({ client.closed }, timeout: 1.0)
    if matched, let f = got { print("[ok] \(describe(f))") }
    else { print("[rfcomm] no response to \(req.name) within \(String(format: "%.1f", timeout))s") }
    return matched
}

// MARK: - BLE transport (service 08A4: write 0003, notify 0002)

final class BleCmd: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    let req: Request
    var central: CBCentralManager!
    var peripheral: CBPeripheral?
    var writeChar: CBCharacteristic?
    var notifyChar: CBCharacteristic?
    var done = false
    var matched = false
    let parser = FrameParser()

    init(_ req: Request) { self.req = req }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { central.scanForPeripherals(withServices: nil, options: nil) }
        else { print("[ble] BT not powered (\(central.state.rawValue))"); done = true }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? ""
        if name.contains("realme Buds Air 5"), self.peripheral == nil {
            self.peripheral = peripheral
            central.stopScan()
            peripheral.delegate = self
            central.connect(peripheral, options: nil)
            print("[ble] connecting to \(name)…")
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([CBUUID(string: "08A4")])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        print("[ble] connect failed: \(error?.localizedDescription ?? "?")"); done = true
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let svcs = peripheral.services, !svcs.isEmpty else {
            print("[ble] service 08A4 not found"); done = true; return
        }
        for s in svcs { peripheral.discoverCharacteristics(nil, for: s) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let cs = service.characteristics else { return }
        for c in cs {
            let u = c.uuid.uuidString.lowercased()
            // CoreBluetooth prints 16-bit UUIDs short ("0003"); bleak/Linux prints them
            // expanded ("00000003-0000-1000-8000-00805f9b34fb") — match both.
            if u == "0003" || u.hasPrefix("00000003") { writeChar = c }
            if u == "0002" || u.hasPrefix("00000002") { notifyChar = c }
        }
        guard let wc = writeChar else { print("[ble] write char 0003 not found"); done = true; return }
        if let nc = notifyChar { peripheral.setNotifyValue(true, for: nc) }
        // small delay so notify subscription lands before the command goes out
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let frame = encodeOPPO(self.req.cmd, self.req.payload, seq: seqCounter)
            seqCounter &+= 1
            print("[\(ts())] TX \(self.req.name) cmd=0x\(String(format: "%04X", self.req.cmd)) \(hexOf(frame[...]))")
            fflush(stdout)
            peripheral.writeValue(frame, for: wc, type: .withResponse)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if let e = error { print("[ble] write error: \(e.localizedDescription)"); done = true }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let e = error { print("[ble] notify error: \(e.localizedDescription)"); return }
        guard let v = characteristic.value else { return }
        for f in parser.feed(v) {
            print("[\(ts())] RX \(f.count)B: \(hexOf(f[...]).prefix(240))\(f.count > 60 ? "…" : "")")
            print("             \(describe(f))")
            fflush(stdout)
            if frameCode(f) == req.expect { matched = true; done = true }
        }
    }
}

func runBLE(_ req: Request) -> Bool {
    let b = BleCmd(req)
    b.central = CBCentralManager(delegate: b, queue: .main)
    let end = Date().addingTimeInterval(12)
    while Date() < end && !b.done {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
    }
    if let c = b.central, let p = b.peripheral { c.cancelPeripheralConnection(p) }
    pump({ false }, timeout: 0.5)
    if b.matched { print("[ok] matched response received") }
    else { print("[ble] no response to \(req.name)") }
    return b.matched
}

// MARK: - CLI

let args = CommandLine.arguments
func opt(_ n: String, _ d: String) -> String {
    if let i = args.firstIndex(of: n), i + 1 < args.count { return args[i + 1] }
    return d
}
func flag(_ n: String) -> Bool { args.contains(n) }

var requests: [Request] = []
var ai = 1
while ai < args.count {
    switch args[ai] {
    case "--battery":   requests.append(Request(name: "battery", cmd: OPPO.batteryReq, payload: [])); ai += 1
    case "--fw":        requests.append(Request(name: "firmware", cmd: OPPO.firmwareGet, payload: [])); ai += 1
    case "--anc-read":  requests.append(Request(name: "anc-read", cmd: OPPO.ancConfigReq, payload: [0x01, 0x01])); ai += 1
    case "--anc":
        guard ai + 1 < args.count, let p = ancSetPayload(args[ai + 1]) else {
            FileHandle.standardError.write("unknown ANC mode — use off|trans|nc|nc-smart|nc-max|nc-deep|nc-moderate|nc-mild\n".data(using: .utf8)!); exit(1)
        }
        requests.append(Request(name: "anc-set(\(args[ai + 1]))", cmd: OPPO.ancConfigSet, payload: p)); ai += 2
    case "--touch":     requests.append(Request(name: "touch", cmd: OPPO.touchConfigReq, payload: [0x02, 0x03, 0x01])); ai += 1
    case "--misc":      requests.append(Request(name: "misc", cmd: OPPO.miscConfigReq, payload: [0x00])); ai += 1
    case "--sub":       requests.append(Request(name: "subscription", cmd: OPPO.subscriptionSet, payload: [0x09, 0x01, 0x02, 0x03, 0x05])); ai += 1
    case "--raw":
        guard ai + 1 < args.count, let c = Int(args[ai + 1], radix: 16) else {
            FileHandle.standardError.write("--raw expects hex command id, e.g. --raw 0106\n".data(using: .utf8)!); exit(1)
        }
        let pay = hexToData(opt("--payload", "")) ?? Data()
        requests.append(Request(name: "raw(0x\(String(format: "%04X", c)))", cmd: c, payload: Array(pay)))
        ai += 2
    case "--payload", "--listen":
        ai += 2
    case "--ble", "--rfcomm":
        ai += 1
    default: ai += 1
    }
}

guard !requests.isEmpty else {
    print("""
    ancctl — realme Buds Air 5 vendor command tool

      ancctl --battery | --fw | --anc-read | --touch | --misc | --sub
      ancctl --anc off|trans|nc|nc-smart|nc-max|nc-deep|nc-moderate|nc-mild
      ancctl --raw 0106 [--payload "hex"]
      --ble / --rfcomm force a transport (default: RFCOMM, BLE fallback)
      --listen N   keep watching status pushes N extra seconds after a reply

    """)
    exit(0)
}

let listenExtra = Double(opt("--listen", "0")) ?? 0
let forceBle = flag("--ble")
let forceRfcomm = flag("--rfcomm")

var failures = 0
for req in requests {
    print("=== \(req.name) ===")
    var ok = false
    if !forceBle { ok = runRFCOMM(req, listenExtra: listenExtra) }
    if !ok && !forceRfcomm {
        print("[fallback] trying BLE 08A4…")
        ok = runBLE(req)
    }
    if !ok { failures += 1; print("[FAIL] \(req.name)") }
}
print(failures == 0 ? "=== all commands answered ===" : "=== \(failures) command(s) unanswered ===")
exit(failures == 0 ? 0 : 1)
