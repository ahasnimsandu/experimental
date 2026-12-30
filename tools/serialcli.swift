// serialcli.swift — RFCOMM command-line client for the realme Buds Air 5 vendor channel (ch12).
// Replaces the dead /dev/cu PTY path; uses IOBluetooth API directly.
//
// usage:
//   serialcli --listen 5                      # passive capture only
//   serialcli --text "AT" --listen 3          # send line + CRLF, capture reply
//   serialcli --hex "AA 01 00 00" --listen 3  # send raw bytes
//   serialcli --file script.txt --listen 5    # lines: ">AT" (send), "# comment", or hex after ">hex:"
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

func ts() -> String {
    let t = Date()
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f.string(from: t)
}

final class Client: NSObject, IOBluetoothRFCOMMChannelDelegate {
    var openDone = false
    var openOK = false
    var closed = false
    var rxTotal = 0
    var rxBytes = 0
    var lastRX = Date.distantPast
    var onRX: ((Data) -> Void)?

    func rfcommChannelOpenComplete(_ channel: IOBluetoothRFCOMMChannel, status: IOReturn) {
        openOK = (status == 0); openDone = true
    }
    func rfcommChannelData(_ channel: IOBluetoothRFCOMMChannel, data: UnsafeMutableRawPointer, length: Int) {
        let d = Data(bytes: data, count: length)
        rxTotal += 1; rxBytes += length; lastRX = Date()
        onRX?(d)
    }
    func rfcommChannelClosed(_ channel: IOBluetoothRFCOMMChannel) {
        closed = true
    }
}

// ---- args ----
let args = CommandLine.arguments
func opt(_ n: String, _ d: String) -> String {
    if let i = args.firstIndex(of: n), i + 1 < args.count { return args[i + 1] }
    return d
}
let listenSec = Double(opt("--listen", "3")) ?? 3
let gapSec = Double(opt("--gap", "2.0")) ?? 2.0
let fileArg = opt("--file", "")

enum Out { case text(String), hex(String) }
var sends: [Out] = []
if !fileArg.isEmpty {
    guard let content = try? String(contentsOfFile: fileArg, encoding: .utf8) else {
        FileHandle.standardError.write("cannot read \(fileArg)\n".data(using: .utf8)!); exit(1)
    }
    for line in content.components(separatedBy: "\n") {
        let l = line.trimmingCharacters(in: .whitespaces)
        if l.isEmpty || l.hasPrefix("#") { continue }
        if l.hasPrefix(">hex:") { sends.append(.hex(String(l.dropFirst(5)))) }
        else if l.hasPrefix(">") { sends.append(.text(String(l.dropFirst(1)))) }
    }
}
// walk argv in order so repeated --text/--hex flags all register
var ai = 0
while ai < args.count {
    switch args[ai] {
    case "--text":
        if ai + 1 < args.count { sends.append(.text(args[ai + 1])); ai += 2 } else { ai += 1 }
    case "--hex":
        if ai + 1 < args.count { sends.append(.hex(args[ai + 1])); ai += 2 } else { ai += 1 }
    case "--gap", "--listen", "--file":
        ai += 2
    default:
        ai += 1
    }
}

guard let device = IOBluetoothDevice(addressString: targetAddr) else {
    FileHandle.standardError.write("device not found\n".data(using: .utf8)!); exit(1)
}
if !device.isConnected() {
    FileHandle.standardError.write("device not connected — run: blueutil --connect \(targetAddr)\n".data(using: .utf8)!); exit(1)
}

let client = Client()
client.onRX = { d in
    let hex = d.map { String(format: "%02X", $0) }.joined(separator: " ")
    let asc = String(data: d, encoding: .ascii)?.replacingOccurrences(of: "\0", with: "·") ?? ""
    print("[\(ts())] RX \(d.count)B: \(hex)")
    print("            ascii: \(asc.prefix(200))")
    fflush(stdout)
}

var chan: IOBluetoothRFCOMMChannel?
let rc = device.openRFCOMMChannelSync(&chan, withChannelID: 12, delegate: client)
guard rc == 0, let channel = chan else {
    FileHandle.standardError.write(String(format: "open failed rc=0x%X\n", UInt32(bitPattern: rc)).data(using: .utf8)!); exit(1)
}
_ = pump({ client.openDone }, timeout: 5)
guard client.openOK else { FileHandle.standardError.write("open complete failed\n".data(using: .utf8)!); exit(1) }
print("[\(ts())] RFCOMM ch12 open")

// passive window: wait for the two unsolicited hello frames (arrive ~1s and ~2s after open)
let passiveEnd = Date().addingTimeInterval(3.0)
while Date() < passiveEnd {
    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
}
if client.rxTotal > 0 { print("[\(ts())] pre-send frames (hello): \(client.rxTotal)") }

for s in sends {
    let payload: [UInt8]
    switch s {
    case .text(let t):
        var b = Array(t.utf8)
        if !t.hasSuffix("\n") { b += [0x0D, 0x0A] }
        payload = b
    case .hex(let h):
        let cleaned = h.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "0x", with: "")
        var out: [UInt8] = []
        var i = cleaned.startIndex
        while i < cleaned.endIndex {
            let j = cleaned.index(i, offsetBy: 2, limitedBy: cleaned.endIndex) ?? cleaned.endIndex
            let pair = String(cleaned[i..<j])
            if let v = UInt8(pair, radix: 16) { out.append(v) } else { break }
            i = j
        }
        payload = out
    }
    let hex = payload.map { String(format: "%02X", $0) }.joined(separator: " ")
    print("[\(ts())] TX \(payload.count)B: \(hex)")
    fflush(stdout)
    var buf = payload
    let wrc = buf.withUnsafeMutableBytes { ptr -> IOReturn in
        guard let base = ptr.baseAddress else { return 1 }
        return channel.writeSync(base, length: UInt16(ptr.count))
    }
    if wrc != 0 { print("[\(ts())] write rc=0x\(String(UInt32(bitPattern: wrc), radix: 16))") }
    // gap: attribute any reply to THIS send
    let gapEnd = Date().addingTimeInterval(gapSec)
    while Date() < gapEnd && !client.closed {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
}

// capture window
let end = Date().addingTimeInterval(listenSec)
while Date() < end && !client.closed {
    RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.05))
}
print("[\(ts())] done: rxEvents=\(client.rxTotal) rxBytes=\(client.rxBytes) closed=\(client.closed)")
if !client.closed { channel.close() }
exit(0)
