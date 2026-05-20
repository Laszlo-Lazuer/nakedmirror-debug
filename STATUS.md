# Status

Snapshot as of **2026-05-17 04:10 UTC, post-first-scan-FSM-execution**. App at **v0.5.0**.

**The tactical plan for the next session is at `NEXT_SESSION.md` at the repo root.** Read that first.

## 2026-05-17 04:08 UTC — the scan FSM actually ran

First end-to-end scan attempt with the corrected `mirror_error = NO_ERROR` understanding. Steps 1-14 all PASSED — first time in project history. Step 15 fired the actual scan finite-state machine: `alignScale → ALIGN_SCALE → initDeviceForScan → WARMING_UP → WAITING_FOR_WEIGHT`. The mirror physically did things — ROL ring changed pattern, laser fired, scale weight detection enabled.

After ~32 seconds in WAITING_FOR_WEIGHT, the coordinator logged `ERROR: Unable to create scan with error 1` + `We lost cloud connectivity and are in the middle of a scan!`, transitioned scanState to ERROR, set scanError to `NO_CLOUD_CONNECTIVITY (0x12 = 18)`. Internet was blocked at Firewalla so this is exactly the failure shape we'd expect.

**Single critical empirical finding:** the coordinator makes a cloud HTTP call **between receiving the BLE scan token and proceeding past WAITING_FOR_WEIGHT**. The call targets an endpoint at `api.nakedfit.net` (probably `POST /scan` or similar; netstat-poll capture will tell us the exact destination). This is the "create scan" call that returns the actual S3 upload URL. The BLE `scanToken` characteristic carries the user-auth token that authorizes this call — it is NOT a redirect / upload destination. The mirror's upload destination is *always* whatever the cloud's create-scan response gives it.

Architectural confirmation:

```
iPhone ──BLE──► Mirror
                  │
   Stage 1:       │ POST api.nakedfit.net/<create-scan> (BLE token as auth)
                  ▼
                ← { scan_id, upload_url (S3 presigned, probably) }
                  │
   Stage 2:       │ PUT capture files to upload_url
                  ▼
              api.nakedfit.net + s3.amazonaws.com
```

Both sides of the protocol exchange are captured at `scan-attempts/2026-05-17-0408/` (gitignored locally; duplicated to external backup drive). Files: iPhone-side log, coordinator journal + myeasylog tail, btmon BLE packet capture in btsnoop format (Wireshark-loadable), filesystem watcher polling /data/scans + hardware_status.json, netstat poll of outbound socket attempts.

The full narrative is in `blog/16-forty-seconds-of-the-scan-fsm.md`.

### Tactical plan for next session

See `NEXT_SESSION.md` at repo root. Summary: stand up a stub HTTPS server on the M2 Max that responds to the "create scan" POST with any JSON-shaped body, redirect `api.nakedfit.net` to it via `/etc/hosts` on the mirror, run the scan again. Each iteration produces a more specific next failure until we know the response shape the coordinator expects.

## 2026-05-16 evening — root shell achieved + five corrected hypotheses

**Authoritative system reference is now `Ref/MIRROR_INTERNALS.md`.** Read that before this section.

`root` + empty password on the local tty1 console gives a root shell. SSH refuses empty passwords (`PermitEmptyPasswords no` default) but console PAM is configured separately and accepts what SSH rejects. Sixty-two cumulative brute-force attempts had failed against the SSH port for exactly this reason. With the case open (originally for the SSD-pull plan, which is now superseded), the motherboard's internal DisplayPort and bottom-of-case USB-C port were the access path: external monitor + USB keyboard, console login, then plant a pubkey at `/home/root/.ssh/authorized_keys` (NOT `/root/.ssh/` — root's home is `/home/root` symlinked to `/data/root`) for persistent SSH. Runbook in `blog/14-how-to-get-root-on-a-naked-mirror.md`.

The recon that followed corrected five operating beliefs:

