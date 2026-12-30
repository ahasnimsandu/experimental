# Firmware Path — Deep-Chip Plan for realme Buds Air 5

Staged by increasing risk. Each stage: **goal / method / tools / success
criteria / failure & recovery**. Read `REVERSE-ENGINEERING.md` first (what
is measured) and `PROTOCOL.md` §4 (the L5 protocol this plan exercises).

**Risk posture:** the user has explicitly authorized whole-firmware edits
and accepts the risk of permanent bricking ("I'm buying new ones anyway").
Battery life is a non-constraint. Android (Samsung Galaxy A20) compatibility
is a hard constraint — standard profiles must remain untouched at every
stage.

```
risk:  0        1          2            3            4
       │ TCC/   │ command  │ read-only  │ patch &    │ DFU /
       │ probe  │ mapping  │ dump       │ reflash    │ UART
       ▼        ▼          ▼            ▼            ▼
   [grant] → [map] → [dump+identify] → [patch] → [write]   ← bricking begins at 4
   no flash access ──────────────────┘ only reads ┘  writes
```

---

## Stage 0 — Unblock the probe surface

**Goal:** restore tooling access: grant Bluetooth TCC, dump SDP records,
confirm the ch12 vendor service class, unwedge the serial port, re-run the
serial enumerator.

**Method:**

1. User grants Bluetooth privacy permission:
   `System Settings > Privacy & Security > Bluetooth > enable OpenCode`
   (fixes the `__TCC_CRASHING_DUE_TO_PRIVACY_VIOLATION__` kill —
   REVERSE-ENGINEERING.md §6).
2. Run `tools/btprobe.swift`: full SDP dump against `08-12-87-A1-89-8F`,
   decode ServiceClassIDList / ProtocolDescriptorList / ProfileDescriptorList
   / ServiceName for every record, then open RFCOMM ch12, send CRLF ping,
   listen 5 s for unsolicited data.
3. Unwedge the serial port: `blueutil --disconnect 08:12:87:A1:89:8F` then
   `--connect` (works only after step 1). Confirm `/dev/cu.realmeBudsAir5`
   responds again.
4. Run `tools/serial_enum.py all`: passive listen, AT determinism test,
   AT sweep, binary frame sweep, byte-influence diff.

**Tools:** Swift 6.4.2 + IOBluetooth, blueutil 2.14.0, Python 3.15
(stdlib termios/select only).

**Success criteria:**

- SDP dump lists the ch12 service with a 128-bit vendor UUID (answers
  REVERSE-ENGINEERING.md Q4).
- Serial port answers at least the two known probes (`AT`,
  `AT+VERSION?`) with the known `0xAA` frames — proves unwedge worked.
- `serial_enum.py` determinism test returns a verdict (same response twice
  ⇒ deterministic; differs ⇒ SEQ++/async — shapes everything downstream).

**Failure/recovery:** TCC still killing ⇒ verify the *exact* binary's
signing identity is granted (running under OpenCode vs a terminal matters).
Serial still silent ⇒ repeat disconnect/reconnect; if the DLCI itself is
dead, a full buds-to-case reset (reseat in case, 30 s) clears firmware-side
state. No flash risk at this stage.

---

## Stage 1 — Command mapping (pure black-box, no flash access)

**Goal:** map the complete `0xAA` command/response surface. This may
reveal ANC / EQ / codec-pref / DFU opcodes **without any flash access at
all** — the vendor service exists precisely to let the companion app
control these.

**Method:**

1. Differential probing with `serial_enum.py`:
   - Build the response corpus (≥20 samples across commands).
   - Fit CRC-8 (poly 0x07) offline over candidate prefixes to answer
     Q6 (stock frames: CRC or padding?).
   - Byte-influence diff: vary one input byte at a time, record which
     response bytes move → derive the OPCODE/TLV structure
     (PROTOCOL.md §4.3 hypotheses H1/H2/H3).
2. Identify `GET_FW_VERSION` (likely what `AT+VERSION?` triggers — payload
   shape matches a version struct) and `GET_CAPS` (capability bitmask).
