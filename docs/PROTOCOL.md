# CLARITY Protocol v0.1

**CL**ear **A**udio **R**elay with **I**ntegrity & **T**ransport

Target: realme Buds Air 5 (BT 08:12:87:A1:89:8F), host MacBook Air M3
(macOS 27.3, BCM_4388). Companion docs: `REVERSE-ENGINEERING.md` (what we
measured), `FIRMWARE-PATH.md` (flash-level plan).

---

## 1. Goals & Non-Goals

### Goals

- **G1** Deliver measurably clearer voice capture and playback than stock
  A2DP/HFP, without replacing any standard Bluetooth profile.
- **G2** Upgrade ANC behavior via vendor-channel parameter control (RFCOMM
  ch12) and, if reachable, firmware coefficient tables.
- **G3** Remain 100% transparent to a stock Android host (Samsung Galaxy A20):
  A2DP + HFP + AVRCP behave exactly as shipped, at all times, whether or not
  the CLARITY host is connected.
- **G4** Be additive: everything CLARITY does lives on the vendor RFCOMM
  channel and/or on the host audio path. Nothing in the L2CAP/L2CAP-signaling
  or profile negotiation is altered.

### Non-Goals

- **NG1** No custom radio link. We do not replace ACL, L2CAP, SDP, or any
  profile with our own transport.
- **NG2** No attempt to exceed the physical limits of the link (see §7).
  "Near-lossless" is a perceptual target, not a bit-exact one.
- **NG3** No Android-side app. The A20 stays stock; CLARITY is host-side
  (Mac) + firmware-side (buds).
- **NG4** No guarantee of survives-vendor-OTA. We preserve the vendor
  handshake where possible, but firmware edits are inherently revocable by
  realme updates (tradeoff documented in `FIRMWARE-PATH.md` §8).

### Threat / Compatibility Model

| Actor | Trust | Impact on CLARITY |
|---|---|---|
| Android A20 (stock) | Full — must always work | Governs constraint: standard profiles untouched |
| realme Link / HeyMelody app on A20 | Full — shares RFCOMM ch12 | Must interleave safely (§4.7) |
| Mac (CLARITY host) | Full — owns the vendor channel when buds paired to it | Primary protocol peer |
| Other paired BT devices / malicious RFCOMM peer | Untrusted | Mitigated by unlock-token gate (§7) |

Key invariant: **the buds' SDP records, supported feature bits, and codec
capability lists visible to any A2DP/HFP/AVRCP controller are identical to
factory state.** All CLARITY state is stored outside the profile config
space (vendor partition params, or host-side only).

---

## 2. Layer Diagram

```
+--------------------------------------------------------------+
| L5  ANC CONTROL          RFCOMM ch12 vendor protocol         |
|     (modes, strength, FF/FB coef, EQ, DFU, DBG)              |
+--------------------------------------------------------------+
| L4  VOICE PATH           HFP 16 kHz mono + host bandwidth    |
|     extension -> virtual wideband (32 kHz perceptual)        |
+--------------------------------------------------------------+
| L3  HOST ENHANCEMENT     clarityd DSP daemon on the Mac      |
|     (uplink NR/EQ/exciter/AGC, downlink loudness/pre-comp)   |
+--------------------------------------------------------------+
| L2  CODEC TIER           AAC >= SBC; pre-compensated AAC;    |
|     future LC3 (Tier 3)                                      |
+--------------------------------------------------------------+
| L1  TRANSPORT            A2DP media | HFP voice | RFCOMM ch12|
+--------------------------------------------------------------+
| L0  PHYSICAL             BR/EDR ACL (+ optional future LEA)  |
+--------------------------------------------------------------+
```

Dependency rule: each layer may use only the layers below it. L5 never
touches L1 internals; L3 never writes to L5 without going through the
framed protocol in §4. L0/L1/L2 for A2DP and HFP are *stock* — we only
observe and post-process.

---

## 3. Codec Tier Reality (L2)

Honest limits, stated up front:

| Path | Achievable | Notes |
|---|---|---|
| (a) Stock A2DP AAC + host pre-comp | ~transparent perceptually | AAC 44.1 kHz stereo already near-transparent; we compensate its HF rolloff and add a gentle pre-encoder shelf. Not bit-exact. |
| (b) HFP voice + bandwidth extension | 16 kHz native, "virtual wideband" perceptually | mSBC/CVSD is hard-capped at 16 kHz by HFP 1.7 wideband; host-side excitation can restore perceived 4–8 kHz air but cannot invent true >8 kHz content. |
| (c) Firmware-enabled higher codec | Depends on chip | If the SoC exposes aptX-class or LDAC-class capability bits, raising them may unlock higher-rate A2DP from capable hosts. The A20 will still use AAC/SBC — no Android regression. |
| (d) True lossless | LE Audio LC3+ or wired | LC3 at high bitrate is transparent-lossless-class, but the buds do **not** advertise LE Audio (host supports LEA, buds do not). Requires new firmware/SoC support (Tier 3, future) or a cable. |