1. **`.noInternet` is a boot transition, not a sticky state.** `mirror_error` transitions NO_WIFI → NO_INTERNET → NO_ERROR within ~3 seconds of boot, and stays at NO_ERROR even when cloud API calls keep failing. Our previous iPhone debug app runs were reading the state during the transition window. **The scan precondition gate is open in steady state.** This unblocks the scan flow without needing to defeat any internet check. Tomorrow's dry-run should walk past `alignScale` for the first time.
2. **OS is Yocto, not Android.** Yocto 2.5 "sumo", kernel 4.14.48 (April 2019), BusyBox 1.27.2 userspace, systemd init. Some earlier internal docs referred to "Android on Celeron" — that was always wrong.
3. **The coordinator is C++ (not Go).** Statically linked against AWS C++ SDK (`libaws-cpp-sdk-s3.so`, `libaws-cpp-sdk-core.so`) and Mozilla NSS (`libnss3.so`). 722 KB binary. Mangled symbols like `_Z16set_mirror_error12mirror_error` visible via `strings`. Binary patching is therefore much harder than we'd assumed; strict preference for `/etc/hosts` overrides and CA injection rather than binary mods.
4. **Upload uses BOTH `api.nakedfit.net` AND S3 directly.** Coordinator strings include hardcoded `https://api.nakedfit.net` AND it links the AWS S3 SDK. Half-intercept (just DNS-spoofing nakedfit.net) is therefore insufficient; we also need to handle S3 traffic — either via iptables redirect or by responding with presigned URLs that point at our LAN endpoint.
5. **The rootfs is encrypted.** The three working partitions are full-disk-encrypted; a key is available at runtime from `/proc/cmdline` from a root shell. Detailed analysis kept in private project notes — out of scope for this debug-app repo, which only needs to talk to a mirror that's already booted normally.

The full narrative is in `blog/14-how-to-get-root-on-a-naked-mirror.md` (the runbook) and `blog/15-five-hypotheses-and-a-key-on-the-cmdline.md` (the corrections + key discovery).

### What's queued for tomorrow

- **Dry-run scan with the corrected understanding.** With mirror_error settled to NO_ERROR, v0.5.0's `alignScale` should pass the precondition gate. Run the iPhone debug app's full sequence while monitoring the mirror side via `journalctl -u naked-coordinator -f`, `btmon`, and a kludged IP-traffic capture (BusyBox has no tcpdump). Capture the upload-attempt payload bytes — answers the long-open Scenario A/B/C question about what the mirror actually POSTs at scan complete.
- **Plan LAN-side processing pipeline scope.** M2 Max (always-on, mock-cloud + storage) + RTX 4090 (on-demand, heavy reconstruction) is the hardware shape. Effort estimate 4-12 weeks bounded by the upload-payload format, which the dry-run resolves.
- **Disable ngrok permanently.** Already inactive most of the time (gated on `enableServiceRemoteDebug=false` in `/data/hardware_status.json`), but it runs for ~60s every boot before the service manager stops it. `systemctl mask ngrok` ends the noise.

## 2026-05-16 late-day update — pivot to physical access

After v0.5.0's DeviceState gate landed, the next hardware run produced specific actionable evidence: **`mirrorExternalState = .error`, `mirrorError = .noInternet`**. The mirror is failing its own internet-reachability check and refusing all scan actions until it clears.

Investigation via Firewalla showed the mirror's **boot-time outbound profile**: `tunnel.us.ngrok.com` (with retry pattern suggesting failed registration), `s3.amazonaws.com`, `dns.google.com` (DoH — bypasses LAN DNS spoofing), `api.logdna.com`. **Notably absent: `api.nakedfit.net`.** The mirror never reaches for it on its own — that domain is only used by the Android *app* during scan initiation. The `.noInternet` flag appears most likely gated on the failed ngrok tunnel registration.

LAN-side intercept (Phase B.0 / DNS spoofing) is **insufficient on its own** because (a) the mirror uses DoH so LAN DNS overrides don't apply, and (b) emulating ngrok's proprietary protocol with cert pinning is a multi-week project. We need root access to disable the ngrok dependency and edit `/etc/hosts` from inside the mirror.

**SSH on the mirror is open** (port 22, OpenSSH 7.6, both `publickey,password` allowed) but 33 default-credential attempts all failed. Naked Labs did basic security hygiene. The APK doesn't ship credentials.

