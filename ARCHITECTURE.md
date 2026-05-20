# Architecture

How the pieces of this project fit together.

## Hardware

Two physical devices, **both required for any scan**:

| Device | Role | Notes |
|--------|------|-------|
| **Mirror** | Stationary | 3× Intel RealSense D410 depth cameras + Intel Celeron G3930T compute (Android, 64 GB SSD). Hosts the BLE GATT server. |
| **Scale** | Rotating turntable | Spins the user 360° during scanning while measuring weight. Paired to the mirror over BLE. |

The cameras are fixed. Coverage of the user's full body comes from rotating *the user*, not the cameras. Without the scale, the mirror only captures three static depth views from one angle — useless for body modelling. The scale also produces the weight value that ends up in `MeasurementsJSON.measurementWeight` (mirror reports it; user does not enter it).

## Software (this repo)

```
NakedMirror/                  Repo root
├── NakedMirror/              Production iOS app (SwiftUI + SwiftData, iOS 17+)
├── NakedMirrorDebug/         Diagnostic app for hardware bring-up  ← you are here
├── nakedfit-server/          Stdlib-only Python mock cloud + replay tool
├── PLAN.md                   Original handoff from Claude Desktop. BLE protocol source of truth.
└── README.md                 Repo-level orientation
```

### `NakedMirror/` — production app

| Module | What it does |
|--------|--------------|
| `BLE/MirrorUUIDs.swift` | All BLE UUIDs from the APK + `ScanState`, `ScaleConnectionState`, `WifiConnectionStatus` enums. |
| `BLE/MirrorBLEManager.swift` | `@MainActor` `ObservableObject`. CoreBluetooth wrapper. `@Published` state for `scaleConnected`, `scanState`, `batteryLevel`, etc. |
| `Server/LocalScanServer.swift` | `NWListener` on port 7777. Listens for `POST /upload/{scanId}` from the mirror. |
| `Models/Models.swift` | `@Model Scan`, `Measurement`, `UserProfile`. `BodyPart` enum. `MeasurementsJSON` Codable. |
| `Models/PLYParser.swift` | Parses Stanford PLY mesh files (assumed scan output format — Scenario A). |
| `Models/ScanProcessor.swift` | Ingests a ZIP (PLY + JSON), persists a `Scan`. Uses ZIPFoundation. |
| `Views/BodyModelView.swift` | SceneKit body rendering. |
| `Views/ScanFlowView.swift` | The scan flow state machine: connect → pick mirror → **wait for scale** → align → countdown → scan → process → complete. |
| `Views/Views.swift` | `ContentView` TabView (Measurements / History / Settings / WiFi setup). |

### `NakedMirrorDebug/` — diagnostic app

A 16-step sequential BLE + HTTP checklist. Each step is one assumption.

| File | What it does |
|------|--------------|
| `MirrorUUIDs.swift` | Local copy of the UUIDs (so the debug app is standalone). |
| `DebugChecklistView.swift` | `DiagnosticEngine` (16 steps + delegate plumbing) and the SwiftUI views. |
| `HARDWARE_CHECKLIST.md` | Step-by-step runbook — what each step verifies, how to interpret pass/fail. |
| `project.yml` | xcodegen spec. Regenerate the `.xcodeproj` from this. |

The 16 steps:

1. Bluetooth powered on
2. Scan finds the mirror
3. Connect
4. Discover services (`884811AA…`, `BDFB8BDF…`)
5. Discover characteristics
6-9. Read `friendlyName`, `deviceBatteryLevel`, `deviceHash`, `wifiStatus`
10. Subscribe to notifications
11. **Scale paired and connected** (reads `scaleConnectionState`, hard-gates downstream)
12. `NWListener` binds 7777/7778/7779
13. Loopback self-test (`GET /health`)
14. Dry-run write to `setScanToken`
15. Trigger wifi scan via `wifiNetworks`
16. End-to-end scan dry-run (manual confirm — physically spins the scale)

Logs are kept in `globalLog` and per-step `step.log`. The 📤 button in the global log pane writes a structured `.txt` to the temp dir and presents the iOS share sheet — AirDrop, Files, Mail, etc.

### `nakedfit-server/` — mock cloud + replay

Stdlib-only Python (no deps). Two modes:
- **`serve`** — pretends to be `api.nakedfit.net`. Lets you exercise the production app's auth + scan upload paths without the legacy cloud.
- **`send`** — replays a captured scan ZIP at the iPhone's `LocalScanServer` for end-to-end testing without real hardware.

## Data flow (intended, not yet verified)

```
[iPhone]                         [Mirror over BLE]            [Mirror over WiFi]
   │                                    │                            │
   ├── connect ────────────────────────▶│                            │
   ├── alignScale ─────────────────────▶│                            │
   ├── setScanToken (upload URL) ──────▶│                            │
   ├── initDeviceForScan ──────────────▶│ scale spins user           │
   │   (BLE notifications: scanState ◀──┤  cameras capture           │
   │    .warmingUp → .scanning →        │                            │
   │    .processing → .uploading)       │                            │
   │◀────────────────────────────────────────── POST /upload/{id} ───┤
   │   ScanProcessor.process(ZIP)                                    │
   │   → SwiftData @Model Scan                                       │
```

## Open architectural question

**Scenario A vs Scenario B.** Does the mirror POST a finished result ZIP (PLY mesh + JSON measurements), or does it POST raw depth data and expect us to reconstruct the body? Settled only by running step 16 against real hardware and inspecting what shows up at `/upload/{id}`.

- Scenario A → `ScanProcessor` already handles it.
- Scenario B → need a turntable-scan reconstruction pipeline (Open3D + SMPL-X fitting, likely server-side because it's heavy).
