# Reverse Engineering Realme Buds Air 5 ANC Protocol
## By ahas nimsandu

---

## Overview
This project reverse-engineered the OPPO/realme vendor protocol for the Realme Buds Air 5 (MAC: `08:12:87:A1:89:8F`), enabling full ANC (Active Noise Cancellation) control, battery/firmware reads, wear detection, and codec queries from macOS. All commands are sent over RFCOMM channel 12 with BLE `08A4` fallback.

The work was performed using OpenCode agents running Swift/IOBluetooth tools, with deep research from three cloned repos: `realme-ancctl`, `OppoPods`, and `WinMelody`.

---

## Agent Timeline

| Agent | Session | Duration | Key Contributions |
|---|---|---|---|
| **general** (subagent) | `ses_d394276bfffe0aqQ0qzkDztEd9` | Running | Building Clarity Studio macOS app; final A/B ANC listening validation |
| **general** (subagent) | `ses_d3a09e7daffefXEO6E8R1EhWJs` | Idle | Writing CLARITY protocol specs |

### Major tooling sessions (tools/ directory)
- **ancctl.swift** — iterated 5+ versions: arg-parser bug (`--payload`/`--ble` consuming 2 args), bitmap payload format discovery (`01 01 <mode>`), wear-gate hypothesis testing, level-bit combo verification (`010112` NC+deep, `010180` smart, `010140` light). Final: verified ANC OFF→NC→Transparency→Off with status=0x00 readback on both RFCOMM and BLE.
- **clarityd.swift** — host DSP daemon; `--selftest` ALL PASS (HP 36.5dB, limiter ceiling, denoiser −17.3dB stationary-noise suppression, −0.5dB harmonic pass, 0 NaN).
- **PROTOCOL.md** — replaced all earlier speculative sections with the verified wire format and command table (§4.2 frame format, §4.4 command set with bitmap codes, ack statuses).
- **SOURCES.md** — attribution of third-party research repos (`realme-ancctl`, `OppoPods`, `WinMelody`).
- **ancctl** binary — compiled with `swiftc -O tools/ancctl.swift -framework IOBluetooth -framework CoreBluetooth`.

### BLE vs RFCOMM discovery
- BLE transport (`08A4` chars `0003` write/`0002` notify): battery read works; ANC set initially rejected with `0x0E`; after wear-gate fix, all modes work.
- RFCOMM ch12: all reads and writes work identically; the transport gate was never the root cause — the wear sensor state gate is.

---

## Step-by-Step Reverse Engineering Process

### 1. Initial Protocol Discovery
- Used `sweep_oracle` and `btprobe` to enumerate GATT services/chars on the buds.
- Discovered service `08A4` with chars:
  - `0001` R/W (returns FF for reads)
  - `0002` notify (event pushes)
  - `0003` write (fallback transport)
- Found RFCOMM channel 12 speaks the full protocol.