**OS correction**: the mirror runs **Poky Yocto Linux**, not Android as previously assumed (matched by the OpenSSH 7.6 + dnsmasq 2.78 fingerprint = Yocto Pyro/Rocko era, ~2017). Hardware is **H110-SF100** mini-PC motherboard (Intel H110 chipset, LGA 1151, ~Skylake/Kaby Lake Celeron, DDR4 SO-DIMM, M.2 SSD). The mirror has **no consumer-accessible display** — only the LED ring — so boot-interrupt + GRUB-edit path is blocked.

**Pivot to physical access.** Action plan kept in private project notes. The short version: open the case, get a console via the motherboard's internal display + USB ports, root login at tty1. Once shell access exists you can disable any cloud dependency and edit `/etc/hosts` from inside.

## 2026-05-16 evening update — scan-workflow APK audit

The deeper-than-step-15 audit happened. **Source of truth for the scan flow is now `Ref/SCAN_WORKFLOW.md`** — read it before proposing fixes to the dry-run code.

Two assumptions we'd been operating on are wrong:

1. **`cloudToken` (884811AA) is a per-scan auth TOKEN, not an upload URL.** The mirror's upload endpoint is hardcoded to `https://api.nakedfit.net/` in firmware. The "write our local server URL to this char" approach can't work — the mirror posts wherever its firmware says. This invalidates Scenario A and Scenario B as previously framed and introduces **Scenario C** (the cloud is hardcoded; we must intercept on-network). See `Ref/SCAN_WORKFLOW.md` → "Architectural implications".
2. **`mirrorExternalState` (82B0745A → DeviceState enum) is the precondition gate.** The Android app reads it before any scan action and only proceeds if `IDLE (1)` or `INVALID (0)`. Anything else (BUSY/ERROR/NOT_CONFIGURED/…) dispatches a specific error fragment and never issues `alignScale`. Our step 15 ignores this char and writes `0x35` blindly, which is why we see `scanState → .error` immediately with no `scanError` notification — the mirror is rejecting the action at the device-state layer.

Also surfaced: cloudToken-write-Task isn't cancelled when the dry-run resumes on failure; `scanError = .noError (1)` is mislabeled as an error; we never subscribe to `subscribeToInternalErrors`. Concrete fix list in `Ref/SCAN_WORKFLOW.md` → "What our diagnostic does wrong".

## 2026-05-16 update (delta from 2026-05-03)

- **WiFi-sheet instrumentation landed (v0.2.0).** `discoverWifiNetworks` now emits per-byte log lines for the 0x31 write, the count read, every SSID read, and the parse. First post-instrumentation hardware run on 2026-05-16 stopped at step 8 before the WiFi sheet was opened — no new evidence yet, but the visibility is in place for the next run.
- **Logs now version-stamped (v0.2.0 onward).** Every export and every `/logs` snapshot starts with `App Version: X.Y.Z (build N)`. Convention: minor bump per instrumentation/behavior cycle. Documented in `CLAUDE.md`.
- **Streaming log pipeline (v0.3.0).** `GET /logs` on the existing iPhone NWListener returns the full current log buffer as text. Companion `tools/tail-debug-log.py` polls every 2s and mirrors to `NakedMirrorDebug/logs/current.txt` (gitignored). Replaces the AirDrop-each-test loop — a Claude session can read `current.txt` directly without user mediation.
- **Scale battery jumped 7% → 85%** between sessions. One of the three environmental gates is effectively cleared if the scale is now off-cable.
- **Blog 09 drafted.** Closes the iteration-loop arc.

The original 2026-05-03 snapshot below is otherwise still current.

---

Snapshot as of **end of 2026-05-03 session, after 7 hardware contacts**.

## TL;DR

Massive arc: from "no hardware contact ever" (start of 2026-04-28) → "BLE protocol verified end-to-end against real hardware" (now). 13 of 16 diagnostic steps pass cleanly against the mirror named **SquirrelFit**. The remaining gates are environmental, not protocol:

1. **Mirror needs WiFi configured** (currently `wifiConnectionStatus = .notConnected`). The diagnostic now has an in-app `WifiSetupSheet` (toolbar 📶 button) that does the configuration via the same protocol the official Naked Android app uses — credentials live only in memory, never in source. Until the user runs through this sheet, step 13 fails (precondition check) and step 15 short-circuits at its own WiFi check.
2. **Scale needs to be on the floor in the cameras' field of view**, not USB-C-cabled to the mirror for charging. Current state: scale is charging via USB-C from the mirror (battery 0% → 2% → 5% → 7% across the last 4 sessions; trend is right). Once it's at usable charge and physically positioned correctly, the alignScale action will have something to align.
3. **Mirror needs to start in `.invalid` scanState**, not `.error` from a previous run. Now true by default — step 13's previously-poisoning fake-URL write was removed in commit 65bd57d.

