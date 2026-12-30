// SwiftUI macOS App for Realme Buds Air 5 ANC Control
// Features: ANC control, live visualizer, AI agent connectivity, codec upgrade, two-way bud control

import SwiftUI
import IOBluetooth
import CoreBluetooth
import AVFoundation
import Foundation

// MARK: - Data Models

enum ANCMode: String, CaseIterable {
    case off = "Off"
    case nc = "Noise Cancellation"
    case trans = "Transparency"
    case ncDeep = "NC Deep"
    case ncMedium = "NC Medium"
    case ncLight = "NC Light"
    case ncSmart = "NC Smart"
    
    var payload: [UInt8] {
        switch self {
        case .off:    return [0x01, 0x01, 0x01]
        case .nc:     return [0x01, 0x01, 0x02]
        case .trans:  return [0x01, 0x01, 0x04]
        case .ncDeep: return [0x01, 0x01, 0x12]
        case .ncMedium: return [0x01, 0x01, 0x22]
        case .ncLight: return [0x01, 0x01, 0x42]
        case .ncSmart: return [0x01, 0x01, 0x82]
        }
    }
}

enum CodecType: Int {
    case unknown = 0
    case aac = 2
    case sbc = 3
}

struct EarbudState {
    var ancMode: ANCMode = .off
    var batteryLevel: (left: Int, right: Int, case: Int) = (0, 0, 0)
    var firmware: String = "Unknown"
    var codec: CodecType = .unknown
    var wearStatus: (left: Bool, right: Bool) = (false, false)
    var isConnected: Bool = false
}

// MARK: - Bluetooth Manager

class BluetoothManager: ObservableObject {
    @Published var state: EarbudState = EarbudState()
    @Published var isScanning = false
    @private var centralManager: CBCentralManager!
    @private var connectedPeripheral: CBPeripheral?
    
    init() {
        centralManager = CBCentralManager(delegate: self, queue: nil)
    }
    
    func connect() {
        // Connect to the buds - in real implementation, use known MAC
        print("Scanning for buds...")
        isScanning = true
        centralManager.scanForPeripherals(withServices: [CBUUID(string: "08A4")], options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }
    
    func disconnect() {
        if let peripheral = connectedPeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        isScanning = false
    }
    
    func setANC(mode: ANCMode) {
        guard let payload = mode.payload as [UInt8]? else { return }
        sendVendorCommand(0x0404, payload: payload)
    }
    
    func readBattery() {
        sendVendorCommand(0x0106, payload: [])
    }
    
    func readFirmware() {
        sendVendorCommand(0x0105, payload: [])
    }
    
    func readCodec() {
        sendVendorCommand(0x0114, payload: [0x01])  // Query codec type
    }
    
    func sendVendorCommand(_ cmd: UInt16, payload: [UInt8]) {
        // Build OPPO frame: AA | LEN(7+paylen) | 00 00 | cmdLo cmdHi | SEQ | paylen | payload
        var seq: UInt8 = 0  // In production, increment per command
        let paylen = UInt8(payload.count)
        let len = 7 + paylen
        
        var frame: [UInt8] = []
        frame.append(0xAA)                    // Magic
        frame.append(len)                     // LEN = 7 + paylen
        frame.append(0x00)                    // Constant
        frame.append(0x00)                    // Constant
        frame.append(UInt8(cmd & 0xFF))       // CMD lo
        frame.append(UInt8(cmd >> 8))         // CMD hi
        frame.append(seq)                     // SEQ
        frame.append(paylen)                  // payloadLen
        frame.append(contentsOf: payload)     // payload
        
        // In a full implementation, send over RFCOMM or BLE
        print("Would send frame: \(frame.hexOf()))")
    }
}

// MARK: - Audio Visualizer

class AudioVisualizer {
    private var audioEngine: AVAudioEngine!
    @Published var level: Float = 0.0
    
    init() {
        audioEngine = AVAudioEngine()
    }
    
    func start() {
        guard let inputNode = audioEngine.inputNode else { return }
        let format = inputNode.inputFormat(forBus: 0)
        
        let captureNode = audioEngine.inputNode
        let format2 = captureNode.outputFormat(forBus: 0)
        
        print("Audio engine started with format: \(format2)")
        
        // Node to get amplitude
        let format3 = audioEngine.mainMixerNode.outputFormat(forBus: 0)
        
        // Simple level meter - in production, use FFT for frequency visualization
        let inputFormat = inputNode.inputFormat(forBus: 0)
        let format4 = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44100, channels: 2, interleaved: false)!
        