**Tier table:**

| Tier | Name | What it is | Voice quality | Music quality |
|---|---|---|---|---|
| 0 | Stock | Factory A2DP AAC/SBC + HFP 16k | HFP 16 kHz mono | AAC 44.1 stereo |
| 1 | CLARITY-host | Tier 0 + `clarityd` DSP chains (L3, L4) | Perceived wideband, NR'd, loudness-normalized | Pre-compensated AAC, -16 LUFS consistent |
| 2 | CLARITY-firmware | Tier 1 + L5 param control: ANC coef, EQ, codec caps | Same + better mic path via ANC-mic reuse | Possible higher A2DP codec if chip dormant |
| 3 | True-lossless | LE Audio LC3+ or wired | Full-band | Bit-exact |

Tier 1 is deliverable today with zero firmware access. Tier 2 is the
FIRMWARE-PATH.md target. Tier 3 is out of scope for these buds.

---

## 4. L5 — The ANC Control Protocol (RFCOMM ch12)

### 4.1 Physical/Link facts

- RFCOMM channel 12, recorded in `/Library/Preferences/com.apple.Bluetooth.plist`
  under `PersistentPorts`, BSDName `realmeBudsAir5`.
- Node pairs: `/dev/cu.realmeBudsAir5` (use this), `/dev/tty.realmeBudsAir5`.
- 115200 8N1, raw binary (no line discipline needed — we set termios by hand).
- No heartbeat/unsolicited traffic when passive (measured over 3 s listen).

### 4.2 Observed frame format

```
byte:   [0]    [1]      [2 .. 2+LEN-1]
        0xAA   LEN      PAYLOAD[LEN]
```

Verified on two samples (length field matches payload exactly, both):

```
Resp to "AT\r\n"           (15 B total: 0xAA + 13 + 13 payload)
aa 0d 00 00 04 02 3d 06 00 01 02 01 46 03 00
   ^^ LEN=0x0D=13
      payload: 00 00 04 02 3d 06 00 01 02 01 46 03 00

Resp to "AT+VERSION?\r\n"  (25 B total: 0xAA + 23 + 23 payload)
aa 17 00 00 0e 05 3e 10 00 03 01 54 0e 00 00 02 00 00 00 00 03 00 00 00 00
   ^^ LEN=0x17=23
      payload: 00 00 0e 05 3e 10 00 03 01 54 0e 00 00 02 00 00 00 00 03 00 00 00 00
```

Hypotheses for payload interior (needs N>2 samples — see
REVERSE-ENGINEERING.md open questions):

- Bytes `[0:2]` = `00 00` in both — candidate status/seq pair, or a 16-bit
  little-endian "OK" result code.
- Frame 1 `[2]=04, [3]=02` vs frame 2 `[2]=0e, [3]=05` — `[2]` correlates
  with remaining payload length (0x0D-3=10? no; 0x04 vs 0x0e), `[3]` could
  be a TLV count (2 vs 5 elements). Frame 2 payload ends in a run of `00`s
  consistent with fixed-width numeric TLV values.
- Both frames end `... 03 00` / `... 00 00 00 00` — trailing `00`s could be
  (i) zero padding, (ii) a CRC8 that happens to be 0, or (iii) no CRC at all.
  **We cannot distinguish (i)/(ii)/(iii) with two samples**; see §4.3.

### 4.3 Proposed CLARITY frame extension (backward compatible)

```
byte:   [0]    [1]    [2]     [3]        [4 .. 4+LEN-1]      [4+LEN]
        0xAA   LEN    SEQ     OPCODE     TLV PAYLOAD          CRC8
```

- `LEN` = 1 (SEQ) + 1 (OPCODE) + N (TLV) + 1 (CRC8) = N + 3.
  *(Wire size = 2 + LEN, same accounting as observed frames.)*
- `SEQ` — host increments per command; echo in responses. Lets us correlate
  request/response and detect loss/duplication on a lossless-ish link.
- `OPCODE` — §4.4.
- TLV: `TAG(1) | L(1) | VALUE[L]`. Tag space disjoint from opcode space.
- `CRC8` over `SEQ..end-of-TLV`, poly **0x07**, init 0x00, no reflect,
  xorout 0x00 (CRC-8/SMBUS parameters).