Once these three are met, step 15 (alignScale → init → cloudToken) should walk the real `scanState` machine and answer the long-open architectural question: does the mirror POST a finished ZIP or raw depth data?

## What's built

### NakedMirrorDebug (this folder)
- 16-step sequential BLE + HTTP diagnostic, all steps wired to the APK-verified protocol.
- **Toolbar 📶 button** opens `WifiSetupSheet`: SSID list (refreshable, sorted by signal), password field, Connect button, typed result inline. Disabled when no peripheral is connected.
- Step 1 two-pass scan (filtered → unfiltered fallback with full advertisement-data logging).
- Single "scanner action" multiplexer — `Command` enum in `MirrorUUIDs.swift` covers all 10 byte commands.
- `ScanState` / `ScaleConnectionState` / `WifiConnectionStatus` / `ScanError` enums match APK byte values exactly.
- Stale-timer bug in `readChar`/`writeChar` fixed — timeout `Task` is cancellable and gets cancelled by the BLE delegate on resolve. No more cross-call continuation poisoning.
- BLE ops fast-fail when peripheral is disconnected (no more 30s of stacked timeouts).
- Step 15 callbacks register before writes; pre-flight `wifiConnectionStatus` check; early-fail on terminal scanErrors (`.noScannerWifi`, `.noCloudConnectivity`, `.scaleNotDetected`).
- Generic NOTIFY logger formats single-byte values as `(0xHH = NN dec)` so future-us can never confuse hex for decimal again.
- Global log + per-step logs, AirDrop export of structured `.txt`.
- Reset / Run All / Continue Anyway / WiFi Setup toolbar.

### NakedMirror (production app, `../NakedMirror/`)
- BLE manager, local HTTP listener, scan flow, model rendering, history/measurements/settings UI.
- `ScanFlowView` is **scale-gated**: a `.waitForScale` step gates the scan flow.
- `ScanProcessor` assumes Scenario A (ZIP with PLY + JSON) — see Open Questions.
- **All BLE protocol assumptions still need to be rewritten** to match the APK ground truth — same scope as the debug app rewrite, deferred until the debug app gets a clean step-15 success.

### nakedfit-server (`../nakedfit-server/`)
- `serve` and `send` modes implemented. Not yet exercised against the real production app end-to-end.

### blog/ (this is new)
- Eight draft posts under `blog/00-…` through `blog/07-…` documenting the bring-up arc, the APK reverse-engineering pivot, and each iteration of debugging since. Each post is anchored to a specific hardware log file or APK file and references the related commits in its front matter. Format settled: lead → log evidence → APK or code analysis → fix → "what we're testing in the next build" → takeaways.

## APK ground truth (extracted 2026-05-03 from Naked 1.4.0 / build 2047)

Source: `jadx`-decompiled `com.nakedlabs.android.nakedfit.apk`. Authoritative file is `BLEUtils.java` plus the per-operation classes under `ble/domain/operations/NakedV1/` and `ui/activities/scan_initiation/ScanInitiationPresenter.java`.

The decompile lives at `/tmp/naked-xapk/decompiled/sources/com/nakedlabs/android/nakedfit/`. `/tmp` is wiped on reboot — re-extract via:

```sh
mkdir -p /tmp/naked-xapk && cd /tmp/naked-xapk
unzip -o ~/Downloads/Naked*nakedfit*.xapk
mkdir decompiled
jadx -d decompiled --no-res com.nakedlabs.android.nakedfit.apk
```

### Discovery
- Android scans **unfiltered** (`scanBleDevices(new UUID[0])`) and matches in software.
- Software filter UUID: **`8C43EF91-BD35-4F72-A812-14F8E35395A8`** — this is the scale GATT service UUID, advertised by the mirror in its adv packet.

