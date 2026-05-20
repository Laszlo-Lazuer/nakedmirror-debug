# NakedMirror Hardware Diagnostic Runbook

## Pre-flight

- Physical iPhone (BLE + local networking don't work in Simulator)
- Mirror powered on and boot-complete (LEDs stable, not flashing)
- iPhone and mirror on the **same Wi-Fi network** (required for step 16)
- **Scale powered on, paired with the mirror, and within BLE range** (required for any scan flow — the scale is the rotating turntable that spins the user during a scan; without it, no body data can be captured)
- iOS Bluetooth permission: Settings → NakedMirrorDebug → Bluetooth = Allow
- iOS Local Network permission: grant when the system prompt appears (step 12)
- No other app already connected to the mirror over BLE
- Xcode build target = physical device; scheme = NakedMirrorDebug

### Physical setup (from `Ref/TechRef.md`)

When you're trying to get to a successful step 16, the room layout matters:

- **Scale placement**: the mirror projects a Class 1 laser of the Naked Labs logo onto the floor. Center the scale on the projected logo — this is the designed minimum-distance anchor.
- **Side-wall clearance**: keep ≥1.5m clearance from side walls. Closer than that, IR reflections off the walls produce `LIGHTING_CONDITIONS (10)` scanErrors that look like sensor faults.
- **Floor levelness**: the scale internally checks tilt; >3° triggers `SCALE_NOT_LEVEL (3)` / `SCALE_ALIGNMENT (11)`. A rug or warped floor reproduces this.
- **Mirror base**: the chassis has a 20lb iron-weighted base for vibration damping. If the mirror is on a compliant surface (rug, floating shelf), expect motion-blur / `USER_MOVEMENT (14)` errors that aren't actually the user's fault.
- **User mounting**: step on the scale only when LED is solid white; feet on the "Heel/Toe" markers (load-cell balance — mismatch can read as `OVERLOADED_WEIGHT_CELLS (12)`).
- **Pose**: A-frame — arms ~20° from torso, fingers straight, chin up. Anything else maps to `IMPROPER_POSE (13)`.
- **Clothing**: skin-tight or minimal. Loose clothing produces point-cloud noise.
- **Stillness**: a full rotation is exactly 15 seconds — stay still for the whole window.

### LED status ring (out-of-band signal)

Useful when BLE is uninformative or you want a quick sanity check on what the mirror thinks it's doing.

| LED state | Meaning | What you should see |
|-----------|---------|---------------------|
| Pulsing blue | BLE discovery / pairing | During steps 2–3 |
| Solid white | System ready, user detected on scale | After step 11, when you step on |
| Rotating white | Scan in progress | During step 16's `scanState = SCANNING` window |
| Pulsing green | Data transmission to cloud | Mirror POSTing to `LocalScanServer` — step 16 success path |
| Solid red | Critical fault / boot self-test failure | Mirror didn't boot cleanly. Power-cycle and re-attempt step 1. |
| Flashing/blinking red | Comm link failure (BLE or WiFi timeout) | Often appears after a destructive `cancelScan` from `.error`, or when WiFi drops mid-scan. |
| Slow red pulse | Environmental obstruction (steam, direct sun, IR noise) | Maps to `LIGHTING_CONDITIONS (10)`. Cover windows or move location. |
| Spinning red ring | Calibration / leveling error (tilt >3° or user motion) | Maps to `SCALE_NOT_LEVEL` / `SCALE_ALIGNMENT` / `USER_MOVEMENT`. Re-level surface or re-pose. |

---

## Steps

### Step 1 — Bluetooth powered on
**Verifies:** CoreBluetooth stack is authorized and hardware is on.

**Pass:** detail shows `state = .poweredOn`.

**Failures:**
- `.poweredOff` → iPhone Bluetooth is off. Toggle it on.
- `.unauthorized` → Bluetooth permission denied. Grant it in Settings.
- `.unsupported` → running in Simulator. Use a real device.

---

### Step 2 — Scan finds the mirror
**Verifies:** The mirror is advertising the expected service UUID `8C43EF91-BD35-4F72-A812-14F8E35395A8` (the scale GATT service — confirmed from the official Android app via APK decompilation).

**Two passes:** First, a 10 s scan filtered by `8C43EF91…`. If that finds nothing, a second 10 s **unfiltered** scan runs automatically and logs every nearby BLE peripheral (name, identifier, RSSI, advertised service UUIDs, manufacturer data). This disambiguates "mirror not in range" from "mirror in range but advertising a different UUID."

**Pass:** Filtered pass found at least one peripheral; first result auto-selected.

**Failures:**
- Filtered = 0, unfiltered = 0 → No BLE devices in range, or iPhone radio is wedged. Power-cycle Bluetooth, walk closer to known BLE devices to sanity-check.
- Filtered = 0, unfiltered > 0 → Mirror either isn't broadcasting or doesn't put service UUIDs in adv. Look through the unfiltered list for:
  - A name that looks like the mirror (`Naked`, `Mirror`, MAC-style hex, etc.)
  - Manufacturer data starting with a known Naked Labs prefix
  - If you find a likely candidate, the next iteration of this app will need to either filter by name or scan unfiltered + identify by post-connect service discovery.
- Multiple mirrors found in filtered pass → The app auto-selects index 0. If that's wrong, tap "Run" on step 2 again after physically moving away from the wrong mirror.

**General checks before assuming the protocol is wrong:**
- Power-cycle the mirror (hold power 5 s)
- Check if the original Android app on another device is holding a persistent connection
- Walk closer — BLE range is ~10 m line-of-sight
- Cross-check with **nRF Connect** or **LightBlue** — those scan unfiltered and show ground truth independent of this app

---

### Step 3 — Connect
**Verifies:** The central can actually open a GATT connection (not just see the advertisement).

**Pass:** `didConnect` fires within 10 s.

**Failures:**
- Timeout → Mirror may have gone to sleep or another app grabbed the connection. Power-cycle mirror, kill other apps.
- `didFailToConnect` logged → Rare; usually means the peripheral was deallocated. Tap Reset and restart from step 1.

---

### Step 4 — Discover services
**Verifies:** All three GATT services are present:
- `8C43EF91-…` — `scaleService` (also the advertised UUID)
- `D916D540-…` — `mirrorService`
- `E089084D-…` — `configService`

**Pass:** All three found; full list logged with friendly labels.

**Failures:**
- One or more missing → Firmware variant mismatch. Log the full service list. The APK targets `NakedScannerV1`; older or newer firmware may use a different layout.
- Unexpected services in the log → Note their UUIDs.

---

### Step 5 — Discover characteristics
**Verifies:** The expected set of characteristics is present under those services, with the expected property flags.

**Pass:** All characteristics in `MirrorUUIDs.expectedCharacteristics` found; each logged with `[read/write/notify/…]` flags.

**Failures:**
- Missing characteristics → Firmware version mismatch. Check the unexpected-char warnings — the UUID may have changed. Compare with the APK analysis.
- `writeNoResp` vs `write` mismatch → The write helper in `DiagnosticEngine.writeChar` already checks the property flag, so this shouldn't cause step 13 to fail, but note it for production code.

> **Note:** `expectedCharacteristics` is a heuristic subset. The mirror may have been shipped in different hardware/firmware variants. A missing characteristic here does not definitely mean the production app is broken — it means an assumption needs checking.

---

### Step 6 — Read friendlyName
**Verifies:** The UTF-8 device name characteristic is readable and non-empty.

**Pass:** A human-readable name logged (e.g. `"Naked Mirror"`).

**Failures:**
- Empty or binary data → Encoding assumption wrong. Log the raw hex and check if it's UTF-16 or length-prefixed.
- Read error → Characteristic may not have `.read` property on this unit. Check step 5 log.

---

### Step 7 — Read deviceBatteryLevel
**Verifies:** Battery level is a single byte 0–100.

**Pass:** Value in range; logged as `N%`.

**Failures:**
- Value > 100 → Protocol assumption wrong; may be encoded differently (e.g. millivolts, or a 16-bit LE integer). Log the raw hex from step 5 disclosure.

---

### Step 8 — Read deviceHash
**Verifies:** The device hash/ID characteristic returns non-empty data.

**Pass:** Non-empty; hex logged.

**Failures:**
- Empty → Characteristic present but not populated. May require the mirror to be in a specific state (e.g. fully booted, WiFi connected). Try again after step 9 confirms wifi is connected.

---

### Step 9 — Read wifiStatus
**Verifies:** WiFi status byte decodes to a known `WifiConnectionStatus` case.

**Pass:** One of `.disconnected`, `.connecting`, `.connected`, `.wrongPassword`, `.noInternet`.

**Failures:**
- Unknown byte → New enum case added in a later firmware. Log the raw value; add the case to `WifiConnectionStatus` if needed.
- `.disconnected` → Mirror isn't on WiFi yet. For step 15 (end-to-end), the mirror needs WiFi. Use the production app's WiFi setup flow or the mirror's own settings UI to connect it first.

---

### Step 10 — Subscribe to notifications
**Verifies:** `setNotifyValue(true)` succeeds for all notification characteristics (scanState, scanError, internalError, mirrorError, scaleConnectionState, deviceBatteryLevel, wifiStatus, wifiNetworks).

**Pass:** All 8 subscriptions accepted; live notifications start logging in the Global Log pane.

**Failures:**
- One or more fail → Characteristic may not have the `.notify` property in this firmware. Check step 5 logs for the property flags.

---

### Step 11 — Scale paired and connected
**Verifies:** The scale (rotating turntable) is paired with the mirror and currently online. Reads the `scaleConnectionState` characteristic (UUID `13417E1F-…`) and checks the byte equals `1` (`.connected`).

**Why it matters:** The scale is the rotation mechanism — it physically spins the user 360° while the three fixed RealSense cameras capture depth from one angle. Without a connected scale, the mirror cannot perform a scan.

**Byte values** (from APK):
- `0` = `.invalid` — uninitialised
- `1` = `.connected`
- `2` = `.disconnected`

**Pass:** Byte = `1`.

**Failures:**
- `.disconnected` (byte 2) → Scale is off, asleep, out of range, or never paired. Power-cycle the scale, step on it to wake, move closer. If brand-new/replacement, a pair-mirror-and-scale flow is required (not yet implemented — APK has it but we haven't decompiled the operation).
- `.invalid` (byte 0) → Mirror's scale subsystem isn't initialised. Power-cycle the mirror.
- Read error → `scaleConnectionState` not in chars map. Firmware variant mismatch (step 4).

---

### Step 12 — Local network listener
**Verifies:** `NWListener` can bind a TCP port (7777, or 7778/7779 if busy) and reaches `.ready`.

**Pass:** Port number and device IP (`en0` IPv4) shown. Grants the iOS local-network permission prompt if not already granted.

**Failures:**
- All three ports fail → Another process is holding them, or local network entitlement missing. Check Info.plist for `NSLocalNetworkUsageDescription` and `NSBonjourServices`.
- IP = `unknown` → iPhone not connected to WiFi (en0 is the WiFi interface). The listener still works for loopback in step 13, but step 16 won't work.

---

### Step 13 — Self-test the listener
**Verifies:** `GET /health` over loopback returns `{"status":"ok"}`.

**Pass:** HTTP 200 with correct body.

**Failures:**
- Connection refused → Listener not actually ready despite step 12 passing; wait a second and retry.
- Non-200 → Bug in `processHTTP`. Check the global log for the raw request.

---

### Step 14 — WiFi connected
**Verifies:** Reads `wifiConnectionStatus` (`BDC94304-…`) and passes if the byte is `1` (`.connected`). Pure read — does not mutate mirror state.

**Why it matters:** The mirror requires `wifiConnectionStatus = .connected` before any scan-related action will succeed. Even `alignScale` (step 16's first action) responds with `scanError = .noScannerWifi` (byte 17 / `0x11`) if WiFi isn't configured. The official Naked Android app's OOBE handles this implicitly; without OOBE we have to do it ourselves.

**To configure WiFi:** Tap the **WiFi (📶)** icon in the toolbar. The sheet:
1. Reads the network list from the mirror via the same `discoverWifiNetworks()` path step 15 uses
2. Lets you pick an SSID (with signal strength)
3. Prompts for the password
4. Writes `"<SSID>/<security>/<password>"` to `wifiSetSSID` per APK `NakedV1ConnectToNetworkOperation`
5. Polls `wifiConnectionStatus` for up to 30s and reports the result

Credentials are sent directly to the mirror over BLE and are not stored anywhere on the iPhone. Close the sheet and re-run Step 14 (or **Run All**) to verify.

**Pass:** `wifiConnectionStatus` byte = `1` (`.connected`).

**Failures:**
- `.notConnected` (byte 4) → No WiFi configured. Use the toolbar WiFi button.
- `.configuredBadAuth` (byte 3) → Configured but wrong password. Use the WiFi button to retry with the correct password.
- `.connecting` (byte 6) → Setup in progress. Wait a few seconds and re-run.
- `.notConfigured` (byte 5) → Same as `.notConnected` for our purposes — use the WiFi button.

**Note:** The WiFi (📶) toolbar button is disabled when no peripheral is connected. Connect first (Steps 1–2), then the button becomes available.

---

### Step 15 — Request wifi networks
**Verifies:** The full wifi-list protocol round-trip — write the action byte, then read the count, then loop reading SSIDs.

**Protocol** (from APK `NakedV1GetWifiNetworksOperation`):
1. Write `0x31` (Command.getWifiNetworks) to `scannerAction` (`767D14AA-…`)
2. Read `wifiNumNetworks` (`6F074DC3-…`) — first byte is the network count
3. Loop `count` times: read `wifiNetworkSSIDEnum` (`B1D045F1-…`)

**Pass:** Action write succeeds, count read succeeds, ≥0 SSIDs logged. Count = 0 also passes (round-trip works; mirror just sees no networks).

**Failures:**
- Action write fails → `scannerAction` may not have write property; check step 5 logs.
- Count read fails → `wifiNumNetworks` missing or read-protected.
- SSID reads fail mid-loop → Logged as warnings; partial result still accepted.

---

### Step 16 — End-to-end scan dry-run
**External action required:** Stand clear of the mirror before tapping "Confirm Scan". The mirror will attempt a full 360° body scan.

**Verifies:** Full protocol path — write upload URL to `cloudToken` → write `0x32` (Command.initDeviceForScan) to `scannerAction` → mirror walks through the scanState machine and POSTs scan data to the local HTTP listener.

**`scanState` byte values** (from APK):
`0` invalid, `1` alignScale, `2` warmingUp, `3` waitingForWeight, `4` countDown, `5` preCheck, `6` scanning, `7` postCheck, `8` complete, `9` error, `10` waitStepOff. **There is no `.uploading` or `.processing` state** — the mirror just hits `complete` and POSTs.

**Pass:** Mirror reaches `scanState = .complete` (byte 8), OR an HTTP POST arrives at `/upload/…` within 90 s.

**Failures:**
- `scanState → .error` (byte 9) → Mirror-side scan error. Check the `scanError` and `mirrorInternalState` notification bytes in the global log. Mirror may be misaligned, cameras may need warm-up, **the scale may not be actually rotating** (verify step 11 passed and the turntable is unblocked).
- No state change, no POST, 90 s timeout → The action write may not have reached the mirror, or the mirror isn't on wifi (can't POST). Verify step 9 showed wifiConnectionStatus `.connected`.
- State walks through but no POST → Either the upload URL was malformed, or the mirror can't reach `deviceIP` (en0) over wifi. Test reachability from a laptop on the same network.
- POST arrives at unexpected path → The scan ID is mirror-generated; check global log for the raw path.

---

## After a successful full run

All 16 steps green means:
1. BLE discovery, connection, service/characteristic layout all match the APK analysis.
2. Reads return plausible data.
3. Notifications flow correctly.
4. **The scale is paired and connected** — the mirror has a turntable to spin the user.
5. The local HTTP server is reachable by the mirror.
6. The full scan trigger path works.

You can now trust the production `NakedMirror` app's `MirrorBLEManager` + `LocalScanServer` assumptions. The next step is inspecting what the mirror actually POSTs (step 16 global log, raw body hex) to determine whether `ScanProcessor` needs to handle a raw depth dump or a pre-processed ZIP.

---

## After failures

Capture these artifacts before moving on:
1. Tap the disclosure arrow on the failed step to see its per-step log.
2. Expand the Global Log pane and screenshot or copy the full output.
3. Note the RSSI from step 2 (weak signal causes intermittent connect failures).
4. Note the firmware version if visible in `deviceHash` or `friendlyName`.

If step 4 or 5 fails (wrong services/characteristics), the UUID map in `MirrorUUIDs.swift` needs updating. Run `nRF Connect` or `LightBlue` to dump the raw GATT table and compare.