**Reconciliation with observed frames:**

| Hypothesis | Observed frame 1 mapped | Status |
|---|---|---|
| H1: stock frames have SEQ=0, no CRC | `00`=SEQ0, `00`=OPCODE0(status/echo), rest TLV, no CRC byte | Fits both frames; OPCODE 0x00 = "OK/unsolicited status" |
| H2: stock frames have CRC as last byte | CRC = `00` twice — CRC8(0x07,init0) over those specific payloads evaluating to 0x00 twice in a row is ~1/256² improbability ⇒ **H2 unlikely** unless CRC only covers a prefix | Testable: compute CRC-8/0x07 over candidate prefixes offline once we have ≥20 samples |
| H3: LEN excludes a trailing CRC | Total length would be 0xAA+LEN+1; observed totals were exactly 2+LEN | **Contradicted by byte counts** |

Working assumption: **H1** — stock frames are `0xAA | LEN | SEQ=0 | OPCODE |
TLV...` with no CRC, and our extension adds CRC only for frames *we* originate.
Firmware that ignores an unknown trailing byte still parses; we verify by
round-trip in Stage 1. If firmware rejects trailing CRC, we fall back to
stock layout + SEQ-in-place-of-status-byte negotiation.

### 4.4 Command set

| OPCODE | Name | Payload (TLV) | Notes |
|---|---|---|---|
| 0x01 | GET_CAPS | — | Returns capability bitmask + max ANC levels + EQ band count |
| 0x02 | GET_FW_VERSION | — | Maps to observed `AT+VERSION?` response shape |
| 0x10 | ANC_SET_MODE | `MODE(1)`: 0=off 1=ANC 2=transparency 3=adaptive | |
| 0x11 | ANC_SET_STRENGTH | `PCT(1)` 0–100 | Interpolated on-chip between coef tables |
| 0x12 | ANC_SET_FF_COEF | `IDX(1) | N(1) | f32[N]` | Feed-forward FIR/IIR taps, index selects curve |
| 0x13 | ANC_SET_FB_COEF | `IDX(1) | N(1) | f32[N]` | Feed-back taps |
| 0x14 | ANC_SET_WIND_GATE | `THRESH(f32) | HOLD_MS(u16)` | Wind-noise gate |
| 0x15 | ANC_SET_ADAPT_PARAMS | `AGGRESS(1) | SCENE_HYST(u16)` | Adaptive mode tuning |
| 0x20 | EQ_SET_BAND | `BAND(1) | FREQ(f32) | GAIN_DB(f32) | Q(f32)` | 10-band peaking, repeat per band |
| 0x21 | EQ_SET_PRESET | `IDX(1)` | Stock presets, if any |
| 0x30 | CODEC_SET_PREF | `MASK(4)` | Preference only; capability bits are Stage 3 flash edit |
| 0x40 | BATTERY_GET | — | Per-bud + case % |
| 0x50 | DFU_ENTER | `IMG_LEN(u32) | IMG_CRC32(u4) | VER(u16)` | Unlock-gated (§8) |
| 0x51 | DFU_DATA | `OFFS(u32) | N(1..128) | BYTES` | |
| 0x52 | DFU_EXIT | `IMG_CRC32(u4)` | Commit + verify |
| 0x60 | DBG_READ | `ADDR(u32) | N(u16)` | Unlock-gated |
| 0x61 | DBG_WRITE | `ADDR(u32) | N(1..64) | BYTES` | Unlock-gated, Stage 3+ |
| 0x7F | NOP/PING | — | Liveness test |

Responses echo `SEQ`; status in TLV tag `0x7F STATUS(1)` (0=OK, else error
code). Unknown OPCODE ⇒ firmware must **ignore silently** (no NAK) — see §6.3.

### 4.5 "Fast loop on-chip, slow loop on network" ANC architecture

```
 ACOUSTIC DOMAIN (<1 ms loop, in-bud firmware — NOT over BT)
 ┌──────────────────────────────────────────────────────────┐
 │  FF mic ──► [FF filter f32 coef] ──┐                     │
 │                                   ├──► speaker          │
 │  FB mic ──► [FB filter] ──► err ──┘    (anti-noise)      │
 │  wind gate │ adaptive gain scheduler                     │
 └────────────┬─────────────────────────────────────────────┘
              │ parameters only (1–10 Hz), RFCOMM ch12
              ▼
 NETWORK / HOST DOMAIN (clarityd on Mac)
 ┌──────────────────────────────────────────────────────────┐
 │  Mac mic ─► scene classifier (wind / traffic / keyboard) │
 │  FB impedance ─► fit-seal estimation (leakage)           │
 │  computes: strength curve, coef table idx, wind gate     │
 │            thresholds, transparency voice-band EQ,       │
 │            dual-bud coordination offsets                 │
 │  pushes ANC_SET_* at 1–10 Hz, smoothed, ACK'd            │
 └──────────────────────────────────────────────────────────┘
```