### GATT services (3, not 2)
| UUID | Constant | Purpose |
|------|----------|---------|
| `8C43EF91-BD35-4F72-A812-14F8E35395A8` | `SERVICE_SCALE_UUID` | Scale-related characteristics. **Also the advertised UUID.** |
| `D916D540-3F4D-4A50-859D-3576B0D45EB1` | `SERVICE_MIRROR_UUID` | Mirror-related characteristics. |
| `E089084D-A260-4AD1-A7E4-5004DB02F16D` | `SERVICE_CONFIG_UUID` | WiFi, cloud token, OTA, friendly-name characteristics. |

### Action multiplexer
A single characteristic at **`767D14AA-BB8A-4ADD-B294-0F6A5B6608EB`** (`CHAR_CONFIG_SCANNER_ACTION_UUID`) takes one-byte commands. There is **no** separate UUID per action.

| Byte (hex) | Decimal | Action |
|------------|---------|--------|
| `0x31` | 49 | get wifi networks / start wifi config |
| `0x32` | 50 | initDeviceForScan |
| `0x33` | 51 | reboot |
| `0x35` | 53 | alignScale |
| `0x36` | 54 | cancelScan (**destructive — drops BLE link from `.error` state**) |
| `0x37` | 55 | requestScannerDisconnection |
| `0x38` | 56 | factoryReset |
| `0x39` | 57 | OOBE complete |
| `0x6E` | 110 | enable OTA now |
| `0x6F` | 111 | pause OOBE OTA |

### Real scan-trigger sequence (per `ScanInitiationPresenter.java`)
1. **`alignScale` (0x35)** — first action. Mirror physically aligns the scale.
2. **`initDeviceForScan` (0x32)** — only after alignment is done.
3. **Write upload URL to `cloudToken` (`884811AA-…`)** — only after init succeeds. The official app fetches a per-user token from the cloud here; we substitute our local `LocalScanServer` URL.
4. **Watch `scanState` (`04285A29-…`) for transitions** through `ALIGN_SCALE → WARMING_UP → … → COMPLETE`.

We had this in reverse (cloudToken first, then 0x32, no alignScale). That's why every cloudToken write in early sessions immediately produced `scanError = .processorBusy`. Fixed in commit 189c200.

### WiFi setup protocol (per `NakedV1ConnectToNetworkOperation.java`)
Write UTF-8 bytes of `"<SSID>/<security>/<password>"` to `wifiSetSSID` (`62FD7453-…`). Then poll `wifiConnectionStatus` (`BDC94304-…`) for the transition to `.connected` (byte 1) or `.configuredBadAuth` (byte 3 — wrong password).

Security values match the integer in the mirror's network listing (`index/SSID/security/signal`): `1`=open, `3`=WEP, `4`=WPA/WPA2.

### Byte enums (APK Java enum ordinals are zero-based)

**`ScanState`:**
`INVALID(0)`, `ALIGN_SCALE(1)`, `WARMING_UP(2)`, `WAITING_FOR_WEIGHT(3)`, `COUNT_DOWN(4)`, `PRE_CHECK(5)`, `SCANNING(6)`, `POST_CHECK(7)`, `COMPLETE(8)`, `ERROR(9)`, `WAIT_STEP_OFF(10)`. **No `.uploading` or `.processing`.**

**`ScanError`:**
`INVALID(0)`, `NO_ERROR(1)`, `SCALE_NOT_DETECTED(2)`, `SCALE_NOT_LEVEL(3)`, `MIRROR_NOT_LEVEL(4)`, `PROCESSOR_BUSY(5)`, `INTERNAL_ERROR(6)`, `BATTERY_LOW(7)`, `BATTERY_CHARGING(8)`, `MIRROR_MOVEMENT(9)`, `LIGHTING_CONDITIONS(10)`, `SCALE_ALIGNMENT(11)`, `OVERLOADED_WEIGHT_CELLS(12)`, `IMPROPER_POSE(13)`, `USER_MOVEMENT(14)`, `USER_STEPPED_OFF(15)`, `MOTOR_OVERUSE(16)`, `NO_SCANNER_WIFI(17)`, `NO_CLOUD_CONNECTIVITY(18)`, `USER_CANCELLATION(19)`.

