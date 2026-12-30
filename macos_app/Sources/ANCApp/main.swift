import IOBluetooth
import CoreBluetooth

// Entry point for CLI usage
print("BudsANC utility for Realme Buds Air 5 ANC control")
print("Usage: BudsANC --anc <mode> | --battery | --fw | --wear")
print()

let args = Array(CommandLine.arguments.dropFirst())

if args.contains("--anc") {
    let idx = args.firstIndex(of: "--anc")!
    let mode = args[idx + 1].lowercased()
    setANC(mode: mode)
} else if args.contains("--battery") {
    readBattery()
} else if args.contains("--fw") {
    readFirmware()
} else if args.contains("--wear") {
    readWear()
} else {
    print("Available modes: off, nc, trans, nc-deep, nc-medium, nc-light, nc-smart")
    print("Try: BudsANC --anc nc")
}

func setANC(mode: String) {
    let payloads: [String: [UInt8]] = [
        "off": [0x01, 0x01, 0x01],
        "nc": [0x01, 0x01, 0x02],
        "trans": [0x01, 0x01, 0x04],
        "nc-deep": [0x01, 0x01, 0x12],
        "nc-medium": [0x01, 0x01, 0x22],
        "nc-light": [0x01, 0x01, 0x42],
        "nc-smart": [0x01, 0x01, 0x82],
    ]
    
    if let data = payloads[mode] {
        print("Setting ANC mode: \(mode)")
        print("Payload: \(data.hexOf())")
        // TODO: Send over RFCOMM/BLE
    } else {
        print("Unknown mode: \(mode)")
    }
}

func readBattery() {
    print("Reading battery...")
    // TODO: Implement
}

func readFirmware() {
    print("Reading firmware...")
    // TODO: Implement
}

func readWear() {
    print("Reading wear status...")
    // TODO: Implement
}

// Helper
extension Array where Element == UInt8 {
    func hexOf() -> String {
        return self.map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}