Rationale: BT ACL round-trip is ~100–500 ms (scheduling + retransmit +
profile stack). Acoustic cancellation needs a closed loop under ~1 ms to
remain causal at audio frequencies. Therefore:

- **On-chip (fast):** FF/FB filtering, wind gating, adaptive gain
  interpolation, safety limiter. Firmware-owned. We only *parameterize* it.
- **Host (slow):** scene classification, personalization, multi-objective
  optimization of strength-vs-artifact-vs-battery, dual-bud sync.
  Pushes scalar/vector parameters at 1–10 Hz over ch12.

Additional host duties:

- **Dual-bud coordination:** compute per-bud strength/phase offsets so the
  two buds' transparency modes don't comb-filter against each other; push
  `ANC_SET_STRENGTH` with per-bud delta + `IDX` selection.
- **Personalization:** estimate fit seal from FB-mic leakage/impedance
  proxy (steady-state FB error energy under known excitation); map to a
  strength cap to avoid pressure build-up with a good seal.
- **Adaptive gain scheduling:** scene classifier output drives
  `ANC_SET_ADAPT_PARAMS` aggressiveness/hysteresis (avoid mode flapping).

### 4.6 QoS, retry, versioning

- **Reliability:** RFCOMM is CRC'd at baseband; our CRC8 catches payload
  corruption. SEQ + 200 ms response timeout + 2 retries, then mark channel
  wedged (observed failure mode — see REVERSE-ENGINEERING.md) and trigger
  BT disconnect/reconnect recovery.
- **Ordering:** single outstanding command (lockstep). Throughput needs
  are ≤10 Hz × small frames — no pipelining needed.
- **Versioning:** GET_CAPS returns `PROTO_VER(u16)` (v0.1 = 0x0001).
  Hosts must tolerate firmware that only speaks the *stock* (H1) layout.
- **Liveness:** NOP every 5 s while an ANC session is active; silence >
  2 s ⇒ wedged → trigger BT disconnect/reconnect recovery.

### 4.7 Backward compat / interleave with realme Link

- Unknown opcodes ignored (both directions).
- Stock Android app traffic on ch12 is byte-interleaved at the RFCOMM
  stream level. **Collision risk:** two hosts cannot own ch12 simultaneously
  (RFCOMM is a single session per DLCI). When the buds are connected to the
  A20, the Mac has no channel; when connected to the Mac, the app has none.
  CLARITY therefore must (a) release ch12 promptly when not in use, (b)
  re-sync with a NOP after every reacquisition, (c) never assume state
  continuity across disconnects — re-read GET_CAPS/version on connect.
- If the vendor app uses ch12 with a *different* framing while connected to
  the A20, our frames are harmless to it only if our framing is a strict
  superset (H1) — a real residual risk, to be empirically checked with the
  app installed (Stage 0/1).

---

## 5. L3 — Host Enhancement Layer (`clarityd`)

DSP chains are specified exactly; implementation is CoreAudio/ffmpeg-based.

### 5.1 Uplink (bud mic → app), 16 kHz mono

```
HP80 (80 Hz HPF, 2nd order)
 → spectral-subtraction NR: FFT 1024 / hop 512 @ 48 kHz
     (uplink resampled 16k→48k for analysis, back down after)
     noise-floor adaptive (min-statistics, 1 s window)
     oversubtraction floor -20 dB
 → EQ: HP90; -1.5 dB @ 250 Hz Q1.2; +2.5 dB @ 3 kHz Q1.0; +2 dB HS @ 11 kHz
 → harmonic exciter: BP 1.5–5 kHz → tanh(x) → HP7 kHz → mix at -20 dB
 → AGC: 3:1 above -22 dBFS, attack 5 ms, release 120 ms
 → limiter: -1 dBTP
```

Note: the 11 kHz shelf operates above the HFP 16 kHz ceiling — it colors
the *exciter's* harmonics and the AAC pre-comp path, and is effectively
bypassed on the pure HFP stream (kept for uniformity across uplink sources).

### 5.2 Downlink (app → bud), 44.1 kHz stereo