Note: byte 11 = `SCALE_ALIGNMENT`, hex `0x11` = decimal 17 = `NO_SCANNER_WIFI`. These are different bytes. Byte-base trap. Generic NOTIFY logger now writes `(0xHH = NN dec)` for single-byte values to make this unambiguous.

**`ScaleConnectionState`:** `INVALID(0)`, `CONNECTED(1)`, `DISCONNECTED(2)`. (Not `.disconnected=0, .connected=1, .pairing=2` — we had it backwards initially.)

**`WifiConnectionStatus`:** `INVALID(0)`, `CONNECTED(1)`, `CONNECTED_NO_INTERNET(2)`, `CONFIGURED_BAD_AUTH(3)`, `NOT_CONNECTED(4)`, `NOT_CONFIGURED(5)`, `CONNECTING(6)`.

### Library
Android app uses **RxAndroidBle** wrapped in something they call `NakedBleSDK`. Connection is by MAC address after discovery. There is one BLE peripheral (the mirror); the scale's connection state is read via `CHAR_SCALE_CONNECTION_UUID` on the mirror — the **scale is paired to the mirror, not to the phone**.

## Operational constants (from `Ref/TechRef.md`)

Synthesized from archived product/spec documentation (BioSpace, Edenspiekermann, Design Milk, Intel RealSense D400 datasheet, nakedlabs.com archive). Useful when interpreting hardware behavior; cross-reference in `Ref/TechRef.md`.

| Constant | Value | What it tells us |
|----------|-------|------------------|
| Scan rotation duration | **15 seconds** for full 360° | Sets the realistic upper bound on `scanState = SCANNING (6)` dwell time. Step 16 should expect transitions on this cadence, not seconds. |
| Scale tilt error threshold | **>3°** | Triggers `SCALE_NOT_LEVEL (3)` / `SCALE_ALIGNMENT (11)` scanError. Physical leveling matters; uneven floor will reproduce these errors. |
| Side-wall clearance | **1.5m** minimum | Below this, IR reflections produce `LIGHTING_CONDITIONS (10)` errors. Scan location matters as much as scan setup. |
| User pose | **A-frame**: arms ~20° from torso, fingers straight, chin up | Mismatch maps to `IMPROPER_POSE (13)`. |
| Local raw capture cache | **~4GB** on a 64GB SSD | Mirror processes raw point-cloud data locally before transmission. Has implications for the Scenario A/B question (see Open Questions). |
| Scale battery | **2200mAh** Li-ion, USB-C | Current observed climb (0% → 7% across 4 sessions) may not yet be enough for a 15s rotation. |
| Mirror chassis | 20lb iron-weighted base | Designed for vibration damping during turntable spin; if the mirror is on something compliant (rug, floating shelf), expect motion-blur errors. |
| Class 1 laser projection | Naked Labs logo on floor | Physical $D_{min}$ anchor for scale placement — this is how you know where to put the scale. |

### LED status ring legend

The mirror's external LED ring is an out-of-band status channel — useful when BLE is uninformative. See `HARDWARE_CHECKLIST.md` for per-step interpretation; full mapping below.

| LED state | Meaning | Maps to |
|-----------|---------|---------|
| Pulsing blue | BLE discovery / pairing | Steps 2–3 (scan, connect) |
| Solid white | System ready; user detected on scale | After step 11 with user on scale |
| Rotating white pattern | Scan in progress | `scanState = SCANNING (6)` |
| Pulsing green | Data transmission to cloud | Mirror POSTing to `LocalScanServer` (step 16 success path) |
| Solid red | Critical fault / POST (boot self-test) failure | Mirror not booted; power-cycle |
| Flashing/blinking red | Comm link failure (BLE handshake or WiFi timeout) | Likely after destructive `cancelScan` from `.error`, or WiFi drop |
| Slow red pulse | Environmental obstruction (steam, direct sun, IR noise) | `LIGHTING_CONDITIONS (10)` |
| Spinning red ring | Calibration/leveling error (tilt >3° or user motion) | `SCALE_NOT_LEVEL (3)` / `SCALE_ALIGNMENT (11)` / `USER_MOVEMENT (14)` |

## What's verified against real hardware

