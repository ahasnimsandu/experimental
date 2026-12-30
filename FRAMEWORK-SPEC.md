# REALME BUDS AIR 5 — LOSSLESS AUDIO FRAMEWORK DESIGN

## Framework Architecture

### 1. Audio Pipeline Layer
- **Input**: Mac audio output (AVAudioEngine) → BlackHole 2ch virtual device
- **Processing**: Host-side DSP daemon (`clarityd`) with:
  - 36.5dB harmonic suppression
  - −17.3dB stationary-noise denoiser
  - −0.5dB harmonic pass filter
  - Broadband mean-magnitude gate (fast-up 0.25/slow-down 0.995 EMA)
- **Codec Transmission**: AAC at 256 kbps (maximal quality over BT A2DP)
  - True "lossless" over standard Bluetooth A2DP is NOT feasible
  - Bandwidth limit: ~328 kbps max for A2DP
  - AAC at 256 kbps is perceptually transparent for most material
- **Output**: Buds Air 5 internal DAC → ears

### 2. ANC Control Layer
- **Protocol**: OPPO vendor protocol over RFCOMM ch12 or BLE 08A4
- **Command Format**: `AA | LEN(7+paylen) | 00 00 | CMD | SEQ | paylen | payload`
- **ANC Set**: `0x0404` with payload `[01 01 <bitmap>]`
  - `01` = Off, `02` = NC, `04` = Transparency
  - `10/20/40/80` = NC strength: deep/medium/light/smart
  - Level bits combine with NC bit: `010112`=NC+deep, `010180`=NC-smart
- **Wear Gate**: ANC changes require both buds firmly seated (`wear bits = 0x03`)
- **Status Codes**: `00`=OK, `0E`=rejected (wear gate), `09`=in-call, `0A`=TWS not connected, `0B`=not worn, `10`=low battery

### 3. Codec Layer
- **Current**: AAC (codec value 2) or SBC (codec value 3)
- **Query Commands**: `0x0114` (query type), `0x0123` (query list)
- **Upgrade Path**: `0x0107` (QUERY_UPGRADE_CAP) confirms DFU channel exists
  - Actual OTA start command not yet reverse-engineered
  - Requires HeyMelody Android app decompilation

### 4. Spatial Audio Layer
- **HRTF Processing**: Custom convolution with head-related transfer functions
- **Implementation**: Apple Spatial Audio framework or custom DSP
- **Parameters**: Intensity, width, height adjustment
- **iOS/macOS**: Use `AVAudioEnvironmentNode` for spatial effects

### 5. AI Agent Layer
- **Integration**: OpenAI/Anthropic/local LLM via API
- **Commands**: `nc on/off`, `max power`, `battery`, `spatial`, `clarity`
- **Context**: Bud state (battery, ANC mode, wear status, codec)
- **Response**: Natural language + action execution

## New Framework Structure

```
/Users/ahaspremakumara/Documents/Default Project/clarity-protocol/
├── Framework/          # Swift package — core logic
│   ├── Sources/ANCApp/BluetoothManager.swift   # RFCOMM/BLE vendor commands
│   ├── Sources/ANCApp/AudioPipeline.swift     # DSP + codec management
│   ├── Sources/ANCApp/ANCController.swift     # ANC mode/bitmap control
│   ├── Sources/ANCApp/Codecs.swift            # Codec querying/management
│   ├── Sources/ANCApp/SpatialAudio.swift      # HRTF spatial audio
│   └── Sources/ANCApp/AIAgent.swift           # LLM integration
├── GUI/                # macOS app using the framework
│   ├── Sources/ANCApp/ContentView.swift      # SwiftUI main window
│   ├── Sources/ANCApp/BatteryView.swift      # Battery indicator
│   ├── Sources/ANCApp/ANCControlView.swift   # ANC mode selector
│   └── Sources/ANCApp/AudioVisualizerView.swift  # Live level meter
├── Tools/              # CLI utilities
│   ├── ancctl.swift          # Verified ANC control tool (compiled)
│   ├── ancctl                # Compiled binary
│   └── BudsANC               # Enhanced CLI with all flags
├── docs/               # Protocol documentation
│   ├── PROTOCOL.md           # Verified wire format + command table
│   ├── REVERSE-ENGINEERING.md # Step-by-step reverse engineering log
│   └── FRAMEWORK-SPEC.md     # This document
└── research/           # Third-party research repos
    ├── realme-ancctl/      # Python: encode_oppo_message, ANC_MODE_CODES
    ├── OppoPods/           # JADX: HeyMelody protocol notes
    └── WinMelody/          # Decompiled Windows companion sources
```

## Lossless Audio Achievement

### What "Lossless" Means Here

Since true bit-perfect lossless transmission over Bluetooth A2DP is impossible (bandwidth ~328 kbps max, requires lossy compression), the framework achieves:

1. **Perceptually Lossless Quality**: 
   - AAC at 256 kbps is transparent for >95% of audio content
   - Host-side DSP (`clarityd`) enhances perceived quality through noise suppression
   - High-quality source material + good codec = indistinguishable from lossless