```
profile EQ (user/scene preset)
 → BS.1770 loudness normalize toward -16 LUFS
     clamp ±6 dB, 500 ms smoothing (K-weighted, gated)
 → limiter: -1 dBTP
 → optional AAC pre-comp shelf (measured rolloff compensation, ≤ +2 dB @ >15 kHz)
```

### 5.3 Latency budget

| Stage | Budget |
|---|---|
| BT A2DP sink buffer (stock) | ~150–200 ms (unavoidable) |
| clarityd processing | < 10 ms (CoreAudio IO buffer dependent) |
| HFP mic path | ~30–50 ms (SCO) |
| RFCOMM param push (L5) | 100–500 ms, async — never in audio path |

CLARITY never adds L5 latency to audio; L5 is out-of-band by construction.

---

## 6. Metrics — How We Measure Success

All measurable with installed tooling (`ffmpeg` afftdn/astats/ebur128/
aspectralstats/firequalizer, no numpy required for the harness — use
ffmpeg's JSON output + Python stdlib for aggregation).

| Metric | Instrument | Stock baseline | Tier 1 target |
|---|---|---|---|
| Uplink SNR delta | `astats` on clean-vs-noise captures, afftdn reference | measured | ≥ +8 dB |
| Noise floor (RMS) | `astats` | −59.4 dBFS (ambient, measured) | ≤ −69 dBFS post-NR |
| Spectral centroid (voice) | `aspectralstats` | to be captured | shift up ≥ 800 Hz (perceived clarity) |
| HF energy 4–8 kHz ratio | `aspectralstats` band stats | to be captured | +3–6 dB (exciter) |
| Loudness consistency | `ebur128` momentary/max | varies with source | ±1 LU around −16 LUFS over 5 min |
| Peak | `ebur128` true_peak | — | ≤ −1 dBTP |
| PESQ/STOI-like proxy | no reference codec available ⇒ use STOI-style correlation: time-align ref/processed, band-energy correlation in 15 bands via `aspectralstats` | baseline | improvement ≥ 0.10 normalized |
| A2DP↔HFP degradation | CoreAudio device stream config before/during mic open | 44100/2ch → 16000/1ch (measured) | unchanged at Tier 0/1 (we work *with* it; Tier 2 may reduce via codec caps) |

Acceptance = all Tier 1 targets met on a scripted 3-condition test suite
(quiet room, keyboard typing, 65 dB traffic babble), 3 runs each.

---

## 7. Security Model

- **Trust root:** Bluetooth pairing. Once paired, RFCOMM ch12 is an
  unauthenticated byte stream — any paired host can send opcodes. There is
  no link-layer encryption guarantee beyond the pair bond.
- **Gate:** `DFU_*` and `DBG_*` (0x50–0x52, 0x60–0x61) require an unlock
  token sequence: `UNLOCK(0x6E, nonce) → firmware echoes challenge →
  UNLOCK_RESP(HMAC-SHA256(nonce, device_secret))`. Device secret is either
  burned at factory (then we need the Stage 2 dump to derive it — acceptable,
  we own the device) or a firmware-patched constant (Stage 3). Before unlock,
  these opcodes return `STATUS=0x03 (locked)`.
- **Malicious peer:** an attacker who pairs could otherwise toggle ANC
  (annoyance, not safety-critical) or attempt DFU (brick). The unlock gate
  plus pairing requirement reduces this to "attacker with the buds in
  pairing mode and physical proximity" — same as factory risk, plus our gate.
- **DBG_WRITE is the sharpest tool:** arbitrary memory write = arbitrary
  code exec on the SoC. Never expose it without unlock; never enable it in
  a "daily driver" firmware image (Stage 3 ships write-locked, read-open).
- **Host side:** `clarityd` listens only on localhost sockets; no network
  exposure. Frames are CRC-checked before dispatch; malformed frames are
  dropped and logged, never partially applied.

---

## 8. Compatibility Guarantee (Android A20)

Invariants, checked at every stage:

1. SDP records, HFP/AVRCP feature bits, and the A2DP SBC/AAC capability
   entries visible to any controller are byte-identical to factory state
   (Stage 3 changes, if any, are append-only).
2. RFCOMM ch12 is only held while the buds are connected to the Mac; when
   connected to the A20, CLARITY is inert (it cannot physically hold the
   DLCI anyway).
3. On-chip L5 state (ANC mode/EQ) is only written in ranges the stock
   realme Link app also writes, so the app reads sane values on next connect.

The single unavoidable interaction: ANC/EQ settings changed via the Mac are
visible to the realme Link app on next connect. That is a *feature*
(interoperable state), not a regression.