| Layer | Status |
|-------|--------|
| Both apps compile for iOS Simulator | ✅ |
| BLE adapter powers on, app reaches `.poweredOn` | ✅ |
| BLE scan finds mirror with filter UUID `8C43EF91-…` | ✅ |
| Connect, discover 3 services + 35 characteristics | ✅ |
| Reads (mirrorFriendlyName, deviceBattery, deviceHash, wifiConnectionStatus, scaleConnectionState) | ✅ |
| Notifications subscribe + fire on change (scanState, scanError, mirrorInternalState, scaleConnectionState, wifiConnectionStatus) | ✅ |
| Scale paired and connected (after USB-C charging) | ✅ |
| Local HTTP listener binds, loopback `/health` works | ✅ |
| Action multiplexer accepts `0x31` (getWifiNetworks), 19+ SSIDs read via the read-loop | ✅ |
| Action multiplexer accepts `0x32` (initDeviceForScan), mirror responds with appropriate scanError | ✅ |
| Action multiplexer accepts `0x35` (alignScale), mirror responds with scanError if precondition unmet | ✅ |
| Action multiplexer `0x36` (cancelScan) is destructive from `.error` state — drops BLE link | ✅ (negative finding) |
| `cloudToken` write succeeds at the BLE layer with short URLs | ✅ |
| `cloudToken` write rejected at app layer when no scan in progress | ✅ (negative finding) |
| Mirror reaches `scanState = .complete` and POSTs to local listener | ❓ blocked on WiFi + scale physical setup |
| Format of upload payload (Scenario A vs B) | ❓ blocked on the above |

## What's pending

### To get to a successful end-to-end scan
1. **User configures mirror's WiFi** via toolbar 📶 button → SSID picker → password → Connect. Sheet shows the result inline.
2. **User physically places the scale on the floor** in the mirror's field of view, with enough charge to operate (currently ~7% — may need more).
3. Re-run **Run All**. Step 13 (WiFi connected) and Step 15 (end-to-end) should both pass. The diagnostic's local listener will log the POST and we'll finally see what the mirror sends — answering the Scenario A vs B question.

### Code work remaining
- **WiFi sheet instrumentation (debug app):** ⏳ pending — `discoverWifiNetworks` and `connectToWifi` (called by `WifiSetupSheet`) bypass the per-step `log(N,...)` path and call `writeChar`/`readChar` directly, which are silent. As of log `nakedmirror-debug-20260503-205448.txt` the sheet returned `Discovered networks (0)` and the global log shows nothing about the byte exchange — we can't tell whether 0x31 wrote successfully, whether the count read returned `[0x00]` or nil, or whether something errored. Add explicit `globalLog.append(...)` for: 0x31 write attempt + outcome, `wifiNumNetworks` read attempt + raw byte + decoded count, each `wifiNetworkSSIDEnum` read result. Then re-test on hardware. Only after that do we know whether the fix is "poll the count for ~3s after 0x31" (mirror needs time to populate) or something else.
- **`MirrorUUIDs.swift` (production app):** ⏳ pending — same rewrite as the debug app's. Defer until debug app gets a clean step-15 success against hardware.
- **`MirrorBLEManager.swift` (production app):** ⏳ pending — restructure command-write code to use the action multiplexer pattern.
- **Production app WiFi setup flow:** ⏳ pending — port the WifiSetupSheet pattern from debug to production.
- **`pairScaleAndMirror` write flow:** ⏳ pending — UUID `9274251E-…` was actually `CHAR_MIRROR_POSN_UUID`, not pairing. The real pairing flow is in the APK under operations we haven't decompiled yet. Brick-recovery scenario remains unsupported.
- CI / automated tests.
- **Master plan**: see `MASTER_PLAN.md` at the repo root for the comprehensive APK + TechRef audit and phased path forward (in progress as of 2026-05-03).

## Open questions