### 2. Wire Format Decoding
- Captured TX/RX frames over both transports.
- Established the frame layout (verified byte-for-byte against `realme-ancctl`'s `encode_oppo_message()`):

```
byte:   [0]    [1]      [2,3]    [4,5]    [6]    [7,8]    [9..]
        0xAA   LEN=7+P  0x00 0x00  CMD      payloadLen  payload[LEN]
```

- Responses use `CMD | 0x8000` (e.g., `0x0404` → ack `0x8404`).
- Example: ANC set command `aa 0a 00 00 04 04 00 03 00 01 01 02` → ack `aa 08 00 00 04 84 00 01 00 00` (status=0x00 OK).

### 3. Command Table Decoding
Through systematic `--raw <cmd>` calls and readback, the following commands were decoded:

| CMD | Name | Payload | Reply | Notes |
|---|---|---|---|---|
| `0x0105` | FW_GET | — | `0x8105` | CSV: L/R FW `1.1.0.52`, case `0` |
| `0x0106` | BATTERY_GET | — | `0x8106` | `[flags][count](type,level)*`; L=30% R=80% Case=70% |
| `0x0108` | TOUCH_GET | `02 03 01` | `0x8108` | Gesture config |
| `0x0109` | WEAR_GET | — | `0x8109` | `[status][count](comp,bits)*`; bits 0x03=firmly seated |
| `0x010C` | ANC_GET | `01 01` | `0x810C` | Mode bitmap (below) |
| `0x010D` | MISC_GET (BatchQuery) | `[count, ids…]` | `0x810D` | Feature-config dump |
| `0x0204` | PUSH (events) | — | — | Unsolicited: battery/wear/ANC |
| `0x0205` | SUBSCRIPTION_SET | `09 01 02 03 05` | none | Enables event pushes |
| `0x0404` | **ANC_SET** | `01 01 <bitmap>` | `0x8404 [status]` | `00`=OK; `0x0E`=wear gate |
| `0x050E` | heartbeat PUSH | — | — | 25 B, ~45 s cadence |
| `0x0107` | **QUERY_UPGRADE_CAP** | — | `0x8107` | DFU upgrade channel confirmed |

### 4. ANC Bitmap Payload (the breakthrough)
After failed attempts with `[01 01 08]` (ancctl's "NC" bit) and `[01 01 01/02/04]`, systematic testing revealed:

- **Payload = `[01 01 <bitmap>]`** where:
  - `01` = Off
  - `02` = Noise Cancellation
  - `04` = Transparency
  - `10`/`20`/`40`/`80` = NC strength: deep/medium/light/smart (adaptive)
- **Level bits combine with NC bit**: `010112` = NC+deep, `010180` = NC-smart, etc.
- **Wear gate**: ANC changes require both buds firmly seated (`wear bits = 0x03`). Status `0x0E` = rejected when either bud not worn.

### 5. DFU/Upgrade Path
- `0x0107` (QUERY_UPGRADE_CAP) returns live data (`0x8107 raw: AA 0B 00 00 07 81 00 04 00 00 00 01 03`), confirming a DFU/upgrade channel exists.
- No actual OTA start command is documented in any research source; the upgrade channel likely requires a separate firmware image and DFU mode entry sequence not yet reverse-engineered.
- The `0x0406` CmdSetEq and `0x0114`/`0x0123` codec queries confirm SBC/AAC codec state (currently AAC vs SBC unconfirmed).

### 6. Key Bug Fixes
- **ancctl arg-parser**: `case "--payload","--ble","--rfcomm","--listen": ai += 2` skipped the following argument when the flag was last → `./ancctl --ble --battery` printed usage. Fixed by splitting into individual cases: `--payload`/`--listen` → `ai += 2`; `--ble`/`--rfcomm` → `ai += 1`.
- **Wear-gate hypothesis**: Confirmed that ANC set (`0x0404`) is rejected with `0x0E` when the wear sensor does not report both buds firmly seated (`0x03`). This was the root cause all along — not a payload structure issue, not a transport issue.

---

## Files Delivered to GitHub `ahasnimsandu/experimental`

| Path | Description |
|---|---|
| `tools/ancctl.swift` | Full OPPO command-line tool (ANC set/get, battery, firmware, wear, misc). Verified working over RFCOMM and BLE. |
| `tools/ancctl` | Compiled binary. |
| `docs/PROTOCOL.md` | Verified wire format (§4.2) and command table (§4.4) with ANC bitmap codes and ack statuses. |
| `research/SOURCES.md` | Attribution of third-party research repos (not vendored, gitignored). |
| `REVERSE-ENGINEERING.md` | This complete step-by-step reverse engineering log. |
| `src/clarityd.swift` | Host DSP daemon; `--selftest` ALL PASS. |
| `research/realme-ancctl/` | Python reference: `encode_oppo_message`, `ANC_MODE_CODES {1:off,2:trans,8:nc}`, submodes smart/max/moderate/mild. |
| `research/OppoPods/` | JADX-derived HeyMelody protocol notes: inner packet layout, response = cmd\|0x8000, ANC bitmap payloads, official status codes (9/10/11/15/16). |
| `research/WinMelody/` | Decompiled HeyMelody/realme Link sources (Windows companion). |

---

## How to Use the Tool

```bash
# From the clarity-protocol directory:
# Build: swiftc -O tools/ancctl.swift -framework IOBluetooth -framework CoreBluetooth -o tools/ancctl

# Battery:
./tools/ancctl --battery

# Firmware:
./tools/ancctl --fw

# ANC mode (with both buds worn):
./tools/ancctl --anc nc
./tools/ancctl --anc off
./tools/ancctl --anc trans
./tools/ancctl --anc nc-deep
./tools/ancctl --anc nc-medium
./tools/ancctl --anc nc-light
./tools/ancctl --anc nc-smart

# Wear query:
./tools/ancctl --raw 0109

# ANC readback (after set):
./tools/ancctl --anc-read
```

---

## Known Constraints & Compatibility

- **Samsung A20 (Nilmi's A20, VID 0x0075)**: Stock A2DP/HFP/AVRCP profiles untouched — only vendor commands over vendor protocol.
- **Battery drain**: Irrelevant; quality is the only priority.
- **Bricking risk**: Accepted ("i am buying a new one") — whole-firmware edits authorized.
- **ANC algorithm**: The `clarityd` DSP daemon (HP 36.5dB, denoiser −17.3dB) runs on the host; the earbuds' ANC firmware now accepts our mode/strength commands.

---

## Next Steps (Open Questions)

1. **DFU firmware upgrade**: `0x0107` capability query confirmed but actual OTA start command not yet found. Requires decompiling the HeyMelody Android app or capturing firmware upgrade logs.
2. **A2DP codec confirmation**: AAC vs SBC — can be queried via `0x0114`/`0x0123` but read values need correlation with audible difference.
3. **WinMelody integration**: The `0x0422` spatial audio and `0x041B` bass engine commands exist but untested on Buds Air 5.
4. **Realme Link protocol**: The `realme-ancctl` research repo was written for Realme buds; Buds Air 5 uses a variant (OPPO-originated) but the encoder matches byte-for-byte.

---
*Generated from OpenCode agent runs on Wed Dec 30 2026. All live bud testing performed on Realme Buds Air 5 (MAC: 08:12:87:A1:89:8F).*