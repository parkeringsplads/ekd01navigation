# EKD01-BF Display Bluetooth Protocol Specification

**Revision:** 1.3 (2026-08-29)
**Changelog:** 1.3 — nav-frame layout confirmed byte-for-byte against decompiled BIKEGO APK (C4471m.java:m16946g) and BTSNOOP captures, including exact parameter order; maneuver-code derivation from routing-provider modifier strings documented (§8.2). 1.2 — **field correction:** light actuator payloads are inverted on hardware vs the stock-app assumption (`00 00` = ON, `01 00` = OFF, §3.3/§6.2/§12); §9.2 battery-percentage mapping flagged unreliable pending captures; step-8 `0xE0` reading confirmed unusable as light state (§5); host-side implementation notes for brightness (§6.3), keep-alive policy (§7.1) and reconnect abandon (§10.2). 1.1 — corrected §12 light checksum examples; MTU handshake note + retry guidance (§1.3); per-frame RX-layout arbitration recipe (§2.3); "no state echo" control semantics (§6); keep-alive pause discipline (§7.1); second-implementation status for telemetry/arrival (§9, §8.2). 1.0 — initial release.
**Scope:** Complete reference for the Bluetooth Low Energy protocol used by the EKD01-BF (a.k.a. `EKD01*`) e-bike display, reverse-engineered from the BIKEGO companion app and BTSNOOP HCI captures. This document enables third-party applications to connect, authenticate, control, navigate, and read telemetry from the display.

> **Disclaimer:** This protocol was reverse-engineered. It is not an official specification and is not endorsed by the display manufacturer. Fields marked *(inferred)* were derived from observation and may be incomplete or wrong for other firmware versions. The embedded AES key below is a fixed hardware protocol key burned into every display at manufacture — it provides **no security boundary** and must not be reused for user data.

---

## Table of Contents