3. Enumerate candidate opcodes from the sweep list already in
   `serial_enum.py` (`AT+ANC?`, `AT+EQ?`, `AT+DFU?`, `AT+CODEC?`, binary
   `0x10`–`0x61` probes).
4. Decode response TLVs; build the opcode table; reconcile against
   PROTOCOL.md §4.4 (mark each opcode observed / inferred / unknown).
5. Probe the lock gate: send `DFU_ENTER`/`DBG_READ` raw (pre-unlock) and
   record the error STATUS — documents the factory lock behavior.

**Tools:** `serial_enum.py` (+ a v2 with a response-corpus recorder if the
sweep outgrows it), Python stdlib.

**Success criteria:**

- Opcode table with ≥ GET_FW_VERSION, GET_CAPS, BATTERY, and at least one
  ANC/EQ/DFU family opcode observed in real traffic.
- CRC question answered with statistical confidence.
- Stock frame layout confirmed or refuted (drives the CLARITY framing
  fallback in PROTOCOL.md §4.3).

**Failure/recovery:** probes get silence ⇒ wedged again; unwedge (Stage 0
recovery) and resume. Unknown opcodes returning nothing is *expected* —
log as "no response," never as "opcode doesn't exist" until ≥3 attempts
with re-sync NOPs. **No flash risk.**

---

## Stage 2 — Read-only memory access (DBG_READ) → firmware dump

**Goal:** dump the firmware image read-only, identify the chip vendor, and
locate the data structures we will later patch: ANC coefficient tables,
codec capability structs, flash map.

**Method:**

1. Establish `DBG_READ(addr, n)` works (Stage 1). If the factory lock
   blocks it, options in order: (a) derive the unlock token from known
   factory defaults found in Stage 1 traffic, (b) defer to Stage 4 UART
   read (physical), (c) accept Stage 2 as blocked and plan patches blind —
   not recommended.
2. Dump the full flash address space in read-only chunks (addr sweep,
   record which ranges return data vs bus error/zero — this *is* the flash
   map).
3. **Chip identification** from the dump (no web lookups available —
   signatures must be self-evident):
   - String tables: vendor names, RTOS names (FreeRTOS/Zephyr/NoneOS),
     SDK paths, build banners.
   - Code signatures: interrupt vector table shape, known boot ROM entry
     patterns for **BES / Realtek / Airoha / JieLi** families.
   - Peripheral register base addresses in init code (UART/I2C/SPI base
     constants are strong vendor hints).
4. Locate structures:
   - **ANC coefficient tables:** float32 arrays of plausible FIR/IIR tap
     lengths, appearing in clusters (multiple curves for off/ANC/trans/
     adaptive × strength), likely near strings like "anc"/"coef" if present.
   - **Codec capability structs:** A2DP SEP config blobs containing
     codec IDs (SBC `0x00`, AAC `0x02`, plus any vendor IDs) — the
     capability bitmask we'd raise in Stage 3.
   - **Flash map + checksum region:** where the image checksum/CRC lives
     (needed for Stage 3 fixups).
5. Record whether the layout is **dual-bank (A/B) or single-bank**, and
   whether a **ROM bootloader** exists (reset-vector behavior, boot pin
   straps). These are the Stage 4 risk inputs — mark as investigation
   items, not assumptions.

**Tools:** `serial_enum.py` DBG_READ driver (v2), Python stdlib for
reassembling/scanning the dump, `strings`/`otool`-style scans, clang for
any disassembly (identify architecture from vector table: Thumb/ARM).

**Success criteria:**

- Complete (or ≥95% of mapped) flash dump saved and hashed.
- Chip vendor identified with stated confidence + evidence.
- ANC coef table and codec-cap struct locations found and annotated.
- Dual-bank/single-bank question answered or explicitly left open with
  the evidence gathered.

**Failure/recovery:** read-only — **cannot brick.** Worst cases: DBG_READ
locked (⇒ Stage 4 physical read path), or address sweep crashes the bud
firmware (⇒ it reboots on reconnect; data untouched). Dump incomplete
⇒ re-run; the port is re-entrant after unwedge.

