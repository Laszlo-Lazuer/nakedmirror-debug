# NakedMirror Debug

[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)
[![Platform iOS 18+](https://img.shields.io/badge/Platform-iOS%2018%2B-lightgrey.svg)](#)
[![Buy Me a Coffee](https://img.shields.io/badge/Buy_Me_a-Coffee-FFDD00?logo=buy-me-a-coffee&logoColor=black)](https://buymeacoffee.com/squirrelyeye)

A native iOS diagnostic app for the [Naked Labs](https://nakedlabs.com) 3D
body-scanner mirror. Walks a 16-step BLE/HTTP runbook against the live
device — discover, connect, enumerate services, subscribe to every state
notification, read status characteristics, exercise scan-flow control
commands — and surfaces everything in a scrollable on-device log you
can inspect or stream to a Mac.

Built originally to recover the device after Naked Labs shut down their
cloud in October 2023 and the official iOS app stopped working. This
debug app is the protocol-observation tool the recovery work was
built on. Sharing it on its own because:

- Most diagnostic value is BLE-side, which doesn't require a working
  cloud at all.
- A mirror owner running this app can confirm in 10 minutes whether
  their hardware is still talking — separate from whether they want
  to do the full self-hosted-cloud setup.
- Several of the BLE writes are destructive from specific states (e.g.
  `0x36` from `.error`). Having the runbook codified prevents bricks.

The companion production iOS app, the LAN mock-cloud server that
impersonates `api.nakedfit.net`, and the full reverse-engineering
journal live in a separate repo. Pointers at the bottom.

## What it actually does

16 steps, run on tap, each gated on the previous succeeding:

1. Bluetooth powered on
2. Scan finds the mirror
3. Connect
4. Discover services (884811AA…, BDFB8BDF…)
5. Discover characteristics (35 total across the two services)
6. Read `friendlyName`
7. Read `deviceBatteryLevel`
8. Read `deviceHash`
9. Read `wifiConnectionStatus`
10. Subscribe to all 5 state notifications
11. Confirm scale paired + connected
12. Read mirror status characteristics
13. Verify preconditions (`mirrorExternalState`, `scanState`)
14. WiFi setup sheet (if not configured)
15. Execute scan FSM (`alignScale → initDeviceForScan → ...`)
16. Verify post-scan state

Steps 1–14 work without any cloud. Step 15 onward needs the mirror to
have a reachable `api.nakedfit.net` (the production cloud, dead since
Oct 2023, or a self-hosted mock cloud — see related repos below).

## What it can confirm without a cloud

- Mirror is BLE-discoverable and connectable
- All 35 characteristics across the two services enumerate
- State notifications fire correctly (`scanState`, `scanError`,
  `mirrorInternalState`, `scaleConnectionState`, `wifiConnectionStatus`)
- Battery level, firmware version, device hash all readable
- Scale pairs and reports `.connected` when on the floor
- iPhone's local HTTP listener accepts the mirror's status pings

If your mirror is sitting bricked since the shutdown and you want to
know whether the *hardware* is still healthy independent of whether
you have the appetite for the full self-hosted setup, this app is
the answer.

## Expected behavior — what you'll actually see

You don't need root access on the mirror, and you don't need to run any
LAN server to use this app. Stock app + stock mirror is enough to get
through most of the runbook.

**With nothing else set up** (no mock cloud, no root shell on the
mirror, no `/etc/hosts` edits — just a healthy mirror in pairing mode
and the iPhone on the same WiFi):

| Steps  | Outcome  |
|---|---|
| 1–4  | Green within ~10 seconds. Bluetooth permission prompt fires once, then the app finds and connects to the mirror by name (the value printed on the LED ring during pairing — e.g. `SquirrelFit`). |
| 5  | Green. 35 characteristics enumerate across the two services. |
| 6–9 | Green. You'll see the mirror's friendlyName, battery %, deviceHash (typically a string of zeros for older firmware), and `wifiConnectionStatus` (probably `notConnected` unless the mirror's WiFi was previously set up). |
| 10 | Green. Five state notifications subscribed. |
| 11 | Green if the scale is on the floor with batteries charged. `disconnected` if the scale is off, charging via USB-C, or out of BLE range of the mirror. |
| 12  | Green. Status reads return current `mirrorExternalState` (`idle` is the healthy steady-state), `mirrorInternalState`, `scaleConnectionState`. |
| 13  | Green if the mirror has been booted for more than ~5 seconds. The boot-transition `mirror_error` flag settles to `NO_ERROR` within a few seconds of power-on, so most users see this green immediately. |
| 14  | If your mirror has WiFi configured: skips through green. If not, opens a sheet — pick your SSID from the discovered list, enter the password, tap Connect. Credentials go to the mirror over BLE; the iPhone doesn't keep them. |
| 15  | **Without a mock cloud running, this stalls.** You'll see the mirror transition through `WARMING_UP → WAITING_FOR_WEIGHT` (the laser fires, the LED ring pattern changes, the scale enables weight detection — visible diagnostic activity), then after ~30 seconds the coordinator times out trying to reach `api.nakedfit.net` and the step fails with `scanError = NO_CLOUD_CONNECTIVITY (0x12)`. That failure is itself useful: it confirms the mirror is *physically capable* of starting a scan and only the cloud handshake is missing. |
| 16  | Won't reach this without 15 completing. |

**What it tells you about your mirror:**

- **All 14 reachable steps green + step 15 failing at `NO_CLOUD_CONNECTIVITY`** = the hardware is fully alive. The only thing standing between you and a working scan is the dead cloud, which is a software problem with known solutions.
- **Step 2 fails** = mirror isn't broadcasting BLE. Most common cause is not holding the pairing button long enough; press and hold until the LED ring is clearly pulsing blue. Less common cause is a dead motherboard battery or a power-supply problem.
- **Step 2 passes but step 3 won't connect** = BLE radio is alive but the mirror's coordinator process isn't responding. Power-cycle the mirror; let it boot fully (~30s) before retrying.
- **Reads return empty values** (battery 0%, blank deviceHash) = firmware regressed or partial-boot. Same fix: power-cycle and wait.

**What's *not* needed to use the debug app:**

- Root access on the mirror (the BLE protocol the app uses is the same one the original Naked Labs app used — no special access required).
- A mock cloud server (steps 1–14 don't touch it; step 15 fails informatively without it).
- An Apple Developer Program membership *if* you're willing to re-install every 7 days via a free Apple ID. Paid membership just removes that ceiling.
- Any modification to the mirror's filesystem, firmware, or WiFi config beyond what the toolbar WiFi sheet does.

**What you'd need root + a mock cloud for** (out of scope here, but for context):

- Completing step 15 end-to-end. The mirror's coordinator binary has `api.nakedfit.net` hardcoded, so a working scan requires either redirecting that DNS name on-device (root needed to edit `/etc/hosts`) or controlling DNS for the mirror's network upstream.
- Disabling the boot-time ngrok dependency if your mirror is stuck in a `mirror_error = NO_INTERNET` state at boot.

That's everything the companion project provides — a Python server that impersonates the dead cloud + the production iOS app that consumes scan output from it. It's currently private; reach out if you have a mirror to recover.

## Quick start

Requires:
- Xcode 16+
- Physical iPhone running iOS 18+ (BLE doesn't work in the iOS Simulator)
- Apple Developer Program membership (or use a free account with the
  7-day signing rotation)
- The Naked Labs mirror powered on and in BLE pairing mode
  (hold the rear pairing button until the LED ring pulses blue)
- Both devices on the same WiFi (no AP isolation between them)

Build:

```sh
cd nakedmirror-debug
xcodegen generate
open NakedMirrorDebug.xcodeproj
```

(Install [XcodeGen](https://github.com/yonaskolb/XcodeGen) if you
don't have it: `brew install xcodegen`.)

If you want the post-scan inbox check to work, edit `mockCloudHost`
in `DebugChecklistView.swift` to point at the LAN IP of whatever
host is running the mock cloud. If you don't have a mock cloud
running, leave it as-is — steps 1–14 still work.

## Project layout

```
nakedmirror-debug/
├── NakedMirrorDebugApp.swift       App entry point
├── DebugChecklistView.swift        16-step runbook + log UI
├── MirrorUUIDs.swift               BLE UUIDs from the APK decompile
├── project.yml                     XcodeGen source-of-truth
├── ARCHITECTURE.md                 Code structure
├── HARDWARE_CHECKLIST.md           Step-by-step diagnostic walkthrough
├── STATUS.md                       Point-in-time recovery state
└── tools/
    └── tail-debug-log.py           Mirror iPhone /logs to local file
```

## Logs

The app exposes a local HTTP endpoint at `GET /logs` on port 7777 that
returns the current debug log as plain text. `tools/tail-debug-log.py`
polls that endpoint from a Mac and writes to a local file you can
`tail -F`. Useful for stepping through the runbook without having to
keep the iPhone glued to a screenshare.

```sh
python3 tools/tail-debug-log.py 192.168.1.42   # your iPhone's LAN IP
```

## Related work

The companion production iOS app and the LAN mock-cloud server that
impersonates `api.nakedfit.net` live in a separate (currently private)
project. If you're recovering your own mirror and would find that
useful, get in touch.

## A word on framing

This is recovery code for hardware the user owns. The original Naked
Labs cloud is no longer operating; this app talks to a powered-on
mirror over its standard BLE interface using protocol details derived
from public-domain APK analysis. Nothing in this repo defeats access
control, bypasses authentication, or modifies firmware.

## Support this work

If this saved you from throwing your mirror in the trash — or just
gave you something interesting to read — a coffee keeps the lights
on for the next abandoned-hardware recovery project.

[![Buy Me A Coffee](https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png)](https://buymeacoffee.com/squirrelyeye)

## License

MIT — see [LICENSE](LICENSE).