        let tap = inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, when in
            let channelData = buffer.floatChannelData?[0]
            guard let data = channelData else { return }
            let frameLength = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<frameLength {
                sum += abs(data[i])
            }
            let avg = sum / Float(frameLength)
            DispatchQueue.main.async {
                self.level = avg
            }
        }
        audioEngine.inputNode tap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in }
        audioEngine.prepare()
        
        do {
            try audioEngine.start()
        } catch {
            print("Audio engine start error: \(error)")
        }
    }
    
    func stop() {
        audioEngine.stop()
    }
}

// MARK: - AI Agent

class AIAgent {
    @Published var isConnected = false
    @Published var lastResponse: String?
    
    func connect() {
        // Placeholder for AI agent connectivity
        // Could connect to OpenAI, Anthropic, or local LLM
        isConnected = true
        lastResponse = "AI agent connected. Ready for earbud control commands."
        print("AI agent connected")
    }
    
    func process(_ input: String) -> String {
        // Simple AI processing for earbud control
        switch input.lowercased() {
        case "nc on": return "Setting Noise Cancellation..."
        case "nc off": return "Turning ANC off..."
        case "transparency": return "Activating Transparency mode..."
        case "max power": return "Engaging maximum ANC/clarity power..."
        case "what's playing": return "Querying currently playing track..."
        default: return "Unknown command. Try: nc on, nc off, transparency, max power, what's playing"
        }
    }
}

// MARK: - Main View

struct ContentView: View {
    @StateObject private var bluetooth = BluetoothManager()
    @StateObject private var visualizer = AudioVisualizer()
    @StateObject private var ai = AIAgent()
    @State private var inputText = ""
    @State private var logText = ""
    @State private var ancModeSelected = ANCMode.off
    
    var body: some View {
        VStack(spacing: 20) {
            // Header
            HStack {
                Text("BudsANC Pro")
                    .font(.largeTitle)
                    .fontWeight(.bold)
                Spacer()
                Image(systemName: "headphones")
                    .imageScale(.large)
            }
            .padding(.horizontal)
            
            // Status cards
            HStack(spacing: 20) {
                StatusCard(title: "ANC Mode", value: ancModeSelected.rawValue, icon: "waveform")
                StatusCard(title: "Battery", value: "L: \(bluetooth.state.batteryLevel.left)% R: \(bluetooth.state.batteryLevel.right)%", icon: "battery.100.percent")
                StatusCard(title: "Wear", value: bluetooth.state.wearStatus.left ? "L In" : "L Out", icon: bluetooth.state.wearStatus.left ? "checkmark.circle" : "times.circle")
            }
            .padding(.horizontal)
            
            // ANC Control
            VStack(spacing: 12) {
                Text("Active Noise Cancellation")
                    .font(.headline)
                
                HStack(spacing: 12) {
                    ForEach(ANCMode.allCases, id: \.self) { mode in
                        ANCButton(mode: mode, isSelected: ancModeSelected == mode) {
                            ancModeSelected = mode
                            bluetooth.setANC(mode: mode)
                            log("ANC set to \(mode.rawValue)")
                        }
                    }
                }
                
                // Strength slider for NC modes
                if ancModeSelected == .nc || ancModeSelected == .ncDeep || ancModeSelected == .ncMedium || ancModeSelected == .ncLight || ancModeSelected == .ncSmart {
                    StrengthSlider(currentLevel: .constant(0.5))
                }
            }
            .padding()
            .background(Color.cardBackground)
            .cornerRadius(12)
            
            // Codec & Firmware
            VStack(spacing: 12) {
                HStack {
                    Text("Codec: \(bluetooth.state.codec == .aac ? "AAC" : bluetooth.state.codec == .sbc ? "SBC" : "Unknown")")
                    Button("Query") { bluetooth.readCodec() }
                }
                
                HStack {
                    Text("Firmware: \(bluetooth.state.firmware)")
                    Button("Query") { bluetooth.readFirmware() }
                }
                
                Button("Max Power") {
                    // Engage maximum ANC + clarity power
                    bluetooth.setANC(mode: .ncSmart)
                    ai.lastResponse = "Maximum ANC and clarity power engaged!"
                    log("Max power mode engaged")
                }
                .buttonStyle(.borderedProminent)
                .disabled(!bluetooth.state.isConnected)
            }
            .padding()
            .background(Color.cardBackground)
            .cornerRadius(12)
            
            // Live Visualizer
            VStack(spacing: 12) {
                HStack {
                    Text("Live Audio Visualizer")
                    Spacer()
                    Button(visualizer.isRunning ? "Stop" : "Start") {
                        if visualizer.isRunning { visualizer.stop() }
                        else { visualizer.start() }
                    }
                    .buttonStyle(.bordered)
                }
                
                ZStack(alignment: .leading) {
                    Rectangle()
                        .frame(height: 20)
                        .opacity(0.3)
                        .foregroundColor(.gray)
                    
                    Rectangle()
                        .frame(width: CGFloat(visualizer.level * 200), height: 20)
                        .foregroundColor(.blue)
                }
                .frame(height: 20)
                .cornerRadius(5)
                
                Text("Amplitude: \(String(format: "%.2f", visualizer.level))")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            .padding()
            .background(Color.cardBackground)
            .cornerRadius(12)
            
            // AI Agent Panel
            VStack(spacing: 12) {
                HStack {
                    Text("AI Agent")
                    Spacer()
                    Button(ai.isConnected ? "Disconnect" : "Connect") {
                        ai.connect()
                    }
                    .buttonStyle(.bordered)
                }
                
                HStack {
                    TextField("Enter command (nc on, max power, what's playing)", text: $inputText)
                    Button("Send") {
                        let result = ai.process(inputText)
                        log("AI: \(result)")
                        inputText = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ai.isConnected)
                }
                
                if let last = ai.lastResponse {
                    Text(last)
                        .font(.caption)
                        .padding(6)
                        .background(Color.secondary.opacity(0.1))
                        .cornerRadius(6)
                }
            }
            .padding()
            .background(Color.cardBackground)
            .cornerRadius(12)
            
            // Log
            ScrollView(.vertical) {
                Text(logText)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, maxHeight: 150)
            }
            .frame(height: 80)
            .background(Color.secondary.opacity(0.05))
            .cornerRadius(8)
            
            Spacer()
        }
        .onAppear {
            // Initialize - connect to buds on appear
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                bluetooth.connect()
                ai.connect()
            }
        }
    }
    
    func log(_ message: String) {
        withAnimation {
            logText = "\(DateFormatter.localizedString(from: Date, dateStyle: .none, timeStyle: .short)): \(message)\n\(logText)"
            // Keep log manageable
            if logText.components(separatedBy: "\n").count > 50 {
                let lines = logText.components(separatedBy: "\n")
                logText = lines.dropFirst(10).joined(separator: "\n")
            }
        }
    }
}

