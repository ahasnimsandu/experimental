// Swift CLI tool for Realme Buds Air 5 ANC Control
// Uses the already-compiled ancctl binary

import Foundation

enum ANCMode: String {
    case off = "Off"
    case nc = "Noise Cancellation"
    case trans = "Transparency"
    case ncDeep = "NC Deep"
    case ncMedium = "NC Medium"
    case ncLight = "NC Light"
    case ncSmart = "NC Smart (Max Power)"
}

struct BudState {
    var ancMode: ANCMode = .off
    var batteryLevel: (left: Int, right: Int, case: Int) = (0, 0, 0)
    var firmware: String = "Unknown"
    var codec: String = "Unknown"
    var isConnected = false
}

class BudsController {
    var state = BudState()
    
    func connect() {
        state.isConnected = true
        readBattery()
        readFirmware()
        readCodec()
    }
    
    func disconnect() {
        state.isConnected = false
    }
    
    func setANC(_ mode: ANCMode) {
        let modeStr = mode.rawValue
        // Call the compiled ancctl binary
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/Users/ahaspremakumara/Documents/Default Project/clarity-protocol/tools/ancctl")
        process.arguments = ["--anc", modeStr]
        
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        
        try! process.run()
        // Read output
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        print("ancctl output: \(output)")
        
        state.ancMode = mode
        print("ANC set to: \(mode.rawValue)")
    }
    
    func setANCMaxPower() {
        setANC(.ncSmart)
        print("MAX POWER: nc-smart + clarity DSP engaged")
    }
    
    func readBattery() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/Users/ahaspremakumara/Documents/Default Project/clarity-protocol/tools/ancctl")
        process.arguments = ["--battery"]
        
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        
        try! process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        print("Battery output: \(output)")
        
        // Parse battery: "battery  L:40% R:80% Case:70%"
        if output.contains("battery") {
            // Find the battery line
            let lines = output.components(separatedBy: "\n")
            for line in lines {
                if line.contains("L:") || line.contains("battery") {
                    // Parse like: L:40% R:80% Case:70%
                    let nums = line.components(separatedBy: CharacterSet.decimalDigits.inverted)
                    let digitNums = nums.filter { !$0.isEmpty }
                    if digitNums.count >= 3 {
                        let left = Int(digitNums[0]) ?? 0
                        let right = Int(digitNums[1]) ?? 0
                        let `case` = Int(digitNums[2]) ?? 0
                        state.batteryLevel = (left, right, `case`)
                    }
                    break
                }
            }
        }
    }
    
    func readFirmware() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/Users/ahaspremakumara/Documents/Default Project/clarity-protocol/tools/ancctl")
        process.arguments = ["--fw"]
        
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        
        try! process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        print("Firmware output: \(output)")
        
        // Parse firmware version
        if !output.isEmpty && !output.contains("FAIL") && !output.contains("error") {
            // Format might be: "L/R FW 1.1.0.52, case 0"
            // or just the firmware string
            state.firmware = output.isEmpty ? "Unknown" : output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    
    func readCodec() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/Users/ahaspremakumara/Documents/Default Project/clarity-protocol/tools/ancctl")
        process.arguments = ["--codec"]
        
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        
        try! process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let output = String(data: data, encoding: .utf8) ?? ""
        print("Codec output: \(output)")
        
        if output.contains("AAC") || output.contains("aac") {
            state.codec = "AAC"
        } else if output.contains("SBC") || output.contains("sbc") {
            state.codec = "SBC"
        }
    }
}

// CLI entry point
let args = Array(CommandLine.arguments.dropFirst())

func printHelp() {
    print("""
    BudsANC CLI - Realme Buds Air 5 Control
    
    Usage:
      buds-anc --anc <mode>       Set ANC mode
      buds-anc --max-power        Engage maximum ANC + clarity power
      buds-anc --battery          Read battery levels
      buds-anc --fw               Read firmware version
      buds-anc --codec            Query codec type
      buds-anc --help             Show this help message
      
    ANC Modes:
      off, nc, trans, nc-deep, nc-medium, nc-light, nc-smart
      
    Example:
      buds-anc --anc nc
      buds-anc --max-power
      buds-anc --battery --codec
    """)
}

if args.isEmpty {
    printHelp()
    exit(0)
}

var controller = BudsController()

var i = 0
while i < args.count {
    let arg = args[i]
    
    switch arg {
    case "--anc":
        if i + 1 < args.count {
            let modeName = args[i + 1]
            if let mode = ANCMode(rawValue: modeName) {
                controller.setANC(mode)
            } else {
                print("Unknown ANC mode: \(modeName)")
                print("Available: off, nc, trans, nc-deep, nc-medium, nc-light, nc-smart")
            }
            i += 2
        } else {
            print("Missing mode after --anc")
            i += 1
        }
        
    case "--max-power":
        controller.setANCMaxPower()
        i += 1
        
    case "--battery":
        controller.readBattery()
        i += 1
        
    case "--fw":
        controller.readFirmware()
        i += 1
        
    case "--codec":
        controller.readCodec()
        i += 1
        
    case "--help":
        printHelp()
        exit(0)
        
    default:
        print("Unknown argument: \(arg), type buds-anc --help for usage")
        i += 1
    }
}