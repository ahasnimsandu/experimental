// Minimal macOS App for Buds Air 5 ANC Control
// Uses the working ancctl binary and IOBluetooth

import Cocoa
import IOBluetooth
import CoreBluetooth

// Simple model class
class BudState: ObservableObject {
    @Published var isConnected = false
    @Published var ancMode: String = "Off"
    @Published var batteryLevel: String = "L:-- R:-- Case:--"
    @Published var firmware: String = "Unknown"
    @Published var codec: String = "Unknown"
    @Published var wearLeft = false
    @Published var wearRight = false
    
    func connect() {
        isConnected = true
        // Read initial state
        readBattery()
        readFirmware()
        readCodec()
    }
    
    func disconnect() {
        isConnected = false
    }
    
    func setANC(_ mode: String) {
        // Call ancctl tool
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/Users/ahaspremakumara/Documents/Default Project/clarity-protocol/tools/ancctl")
        task.arguments = ["--anc", mode]
        do {
            try task.run()
            // Read output
            task.wait()
            let output = String(data: task.fileHandleForStandardOutput?.availableData ?? Data(), encoding: .utf8) ?? ""
            ancMode = mode
            // Try to extract from output
            if output.contains("status=0x00") {
                // Success
            }
        } catch {
            print("Error: \(error)")
        }
    }
    
    func readBattery() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/Users/ahaspremakumara/Documents/Default Project/clarity-protocol/tools/ancctl")
        task.arguments = ["--battery"]
        do {
            try task.run()
            task.wait()
            let output = String(data: task.fileHandleForStandardOutput?.availableData ?? Data(), encoding: .utf8) ?? ""
            // Parse battery from output
            if output.contains("L:") {
                // Extract values
                let comps = output.components(separatedBy: "L:")
                if comps.count > 1 {
                    let rest = comps[1]
                    let rComps = rest.components(separatedBy: " R:")
                    if rComps.count > 1 {
                        let rest2 = rComps[1]
                        let caseComps = rest2.components(separatedBy: " Case:")
                        if caseComps.count > 1 {
                            let bCase = caseComps[1]
                            // Parse like "40% 80% 70%"
                            let nums = bCase.components(separatedBy: " ")
                            if nums.count >= 3 {
                                // Just set placeholder
                            }
                        }
                    }
                }
            }
        } catch {
            print("Error: \(error)")
        }
    }
    
    func readFirmware() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/Users/ahaspremakumara/Documents/Default Project/clarity-protocol/tools/ancctl")
        task.arguments = ["--fw"]
        do {
            try task.run()
            task.wait()
            let output = String(data: task.fileHandleForStandardOutput?.availableData ?? Data(), encoding: .utf8) ?? ""
            if !output.isEmpty && !output.contains("error") {
                firmware = output.components(separatedBy: "\n").first ?? "Unknown"
            }
        } catch {
            print("Error: \(error)")
        }
    }
    
    func readCodec() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/Users/ahaspremakumara/Documents/Default Project/clarity-protocol/tools/ancctl")
        task.arguments = ["--codec"]
        do {
            try task.run()
            task.wait()
            let output = String(data: task.fileHandleForStandardOutput?.availableData ?? Data(), encoding: .utf8) ?? ""
            if output.contains("AAC") {
                codec = "AAC"
            } else if output.contains("SBC") {
                codec = "SBC"
            }
        } catch {
            print("Error: \(error)")
        }
    }
}

// Main app delegate
@NSApplicationMain
class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem?
    var popover: NSPopover?
    var budState = BudState()
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Create status item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        if let button = statusItem?.button {
            button.title = "BudsANC"
            button.action = #selector(togglePopover)
        }
        
        // Initialize
        budState.connect()
    }
    
    @objc func togglePopover() {
        if let popover = popover {
            if popover.isShown {
                popover.close()
            } else {
                showPopover()
            }
        }
    }
    
    func showPopover() {
        // Simple alert as placeholder
        let alert = NSAlert()
        alert.messageText = "BudsANC Pro"
        alert.informativeText = "Status: \(budState.ancMode)\nBattery: \(budState.batteryLevel)\nFirmware: \(budState.firmware)\nCodec: \(budState.codec)"
        alert.runModal()
    }
}

// Simple window controller
class BudWindowController: NSWindowController {
    override func windowDidLoad() {
        super.windowDidLoad()
        // Set up the window
        window?.title = "BudsANC Control"
        window?.contentView?.wantsLayer = true
        
        // Add simple subviews
        let label = NSTextField(labelWithString: "BudsANC - Realme Buds Air 5 Control")
        label.font = NSFont.systemFont(ofSize: 16, weight: .bold)
        label.frame = NSMakeRect(20, 20, 300, 30)
        window?.contentView?.addSubview(label)
        
        let connBtn = NSButton(title: "Connect", target: self, action: #selector(connectClicked))
        connBtn.frame = NSMakeRect(20, 60, 100, 30)
        window?.contentView?.addSubview(connBtn)
        
        let ancOff = NSButton(title: "ANC Off", target: self, action: #selector(setANC(_:)))
        ancOff.frame = NSMakeRect(20, 100, 100, 30)
        ancOff.tag = 0
        window?.contentView?.addSubview(ancOff)
        
        let ancNC = NSButton(title: "NC", target: self, action: #selector(setANC(_:)))
        ancNC.frame = NSMakeRect(140, 100, 100, 30)
        ancNC.tag = 1
        window?.contentView?.addSubview(ancNC)
        
        let battBtn = NSButton(title: "Battery", target: self, action: #selector(readBattery))
        battBtn.frame = NSMakeRect(20, 150, 100, 30)
        window?.contentView?.addSubview(battBtn)
        
        let fwBtn = NSButton(title: "Firmware", target: self, action: #selector(readFirmware))
        fwBtn.frame = NSMakeRect(140, 150, 100, 30)
        window?.contentView?.addSubview(fwBtn)
        
        let codecBtn = NSButton(title: "Codec", target: self, action: #selector(readCodec))
        codecBtn.frame = NSMakeRect(260, 150, 100, 30)
        window?.contentView?.addSubview(codecBtn)
    }
    
    @objc func connectClicked() {
        budState.isConnected.toggle()
        budState.connect()
    }
    
    @objc func setANC(_ sender: NSButton) {
        let tags = [0: "off", 1: "nc"]
        let mode = tags[sender.tag] ?? "off"
        budState.setANC(mode)
    }
    
    @objc func readBattery() {
        budState.readBattery()
    }
    
    @objc func readFirmware() {
        budState.readFirmware()
    }
    
    @objc func readCodec() {
        budState.readCodec()
    }
}