1. **Scenario A vs B.** Mirror posts finished ZIP (PLY + JSON) vs raw depth. Still unresolved — one successful step-15 run answers it. Spec docs in `Ref/TechRef.md` ("Stitching Engine" cloud component, ~4GB raw capture cache locally on the mirror, "processes locally before cloud transmission") **bias toward Scenario B** but don't decide it: the mirror clearly does some local processing, we just don't know if it's full stitching or only preprocessing/compression. If Scenario B holds, `ScanProcessor`'s ZIP/PLY assumption is wrong and the project needs a server-side reconstruction pipeline (Open3D + SMPL-X fitting, likely outside the iPhone).
2. **Firmware variants.** The APK targets `NakedScannerV1`. Two truly novel UUIDs were discovered on real hardware that don't appear in the APK at all: `09F97B9E-84FF-43D6-80E3-840B03067650` (in scale service, read-only) and `4C3EDA85-5EA6-4B6A-A445-27DE7F5E4DEA` (in mirror service, read+notify). Likely a newer firmware than what shipped in v1.4.0. Worth subscribing to the notify char to see what it emits.
3. **Pairing handshake.** The real pair-mirror-and-scale flow is not yet decompiled.
4. **Does the mirror need internet, or only LAN reachability?** Probably just LAN to the iPhone (the legacy cloud is dead and we POST to the iPhone's `LocalScanServer`). Will be confirmed during step 15.

## Convention reminders

- **Ground assumptions in the APK.** See `CLAUDE.md` for the full workflow rule. Briefly: when a hardware log surprises you, look up the official client's handling of the same operation in the decompile *before* proposing a fix. Multiple iterations were burned debugging behaviors the APK explained directly.
- **Commit messages are blog-series first drafts.** See `CLAUDE.md`. Default to 2–6 narrative paragraphs covering what changed, why (with citations to the APK or specific log lines), what we learned, what's next.
- **Step indices are fragile.** Inserting/removing a step requires renumbering every `log(N, …)`, `setStatus(N, …)`, `case N:` in `runStep`, and `step.id == N` in `StepRow`. Work highest→lowest. Detail-string cross-refs ("run step N first") use the **1-indexed** display number, not the 0-based code index.

## Recent changes (2026-05-03 session, all committed)

Reverse-chronological order. See `git log` for full commit messages.

- `f4b1358` blog/07: credentials belong at runtime, not in source
- `2280a9c` WiFi setup as in-app sheet (no source-side credentials)
- `d4e93ea` blog/06: the diagnostic step that was poisoning every run
- `65bd57d` Step 13: replace harmful fake-URL write with WiFi configuration; byte-base log fix
- `7a40114` blog/05: NO_SCANNER_WIFI, and the trap of reading bytes in two number bases
- `dd61e40` Step 15: WiFi precondition + early-fail on terminal scanErrors
- `c13bb09` blog/04: we had the scan sequence backwards
- `189c200` Step 15: reorder writes to match APK — alignScale → init → cloudToken
- `e38f3f7` CLAUDE.md: ground all assumptions in the APK before proposing fixes
- `4590bc7` Disable auto-cancelScan; fast-fail BLE ops on disconnected peripheral
- `8062d11` blog/03: notifications only fire on change, and the mirror was already broken
- `9347e8c` Step 15: register notification callbacks before writes; cancelScan + scanState polling
- `aa22c94` blog/02: the 10-second timeout that fired in 2
- `0c171fe` blog/00-01: comprehensive intro post + errata on the MTU misdiagnosis
- `3bb9d14` Fix stale-timer race in readChar/writeChar; surface scanError in step 15
- `2755c69` Step 15: short scanId + MTU-budget check; log MTU at step 4
- `c578692` Debug app: gate notify subscribe on .notify property; label novel UUIDs
- `95f771f` Reverse-engineer real BLE protocol from APK; debug app verified on hardware
- `fa26386` Adopt richer commit-message convention for blog-series narrative

## Next session pickup

1. Re-read this file plus `CLAUDE.md`.
2. The user will likely arrive with either (a) a hardware log showing whatever happened when they configured WiFi via the new sheet, or (b) a fresh question about an aspect of the project. Either way: read what they sent, look up the APK's handling of any surprising behavior, then propose a fix.
3. The most likely *next* finding is whatever scanError the mirror surfaces once WiFi is connected — probably scale-related given the physical setup constraints. Be ready to decode `ScanError` byte values and look up corresponding handlers in `ScanInitiationPresenter.handleScanState` / `handleScanError`.
4. If the hardware run successfully reaches `scanState = .complete` and the local listener captures a POST, **stop and inspect the POST body byte-for-byte before declaring victory.** The Scenario A vs B question hinges on what's in that body. Whether it's a ZIP magic header, raw depth bytes, or something else entirely will dictate the next month of work.
