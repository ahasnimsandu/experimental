# Reverse Engineering Notes — realme Buds Air 5

Everything in this document was measured on the target rig. Dates: session
of record, macOS 27.3 (build 26C62). Treat numbers as ground truth; treat
hypotheses as hypotheses (marked).

**Target:** realme Buds Air 5 TWS, BT address `08:12:87:A1:89:8F`.
**Host:** MacBook Air M3, Apple BCM_4388 Bluetooth controller.

---

## 1. System Inventory

### 1.1 Host controller supported services

From `system_profiler SPBluetoothDataType`:

```
HFP  AVRCP  A2DP  HID  LEA  AACP  GATT  SerialPort  SCO
```

Notable: **LEA (LE Audio) is supported by the BCM_4388 host** — the buds do
not use it (see §1.2). The host can therefore serve as the LE Audio test
platform *if* the buds ever gain LC3 capability (Tier 3 in PROTOCOL.md).

### 1.2 Buds' advertised Bluetooth services

```
0x800019 = HFP | AVRCP | A2DP | ACL
```

- Classic BR/EDR only. **No LE Audio, no LE advertisement of LC3, no
  GATT services of note.**
- Consequence: any LE Audio/LC3 path is firmware/SoC-limited, not
  host-limited. Documented as Tier 3 / future in PROTOCOL.md §3.

### 1.3 Audio devices (CoreAudio / avfoundation enumeration)

| Device | Direction | Rates | Ch | Transport | Notes |
|---|---|---|---|---|---|
| Buds A2DP (default out) | playback | 44100 | 2 | Bluetooth A2DP | codec AAC or SBC — **unconfirmed** (§7 Q1) |
| Buds HFP (SCO) | capture + playback | 16000 | 1 | Bluetooth SCO/HFP | mic path; mSBC wideband or CVSD (§7 Q2) |
| BlackHole 2ch | capture | (virtual) | 2 | HAL plugin | verified as avfoundation **device index 2** for capture — used as routing tap |
| eqMac.driver | virtual | — | — | HAL plugin | present, unused |
| ParrotAudioPlugin.driver | virtual | — | — | HAL plugin | present, unused |

---

## 2. The A2DP ↔ HFP Mode-Switch Experiment (critical measurement)

**Question:** can A2DP output and HFP mic input run at full quality
simultaneously on this link?

**Method:** start a clean A2DP stream, enumerate the output stream config,
then open the buds' mic input (any process — e.g. a capture from the buds'
HFP endpoint), re-enumerate, then close and re-enumerate again.

**Results:**

| Phase | Output rate | Output ch | Codec path |
|---|---|---|---|
| Before mic open | **44100 Hz** | **2** | A2DP (AAC/SBC) |
| During mic open | **16000 Hz** | **1** | HFP (SCO) |
| After mic close | **16000 Hz** | **1** | still HFP — **stayed degraded until link reset** |

**Conclusion (hard constraint):**

1. Opening the buds' mic forces the BT link into HFP/SCO; A2DP output is
   torn down and re-established at 16 kHz mono.
2. **A2DP and HFP cannot run full-quality simultaneously on this link.**
   This is inherent to Classic BT headset profile design (one ACL role,
   SCO for voice), not a macOS bug.
3. The degradation is *sticky* — closing the mic does not restore A2DP;
   only a BT link reset (disconnect/reconnect) does.

**Implications for CLARITY:**

- L4 (voice path) and L2 (music path) are mutually exclusive at runtime.
  `clarityd` must treat "mic open" as a mode transition, flush its
  downlink buffers, and re-run loudness normalization on mode re-entry.
- The bandwidth-extension work in L4 operates on the *only* voice path
  available (16 kHz mono HFP). There is no full-band alternative on this
  link (see PROTOCOL.md §3, rows a–d).
- The "output degraded until link reset" behavior gives us a cheap
  recovery primitive: `blueutil --disconnect` / `--connect` (Stage 0).

---

## 3. Mic Capture Analysis

Captured from the buds' HFP mic endpoint (16 kHz, mono):

| Metric | Value |
|---|---|
| Sample rate / channels | 16000 Hz / 1 (HFP wideband) |
| Ambient noise floor | **−59.4 dBFS RMS** |
| Peak | **−21.8 dBFS** |
| Zero-crossing rate (ZCR) equivalent freq | **2280 Hz** |

ZCR ≈ 2280 Hz is consistent with a quiet ambient/room condition (no
dominant high-frequency hiss, no speech present during the capture window).
This is the **Tier 0 baseline** for the SNR-delta metric in PROTOCOL.md §6 —
all uplink NR claims are referenced to this capture.

---

## 4. Serial / Debug Surface Discovery Chain

### 4.1 PersistentPorts → TTY nodes

Chain of evidence:

```
/Library/Preferences/com.apple.Bluetooth.plist
  └─ PersistentPorts
       └─ entry: BSDName = "realmeBudsAir5"
            └─ RFCOMM channel 12
                 └─ creates /dev/cu.realmeBudsAir5
                 └─ creates /dev/tty.realmeBudsAir5
```

- Use `/dev/cu.*` (call-out) — ignores DCD, correct for this use.
- No other TTY nodes exist for the buds. No realme/HeyMelody apps installed
  on the Mac. No iOS backups present. **No local firmware files anywhere
  on disk** (searched). Firmware must come from the device itself
  (`FIRMWARE-PATH.md` Stage 2) or vendor OTA via Android.

### 4.2 First serial session — captured frames

115200 8N1, raw termios (no line discipline). Two commands, two responses:

```
TX: 41 54 0d 0a                              "AT\r\n"
RX: aa 0d 00 00 04 02 3d 06 00 01 02 01 46 03 00          (15 bytes)

TX: 41 54 2b 56 45 52 53 49 4f 4e 3f 0d 0a  "AT+VERSION?\r\n"
RX: aa 17 00 00 0e 05 3e 10 00 03 01 54 0e 00
    00 02 00 00 00 00 03 00 00 00 00                         (25 bytes)
```

### 4.3 Frame-structure hypothesis (verified length field)

```
byte:  [0]    [1]     [2 .. 2+LEN-1]
       0xAA   LEN     PAYLOAD[LEN]
```

| Frame | LEN byte | LEN value | Payload bytes present | Match? |
|---|---|---|---|---|
| 1 | `0d` | 13 | 13 | **✓** |
| 2 | `17` | 23 | 23 | **✓** |

Payload breakdown (working hypothesis, 2 samples only):

```
frame1 payload: 00 00 | 04 02 | 3d 06 00 01 02 01 | 46 03 00
                ^^^^   ^^^^^^   ^^^^^^^^^^^^^^^^^^   ^^^^^^^^^
                status  ?TLV?   TLV elements          tail

frame2 payload: 00 00 | 0e 05 | 3e 10 00 03 01 54 0e 00 00 02
                                    00 00 00 00 03 00 00 00 00
                ^^^^   ^^^^^^   ^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^^
                status  ?TLV?   TLV elements (5? incl. numeric fields)
```

- Both payloads start `00 00` — candidate `STATUS | SEQ` or a 16-bit
  little-endian OK code.
- `AT+VERSION?` payload contains `03 01 54 0e ... 03 00 00 00 00` —
  plausibly a version struct (major/minor/build, 4-byte fields). The
  `0e 05 3e 10` prefix differs from frame 1's `04 02 3d 06` in byte 0
  (0x0e vs 0x04) and byte 1 (0x05 vs 0x02) — consistent with
  `[2]=TLV-stream length-ish, [3]=TLV-count` (frame1: count 2, frame2:
  count 5).
- Both frames end in `00` runs. Three possibilities (CRC / padding / none)
  cannot be distinguished from 2 samples. CRC-8/0x07 evaluating to 0x00 on
  two different payloads back-to-back is unlikely (p ≈ 1/65536) — so
  **most likely: no CRC, trailing zeros are padding/zero-valued fields.**
  Full reconciliation with the proposed CLARITY framing is in
  PROTOCOL.md §4.3.

### 4.4 Wedged state (failure mode of record)

- All probes after the first session returned **silence**.
- Most likely cause: a crashed session close left the RFCOMM DLCI / kernel
  serial object in a bad state (the `cu` node still existed but the
  firmware or the Bluetooth stack stopped delivering data).
- **Recovery:** BT disconnect → reconnect (blueutil, Stage 0), then reopen
  `/dev/cu.realmeBudsAir5`. This is the documented reset primitive; the
  protocol layer must also implement it (PROTOCOL.md §4.6 liveness/watchdog).
- **No unsolicited or heartbeat traffic** was observed during a 3 s passive
  listen on the fresh session. The channel is command/response only, at
  least in its default state.

---

## 5. Tooling Status

| Tool | Path | Purpose | Status |
|---|---|---|---|
| `btprobe.swift` | `clarity-protocol/tools/btprobe.swift` | SDP dump (service UUIDs, names, RFCOMM channels, attribute decode) + RFCOMM ch12 open/listen/probe | **Compiles** (binary present). **Crashes on TCC** until Bluetooth permission granted (§6). |
| `serial_enum.py` | `clarity-protocol/tools/serial_enum.py` | Differential explorer of the `0xAA` protocol: passive listen → determinism test → AT sweep → binary frame sweep → byte-influence diff | Written; blocked behind the wedged serial state (§4.4) until a reconnect reset. |