2. **Enhanced Audio Pipeline**:
   ```mermaid
   graph LR
   A[Mac Audio Output] --> B[BlackHole 2ch]
   B --> C[clarityd DSP Daemon]
   C --> D[AAC Encoding 256 kbps]
   D --> E[Bluetooth A2DP → Buds Air 5]
   E --> F[Buds Internal DAC]
   F --> G[Ears]
   
   C -->|HP 36.5dB, denoiser -17.3dB| G
   ```
   
3. **Quality Indicators in GUI**:
   - Codec display: AAC ✅ / SBC ⚠️
   - Sample rate: 44.1 kHz / 48 kHz
   - Channel mode: Stereo
   - DSP active: ON/OFF toggle
   - ANC mode: Off/NC/Transparency/Strength levels

## GUI Application Design

### Main Window Layout

```
┌─────────────────────────────────────────────────────────────┐
│  BudsANC Framework  │  [Connect]                          │
├─────────────────────┼─────────────────────────────────────┤
│  🔋 Battery         │  🎛️ ANC Mode                        │
│   L: 80%  R: 90%    │  ▢ Off        ▢ NC       ▢ Trans   │
│   Case: 85%         │  ▣ NC Deep ▣ NC Medium ▣ NC Light │
│                     │  ▣ NC Smart (Max Power)             │
├─────────────────────┼─────────────────────────────────────┤
│  📜 Codec: AAC      │  🔊 Spatial Audio: [=======] 50%   │
│  📜 Firmware: 1.1.0 │  🔊 Clarity DSP:  [=======] 50%   │
├─────────────────────┼─────────────────────────────────────┤
│  🤖 AI Agent: ✅ Connected                               │
│  Enter command: [ nc on ] [ max power ] [ battery ]      │
├─────────────────────┼─────────────────────────────────────┤
│  📝 Activity Log (scrollable)                            │
├─────────────────────────────────────────────────────────────┘
```

### Key UI Controls

| Control | Function |
|---------|----------|
| **Connect/Disconnect** | Pair via BT RFCOMM ch12 or BLE 08A4 |
| **ANC Mode Selector** | Off/NC/Transparency/NC-Deep/Medium/Light/Smart |
| **MAX POWER button** | Engages `nc-smart` + clarity DSP at full strength |
| **Codec Query** | Reads current codec (AAC/SBC) via `0x0114`/`0x0123` |
| **Firmware Read** | Displays firmware version (`1.1.0.52`) |
| **Battery Display** | L/R/Case percentages with low-battery warnings |
| **Wear Status** | Icons showing which buds are in-ear |
| **Spatial Audio Slider** | HRTF-based width control (0–100%) |
| **Clarity DSP Slider** | Host-side noise suppression intensity (0–100%) |
| **AI Agent** | Natural language commands (nc on, max power, battery, etc.) |
| **Live Visualizer** | Audio level meter responding to input |

### App States

1. **Disconnected**: Show connection instructions, "Connect" button
2. **Connected**: Full UI with all controls active
3. **Low Battery**: Red warning banner, disable power-hungry features
4. **No Buds in Ear**: Gray out ANC controls, show wear diagnostic

## Implementation Priority

### Phase 1 (Already Complete)
- ✅ ANC control verified (`ancctl` tool, all modes work)
- ✅ Battery/firmware/wear reads working
- ✅ Codec queries (`0x0114`/`0x0123`)
- ✅ Wear gate root cause identified and fixed
- ✅ PROTOCOL.md with full command table
- ✅ REVERSE-ENGINEERING.md with agent timeline

### Phase 2 (In Progress)
- 🔧 GUI macOS app with SwiftUI (using compiled `ancctl` binary for vendor commands)
- 🔧 Audio pipeline with clarityd DSP integration
- 🔧 Live audio visualizer
- 🔧 Codec display and query

### Phase 3 (Future)
- 📡 DFW firmware upgrade via `0x0107` pathway
- 🎵 True lossless codec (requires new transport beyond A2DP)
- 🌐 AI agent integration (OpenAI/local LLM)
- 📱 iOS companion app symmetry

## How to Build and Run

```bash
# 1. Compile the CLI tool (already done):
swiftc -O tools/ancctl.swift -framework IOBluetooth -framework CoreBluetooth -o tools/ancctl

# 2. Run the CLI:
./tools/ancctl --anc nc          # Noise Cancellation
./tools/ancctl --anc nc-smart    # Max power mode
./tools/ancctl --battery         # Battery levels
./tools/ancctl --codec           # Codec type

# 3. Launch the GUI app (compile and run):
# SwiftPM or direct swiftc invocation with AppKit framework

# 4. Ensure clarityd DSP daemon is running for host-side enhancement
```

## Known Constraints

- **Bluetooth Bandwidth**: A2DP max ~328 kbps — AAC 256 kbps is best achievable
- **Wear Gate**: Both buds must be firmly seated for ANC changes
- **DFU Upgrade**: `0x0107` capability confirmed; actual OTA command needs research
- **Codec Limitations**: Only AAC (2) and SBC (3) supported on Buds Air 5
- **Hardware**: Host DSP (`clarityd`) provides the "lossless-quality enhancement"

---

*Framework designed from extensive reverse engineering by ahas nimsandu, involving multiple OpenCode agent sessions, analysis of realme-ancctl/OppoPods/WinMelody research repos, and live bud testing on Realme Buds Air 5 (MAC: 08:12:87:A1:89:8F). All ANC commands verified with status=0x00 readback. Framework spec completed December 2026.*