---

## Stage 3 — Patch planning (still no writes to device)

**Goal:** build a patched firmware image offline, with checksum fixed,
documenting exactly which bytes change and proving the Android A20
compatibility guarantee.

**Planned edits (all vendor-partition params — the BT stack config is
untouched):**

| Edit | Target | Rationale |
|---|---|---|
| Raise A2DP codec caps *if present* | codec capability struct (Stage 2 find) | May unlock higher-rate codecs from capable hosts (PROTOCOL.md §3 row c). **Additive only:** SBC/AAC entries byte-identical, new entries appended. |
| Retune ANC FF/FB coefficients | ANC coef table (Stage 2 find) | User's core ANC-improvement request; tables are data, not code. |
| Wind gate thresholds | wind gate params | Reduce wind false-triggering. |
| Enable dormant codecs (if any bit-flag gated) | codec cap bitmask | Same additive rule. |
| Ship `DBG_WRITE` **disabled**, `DBG_READ` open | debug opcode handler | Safety: arbitrary-write is the sharpest tool (PROTOCOL.md §7). |

**Compatibility guarantee (documented in the patch manifest):**

1. SDP records: untouched.
2. A2DP SEP capability list: existing SBC/AAC entries **byte-identical**;
   any change is append-only new codec IDs.
3. HFP/AVRCP feature bits: untouched.
4. RFCOMM ch12 vendor service: preserved (the realme Link app depends on
   it).
5. Only vendor-partition *parameters* change — **not** the BT stack config
   (no changes to link-policy, page-scan, or profile negotiation tables).

**Method:** copy dump → apply byte-level edits → recompute the image
checksum/CRC found in Stage 2 → produce `patched.bin` + a machine-readable
manifest (offset, before, after, rationale) + SHA-256 of both images.

**Tools:** Python stdlib (binary patching, checksum calc), a checksum tool
written from the Stage 2 finding (CRC32/CRC16/sum — whichever the image
uses), `shasum`.

**Success criteria:**

- `patched.bin` passes an offline verifier: correct size, checksum field
  matches recomputed value, diff vs original is exactly the manifest.
- Manifest reviewed against the 5-point compatibility guarantee.

**Failure/recovery:** offline only — **cannot brick.** Bad checksum found
by our own verifier, not by the device. Iterate until the verifier passes.

---

## Stage 4 — Write path: DFU over vendor protocol, UART fallback

**Goal:** actually write `patched.bin` to the buds.

### 4a. DFU over RFCOMM ch12 (preferred)

**Method:** `DFU_ENTER(IMG_LEN, IMG_CRC32, VER)` → unlock token sequence
(PROTOCOL.md §7) → `DFU_DATA` chunks (offset + ≤128 B payload) →
`DFU_EXIT(IMG_CRC32)` → device verifies and commits.

**Tools:** Stage 1 opcode table, `serial_enum.py` v2 DFU driver, blueutil
for reconnect cycles.

**Success criteria:** device reboots, enumerates with unchanged SDP/A2DP/
HFP behavior on the A20 (stock profiles intact), `GET_FW_VERSION` returns
the new version, ANC/EQ parameter changes observable via L5 and audible
(measurable per PROTOCOL.md §6).

**Failure/recovery:** see risk matrix (§7). Depends entirely on whether
Stage 2 found dual-bank/ROM-bootloader — **if single-bank with no ROM
bootloader, a failed write is unrecoverable without UART.**

### 4b. UART pads on the bud PCB (documented fallback)

**Method:** physical access to the SoC's UART TX/RX/GND test points —
typically under the ear-tip cavity or on the flex PCB. Connect with a
USB-TTL adapter (3.3 V logic; **do not use 5 V TTL**). Enter the boot ROM
(if Stage 2 confirmed one) or drive the vendor's UART flash protocol.

**Safety notes (mandatory):**

- **Disconnect the battery first** (tiny JST/pogo connector) before any
  probing — shorts across the flex with a live cell are a fire risk.