`btprobe.swift` details: uses `IOBluetooth.performSDPQuery`, dumps
ServiceClassIDList / ProtocolDescriptorList / ProfileDescriptorList /
ServiceName / ServiceDescription / attr 0x0200 for each record, then
`openRFCOMMChannelSync(channelID: 12)` with an `IOBluetoothRFCOMMChannelDelegate`
that logs RX hex + ASCII, sends a CRLF ping on open, and listens 5 s for
unsolicited data. Target address hardcoded `08-12-87-A1-89-8F`.

`serial_enum.py` details: raw `termios` (iflag/oflag/lflag zeroed,
CS8, CLOCAL|CREAD, VMIN=0/VTIME=1, B115200), `select`-based drain with
quiet-period framing, `analyze_frames()` splits `0xAA | LEN | PAYLOAD`
and reports payload + trailing tail bytes. Five-stage differential strategy
(documented in the file header).

---

## 6. TCC / Bluetooth-Permission Blocker

**Symptom:** any process using the IOBluetooth framework (including
`btprobe`) or `blueutil` is **killed by macOS TCC** with:

```
__TCC_CRASHING_DUE_TO_PRIVACY_VIOLATION__
```

**Cause:** OpenCode (the agent host app) does not hold the macOS Bluetooth
privacy permission. TCC terminates the child process on first BT API call.

**Fix (manual, user action required):**

```
System Settings > Privacy & Security > Bluetooth > enable OpenCode
```

(Or grant it to whichever terminal host spawns the tools, if running them
outside OpenCode.)

**Important scoping note:** raw `/dev/cu.realmeBudsAir5` serial access does
**not** require this permission — it is a TTY open, not an IOBluetooth call.
Serial work (Stage 1) can proceed without TCC; SDP/RFCOMM/blueutil work
(Stage 0) cannot.

`blueutil 2.14.0` is installed (Homebrew) and is the preferred
disconnect/reconnect driver for unwedging the serial port — currently
unusable for the same TCC reason.

**Other environment constraints (do not rediscover):**

- No passwordless sudo (sudo prompts for a password).
- Swift 6.4.2, clang 21, ffmpeg (afftdn, acompressor, equalizer, loudnorm,
  deesser, firequalizer, superequalizer, aspectralstats, ebur128, astats),
  Python 3.15 (**no numpy**), Homebrew available.
- **Web search is unavailable** in this environment (payment required) —
  no live lookups; chip-identifying signatures must come from the firmware
  dump itself.

---

## 7. Open Questions

| # | Question | Blocking? | How we'll answer it |
|---|---|---|---|
| Q1 | **Which codec on A2DP — AAC or SBC?** | Medium (affects pre-comp design, PROTOCOL.md §5.2) | Query CoreAudio codec subtype on the active A2DP stream; or `system_profiler` while streaming; macOS negotiates AAC for capable devices but unconfirmed for this pair. |
| Q2 | **mSBC (wideband) or CVSD on HFP?** | Low (both are 16 kHz here) | Inspect SCO codec selection via CoreAudio/IOBluetooth; mSBC = WBS negotiated. |
| Q3 | **Chip vendor?** (BES / Realtek / Airoha / JieLi / other) | High (gates Stage 2–3) | DBG_READ firmware dump → signature/string scan (`FIRMWARE-PATH.md` Stage 2). No local firmware files exist. |
| Q4 | **What is the service UUID for the ch12 vendor service?** | High (needed for clean SDP confirmation + app-interleave analysis) | `btprobe` SDP dump once TCC granted (Stage 0). |
| Q5 | **Full command set behind `0xAA` frames?** | High (gates L5 spec validation) | `serial_enum.py` differential sweep once serial is unwedged (Stage 1). |
| Q6 | **Is there a CRC in stock frames?** | Medium (framing compat) | ≥20 samples + offline CRC-8/0x07 fitting (PROTOCOL.md §4.3). |
| Q7 | **Does the realme Link/HeyMelody app share ch12 framing?** | Medium (interleave safety) | Install app on A20, connect, observe; or infer from SDP + app traffic capture (Stage 0/1). |
| Q8 | **DFU: dual-bank or single-bank? ROM bootloader?** | Critical for Stage 4 risk | Stage 1/2 investigation items (`FIRMWARE-PATH.md` §7). |

---

## 8. Reproduction Summary

```
# Stage 0 prerequisites
grant Bluetooth TCC to OpenCode (System Settings)

# SDP + RFCOMM probe (after TCC)
swift clarity-protocol/tools/btprobe.swift

# unwedge the serial port
blueutil --disconnect 08:12:87:A1:89:8F
blueutil --connect    08:12:87:A1:89:8F

# map the command set
python3 clarity-protocol/tools/serial_enum.py all
```

Every number in this document should be reproducible from the commands
above plus the measurement procedure in §2–§3.
