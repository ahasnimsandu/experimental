// sweep_oracle.swift — find state-changing vendor commands using the hello frames as an oracle.
// Cycle: open RFCOMM -> capture hello state (F1+F2) -> write one candidate -> close -> repeat.
// Diff report shows which state fields each candidate command mutates.
import IOBluetooth
import Foundation

let targetAddr = "08-12-87-A1-89-8F"

func pump(_ cond: () -> Bool, timeout: TimeInterval) -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
    return cond()
}

final class Sink: NSObject, IOBluetoothRFCOMMChannelDelegate {
    var frames: [Data] = []
    var closed = false
    func rfcommChannelOpenComplete(_ c: IOBluetoothRFCOMMChannel, status: IOReturn) {}
    func rfcommChannelData(_ c: IOBluetoothRFCOMMChannel, data: UnsafeMutableRawPointer, length: Int) {
        frames.append(Data(bytes: data, count: length))
    }
    func rfcommChannelClosed(_ c: IOBluetoothRFCOMMChannel) { closed = true }
}

// ---- frame parsing ----
// observed: AA | LEN | payload[LEN]; payload = 00 00 | TYPE | SUB | CTR | LEN16 | DATA[LEN16]
// we diff only DATA sections (ignore CTR/session counter)
func dataSection(_ f: Data) -> (type: UInt8, sub: UInt8, data: Data)? {
    guard f.count >= 8, f[0] == 0xAA else { return nil }
    let len = Int(f[1])
    guard f.count >= 2 + len else { return nil }
    let p = Array(f[2..<2 + len])
    guard p.count >= 7 else { return nil }
    let type = p[2], sub = p[3]
    let n = Int(p[5]) | (Int(p[6]) << 8)
    guard p.count >= 7 + n else { return (type, sub, Data(p[7...])) }
    return (type, sub, Data(p[7..<7 + n]))
}

func hexs(_ d: Data) -> String { d.map { String(format: "%02X", $0) }.joined(separator: " ") }

// ---- session: capture hello ----
func captureHello() -> (f1: Data?, f2: Data?)? {
    for attempt in 0..<2 {
        guard let device = IOBluetoothDevice(addressString: targetAddr), device.isConnected() else { return nil }
        let sink = Sink()
        var chan: IOBluetoothRFCOMMChannel?
        let rc = device.openRFCOMMChannelSync(&chan, withChannelID: 12, delegate: sink)
        guard rc == 0, let channel = chan else {
            _ = pump({ false }, timeout: 0.8 + Double(attempt)); continue
        }
        _ = pump({ sink.frames.count >= 2 }, timeout: 3.0)
        let f1 = sink.frames.first { $0.count == 17 || ($0.count > 1 && $0[0] == 0xAA && Int($0[1]) == 0x0D) }
        let f2 = sink.frames.first { $0.count == 25 }
        channel.close()
        _ = pump({ sink.closed }, timeout: 0.8)
        if f1 != nil || f2 != nil { return (f1, f2) }
    }
    return nil
}

func sendOnChannel(_ payload: [UInt8]) -> Bool {
    guard let device = IOBluetoothDevice(addressString: targetAddr), device.isConnected() else { return false }
    let sink = Sink()
    var chan: IOBluetoothRFCOMMChannel?
    let rc = device.openRFCOMMChannelSync(&chan, withChannelID: 12, delegate: sink)
    guard rc == 0, let channel = chan else { return false }
    _ = pump({ sink.frames.count >= 2 }, timeout: 3.0)   // wait out hello
    var buf = payload
    let wrc = buf.withUnsafeMutableBytes { ptr -> IOReturn in
        guard let base = ptr.baseAddress else { return 1 }
        return channel.writeSync(base, length: UInt16(ptr.count))
    }
    _ = pump({ false }, timeout: 0.3)                    // let it process
    channel.close()
    _ = pump({ sink.closed }, timeout: 0.8)
    return wrc == 0
}

// ---- candidate list ----
let args = CommandLine.arguments
func opt(_ n: String, _ d: String) -> String {
    if let i = args.firstIndex(of: n), i + 1 < args.count { return args[i + 1] }
    return d
}
var cmds: [[UInt8]] = []
let rangeStr = opt("--ops", "1-64")
let parts = rangeStr.split(separator: ",")
for part in parts {
    if part.contains("-") {
        let ab = part.split(separator: "-")
        if let a = Int(ab[0]), let b = Int(ab[1]) { for op in a...b { cmds.append([0xAA, 0x02, UInt8(op), 0x00]) } }
    } else if let op = Int(part) {
        cmds.append([0xAA, 0x02, UInt8(op), 0x00])
    }
}
for extra in args.filter({ $0.hasPrefix("--cmd:") }) {
    let hexStr = String(extra.dropFirst(6)).replacingOccurrences(of: " ", with: "")
    var b: [UInt8] = []; var i = hexStr.startIndex
    while i < hexStr.endIndex {
        let j = hexStr.index(i, offsetBy: 2, limitedBy: hexStr.endIndex) ?? hexStr.endIndex
        if let v = UInt8(hexStr[i..<j], radix: 16) { b.append(v) } else { break }
        i = j
    }
    if !b.isEmpty { cmds.append(b) }
}

print("=== oracle sweep: \(cmds.count) candidates ===")

// baseline
guard let base = captureHello() else { print("FATAL: cannot capture baseline"); exit(1) }
func report(_ label: String, _ s: (f1: Data?, f2: Data?)) {
    let d1 = s.f1.flatMap(dataSection)
    let d2 = s.f2.flatMap(dataSection)
    print("  \(label): F1[\(d1.map { hexs($0.data).count > 0 ? hexs($0.data) : "-" } ?? "n/a")] F2[\(d2.map { hexs($0.data) } ?? "n/a")]")
}
print("baseline:")
report("init", base)
var prev = base

var changes = 0
for (i, cmd) in cmds.enumerated() {
    guard sendOnChannel(cmd) else { print("  [\(i)] send failed"); continue }
    guard let snap = captureHello() else { print("  [\(i)] capture failed (2 attempts)"); continue }
    let b1 = prev.f1.flatMap(dataSection)?.data
    let n1 = snap.f1.flatMap(dataSection)?.data
    let b2 = prev.f2.flatMap(dataSection)?.data
    let n2 = snap.f2.flatMap(dataSection)?.data
    var diffs: [String] = []
    if let a = b1, let b = n1, a != b {
        diffs.append("F1: \(hexs(a)) -> \(hexs(b))")
    }
    if let a = b2, let b = n2, a != b {
        diffs.append("F2: \(hexs(a)) -> \(hexs(b))")
    }
    let cmdHex = cmd.map { String(format: "%02X", $0) }.joined(separator: " ")
    if diffs.isEmpty {
        if i % 16 == 0 { print("  [\(i)] \(cmdHex) — no change") }
    } else {
        changes += 1
        print("  [\(i)] \(cmdHex)  *** STATE CHANGE ***")
        for d in diffs { print("        \(d)") }
    }
    prev = snap
}
print("=== sweep done: \(changes)/\(cmds.count) candidates mutated state ===")
exit(0)