- **ESD:** ground yourself, work on an anti-static mat; the SoC is bare.
- Identify test-point voltages **before** connecting the adapter; verify
  with a multimeter. 3.3 V or 1.8 V logic — level-shift if needed.
- Photograph the flex and connector before disassembly; these buds are
  glued, not screwed — opening risks acoustic-seal damage (relevant to
  ANC quality, our core goal).

**Success criteria:** boot ROM prompt or vendor flash-tool handshake
observed; image read back and byte-compared to the Stage 2 dump (proves
the path works) before any write.

**Failure/recovery:** if the ROM bootloader is confirmed (Stage 2), UART
recovery can un-brick a failed 4a. If it is not, **4b is the only path and
a bad write is permanent.**

---

## 7. Brick Risk Matrix

| Scenario | Likelihood | Impact | Recovery |
|---|---|---|---|
| DFU rejected (bad checksum/lock) — no commit | Medium | None (image not committed) | Fix offline, retry |
| DFU commits corrupt image, dual-bank present | — | Boot fails on bank A | Roll back to bank B (if Stage 2 confirmed A/B) |
| DFU commits corrupt image, single-bank, no ROM boot | — | **Permanent brick** | UART (4b) only if test points reachable & protocol known; else lost |
| DFU fails mid-transfer (link drop) | Medium | Partial image | Re-run DFU; only fatal if no rollback — **investigation item, answer at Stage 1/2** |
| DBG_WRITE misfire (Stage 3+ images) | Low | Runtime corruption | Reboot; persistent if flash-backed | 
| Physical disassembly damage (4b) | Medium | Acoustic seal / flex tear | Glue re-seal possible; seal quality may degrade ANC permanently |

**Honest statement:** Stage 4 can permanently brick the buds. This risk has
been explicitly accepted by the user. Stages 0–3 carry **zero** flash-write
risk by construction — all discovery, dumping, and patch-building happen
without writing to the device. The first irreversible byte is the first
`DFU_DATA` in Stage 4a (or the first flash write in 4b).

**Investigation items that decide the actual risk (answer before Stage 4):**

- Dual-bank (A/B) or single-bank? *(Stage 2)*
- ROM bootloader present? Boot pin/strap? *(Stage 2)*
- Does DFU_ENTER validate CRC before any erase? *(Stage 1)*
- Is there a factory "safe mode" (e.g., both buds held in case + long
  button press) that forces ROM reflash? *(Stage 1 — try with stock
  firmware first, while it still works)*

---

## 8. Android-Side Note — Vendor OTA Coexistence

The realme Link / HeyMelody app on the Galaxy A20 performs vendor OTA —
over BLE or over the same `0xAA` serial protocol (unconfirmed which;
Q7 in REVERSE-ENGINEERING.md). Two strategies, pick deliberately:

| Strategy | Effect | Tradeoff |
|---|---|---|
| **Preserve the handshake** | Keep the app's expected SDP records, ch12 framing, version-string format, and unlock sequence intact in our patched image. Future vendor updates remain installable. | Vendor OTA may silently overwrite our patches; we must re-apply after each update (scriptable — our manifest is the re-application spec). |
| **Deliberately block vendor updates** | Corrupt/alter the OTA acceptance path or version gate so the app refuses to update (or we simply never approve). | Patches are permanent until we manually reflash via 4b; we lose vendor bug fixes; if our patch has a defect, only UART saves us. |

**Recommendation:** preserve the handshake (row 1). Our patches are
data-only (params, coefficients, additive caps), so a vendor update that
overwrites them is recoverable by re-running the manifest — whereas a
blocked-update strategy converts every future defect into a Stage 4
physical-recovery event. The manifest from Stage 3 is written to be
re-appliable to *any* future dump, so vendor-OTA → re-dump → re-patch is a
bounded, repeatable loop.

Whichever is chosen, the A20 itself never sees any difference: standard
A2DP/HFP/AVRCP behavior is identical before and after every stage — that
guarantee is what makes this whole plan safe to run on a daily-driver pair.