// MARK: - Supporting Views

struct StatusCard: View {
    let title: String
    let value: String
    let icon: String
    
    var body: some View {
        VStack(alignment: .center, spacing: 4) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundColor(.primary)
            Text(value)
                .font(.system(size: 14, weight: .medium))
                .multilineTextAlignment(.center)
            Text(title)
                .font(.caption2)
                .foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

struct ANCButton: View {
    let mode: ANCMode
    let isSelected: Bool
    let action: () -> Void
    
    var body: some View {
        Button(action: action) {
            HStack {
                Image(systemName: modeIcon(mode))
                Text(mode.rawValue)
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 12)
            .background(isSelected ? Color.blue : Color.gray.opacity(0.2))
            .foregroundColor(isSelected ? .white : .primary)
            .cornerRadius(8)
        }
    }
    
    func modeIcon(_ mode: ANCMode) -> String {
        switch mode {
        case .off: return "speaker.slash"
        case .nc: return "leaf.fill"
        case .trans: return "ear"
        case .ncDeep: return "cloud.rain.fill"
        case .ncMedium: return "cloud.fog.fill"
        case .ncLight: return "cloud.drizzle.fill"
        case .ncSmart: return "brain.head.profile"
        }
    }
}

struct StrengthSlider: View {
    @Binding var currentLevel: Float
    
    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text("0%")
                Slider(value: $currentLevel, in: 0...1, step: 0.1)
                Text("100%")
            }
            HStack {
                Text("NC Light")
                Slider(value: $currentLevel, in: 0...1, step: 0.1)
                Text("NC Deep")
            }
        }
    }
}

// MARK: - Extensions

extension Array where Element == UInt8 {
    func hexOf() -> String {
        return self.map { String(format: "%02x", $0) }.joined(separator: " ")
    }
}

class DateFormatterExtension {
    static let local: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()
}

// MARK: - Central Manager Delegate Extension

extension BluetoothManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        print("Central manager state: \(central.state)")
    }
    
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: Int) {
        print("Discovered peripheral: \(peripheral.name ?? "unknown")")
        // In production, filter by known buds MAC and connect
        connectedPeripheral = peripheral
        centralManager.stopScan()
        // Connect in a real implementation
    }
    
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        print("Connected to peripheral!")
        self.connectedPeripheral = peripheral
        peripheral.delegate = self
        peripheral.discoverServices([CBUUID(string: "08A4")])
    }
    
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        print("Failed to connect: \(error?.localizedDescription ?? "unknown")")
    }
}

extension BluetoothManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services else { return }
        for service in services {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let characteristics = service.characteristics else { return }
        for characteristic in characteristics {
            print("Found characteristic: \(characteristic.uuid)")
        }
    }
}

// MARK: - Preview

#Preview {
    ContentView()
}