1. [Radio Layer (BLE/GATT)](#1-radio-layer-blegatt)
2. [Frame Envelope](#2-frame-envelope)
3. [Addressing Model (Targets & Sub-commands)](#3-addressing-model-targets--sub-commands)
4. [Authentication Handshake (AES-128-ECB Challenge–Response)](#4-authentication-handshake)
5. [Post-Authentication Initialization Sequence](#5-post-authentication-initialization-sequence)
6. [Control Commands (Writes)](#6-control-commands-writes)
7. [Read Commands & Heartbeat](#7-read-commands--heartbeat)
8. [Navigation Data Protocol](#8-navigation-data-protocol)
9. [Display → Phone Telemetry](#9-display--phone-telemetry)
10. [Connection Lifecycle & Error Handling](#10-connection-lifecycle--error-handling)
11. [Timing Constants Summary](#11-timing-constants-summary)
12. [Worked Examples (Full Hex Frames)](#12-worked-examples-full-hex-frames)
13. [Reference Implementation Snippets](#13-reference-implementation-snippets)
14. [Integrator Checklist & Gotchas](#14-integrator-checklist--gotchas)
15. [Field Confidence Matrix](#15-field-confidence-matrix)

---

## 1. Radio Layer (BLE/GATT)

### 1.1 Device Discovery

| Property | Value |
|---|---|
| Transport | Bluetooth Low Energy (BLE 4.2+) |
| Advertising name | Starts with `EKD01` (observed: `EKD01-BF`) |
| Discovery filter | Name prefix `EKD01` |
| Pairing/bonding | Not required at the radio layer. Protocol-level auth is done in-band (§4). |

The physical display shows a **QR code on its Bluetooth menu screen** containing its MAC address in the form `AA:BB:CC:DD:EE:FF`. Scanning the QR code is optional — it only identifies *which* device to select in the OS picker; the actual link is always established via a normal BLE connection to the advertised peripheral.

### 1.2 GATT Layout — Nordic UART Service (NUS) with **reversed roles**

The display exposes the standard Nordic UART Service UUIDs, but the firmware **swaps the conventional TX/RX roles**. This is the single most common integration failure.

| UUID | Standard NUS role | **EKD01 actual role** | Usage |
|---|---|---|---|
| `6e400001-b5a3-f393-e0a9-e50e24dcca9e` | Service | Service | Primary service |
| `6e400002-b5a3-f393-e0a9-e50e24dcca9e` | RX (phone writes here) | **TX — Write (WriteReq)** | Phone → display frames |
| `6e400003-b5a3-f393-e0a9-e50e24dcca9e` | TX (notify) | **RX — Notify** | Display → phone frames |

**Connection procedure:**

1. Connect GATT.
2. Get primary service `6e400001-…`.
3. Get characteristic `6e400002-…` → use for **writes with response** (`WriteRequest`, i.e. `writeValueWithResponse`). Do not use write-without-response.
4. Get characteristic `6e400003-…` → **subscribe to notifications** *before* sending any frame. The display answers asynchronously on this characteristic.
5. Wait **~500 ms** after GATT connect before the first write (the display needs settle time; early writes are lost).

### 1.3 MTU Considerations *(implementation note)*

Navigation frames are **27 bytes** on air and the auth handshake **25 bytes**; with the default ATT MTU of 23 (max 20-byte write payload) both are fragmented and the display silently drops partial frames. Most modern phones negotiate larger MTUs automatically during connection, but an integrator should ensure negotiated ATT MTU ≥ 30. Field note (EKDNav Android): some radios report MTU 23 if `requestMtu` is issued immediately after connect — retry up to ~3× with a short delay until ≥ 30 before treating it as final. If you cannot guarantee MTU, implement fragmentation — though the stock firmware is only known to accept whole frames per write.

### 1.4 Traffic Discipline

- **Serialize writes.** Queue outgoing frames and write strictly one at a time (await each `WriteReq` completion). The reference implementation chains all writes through a single promise queue.
- **Request/response correlation** is done by `(command, sub, param)` matching, not by a transaction ID (see §2.3). Avoid pipelining two different reads concurrently.

---

## 2. Frame Envelope

All application data — both directions — is wrapped in the same envelope family.

### 2.1 Phone → Display frame layout

```
Offset  Size  Field        Description
------  ----  -----------  ---------------------------------------------------
0       2     SYNC         Fixed 0x55 0xAA
2       1     LEN          Payload length ONLY (excludes 7-byte header and 2-byte checksum)
3       1     DIR          Always 0x11 for phone→display frames
4       1     TARGET       Destination block address (0x10 / 0xA5 / 0xA6 / 0xF1, see §3)
5       1     SUB          Sub-command (operation selector)
6       1     PARAM        Register / parameter offset within the target
7..N    LEN   PAYLOAD      Register data (little-endian multi-byte values)
N+1     1     CS1          Low checksum byte
N+2     1     CS2          Carry checksum byte
```

Total frame length = `LEN + 9`.

### 2.2 Dual Checksum Algorithm

Sum every byte from offset 0 through the last payload byte (i.e. everything except CS1/CS2):

```
sum = Σ frame[0 .. LEN+6]          (plain integer accumulation)
CS1 = (0xFE - (sum & 0xFF)) & 0xFF        # complement of low byte (note: 0xFE, NOT 0xFF/0x100)
CS2 = (0x100 - ((sum >> 8) & 0xFF)) & 0xFF  # negation of the carry into the 9th bit
```

Reference implementations:

```javascript
function calcChecksums(bytes) {
  let sum = 0;
  for (const b of bytes) sum += b;
  const cs1 = (0xFE - (sum & 0xFF)) & 0xFF;
  const cs2 = (0x100 - ((sum >> 8) & 0xFF)) & 0xFF;
  return [cs1, cs2];
}
```

```python
def calc_checksums(payload: bytes) -> tuple[int, int]:
    s = sum(payload)
    return ((0xFE - (s & 0xFF)) & 0xFF, (0x100 - ((s >> 8) & 0xFF)) & 0xFF)
```

Validate **both** bytes on receive. Frames failing checksum must be dropped silently.

### 2.2.1 Checksum property

Because CS1 uses `0xFE` (not the usual two's complement `0x100`), `low(sum) + CS1 ≡ 0xFE (mod 256)` — a quick sanity check when hand-building frames: adding all bytes of a valid frame yields a value whose low byte is `0xFE`.

### 2.3 Display → Phone frame layout

Notifications arrive in the same `55 AA` envelope. Across every parser in the reference implementation these positions are stable:

```
Offset  Size  Field        Notes
------  ----  -----------  -----------------------------------------------
0..1    2     SYNC         0x55 0xAA
2       1     LEN          Payload length
3       1     CMD?         Interpreted as the echoed command/target by the
                           auth/init matcher *(observed)*
4       1     ???          Never validated; mock traffic fills 0x11
                           *(unverified — do not rely on it)*
5       1     SUB          Sub-command (0x04 ACK, 0x06 telemetry, …)
6       1     PARAM        Echoed register offset
7..N    LEN   PAYLOAD
N+1..2  2     CS1 CS2      Same algorithm as §2.2
```

**Matching rules used by the reference implementation:**

| Context | Match criteria on RX frame |
|---|---|
| Auth / init request–response | `frame[0..1] == 55 AA`; `frame[3] == expected target`; `frame[6] == expected param`; `frame[5] == expected sub` **or** `frame[5] == 0x04` (ACK). Payload = `frame[7 .. 7+LEN]`. |
| Control-write ACK | `frame[5] ∈ {0x04, 0x05}`; command compared against `frame[4]` or literal `0x11`; `frame[6] == expected param`. *(Two independent parsers disagree on whether the command sits at index 3 or 4 — see §15.)* |
| Unsolicited telemetry | `frame[5] == 0x06`; dispatch on `frame[6]`. |

Practical guidance for integrators: **validate the checksum first**, then match primarily on `[5]` (SUB) and `[6]` (PARAM); treat `[3]`/`[4]` as informational.

**Robust parsing recipe (field-validated, EKDNav):** because the RX command position was never conclusively resolved, parse each frame by *arbitration* instead of assuming a layout. Layout A (`… cmd 0x11 sub param payload …`) totals `LEN + 9`; layout B (`… cmd sub param payload …`, one header byte shorter) totals `LEN + 8`. For every notification: if `frame[4] == 0x11` treat it as layout A (the SUB byte is never `0x11`); otherwise try layout B first, then A — and require that LEN equals `total − header − checksum` **and** the dual checksum verifies over `0 .. payloadStart+LEN−1` for whichever layout wins. This makes request/response correlation layout-agnostic and self-verifying per frame.

**ACK semantics** *(observed)*:

| SUB | Meaning |
|---|---|
| `0x04` | Success / acknowledgement (payload usually one status byte, `0x00` = OK) |
| `0x05` | Accepted by the ACK matcher alongside 0x04 — believed to be a negative/error variant *(inferred)* |

---

## 3. Addressing Model (Targets & Sub-commands)

Frames are addressed to four known **targets**. Within a target, `SUB` selects the operation and `PARAM` selects a register.

### 3.1 Targets

| Target | Name | Function |
|---|---|---|
| `0x10` | SYSTEM | Authentication, clock, misc system config |
| `0xA5` | MCU / SETTINGS | Ride settings: assist level, lights, brightness, units |
| `0xA6` | MISC / BATTERY | Battery info reads; walk-assist register family |
| `0xF1` | NAVIGATION | Turn-by-turn nav data stream and nav start/stop |

### 3.2 Sub-commands observed

| SUB | Direction | Meaning |
|---|---|---|
| `0x01` | phone→display | READ register (payload = 1 byte: number of bytes requested) |
| `0x02` | phone→display | WRITE register (payload = data), or nav stop when target `0xF1` |
| `0x03` | phone→display | NAV DATA push (target `0xF1` only) |
| `0x04` | display→phone | ACK / success response |
| `0x05` | display→phone | Secondary ACK variant *(inferred)* |
| `0x06` | display→phone | Unsolicited ride telemetry |
| `0x20` | phone→display | AUTH handshake (target `0x10` only) |

### 3.3 Register map (PARAM values)

| Target | PARAM | R/W | Size | Contents |
|---|---|---|---|---|
| `0x10` | `0x00` | R | 4 | **Auth challenge** (random, per-connection) |
| `0x10` | `0x00` | W (SUB `0x20`) | 16 | **Auth response** (AES ciphertext) |
| `0x10` | `0x3E` | W | 4 | Unix timestamp, uint32 LE (clock sync) |
| `0x10` | `0x42` | W | 4 | Unknown — BIKEGO writes `A0 8C 00 00` during init *(observed, purpose unknown)* |
| `0x10` | `0x46` | W | 4 | Unknown — BIKEGO writes `AA 6A 24 6A` during init *(observed, purpose unknown)* |
| `0xA5` | `0x18` | R | 24 | Model name, NUL-terminated ASCII |
| `0xA5` | `0x88` | R | 24 | Device name, NUL-terminated ASCII |
| `0xA5` | `0xA4` | R/W | 2 | Assist level, uint16 LE, valid range 0–5 |
| `0xA5` | `0xA6` | W | 2 | Light / walk-assist actuator: `00 00` on, `01 00` off *(field-corrected rev 1.2 — inverted vs stock-app capture assumption)* |
| `0xA5` | `0xA7` | W | 1 | Backlight brightness, 1–5 |
| `0xA5` | `0xE0` | W | 1 | Speed unit: `0` = km/h, `1` = mph |
| `0xA6` | `0x1C` | R | 24 | Battery info blob (format not decoded) |
| `0xF1` | `0x01` | R | 26 | Nav status block (format not decoded) |
| `0xF1` | `0x02` | W | 1 | Nav session control — `00` stops navigation |
| `0xF1` | `0x03` | W | 18 | Nav data push (see §8) |

---

## 4. Authentication Handshake

Every new GATT connection must complete a challenge–response authentication before control/navigation registers are honored. The scheme is AES-128 **ECB** over a single block.

### 4.1 Key

```
ASCII : 2CTDU40qNyCgTjb1
Hex   : 32 43 54 44 55 34 30 71 4E 79 43 67 54 6A 62 31
```

(Fixed hardware key, identical on all displays.)

### 4.2 Sequence

```
Phone                                          Display
  |                                               |
  |-- 55 AA 01 11 10 01 00 04 CS1 CS2 ----------->|  READ system@0x00, expect 4 bytes
  |<-- ................ 55 AA 04 10 04 00 [c0 c1 c2 c3] .... --|  4-byte CHALLENGE
  |                                               |
  |  plaintext = challenge || 00*12               |
  |  ciphertext = AES-128-ECB(key, plaintext)     |
  |                                               |
  |-- 55 AA 10 11 10 20 00 [16-byte ct] CS1 CS2 ->|  HANDSHAKE
  |<-- ................ payload[0] = 0x00 ........|--  ACCEPTED → display leaves QR screen
  |            (0x01 = rejected)                  |
```

### 4.3 Details and edge cases

- The challenge is **4 random bytes**, fresh per connection. Read it with the standard READ envelope: target `0x10`, SUB `0x01`, PARAM `0x00`, payload `[0x04]` (requesting 4 bytes).
- Build a 16-byte plaintext: copy the 4 challenge bytes to offsets 0–3, fill offsets 4–15 with `0x00`.
- Encrypt the single block with AES-128-ECB (no IV, no padding beyond the zero-fill).
- Send the 16-byte ciphertext as the payload of a frame with target `0x10`, SUB `0x20`, PARAM `0x00`.
- The response payload's first byte indicates the result: `0x00` = success, anything else (typically `0x01`) = failure.
- On success the display exits its QR/bluetooth pairing screen and begins accepting control and navigation frames.
- Because ECB is deterministic and the plaintext is mostly zeros, the ciphertext leaks only the encrypted challenge — acceptable for a hardware handshake; do not extend this scheme to user data.

---

## 5. Post-Authentication Initialization Sequence

After the handshake succeeds, the reference implementation replays the same 14-step exchange observed in the stock app. Only step 0 (challenge read, already done during auth) is essential; **all remaining steps are individually non-fatal** — a failed step is retried once and then skipped.

Each step: send frame → wait up to **2000 ms** for a matching response (matching rules §2.3) → retry once → give up.

| # | Step | Target | SUB | PARAM | Payload (request) | Response handling |
|---|---|---|---|---|---|---|
| 0 | read-challenge *(done during auth)* | `0x10` | `0x01` | `0x00` | `04` | 4 challenge bytes |
| 1 | read-device-name | `0xA5` | `0x01` | `0x88` | `18` | ASCII up to NUL → device name |
| 2 | read-model-name | `0xA5` | `0x01` | `0x18` | `18` | ASCII up to NUL → model name |
| 3 | read-nav-status | `0xF1` | `0x01` | `0x01` | `1A` | 26-byte blob stored opaque |
| 4 | sync-time | `0x10` | `0x02` | `0x3E` | uint32 LE unix seconds | — |
| 5 | sys-write-42 | `0x10` | `0x02` | `0x42` | `A0 8C 00 00` | — |
| 6 | sys-write-46 | `0x10` | `0x02` | `0x46` | `AA 6A 24 6A` | — |
| 7 | read-assist-level | `0xA5` | `0x01` | `0xA4` | `02` | `payload[0]` = current assist level |
| 8 | read-light-status | `0xA5` | `0x01` | `0xE0` | `01` | `payload[0]==1` treated as light-on ⚠︎ |
| 9 | read-model-repeat1 | `0xA5` | `0x01` | `0x18` | `18` | ignored |
| 10 | read-model-repeat2 | `0xA5` | `0x01` | `0x18` | `18` | ignored |
| 11 | read-battery | `0xA6` | `0x01` | `0x1C` | `18` | 24-byte blob stored opaque |
| 12 | read-light-repeat | `0xA5` | `0x01` | `0xE0` | `01` | ignored |
| 13 | read-model-repeat3 | `0xA5` | `0x01` | `0x18` | `18` | ignored |
| 14 | read-model-repeat4 | `0xA5` | `0x01` | `0x18` | `18` | ignored |

Notes:

- Steps 9–14 mirror redundant polls the stock BIKEGO app performs; they appear unnecessary but are kept for behavioral parity.
- ⚠︎ Step 8 reads register `0xE0` and interprets it as light status, yet §6 documents `0xE0` as the *speed unit* register (and light control lives at `0xA6`). One of these interpretations is wrong at the firmware level; treat the "light status" reading as unreliable and prefer writing `0xA6` for light control. **Field-confirmed (EKDNav, rev 1.2):** mapping this reading into light state corrupted UI state on hardware — do **not** use it to seed light state; treat the light as unknown until the user first toggles it.

Minimal viable init for third-party integrations: **handshake (§4) → time sync (step 4)**. Everything else is advisory.

---

## 6. Control Commands (Writes)

All control writes use envelope: `55 AA LEN 11 TARGET 02 PARAM DATA… CS1 CS2`. Send them fire-and-forget or await an ACK (SUB `0x04`/`0x05`, PARAM echoed) with a 2000 ms timeout.

**No state echo:** the display applies the register immediately and replies with at most an ACK — it never pushes the new value back (except via §9 telemetry). Hosts must therefore track control state **optimistically**: update local UI on user intent, send the write, and only revert on a transport-level failure. Waiting for "confirmation" before updating UI leaves toggles permanently stale.

### 6.1 Assist level — target `0xA5`, PARAM `0xA4`

Payload: 2 bytes, uint16 LE. Valid levels `0`–`5` (0 = off).

```
Set assist 3:  55 AA 02 11 A5 02 A4 03 00 9E FE
```

### 6.2 Light / walk assist — target `0xA5`, PARAM `0xA6`

Payload: 2 bytes. `00 00` = on, `01 00` = off *(field-corrected rev 1.2: hardware testing showed the payloads inverted vs the stock-app capture assumption)*. Walk assist shares this register; differentiation happens inside the display firmware/mode context.

```
Light ON :  55 AA 02 11 A5 02 A6 00 00 9F FE
Light OFF:  55 AA 02 11 A5 02 A6 01 00 9E FE
```

### 6.3 Brightness — target `0xA5`, PARAM `0xA7`

Payload: 1 byte, `1`–`5`.

```
Brightness 3:  55 AA 01 11 A5 02 A7 03 9C FE
```

Implementation status: EKDNav exposes this as five discrete chips (one write per tap — a drag slider fires one write per tick into the serialized queue and lags the display). The register is write-only with no read-back anywhere in §5, so hosts cannot know the current level at connect; leave the control unselected until first use.

### 6.4 Speed unit — target `0xA5`, PARAM `0xE0`

Payload: 1 byte. `0` = km/h, `1` = mph.

```
Set mph:  55 AA 01 11 A5 02 E0 01 65 FE
Set kmh:  55 AA 01 11 A5 02 E0 00 66 FE
```

### 6.5 Time sync — target `0x10`, PARAM `0x3E`

Payload: 4 bytes, uint32 LE Unix epoch seconds (UTC-based).

```
Set t = 1700000000 (0x6553F540):
  55 AA 04 11 10 02 3E 40 F5 53 65 AD FD
```

---

## 7. Read Commands & Heartbeat

READ frames use SUB `0x01`; the payload is a **single byte equal to the number of bytes you expect back**:

```
READ target SUB=0x01 PARAM=<register> PAYLOAD=[expected_size]
```

Examples:

```
Read assist level (2 bytes):  55 AA 01 11 A5 01 A4 01 A2 FE
```

### 7.1 Heartbeat / keep-alive

To keep the link alive during idle periods, poll the assist-level register:

```
Periodic (interval chosen by host, e.g. 10–30 s):
  → 55 AA 01 11 A5 01 A4 01 A2 FE
  ← ACK with 1-byte payload = current assist level
```

Treat repeated heartbeat timeouts as a dead link and trigger your reconnect logic (§10).

Field note (EKDNav): **pause keep-alive polling while any init-style exchange is in flight** (handshake, §5 sequence, or an awaited control-write ACK). A periodic assist poll interleaved with a pending request/response pair shares the same `(cmd, sub)` matcher surface and muddies timeout attribution; the poll can also land between a write and its response on the serialized queue. Start the poll loop only after init completes.

Policy note (EKDNav divergence): the reference implementation only polls while navigating with the host screen hidden (10 s interval) and stops otherwise; EKDNav polls whenever connected (15 s) and additionally treats **3 consecutive failed writes** as a dead link even without a GATT disconnect callback. Either policy satisfies §7.1 — the essential parts are: poll the assist register, pause during init, and react to repeated failures.

---

## 8. Navigation Data Protocol

### 8.1 Nav data frame — target `0xF1`, SUB `0x03`, PARAM `0x00`

Pushed periodically while navigating. Payload is exactly **18 bytes**:

```
Offset  Size  Field          Encoding
------  ----  -------------  -----------------------------------------
+0      1     SEQ            Rolling sequence counter, wraps 0x00–0xFF
+1      1     SUBCMD         Always 0x02 ("navigation data")
+2      3     CUR_DIST       Distance to current maneuver, uint24 LE, meters
+5      1     CUR_MAN        Maneuver code (table below)
+6      3     NEXT_DIST      Distance to following maneuver, uint24 LE, m
+9      1     NEXT_MAN
+10     3     NNEXT_DIST     Distance to maneuver after that, uint24 LE, m
+13     1     NNEXT_MAN
+14     4     TOTAL_DIST     Remaining route distance, uint32 LE, meters
```

Full frame (27 bytes):

```
55 AA 12 11 F1 03 00 | SEQ 02 | CD0 CD1 CD2 CM | ND0 ND1 ND2 NM | XD0 XD1 XD2 XM | TD0 TD1 TD2 TD3 | CS1 CS2
```

**Stock-app confirmation (decompiled BIKEGO APK, C4471m.java:m16946g):** this exact byte layout and parameter order — `[seq, 0x02, curDist×3B, curMan, nextDist×3B, nextMan, nnextDist×3B, nnextMan, totalDist×4B]` — is what the reference app writes. The builder is invoked as `m16946g(curMan, distToCurStep, nextMan, curStepDist, nextNextMan, nextStepDist, totalDist)` and wraps each frame with the standard `[0x55, 0xAA, LEN, 0x11, 0xF1, 0x03, 0x00]` header plus dual checksum. BTSNOOP captures confirm the same layout on air during live rides.

### 8.2 Maneuver codes

| Code | Maneuver |
|---|---|
| `0x01` | Continue straight |
| `0x02` | Turn left |
| `0x03` | Turn right |
| `0x04` | Slight left |
| `0x05` | Slight right |
| `0x06` | Sharp left |
| `0x07` | Sharp right |
| `0x08` | U-turn |
| `0x09` | *unused/unknown* |
| `0x0A` | Arrive at destination |

**Derivation (stock app, C4599a.java:m17560a):** the reference app does not read these codes from the display — it computes them from the routing provider's turn modifier string via a lookup. Integrators must map their router's turn descriptions to the codes above:

| Modifier string | Code |
|---|---|
| `straight` | `0x01` |
| `left` | `0x02` |
| `right` | `0x03` |
| `slight left` | `0x04` |
| `slight right` | `0x05` |
| `sharp left` | `0x06` |
| `sharp right` | `0x07` |
| `uturn` | `0x08` |
| `COMPLETE` / arrive | `0x0A` |
| null / unrecognized | `0x00` |

Routers that emit human-readable instructions (e.g. OSRM/ORS "Turn right onto Main St") rather than modifier tokens must parse the direction keyword out of the instruction string — the display only renders the code, not the text.

When fewer than three maneuvers remain, repeat the last available maneuver/distance or pad with `distance=0, maneuver=STRAIGHT/ARRIVE` as appropriate. At arrival, the reference implementation sends `encodeNav(0, ARRIVE, 0, ARRIVE, 0, ARRIVE, 0)` — three copies spaced 500 ms apart — then stops the session 10 s later.

### 8.3 Push cadence (recommended, mirrors reference implementation)

| Condition | Interval |
|---|---|
| Screen on, actively riding | every **2000 ms** |
| Host screen off (background/wake-lock mode) | every **5000 ms** |

Each push should reflect freshly snapped position data (see below), recomputed even if GPS hasn't updated.

### 8.4 Host-side pipeline expectations

The display renders whatever you push; quality depends entirely on the host:

- Snap raw GPS fixes onto the route polyline (reference: project-to-segment, snap acceptance threshold **30 m**).
- Compute distances to the next three maneuvers from the snapped arc-length position.
- Off-route detection: if snap fails, count consecutive failures; after **3 consecutive misses (>50 m off route)** recalculate the route (cooldown: **30 s** between recalculations).
- Arrival: when remaining distance < **30 m**, switch to ARRIVE pushes (§8.2).

### 8.5 Nav stop — target `0xF1`, SUB `0x02`, PARAM `0x02`

Ends the navigation session on the display:

```
55 AA 01 11 F1 02 02 00 F8 FE
```

### 8.6 Session restore after reconnect

If the host app restarts mid-ride (or the BLE link drops and re-establishes), immediately re-push the last known nav state after reconnecting — the display resumes showing instructions without needing a fresh "start" command. There is no explicit nav-start frame; **the first valid `0xF1/0x03` push effectively starts navigation rendering**.

---

## 9. Display → Phone Telemetry

Unsolicited notifications with SUB `0x06` carry live ride data. Dispatch on PARAM.

### 9.1 PARAM `0x01` — speed & assist

Payload ≥ 5 bytes:

```
Offset  Size  Field
------  ----  -----
+0..1         (opaque flags/status — not decoded)
+2      2     SPEED   uint16 LE, value / 100  → km/h
+4      1     ASSIST  current assist level (0–5)
```

### 9.2 PARAM `0x09` — odometer & battery

Payload ≥ 7 bytes:

```
Offset  Size  Field
------  ----  -----
+0      4     DISTANCE uint32 LE, value / 1000 → km (total trip/odometer)
+4..5         (opaque)
+6      1     BATTERY percent (0–100) ⚠︎ *(rev 1.2: a live EKDNav capture read 170 here with a battery that cannot exceed 100 — the +6 offset and/or scale is unreliable; treat as unvalidated until a BTSNOOP-correlated capture exists)*
```

Both frames arrive periodically while riding. Parse defensively: check SYNC, verify checksums, require minimum payload lengths, and ignore unknown PARAM values — firmware updates may add more.

Implementation status: a second independent implementation (EKDNav, Dart) now parses both PARAM layouts through the §2.3 arbitration parser (layout-agnostic), with battery/odometer surfaced in its UI. Hardware log validation of real SUB `0x06` captures on that stack is still pending — treat the inner flag bytes as opaque exactly as documented here.

---

## 10. Connection Lifecycle & Error Handling

### 10.1 State machine

```
DISCONNECTED ──connect()──▶ CONNECTING ──GATT+chars+notify ok──▶ CONNECTED
                                   │                                 │
                                   └────failure──────────────────────┤
                                                                     │ gattserverdisconnected
CONNECTED ──manual disconnect()──▶ DISCONNECTED (no auto-retry) ◀────┘
                                     └──unexpected──▶ RECONNECTING ──backoff──▶ CONNECTED
```

### 10.2 Reconnection strategy (reference behavior)

- Remember the granted device id/name (Web Bluetooth `getDevices()` on subsequent launches enables silent reconnect without the OS picker; first-ever pairing needs a user-gesture picker selection).
- On unexpected disconnect: exponential backoff `1 s, 2 s, 4 s, 8 s, 16 s` (cap 30 s), abandon after **5 attempts**. *(EKDNav divergence: retries indefinitely with the same backoff — a bike computer in a garage should recover when the rider returns; abandon-and-prompt suits browser sessions only.)*
- After each successful reconnect: resubscribe notifications, wait ~500 ms, replay last nav state if fresh (§8.6).

### 10.3 Request/response reliability rules

- Every init-style exchange: timeout **2000 ms**, **1 retry** (2 attempts total), then skip-or-abort depending on whether the step is essential.
- Writes during a non-CONNECTED state should be dropped (or queued briefly), not errored fatally — the radio can blip while riding.
- A failed *write* (GATT error) should be treated as a strong disconnect signal.

---

## 11. Timing Constants Summary

| Constant | Value | Context |
|---|---|---|
| Post-connect settle delay | 500 ms | Delay before first write after GATT connect |
| Init response timeout | 2000 ms | Per-step wait for matching RX |
| Init retry count | 1 (2 attempts) | Per init step |
| Nav push interval (screen on) | 2000 ms | `0xF1/0x03` cadence |
| Nav push interval (screen off) | 5000 ms | Background cadence |
| Snap acceptance threshold | 30 m | GPS→route projection |
| Off-route threshold | 50 m | Beyond this a fix counts as off-route |
| Off-route consecutive misses | 3 | Before reroute triggers |
| Reroute cooldown | 30 000 ms | Min gap between recalculations |
| Arrival threshold | 30 m | Remaining distance to trigger ARRIVE |
| ARRIVE burst | 3 frames @ 500 ms apart | Then auto-stop 10 s later |
| Reconnect backoff | 1→2→4→8→16 s (cap 30 s), max 5 tries | Unexpected disconnects |

---

## 12. Worked Examples (Full Hex Frames)

All frames below are complete and checksum-valid; reuse them as unit-test vectors.

```
# Auth challenge read (target 0x10, read 4 bytes @ 0x00)
55 AA 01 11 10 01 00 04 D8 FF

# Handshake (target 0x10, sub 0x20) — <CT> = 16-byte AES-ECB(challenge || zeros)
55 AA 10 11 10 20 00 <CT×16> CS1 CS2

# Time sync to 2023-11-14T22:13:20Z (t=1700000000 = 0x6553F540, LE)
55 AA 04 11 10 02 3E 40 F5 53 65 AD FD

# Undocumented init writes (copy verbatim from stock app)
55 AA 04 11 10 02 42 A0 8C 00 00 6A FE
55 AA 04 11 10 02 46 AA 6A 24 6A F0 FD

# Set assist level 3
55 AA 02 11 A5 02 A4 03 00 9E FE

# Light on / off
55 AA 02 11 A5 02 A6 00 00 9F FE
55 AA 02 11 A5 02 A6 01 00 9E FE

# Brightness 3
55 AA 01 11 A5 02 A7 03 9C FE

# Speed unit mph / km/h
55 AA 01 11 A5 02 E0 01 65 FE
55 AA 01 11 A5 02 E0 00 66 FE

# Heartbeat: read assist level
55 AA 01 11 A5 01 A4 01 A2 FE

# Nav data, SEQ=00, cur:150m straight, next:400m right, nnext:1200m left, 15234m total
55 AA 12 11 F1 03 00 00 02 96 00 00 01 90 01 00 03 B0 04 00 02 62 3B 00 00 68 FC

# Arrival burst frame (SEQ=n, all maneuvers = 0x0A, zero distances)
55 AA 12 11 F1 03 00 <SEQ> 02 00 00 00 0A 00 00 00 0A 00 00 00 0A 00 00 00 00 CS1 CS2

# Nav stop
55 AA 01 11 F1 02 02 00 F8 FE
```

---

## 13. Reference Implementation Snippets

Language-neutral building blocks (JavaScript-flavored pseudocode):

```javascript
const KEY = new TextEncoder().encode('2CTDU40qNyCgTjb1'); // 16 bytes

function frame(target, sub, param, payload = []) {
  const head = [0x55, 0xAA, payload.length, 0x11, target, sub, param];
  const body = [...head, ...payload];
  let sum = 0;
  for (const b of body) sum += b;
  return new Uint8Array([...body,
    (0xFE - (sum & 0xFF)) & 0xFF,
    (0x100 - ((sum >> 8) & 0xFF)) & 0xFF]);
}

// --- Minimal integration flow ---
async function integrate(bluetoothDevice) {
  const server  = await bluetoothDevice.gatt.connect();
  const svc     = await server.getPrimaryService('6e400001-b5a3-f393-e0a9-e50e24dcca9e');
  const txChar  = await svc.getCharacteristic('6e400002-...'); // WRITE here (roles reversed!)
  const rxChar  = await svc.getCharacteristic('6e400003-...');
  await rxChar.startNotifications();
  rxChar.addEventListener('characteristicvaluechanged', e => handleRx(new Uint8Array(e.target.value.buffer)));

  await sleep(500);                                  // display settle time

  // 1) fetch challenge
  const chal = (await rpc(frame(0x10, 0x01, 0x00, [0x04]))).slice(0, 4);

  // 2) build + encrypt handshake block (AES-128-ECB, zero-padded)
  const pt = new Uint8Array(16); pt.set(chal);
  const ct = aesEcbEncryptBlock(KEY, pt);

  // 3) authenticate
  const resp = await rpc(frame(0x10, 0x20, 0x00, [...ct]));
  if (resp?.[0] !== 0) throw new Error('Handshake rejected');

  // 4) sync clock — minimal viable init
  const now = Math.floor(Date.now() / 1000);
  await write(frame(0x10, 0x02, 0x3E,
    [now & 255, (now >> 8) & 255, (now >> 16) & 255, (now >>> 24) & 255]));
}
```

`rpc()` semantics: write frame, then await a notification matching §2.3 rules with a 2 s timeout and one retry.

---

## 14. Integrator Checklist & Gotchas

- ☐ Use `6e400002` for writes and `6e400003` for notify (**reversed vs. standard NUS**).
- ☐ Subscribe to notifications **before** the first write; wait **≥500 ms** after connect.
- ☐ Validate both checksum bytes on every RX frame; drop invalid frames silently.
- ☐ Serialize writes; never overlap two outstanding WriteRequests.
- ☐ Match responses on SUB `[5]` / PARAM `[6]`; do not depend on RX byte `[4]`.
- ☐ Complete the §4 handshake before expecting any control or nav register to respond.
- ☐ All multi-byte integers are **little-endian**; nav distances are **uint24** (3 bytes), totals **uint32**.
- ☐ Increment and wrap the nav SEQ byte; keep pushing at a steady cadence — the display expects a live stream, not event-only updates.
- ☐ Ensure negotiated ATT MTU ≥ 30 for 27-byte nav frames.
- ☐ Implement the reconnect/backoff policy and nav-state replay so a mid-ride BLE blip doesn't blank the display.
- ☐ Treat unknown SUB/PARAM values as ignorable noise (forward compatibility).
- ☐ Pause periodic keep-alive polls while an init-style exchange is in flight (§7.1 field note).
- ☐ Track control state optimistically — the display ACKs but never echoes register values back (§6).
- ☐ Do not reuse the hardcoded AES key for anything user-facing — ECB with a fixed key is confidentiality theater.

---

## 15. Field Confidence Matrix

| Item | Confidence | Basis |
|---|---|---|
| Envelope `55 AA LEN 11 TGT SUB PARAM …` (phone→display) | High | BTSNOOP captures |
| Dual-checksum formula | High | BTSNOOP captures, verified against live traffic |
| NUS role reversal | High | Live GATT discovery + BTSNOOP |
| AES key + challenge/response flow | High | App decompilation + live capture |
| Init step list & payloads | High (order/parity) | Stock app trace; steps 5–6 purpose unknown |
| Control register map (`0xA4/0xA6/0xA7/0xE0`) | Medium-high | Live testing; light actuator payloads **inverted on hardware** (rev 1.2); light-status read at `0xE0` conflicts with unit write — flagged §5 |
| Nav payload layout & maneuver codes | High | BTSNOOP + live rides; **layout confirmed byte-for-byte against decompiled BIKEGO APK (C4471m.java) and maneuver-code derivation against C4599a.java (rev 1.3)** |
| Telemetry PARAM `0x01/0x09` layouts | Medium | Observed frames; inner flag bytes undecoded; second implementation (EKDNav) ported the same offsets, hardware log validation pending |
| Arrival burst + nav stop (`0xF1/0x03` ARRIVE ×3, `0xF1/0x02/02`) | High | BTSNOOP + live rides (PWA) ; EKDNav implements per §8.2/§8.5 |
| RX byte `[3]` vs `[4]` command position | Low | Parsers disagree; see §2.3 — use the per-frame arbitration recipe there rather than assuming |
| ACK SUB `0x05` meaning | Low | Inferred from matcher tolerance |

Contributions correcting or extending any *(inferred)* item are welcome — capture logs, firmware dumps, and reproducible test vectors especially.
