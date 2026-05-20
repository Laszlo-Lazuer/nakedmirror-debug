import SwiftUI
import CoreBluetooth
import Network
import Foundation
import UIKit

// MARK: - Demo-mode redaction
//
// When `demoMode` is on, strip identifiable network details from displayed
// and exported log text. Applied at the display/export layer only — the
// in-memory `LogLine.message` is never modified, so toggling demo mode
// off restores the real text without re-running anything.

// MARK: - Mock-cloud scan summary
//
// Returned by `GET /inbox/scans/latest/summary` on the mock cloud — a
// distilled view of the most recent /scans/complete body. Used by the
// step-16 results card.

struct ScanSummary: Codable {
    let scanCode: String
    let completedAt: String?
    let bodyfat: Double
    let bodyfatConfidence: Double?
    let measurements: [String: Double]   // region → default-band circumference (m)
    let regionCount: Int
}

// MARK: - URLSession delegate for self-signed TLS
//
// The mock cloud serves a self-signed cert (CN=api.nakedfit.net) on
// whatever LAN host you run it on. The mirror trusts it via injected CA.
// iOS doesn't see that CA, but for an opt-in debug-only client we just
// accept any server trust offered by the configured mockCloudHost.

final class AllowSelfSignedSessionDelegate: NSObject, URLSessionDelegate {
    func urlSession(_ session: URLSession,
                    didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

extension String {
    func demoRedacted(if on: Bool) -> String {
        guard on else { return self }
        var s = self
        // IPv4 (incl. host:port forms)
        s = s.replacingOccurrences(
            of: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#,
            with: "<redacted:ip>",
            options: .regularExpression
        )
        // Mirror's wifiNetworkSSIDEnum SSID record format:
        //   "<security>/<name>/<security2>/<signal>"  e.g. "0/Nuthouse/4/72"
        s = s.replacingOccurrences(
            of: #"\d+/[A-Za-z0-9_\-]+/\d+/\d+"#,
            with: "<redacted:ssid-record>",
            options: .regularExpression
        )
        // "Network N: <name> (security=..., signal=...%)" from discovery output
        s = s.replacingOccurrences(
            of: #"(Network \d+: )[^ (]+"#,
            with: "$1<redacted:ssid>",
            options: .regularExpression
        )
        return s
    }
}

// MARK: - Data model

enum StepStatus {
    case pending, running, pass, fail, skipped

    var icon: String {
        switch self {
        case .pending:  return "circle"
        case .running:  return "clock"
        case .pass:     return "checkmark.circle.fill"
        case .fail:     return "xmark.circle.fill"
        case .skipped:  return "minus.circle"
        }
    }

    var color: Color {
        switch self {
        case .pending:  return .secondary
        case .running:  return .yellow
        case .pass:     return .green
        case .fail:     return .red
        case .skipped:  return .secondary
        }
    }

    var exportTag: String {
        switch self {
        case .pending:  return "PENDING"
        case .running:  return "RUNNING"
        case .pass:     return "PASS"
        case .fail:     return "FAIL"
        case .skipped:  return "SKIPPED"
        }
    }
}

enum LogLevel {
    case info, warn, error

    var exportTag: String {
        switch self {
        case .info:  return "INFO"
        case .warn:  return "WARN"
        case .error: return "ERR "
        }
    }
}

struct LogLine: Identifiable {
    let id = UUID()
    let timestamp: Date
    let level: LogLevel
    let message: String

    var prefix: String {
        let ts = timestamp.formatted(date: .omitted, time: .standard)
        switch level {
        case .info:  return "[\(ts)] "
        case .warn:  return "[\(ts)] WARN "
        case .error: return "[\(ts)] ERR  "
        }
    }

    var color: Color {
        switch level {
        case .info:  return .primary
        case .warn:  return .yellow
        case .error: return .red
        }
    }
}

struct Step: Identifiable {
    let id: Int
    let title: String
    var status: StepStatus = .pending
    var detail: String = ""
    var log: [LogLine] = []
    var isExpanded: Bool = false
}

// MARK: - Engine

// MARK: - WiFi setup model
//
// The mirror requires WiFi to be configured + connected before any scan-related
// action will succeed (alignScale → scanError = .noScannerWifi otherwise). The
// official Naked Android app's OOBE handles WiFi setup before the scan flow.
// We do the same in-app via WifiSetupSheet — credentials never touch source.
//
// Network listing format from the mirror (step 14 output): "index/SSID/security/signal"
// where security is the integer the mirror uses (1=open, 3=WEP, 4=WPA/WPA2).

struct DiscoveredWifiNetwork: Identifiable, Hashable {
    let id = UUID()
    let mirrorIndex: Int
    let ssid: String
    let security: String
    let signal: Int
}

enum WifiConnectionResult {
    case connected
    case badAuth
    case timedOut(lastSeen: WifiConnectionStatus?)
    case writeError(String)
    case missingChars
    case discoveryFailed(String)
}

@MainActor
final class DiagnosticEngine: NSObject, ObservableObject {

    @Published var steps: [Step] = DiagnosticEngine.makeSteps()
    @Published var globalLog: [LogLine] = []
    @Published var isRunningAll = false
    @Published var listenerPort: Int = 7777
    @Published var listenerReady = false
    @Published var deviceIP: String = "unknown"
    @Published var isPeripheralConnected = false
    // Surfaces a banner above the step list when the mirror's scanState reaches
    // a state that requires a physical gesture from the user (.waitingForWeight,
    // .waitStepOff). Cleared on any other scanState transition. See the scan
    // dry-run step's scanStateNotifCallback.
    @Published var pendingUserAction: String?
    // When true, IPv4 addresses and WiFi SSIDs are masked in the on-screen log
    // and in exported log files. For safe screen recording / sharing.
    @Published var demoMode: Bool = false

    var selectedPeripheral: CBPeripheral?

    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var chars: [CBUUID: CBCharacteristic] = [:]
    private var listener: NWListener?
    private var listenerConnections: [NWConnection] = []
    private let listenerQueue = DispatchQueue(label: "debug.listener")

    // Continuations for one-shot async waits
    private var bleStateContinuation: CheckedContinuation<CBManagerState, Never>?
    private var scanContinuation: CheckedContinuation<[(CBPeripheral, NSNumber, [String: Any])], Never>?
    private var connectContinuation: CheckedContinuation<Bool, Never>?
    private var servicesContinuation: CheckedContinuation<Bool, Never>?
    private var charsContinuation: CheckedContinuation<Bool, Never>?
    private var pendingReadContinuation: CheckedContinuation<(Data?, Error?), Never>?
    private var pendingReadTimeoutTask: Task<Void, Never>?
    private var pendingWriteContinuation: CheckedContinuation<Error?, Never>?
    private var pendingWriteTimeoutTask: Task<Void, Never>?
    private var notifyStateContinuation: CheckedContinuation<Error?, Never>?

    // Accumulate discovered peripherals during scan step
    private var scanResults: [(CBPeripheral, NSNumber, [String: Any])] = []


    // Scan dry-run notification accumulator
    private var scanStateNotifCallback: ((ScanState) -> Void)?
    private var scanErrorNotifCallback: ((UInt8) -> Void)?
    private var postReceivedCallback: (() -> Void)?

    /// Marketing version stamped into every log so a test cycle's log file
    /// can be correlated back to the build that produced it. Bumped (minor)
    /// in `project.yml` for each instrumentation/improvement cycle.
    static let appVersion: String =
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
    static let buildNumber: String =
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "?"

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
        deviceIP = Self.localIPAddress() ?? "unknown"
        globalLog.append(LogLine(timestamp: .now, level: .info,
            message: "NakedMirrorDebug v\(Self.appVersion) (build \(Self.buildNumber)) starting"))
        bootstrapListener()
    }

    /// Bind the local HTTP listener at app launch so /logs is reachable from
    /// the Mac (via tools/tail-debug-log.py) before the user taps Run All.
    /// Step 11 still verifies; it just won't re-bind if we already succeeded.
    private func bootstrapListener() {
        for candidate in [7777, 7778, 7779] {
            do {
                try startListener(port: candidate)
                listenerPort = candidate
                globalLog.append(LogLine(timestamp: .now, level: .info,
                    message: "Listener auto-started at app launch on port \(candidate) (Device IP: \(deviceIP))"))
                return
            } catch {
                globalLog.append(LogLine(timestamp: .now, level: .warn,
                    message: "Listener auto-start: port \(candidate) failed: \(error.localizedDescription)"))
            }
        }
        globalLog.append(LogLine(timestamp: .now, level: .error,
            message: "Listener auto-start: could not bind any of 7777/7778/7779 — step 11 will retry"))
    }

    static func makeSteps() -> [Step] {
        let titles = [
            "Bluetooth powered on",
            "Scan finds the mirror",
            "Connect",
            "Discover services",
            "Discover characteristics",
            "Read friendlyName",
            "Read deviceBatteryLevel",
            "Read deviceHash",
            "Read wifiStatus",
            "Subscribe to notifications",
            "Scale paired and connected",
            "Local network listener",
            "Self-test the listener",
            "WiFi connected (use WiFi Setup button if not)",
            "Request wifi networks",
            "Mock cloud reachable",
            "End-to-end scan dry-run",
        ]
        return titles.enumerated().map { Step(id: $0.offset, title: $0.element) }
    }

    /// LAN IP of the host running the mock-cloud server. Change this to
    /// your own host's IP before building. The debug app only contacts
    /// this host for the post-scan inbox listing; the BLE-level runbook
    /// steps (most of what this app does) work without the mock cloud.
    /// See the main repo's nakedfit-server/mock_cloud.py for the server.
    /// TODO: promote to a runtime setting so it can be changed in-app.
    static let mockCloudHost = "192.168.1.100"

    // Most-recent successful scan, fetched from the mock cloud's inbox
    // endpoint after scanState reaches .complete. nil while a scan is in
    // progress or before any scan has happened.
    @Published var lastScanSummary: ScanSummary?

    func fetchLatestScanSummary() async -> ScanSummary? {
        let url = URL(string: "https://\(Self.mockCloudHost)/inbox/scans/latest/summary")!
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let delegate = AllowSelfSignedSessionDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        do {
            let (data, _) = try await session.data(from: url)
            return try JSONDecoder().decode(ScanSummary.self, from: data)
        } catch {
            return nil
        }
    }

    // MARK: - Logging

    func log(_ step: Int, _ level: LogLevel = .info, _ message: String) {
        let line = LogLine(timestamp: .now, level: level, message: message)
        steps[step].log.append(line)
        globalLog.append(line)
    }

    // MARK: - State helpers

    func setStatus(_ step: Int, _ status: StepStatus, detail: String = "") {
        steps[step].status = status
        if !detail.isEmpty { steps[step].detail = detail }
    }

    func reset() {
        peripheral?.delegate = nil
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        peripheral = nil
        chars = [:]
        isPeripheralConnected = false
        stopListener()
        listenerReady = false
        isRunningAll = false
        scanResults = []
        bleStateContinuation = nil
        scanContinuation = nil
        connectContinuation = nil
        servicesContinuation = nil
        charsContinuation = nil
        pendingReadContinuation = nil
        pendingReadTimeoutTask?.cancel()
        pendingReadTimeoutTask = nil
        pendingWriteContinuation = nil
        pendingWriteTimeoutTask?.cancel()
        pendingWriteTimeoutTask = nil
        notifyStateContinuation = nil
        scanStateNotifCallback = nil
        scanErrorNotifCallback = nil
        postReceivedCallback = nil
        pendingUserAction = nil
        lastScanSummary = nil
        alignmentConfirmContinuation?.resume(returning: false)
        alignmentConfirmContinuation = nil
        dryRunConfirmationContinuation?.resume(returning: false)
        dryRunConfirmationContinuation = nil
        steps = Self.makeSteps()
        globalLog = []
    }

    // MARK: - Run all

    func runAll() {
        guard !isRunningAll else { return }
        isRunningAll = true
        Task {
            for i in 0..<steps.count {
                guard isRunningAll else { break }
                if steps[i].status == .pass || steps[i].status == .skipped { continue }
                await runStep(i)
                if steps[i].status == .fail {
                    isRunningAll = false
                    break
                }
            }
            isRunningAll = false
        }
    }

    func continueAnyway(from failedStep: Int) {
        guard !isRunningAll else { return }
        isRunningAll = true
        Task {
            for i in (failedStep + 1)..<steps.count {
                guard isRunningAll else { break }
                if steps[i].status == .pass || steps[i].status == .skipped { continue }
                await runStep(i)
                if steps[i].status == .fail {
                    isRunningAll = false
                    break
                }
            }
            isRunningAll = false
        }
    }

    func runStep(_ index: Int) async {
        steps[index].status = .running
        steps[index].detail = ""
        steps[index].log = []
        switch index {
        case 0: await stepBLEPoweredOn()
        case 1: await stepScanForMirror()
        case 2: await stepConnect()
        case 3: await stepDiscoverServices()
        case 4: await stepDiscoverCharacteristics()
        case 5: await stepReadFriendlyName()
        case 6: await stepReadBatteryLevel()
        case 7: await stepReadDeviceHash()
        case 8: await stepReadWifiStatus()
        case 9: await stepSubscribeNotifications()
        case 10: await stepScaleConnected()
        case 11: await stepStartListener()
        case 12: await stepSelfTestListener()
        case 13: await stepCheckWifiConnected()
        case 14: await stepRequestWifiNetworks()
        case 15: await stepCloudReachable()
        case 16: await stepDryRunScan()
        default: break
        }
    }

    // MARK: - Step implementations

    private func stepBLEPoweredOn() async {
        log(0, .info, "Checking CBCentralManager state")
        if central.state == .poweredOn {
            log(0, .info, "State = .poweredOn")
            setStatus(0, .pass, detail: "state = .poweredOn")
            return
        }
        log(0, .info, "State = \(central.state.debugDescription) — waiting up to 10s")
        let state = await withCheckedContinuation { (cont: CheckedContinuation<CBManagerState, Never>) in
            bleStateContinuation = cont
            Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if let c = self.bleStateContinuation {
                    self.bleStateContinuation = nil
                    c.resume(returning: self.central.state)
                }
            }
        }
        if state == .poweredOn {
            log(0, .info, "State transitioned to .poweredOn")
            setStatus(0, .pass, detail: "state = .poweredOn")
        } else {
            log(0, .error, "State = \(state.debugDescription) after timeout")
            setStatus(0, .fail, detail: "state = \(state.debugDescription)")
        }
    }

    private func stepScanForMirror() async {
        guard central.state == .poweredOn else {
            setStatus(1, .fail, detail: "BLE not powered on — run step 0 first")
            return
        }

        log(1, .info, "Pass 1: scanForPeripherals(withServices: [advertisedServiceUUID = scaleService 8C43EF91…])")
        let filtered = await runScan(filterServices: [MirrorUUIDs.advertisedServiceUUID], durationNs: 10_000_000_000)

        if !filtered.isEmpty {
            for (p, rssi, _) in filtered {
                log(1, .info, "Found: \(p.name ?? "unnamed") id=\(p.identifier) RSSI=\(rssi)")
            }
            peripheral = filtered[0].0
            let detail = "\(filtered.count) found — auto-selected \(peripheral?.name ?? peripheral?.identifier.uuidString ?? "?")"
            log(1, .info, detail)
            setStatus(1, .pass, detail: detail)
            return
        }

        // Filtered scan saw nothing. The mirror may not advertise its 128-bit service UUIDs in the
        // adv packet (common — they often live only post-connect). Fall back to an unfiltered scan
        // so we can see what's actually nearby and identify the mirror by name / advertised data.
        log(1, .warn, "Filtered scan found 0 peripherals. Pass 2: scanForPeripherals(withServices: nil) — listing every nearby BLE device")
        let unfiltered = await runScan(filterServices: nil, durationNs: 10_000_000_000)

        if unfiltered.isEmpty {
            log(1, .error, "Unfiltered scan also found 0 peripherals. Either no BLE devices in range, or the iPhone radio is wedged.")
            setStatus(1, .fail, detail: "0 peripherals (filtered AND unfiltered)")
            return
        }

        let sorted = unfiltered.sorted { $0.1.intValue > $1.1.intValue }
        log(1, .info, "Found \(sorted.count) nearby BLE peripheral(s) (unfiltered, strongest first):")
        for (p, rssi, adv) in sorted {
            let advName = adv[CBAdvertisementDataLocalNameKey] as? String
            let name = p.name ?? advName ?? "unnamed"
            let advUUIDs = (adv[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID])?.map { $0.uuidString } ?? []
            let overflowUUIDs = (adv[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID])?.map { $0.uuidString } ?? []
            let allAdv = (advUUIDs + overflowUUIDs).joined(separator: ", ")
            let mfg = (adv[CBAdvertisementDataManufacturerDataKey] as? Data)?.hexString ?? "none"
            log(1, .info, "  \(name) | id=\(p.identifier) | RSSI=\(rssi) | advServices=[\(allAdv.isEmpty ? "none" : allAdv)] | mfgData=\(mfg)")
        }
        setStatus(1, .fail, detail: "Mirror not advertising expected services. \(sorted.count) other device(s) listed in log — look for one named like the mirror or with mfgData matching Naked Labs")
    }

    private func runScan(filterServices: [CBUUID]?, durationNs: UInt64) async -> [(CBPeripheral, NSNumber, [String: Any])] {
        scanResults = []
        central.scanForPeripherals(withServices: filterServices, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        return await withCheckedContinuation { (cont: CheckedContinuation<[(CBPeripheral, NSNumber, [String: Any])], Never>) in
            scanContinuation = cont
            Task {
                try? await Task.sleep(nanoseconds: durationNs)
                self.central.stopScan()
                if let c = self.scanContinuation {
                    self.scanContinuation = nil
                    c.resume(returning: self.scanResults)
                }
            }
        }
    }

    private func stepConnect() async {
        guard let p = peripheral else {
            setStatus(2, .fail, detail: "No peripheral selected — run step 1 first")
            return
        }
        log(2, .info, "central.connect(\(p.name ?? p.identifier.uuidString))")
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            connectContinuation = cont
            central.connect(p, options: nil)
            Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if let c = self.connectContinuation {
                    self.connectContinuation = nil
                    c.resume(returning: false)
                }
            }
        }
        if ok {
            log(2, .info, "didConnect fired")
            setStatus(2, .pass, detail: "Connected to \(p.name ?? p.identifier.uuidString)")
        } else {
            log(2, .error, "didConnect did not fire within 10s")
            setStatus(2, .fail, detail: "Connect timeout")
        }
    }

    private func stepDiscoverServices() async {
        guard let p = peripheral, p.state == .connected else {
            setStatus(3, .fail, detail: "Not connected — run step 2 first")
            return
        }
        log(3, .info, "discoverServices(nil) — discovering all")
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            servicesContinuation = cont
            p.delegate = self
            p.discoverServices(nil)
            Task {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if let c = self.servicesContinuation {
                    self.servicesContinuation = nil
                    c.resume(returning: false)
                }
            }
        }
        if ok {
            setStatus(3, .pass, detail: "scale + mirror + config services all present")
        } else {
            let found = peripheral?.services?.map { $0.uuid.uuidString }.joined(separator: ", ") ?? "none"
            log(3, .error, "Service discovery timeout or missing expected services. Found: \(found)")
            setStatus(3, .fail, detail: "Expected services not found. Found: \(found)")
        }
    }

    private func stepDiscoverCharacteristics() async {
        guard let p = peripheral, let services = p.services, !services.isEmpty else {
            setStatus(4, .fail, detail: "No services discovered — run step 3 first")
            return
        }
        log(4, .info, "Discovering characteristics for \(services.count) services")
        let ok = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            charsContinuation = cont
            for svc in services { p.discoverCharacteristics(nil, for: svc) }
            Task {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                if let c = self.charsContinuation {
                    self.charsContinuation = nil
                    c.resume(returning: false)
                }
            }
        }
        let found = Set(chars.keys)
        let expected = MirrorUUIDs.expectedCharacteristics
        let known = Set(MirrorUUIDs.friendlyNames.keys)
        let missing = expected.subtracting(found)
        let novel = found.subtracting(known)
        let knownButUnused = found.subtracting(expected).subtracting(novel)
        for uuid in novel {
            log(4, .warn, "Novel UUID (not in APK v1.4.0 reference map): \(uuid) — may be a newer-firmware addition")
        }
        if !knownButUnused.isEmpty {
            log(4, .info, "\(knownButUnused.count) known characteristic(s) discovered but not exercised by this diagnostic")
        }
        if missing.isEmpty && ok {
            let maxWithResp = peripheral?.maximumWriteValueLength(for: .withResponse) ?? 0
            let maxWithoutResp = peripheral?.maximumWriteValueLength(for: .withoutResponse) ?? 0
            log(4, .info, "MTU-based write limits: .withResponse=\(maxWithResp) bytes, .withoutResponse=\(maxWithoutResp) bytes")
            setStatus(4, .pass, detail: "\(found.count) chars found, all expected present")
        } else if !missing.isEmpty {
            let names = missing.map { MirrorUUIDs.friendlyNames[$0] ?? $0.uuidString }.joined(separator: ", ")
            log(4, .error, "Missing expected characteristics: \(names)")
            setStatus(4, .fail, detail: "Missing: \(names)")
        } else {
            log(4, .error, "Discovery timeout")
            setStatus(4, .fail, detail: "Characteristic discovery timed out")
        }
    }

    private func stepReadFriendlyName() async {
        guard let char = chars[MirrorUUIDs.mirrorFriendlyName] else {
            setStatus(5, .fail, detail: "mirrorFriendlyName characteristic not found — run step 4 first")
            return
        }
        log(5, .info, "readValue for mirrorFriendlyName")
        let (data, err) = await readChar(char)
        if let err {
            log(5, .error, "Read error: \(err.localizedDescription)")
            setStatus(5, .fail, detail: err.localizedDescription)
            return
        }
        guard let data, let name = String(data: data, encoding: .utf8), !name.isEmpty else {
            log(5, .error, "Value empty or not valid UTF-8. Raw: \(data?.hexString ?? "nil")")
            setStatus(5, .fail, detail: "Not valid UTF-8 or empty")
            return
        }
        log(5, .info, "mirrorFriendlyName = \"\(name)\"")
        setStatus(5, .pass, detail: "\"\(name)\"")
    }

    private func stepReadBatteryLevel() async {
        guard let char = chars[MirrorUUIDs.deviceBattery] else {
            setStatus(6, .fail, detail: "deviceBattery (= scaleBattery) not found — run step 4 first")
            return
        }
        log(6, .info, "readValue for deviceBattery")
        let (data, err) = await readChar(char)
        if let err {
            log(6, .error, "Read error: \(err.localizedDescription)")
            setStatus(6, .fail, detail: err.localizedDescription)
            return
        }
        guard let data, let byte = data.first else {
            log(6, .error, "Empty value")
            setStatus(6, .fail, detail: "Empty value")
            return
        }
        if byte > 100 {
            log(6, .warn, "Battery byte = \(byte) — out of 0-100 range, suspicious")
        } else {
            log(6, .info, "Battery = \(byte)%")
        }
        setStatus(6, byte <= 100 ? .pass : .fail, detail: "\(byte)%")
    }

    private func stepReadDeviceHash() async {
        guard let char = chars[MirrorUUIDs.deviceHash] else {
            setStatus(7, .fail, detail: "deviceHash not found — run step 4 first")
            return
        }
        log(7, .info, "readValue for deviceHash")
        let (data, err) = await readChar(char)
        if let err {
            log(7, .error, "Read error: \(err.localizedDescription)")
            setStatus(7, .fail, detail: err.localizedDescription)
            return
        }
        guard let data, !data.isEmpty else {
            log(7, .error, "Empty value")
            setStatus(7, .fail, detail: "Empty")
            return
        }
        let hex = data.hexString
        log(7, .info, "deviceHash = \(hex)")
        setStatus(7, .pass, detail: hex.prefix(16) + "…")
    }

    private func stepReadWifiStatus() async {
        guard let char = chars[MirrorUUIDs.wifiConnectionStatus] else {
            setStatus(8, .fail, detail: "wifiConnectionStatus not found — run step 4 first")
            return
        }
        log(8, .info, "readValue for wifiConnectionStatus")
        let (data, err) = await readChar(char)
        if let err {
            log(8, .error, "Read error: \(err.localizedDescription)")
            setStatus(8, .fail, detail: err.localizedDescription)
            return
        }
        guard let data, let byte = data.first else {
            log(8, .error, "Empty value")
            setStatus(8, .fail, detail: "Empty")
            return
        }
        if let status = WifiConnectionStatus(rawValue: byte) {
            log(8, .info, "wifiConnectionStatus byte=\(byte) → .\(status.name)")
            setStatus(8, .pass, detail: ".\(status.name) (0x\(String(byte, radix: 16)))")
        } else {
            log(8, .warn, "wifiConnectionStatus byte=\(byte) — not a known WifiConnectionStatus case")
            setStatus(8, .fail, detail: "Unknown value 0x\(String(byte, radix: 16))")
        }
    }

    private func stepSubscribeNotifications() async {
        let uuids: [CBUUID] = [
            MirrorUUIDs.scanState, MirrorUUIDs.scanError,
            MirrorUUIDs.mirrorInternalState, MirrorUUIDs.mirrorError,
            MirrorUUIDs.scaleConnectionState, MirrorUUIDs.deviceBattery,
            MirrorUUIDs.wifiConnectionStatus,
        ]
        var failed: [String] = []
        var subscribed = 0
        var skipped: [String] = []
        for uuid in uuids {
            let name = MirrorUUIDs.friendlyNames[uuid] ?? uuid.uuidString
            guard let char = chars[uuid] else {
                log(9, .warn, "Characteristic \(name) not in chars map — skipping")
                failed.append(name)
                continue
            }
            guard char.properties.contains(.notify) else {
                log(9, .info, "\(name): no .notify property on this firmware — skipping (read-only)")
                skipped.append(name)
                continue
            }
            log(9, .info, "setNotifyValue(true) for \(name)")
            let err = await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
                notifyStateContinuation = cont
                peripheral?.setNotifyValue(true, for: char)
                Task {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if let c = self.notifyStateContinuation {
                        self.notifyStateContinuation = nil
                        c.resume(returning: nil)
                    }
                }
            }
            if let err {
                log(9, .error, "\(name): notify failed — \(err.localizedDescription)")
                failed.append(name)
            } else {
                log(9, .info, "\(name): notify enabled")
                subscribed += 1
            }
        }
        let skippedSuffix = skipped.isEmpty ? "" : " (\(skipped.count) skipped: read-only)"
        if failed.isEmpty {
            setStatus(9, .pass, detail: "\(subscribed)/\(uuids.count) subscribed\(skippedSuffix)")
        } else {
            setStatus(9, .fail, detail: "Failed: \(failed.joined(separator: ", "))\(skippedSuffix)")
        }
    }

    private func stepScaleConnected() async {
        guard let char = chars[MirrorUUIDs.scaleConnectionState] else {
            setStatus(10, .fail, detail: "scaleConnectionState not found — run step 4 first")
            return
        }
        log(10, .info, "readValue for scaleConnectionState")
        let (data, err) = await readChar(char)
        if let err {
            log(10, .error, "Read error: \(err.localizedDescription)")
            setStatus(10, .fail, detail: err.localizedDescription)
            return
        }
        guard let data, let byte = data.first else {
            log(10, .error, "Empty value")
            setStatus(10, .fail, detail: "Empty value")
            return
        }
        guard let state = ScaleConnectionState(rawValue: byte) else {
            log(10, .error, "Unknown scale state byte: \(byte)")
            setStatus(10, .fail, detail: "Unknown value 0x\(String(byte, radix: 16))")
            return
        }
        log(10, .info, "scaleConnectionState = .\(state.name)")
        switch state {
        case .connected:
            setStatus(10, .pass, detail: ".connected — scale paired and online")
        case .disconnected:
            setStatus(10, .fail, detail: "Scale disconnected — power it on, step on it to wake, and ensure it's within BLE range of the mirror. If never paired, a pair-mirror-and-scale flow is required (not yet implemented).")
        case .invalid:
            setStatus(10, .fail, detail: ".invalid (0) — mirror reports the scale state isn't initialised. Power-cycle the mirror.")
        }
    }

    private func stepStartListener() async {
        deviceIP = Self.localIPAddress() ?? "unknown"

        // If bootstrapListener() at app launch already bound a port, wait briefly
        // for NWListener.state to settle to .ready and just verify.
        if listener != nil {
            for _ in 0..<6 {
                if listenerReady {
                    log(11, .info, "Listener already running on port \(listenerPort) (auto-started at app launch)")
                    log(11, .info, "Device IP (en0): \(deviceIP)")
                    setStatus(11, .pass, detail: "port \(listenerPort) — \(deviceIP):\(listenerPort) (auto-started)")
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            log(11, .warn, "Auto-started listener still not .ready after 3s — falling through to re-bind")
        }

        for candidate in [7777, 7778, 7779] {
            do {
                try startListener(port: candidate)
                listenerPort = candidate
                log(11, .info, "NWListener started on port \(candidate)")
                log(11, .info, "Device IP (en0): \(deviceIP)")
                try? await Task.sleep(nanoseconds: 500_000_000)
                if listenerReady {
                    setStatus(11, .pass, detail: "port \(candidate) — \(deviceIP):\(candidate)")
                    return
                }
            } catch {
                log(11, .warn, "Port \(candidate) failed: \(error.localizedDescription)")
            }
        }
        setStatus(11, .fail, detail: "Could not bind any of 7777/7778/7779")
    }

    private func stepSelfTestListener() async {
        guard listenerReady else {
            setStatus(12, .fail, detail: "Listener not running — run step 11 first")
            return
        }
        let urlString = "http://127.0.0.1:\(listenerPort)/health"
        log(12, .info, "GET \(urlString)")
        do {
            let (data, response) = try await URLSession.shared.data(from: URL(string: urlString)!)
            guard let http = response as? HTTPURLResponse else {
                setStatus(12, .fail, detail: "Not an HTTP response")
                return
            }
            let body = String(data: data, encoding: .utf8) ?? "(binary)"
            log(12, .info, "HTTP \(http.statusCode) body=\(body)")
            if http.statusCode == 200 && body.contains("\"ok\"") {
                setStatus(12, .pass, detail: "200 {\"status\":\"ok\"}")
            } else {
                setStatus(12, .fail, detail: "HTTP \(http.statusCode) — body: \(body)")
            }
        } catch {
            log(12, .error, "Request failed: \(error.localizedDescription)")
            setStatus(12, .fail, detail: error.localizedDescription)
        }
    }

    // Step 13 is now a precondition check: read wifiConnectionStatus and pass if .connected.
    // Configuration happens out-of-band via the WiFi Setup toolbar button (WifiSetupSheet),
    // which lets the user pick from the discovered SSID list and enter a password at runtime.
    // Credentials never touch source — that mattered when this codebase went open-source.
    private func stepCheckWifiConnected() async {
        guard let statusChar = chars[MirrorUUIDs.wifiConnectionStatus] else {
            setStatus(13, .fail, detail: "wifiConnectionStatus not found — run step 4 first")
            return
        }
        let (data, err) = await readChar(statusChar)
        if let err {
            log(13, .error, "Read failed: \(err.localizedDescription)")
            setStatus(13, .fail, detail: err.localizedDescription)
            return
        }
        guard let byte = data?.first else {
            log(13, .error, "Empty read")
            setStatus(13, .fail, detail: "Empty read")
            return
        }
        let name = WifiConnectionStatus(rawValue: byte)?.name ?? "unknown(\(byte))"
        log(13, .info, "wifiConnectionStatus = .\(name) (0x\(String(byte, radix: 16)) = \(byte) dec)")
        if byte == WifiConnectionStatus.connected.rawValue {
            setStatus(13, .pass, detail: ".connected — mirror has WiFi, scan can proceed")
        } else {
            setStatus(13, .fail, detail: ".\(name) — tap the WiFi (toolbar) button to configure, then re-run")
        }
    }

    // MARK: - Public WiFi setup methods (called from WifiSetupSheet)

    /// Issue Command.getWifiNetworks (0x31), then read wifiNumNetworks, then loop SSID reads.
    /// Same protocol as step 14 — factored out so the WifiSetupSheet can refresh the list
    /// independently. Network listing format is `index/SSID/security/signal`.
    func discoverWifiNetworks() async -> Result<[DiscoveredWifiNetwork], Error> {
        globalLog.append(LogLine(timestamp: .now, level: .info,
            message: "WiFi discovery: starting (0x31 → wifiNumNetworks → loop wifiNetworkSSIDEnum)"))

        guard let actionChar = chars[MirrorUUIDs.scannerAction],
              let numChar = chars[MirrorUUIDs.wifiNumNetworks],
              let ssidChar = chars[MirrorUUIDs.wifiNetworkSSIDEnum] else {
            let msg = "WiFi discovery: required characteristics not in chars map — run step 4 first"
            globalLog.append(LogLine(timestamp: .now, level: .error, message: msg))
            return .failure(NSError(domain: "DebugChecklistView", code: 2,
                userInfo: [NSLocalizedDescriptionKey: msg]))
        }

        globalLog.append(LogLine(timestamp: .now, level: .info,
            message: "WiFi discovery: writing 0x31 (getWifiNetworks) to scannerAction"))
        if let e = await writeChar(actionChar, data: Data([MirrorUUIDs.Command.getWifiNetworks.rawValue])) {
            globalLog.append(LogLine(timestamp: .now, level: .error,
                message: "WiFi discovery: 0x31 write failed: \(e.localizedDescription)"))
            return .failure(e)
        }
        globalLog.append(LogLine(timestamp: .now, level: .info,
            message: "WiFi discovery: 0x31 write OK"))

        globalLog.append(LogLine(timestamp: .now, level: .info,
            message: "WiFi discovery: reading wifiNumNetworks"))
        let (numData, numErr) = await readChar(numChar)
        if let numErr {
            globalLog.append(LogLine(timestamp: .now, level: .error,
                message: "WiFi discovery: wifiNumNetworks read failed: \(numErr.localizedDescription)"))
            return .failure(numErr)
        }
        let numHex = numData.map { $0.map { String(format: "%02x", $0) }.joined(separator: " ") } ?? "nil"
        let count = numData?.first ?? 0
        globalLog.append(LogLine(timestamp: .now, level: .info,
            message: "WiFi discovery: wifiNumNetworks raw=[\(numHex)] count=\(count) dec"))
        guard count > 0 else {
            globalLog.append(LogLine(timestamp: .now, level: .warn,
                message: "WiFi discovery: count is 0 — mirror sees no SSIDs (or hasn't populated the list yet)"))
            return .success([])
        }

        var networks: [DiscoveredWifiNetwork] = []
        for i in 0..<Int(count) {
            let (ssidData, ssidErr) = await readChar(ssidChar)
            if let ssidErr {
                globalLog.append(LogLine(timestamp: .now, level: .warn,
                    message: "WiFi discovery: SSID[\(i)] read failed: \(ssidErr.localizedDescription)"))
                continue
            }
            guard let ssidData, !ssidData.isEmpty else {
                globalLog.append(LogLine(timestamp: .now, level: .warn,
                    message: "WiFi discovery: SSID[\(i)] empty/nil"))
                continue
            }
            let ssidHex = ssidData.map { String(format: "%02x", $0) }.joined(separator: " ")
            // Mirror sends each SSID as an 81-byte fixed-width buffer holding a C-string,
            // null-padded after the format payload. Strip the trailing NULs before parsing —
            // .whitespacesAndNewlines doesn't include 0x00, so a plain trimmingCharacters
            // call leaves them in and breaks the final Int() of the signal field.
            let cString = Data(ssidData.prefix(while: { $0 != 0 }))
            let raw = String(data: cString, encoding: .utf8) ?? ""
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            globalLog.append(LogLine(timestamp: .now, level: .info,
                message: "WiFi discovery: SSID[\(i)] (\(ssidData.count) bytes, \(cString.count) before NUL padding) raw=[\(ssidHex)] str=\"\(trimmed)\""))
            // Format: "index/SSID/security/signal" — SSID may contain slashes, so split with maxSplits=3
            let parts = trimmed.split(separator: "/", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 4,
                  let idx = Int(parts[0].trimmingCharacters(in: .whitespaces)),
                  let signal = Int(parts[3].trimmingCharacters(in: .whitespaces)) else {
                globalLog.append(LogLine(timestamp: .now, level: .warn,
                    message: "WiFi discovery: SSID[\(i)] parse failed (expected index/SSID/security/signal)"))
                continue
            }
            networks.append(DiscoveredWifiNetwork(
                mirrorIndex: idx,
                ssid: parts[1],
                security: parts[2],
                signal: signal
            ))
        }
        globalLog.append(LogLine(timestamp: .now, level: .info,
            message: "WiFi discovery: parsed \(networks.count) network(s) from \(count) advertised"))
        return .success(networks)
    }

    /// Write the credential payload to wifiSetSSID per APK NakedV1ConnectToNetworkOperation,
    /// then poll wifiConnectionStatus every 2s for up to 30s, watching for .connected
    /// (success) or .configuredBadAuth (wrong password — surface explicitly).
    func connectToWifi(ssid: String, security: String, password: String) async -> WifiConnectionResult {
        guard let setSSIDChar = chars[MirrorUUIDs.wifiSetSSID],
              let statusChar  = chars[MirrorUUIDs.wifiConnectionStatus] else {
            return .missingChars
        }
        let payload = "\(ssid)/\(security)/\(password)"
        let logLine = LogLine(timestamp: .now, level: .info,
            message: "WiFi setup: writing \"\(ssid)/\(security)/<password>\" (\(payload.utf8.count) bytes) to wifiSetSSID")
        globalLog.append(logLine)

        if let e = await writeChar(setSSIDChar, data: Data(payload.utf8)) {
            globalLog.append(LogLine(timestamp: .now, level: .error,
                message: "WiFi setup: wifiSetSSID write failed: \(e.localizedDescription)"))
            return .writeError(e.localizedDescription)
        }
        globalLog.append(LogLine(timestamp: .now, level: .info,
            message: "WiFi setup: wifiSetSSID write OK — polling wifiConnectionStatus (2s × 15)"))

        var lastSeen: WifiConnectionStatus?
        for i in 1...15 {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let (data, _) = await readChar(statusChar)
            guard let byte = data?.first else { continue }
            let status = WifiConnectionStatus(rawValue: byte)
            if let status { lastSeen = status }
            globalLog.append(LogLine(timestamp: .now, level: .info,
                message: "WiFi setup poll \(i)/15: wifiConnectionStatus = .\(status?.name ?? "unknown(\(byte))") (0x\(String(byte, radix: 16)) = \(byte) dec)"))
            if byte == WifiConnectionStatus.connected.rawValue { return .connected }
            if byte == WifiConnectionStatus.configuredBadAuth.rawValue { return .badAuth }
        }
        return .timedOut(lastSeen: lastSeen)
    }

    private func stepRequestWifiNetworks() async {
        log(14, .info, "Calling discoverWifiNetworks() (write 0x31, read count, loop SSIDs)")
        let result = await discoverWifiNetworks()
        switch result {
        case .failure(let e):
            log(14, .error, "discoverWifiNetworks failed: \(e.localizedDescription)")
            setStatus(14, .fail, detail: e.localizedDescription)
        case .success(let networks):
            for n in networks {
                log(14, .info, "Network \(n.mirrorIndex): \(n.ssid) (security=\(n.security), signal=\(n.signal)%)")
            }
            if networks.isEmpty {
                setStatus(14, .pass, detail: "0 networks — round-trip OK, mirror sees no SSIDs")
            } else {
                setStatus(14, .pass, detail: "\(networks.count) network(s) — \(networks.first?.ssid ?? "")")
            }
        }
    }

    // MARK: - Step 15: Mock cloud reachable
    //
    // Pre-flight from the iPhone's perspective: confirm the LAN setup
    // (M2 Max up, mock_cloud.py running on 443, our cert + /etc/hosts
    // wiring works) before we waste 2+ minutes of pipeline time on a
    // scan that'll just timeout at the cloud step. Hits the same
    // /hardware/me endpoint the coordinator pings, validates the
    // response shape.

    private func stepCloudReachable() async {
        let host = Self.mockCloudHost
        let url = URL(string: "https://\(host)/hardware/me")!
        log(15, .info, "GET \(url.absoluteString) (5s timeout, self-signed cert trusted via delegate)")

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let delegate = AllowSelfSignedSessionDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse else {
                setStatus(15, .fail, detail: "No HTTPURLResponse"); return
            }
            log(15, .info, "HTTP \(http.statusCode), \(data.count) bytes")
            guard http.statusCode == 200 else {
                setStatus(15, .fail, detail: "HTTP \(http.statusCode) from mock cloud"); return
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let coordStatus = json["coordinatorStatus"] as? String else {
                setStatus(15, .fail, detail: "Response missing coordinatorStatus — mock cloud running an old shape?"); return
            }
            let needsOobe = json["needsOobe"] as? Int ?? -1
            log(15, .info, "Mock cloud OK: coordinatorStatus=\(coordStatus), needsOobe=\(needsOobe)")
            setStatus(15, .pass, detail: "Mock at \(host) is up · coordinatorStatus=\(coordStatus)")
        } catch {
            log(15, .error, "Request failed: \(error.localizedDescription)")
            setStatus(15, .fail, detail: "Could not reach \(host) — is `mock-cloud` running on the M2?")
        }
    }

    private func stepDryRunScan() async {
        guard let scanStateChar = chars[MirrorUUIDs.scanState],
              let actionChar = chars[MirrorUUIDs.scannerAction],
              let cloudTokenChar = chars[MirrorUUIDs.cloudToken] else {
            setStatus(16, .fail, detail: "Missing BLE characteristics (scanState / scannerAction / cloudToken) — run steps 4 and 11 first")
            return
        }
        guard listenerReady else {
            setStatus(16, .fail, detail: "Listener not running — run step 11 first")
            return
        }
        guard deviceIP != "unknown" else {
            setStatus(16, .fail, detail: "Could not determine device IP")
            return
        }

        // This step requires manual confirmation — we surface it through a flag the UI watches.
        // The actual execution is triggered by confirmDryRun().
        setStatus(16, .running, detail: "Waiting for manual confirmation in UI")
        log(16, .info, "Dry run requires user confirmation — tap 'Confirm Scan' in the step row")

        _ = await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            dryRunConfirmationContinuation = cont
        }

        // =====================================================================
        // Pre-flight: mirrorExternalState (DeviceState) precondition gate.
        //
        // Per APK ScanInitiationPresenter.checkMirrorState (line 304-359) and
        // Ref/SCAN_WORKFLOW.md: the Android app reads this characteristic BEFORE
        // any scan action and only proceeds if DeviceState is IDLE or INVALID.
        // Anything else dispatches a specific error and skips alignScale.
        //
        // Our previous step-15 implementation jumped to alignScale based only on
        // scanState being .invalid — a different characteristic entirely. The
        // mirror was rejecting the action at the device-state layer and producing
        // scanState → .error with no accompanying scanError. This gate is what
        // we'd been missing.
        // =====================================================================
        if !(await preflightDeviceState()) {
            return  // status already set inside preflightDeviceState
        }

        // Pre-flight read of scanState — informational only now. The DeviceState gate
        // above is the authoritative precondition; scanState can be any value at this
        // point so long as DeviceState was IDLE/INVALID.
        let (preData, preErr) = await readChar(scanStateChar)
        if let preErr {
            log(16, .warn, "Pre-flight scanState read failed: \(preErr.localizedDescription)")
        } else if let preByte = preData?.first {
            let preName = ScanState(rawValue: preByte)?.name ?? "unknown(\(preByte))"
            log(16, .info, "Pre-flight scanState = .\(preName) (0x\(String(preByte, radix: 16)))")
        }

        // Pre-flight read of scanError — also informational. The mirror's notification
        // model only fires on change, so a stale value from a prior run won't reach
        // us via the subscribe path. Reading explicitly here surfaces it.
        if let scanErrChar = chars[MirrorUUIDs.scanError] {
            let (data, _) = await readChar(scanErrChar)
            if let byte = data?.first {
                let isSentinel = (byte == ScanError.invalid.rawValue || byte == ScanError.noError.rawValue)
                log(16, .info, "Pre-flight scanError = \(ScanError.describe(byte)) (0x\(String(byte, radix: 16))\(isSentinel ? ", sentinel — not an error" : ""))")
            }
        }

        // Pre-flight wifiConnectionStatus check. Even with DeviceState=IDLE, the mirror
        // will reject scan actions with .noScannerWifi if WiFi isn't connected.
        if let wifiChar = chars[MirrorUUIDs.wifiConnectionStatus] {
            let (wifiData, _) = await readChar(wifiChar)
            if let wifiByte = wifiData?.first {
                let wifiName = WifiConnectionStatus(rawValue: wifiByte)?.name ?? "unknown(\(wifiByte))"
                log(16, .info, "Pre-flight wifiConnectionStatus = .\(wifiName) (0x\(String(wifiByte, radix: 16)))")
                if wifiByte != WifiConnectionStatus.connected.rawValue {
                    log(16, .error, "Mirror has no WiFi. The mirror requires .connected before any scan-related action will succeed (alignScale will respond with scanError = .noScannerWifi). Configure WiFi first — see step 14 for the SSID list.")
                    setStatus(16, .fail, detail: "Mirror wifiConnectionStatus = .\(wifiName); needs .connected. No writes attempted.")
                    return
                }
            }
        }

        // Register notification callbacks BEFORE writing the actions. The mirror has been
        // observed to emit scanError within ~90 ms of receiving an action byte; if the
        // callbacks aren't registered yet, the notification is logged generically but
        // never feeds the dry-run wait, and we end up with a misleading 90-second timeout
        // when the mirror actually responded immediately.
        var lastScanError: UInt8?
        var sawAnyScanState = false
        // Holds the writes-issuing Task so callbacks can cancel it on early-resume.
        // Without this, writes Task continues through init/cloudToken after .error
        // already fired, generating downstream .processorBusy noise.
        var writesTask: Task<Void, Never>?

        let result = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            var done = false
            scanStateNotifCallback = { state in
                sawAnyScanState = true
                guard !done else { return }
                self.log(16, .info, "scanState → .\(state.name)")
                // User-facing signals matching the official app's per-state UX
                // (see ScanInitiationPresenter.handleScanState + the rol_* Lottie
                // animation names, e.g. rol_phone_down_step_up at
                // waitingForWeight, rol_countdown at countDown).
                switch state {
                case .waitingForWeight:
                    self.pendingUserAction = "Put your phone down and step up on the scale"
                    UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                case .countDown:
                    self.pendingUserAction = "Wide stance, arms straight (thumb-width from body), fists clenched. Hold still."
                    UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                case .scanning:
                    self.pendingUserAction = "Scanning — stay still, the scale will rotate"
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                case .waitStepOff:
                    self.pendingUserAction = "Step off the scale"
                    UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                case .postCheck:
                    self.pendingUserAction = "Checking for errors…"
                default:
                    self.pendingUserAction = nil
                }
                if state == .complete {
                    done = true
                    writesTask?.cancel()
                    self.scanStateNotifCallback = nil
                    self.scanErrorNotifCallback = nil
                    cont.resume(returning: "scanState=.complete")
                    // Fetch the measurements that the mirror just shipped
                    // to the mock cloud, so the results card can render
                    // them inline with the step's PASS state.
                    Task { @MainActor in
                        self.lastScanSummary = await self.fetchLatestScanSummary()
                        if let s = self.lastScanSummary {
                            self.log(16, .info, "Mock cloud summary: \(s.regionCount) regions, bodyfat=\(String(format: "%.1f", s.bodyfat))%")
                        } else {
                            self.log(16, .warn, "Mock cloud /inbox summary fetch failed (scan still succeeded on the mirror)")
                        }
                    }
                } else if state == .error {
                    done = true
                    writesTask?.cancel()
                    self.scanStateNotifCallback = nil
                    self.scanErrorNotifCallback = nil
                    cont.resume(returning: nil)
                }
            }
            scanErrorNotifCallback = { errByte in
                lastScanError = errByte
                // Per APK ScanInitiationPresenter.onScanErrorReceived (line 1019-1040):
                // ScanError.INVALID (0) is the reset sentinel ("no active error"); NO_ERROR (1)
                // is the explicit "no error condition" value. Neither is a failure mode — log
                // at INFO. All other values are warnings (potentially-terminal conditions).
                let isSentinel = (errByte == ScanError.invalid.rawValue || errByte == ScanError.noError.rawValue)
                self.log(16, isSentinel ? .info : .warn,
                    "scanError → \(ScanError.describe(errByte)) (0x\(String(errByte, radix: 16))\(isSentinel ? ", sentinel" : ""))")
                // Hard-fail fast on terminal errors that won't resolve by themselves.
                let terminal: Set<UInt8> = [
                    ScanError.noScannerWifi.rawValue,        // 17 (0x11)
                    ScanError.noCloudConnectivity.rawValue,  // 18 (0x12)
                    ScanError.scaleNotDetected.rawValue,     // 2
                ]
                if terminal.contains(errByte), !done {
                    done = true
                    writesTask?.cancel()
                    self.scanStateNotifCallback = nil
                    self.scanErrorNotifCallback = nil
                    self.postReceivedCallback = nil
                    cont.resume(returning: nil)
                }
            }
            postReceivedCallback = {
                guard !done else { return }
                done = true
                writesTask?.cancel()
                self.postReceivedCallback = nil
                cont.resume(returning: "POST received by listener")
            }

            // Issue the writes from a Task — closure-bodies of withCheckedContinuation
            // can't await directly. The callbacks above are already armed, so any
            // notifications the mirror emits during/after the writes will be captured.
            //
            // Order per APK ScanInitiationPresenter:
            //   1. alignScale (0x35)         — mirror physically aligns the scale
            //   2. initDeviceForScan (0x32)  — start the scan state machine
            //   3. write scanToken (884811AA) — per APK semantic, this is an opaque
            //      auth token, NOT an upload URL. The mirror's upload endpoint is
            //      hardcoded to api.nakedfit.net in firmware. See Ref/SCAN_WORKFLOW.md.
            //      We write a local-listener URL here as a placeholder so the byte
            //      exchange happens, but the mirror will treat it as a token string —
            //      no redirect happens.
            //
            // The Task body checks Task.isCancelled between operations so an early
            // resume (e.g., scanState → .error fires) tears down the in-flight write
            // sequence instead of poking a wedged mirror with init/cloudToken writes
            // that just generate .processorBusy noise.
            writesTask = Task {
                // 1. alignScale (0x35)
                if Task.isCancelled { return }
                self.log(16, .info, "Step 1/3: writing Command.alignScale (0x35) to scannerAction")
                if let e = await self.writeChar(actionChar, data: Data([MirrorUUIDs.Command.alignScale.rawValue])) {
                    if !done {
                        done = true
                        self.scanStateNotifCallback = nil; self.scanErrorNotifCallback = nil; self.postReceivedCallback = nil
                        cont.resume(returning: "WRITE_FAIL:alignScale: \(e.localizedDescription)")
                    }
                    return
                }
                // Gate the alignScale → init transition on a manual tap from
                // the user, matching the official Naked iOS app
                // (ScaleAlignFragment.onContinueClick — see Ref/SCAN_WORKFLOW.md).
                // The FW finishes the scale's internal homing in ~3s, but
                // the laser / ROL align pattern stays on as long as the
                // mirror is in scanState=.alignScale waiting for init. That
                // makes this an effective "verify your setup" step.
                self.log(16, .info, "Mirror is in scanState=.alignScale (laser + ROL align pattern on). Tap 'Aligned, continue' when ready to write init.")
                let confirmed = await withCheckedContinuation { (cc: CheckedContinuation<Bool, Never>) in
                    Task { @MainActor in self.alignmentConfirmContinuation = cc }
                }
                if Task.isCancelled || !confirmed {
                    self.log(16, .info, "Writes Task cancelled before init — mirror surfaced result early")
                    return
                }

                // 2. initDeviceForScan (0x32)
                self.log(16, .info, "Step 2/3: writing Command.initDeviceForScan (0x32) to scannerAction")
                if let e = await self.writeChar(actionChar, data: Data([MirrorUUIDs.Command.initDeviceForScan.rawValue])) {
                    if !done {
                        done = true
                        self.scanStateNotifCallback = nil; self.scanErrorNotifCallback = nil; self.postReceivedCallback = nil
                        cont.resume(returning: "WRITE_FAIL:initDeviceForScan: \(e.localizedDescription)")
                    }
                    return
                }
                if Task.isCancelled {
                    self.log(16, .info, "Writes Task cancelled before scanToken — mirror surfaced result early")
                    return
                }

                // 3. Write scanToken (884811AA). See block comment above — this is an
                // opaque auth token per APK semantics, not an upload-URL redirect.
                let scanId = "d\(Int(Date().timeIntervalSince1970) % 100000)"
                let tokenPayload = "http://\(self.deviceIP):\(self.listenerPort)/upload/\(scanId)"
                let maxWrite = self.peripheral?.maximumWriteValueLength(for: .withResponse) ?? 0
                self.log(16, .info, "Step 3/3: writing scanToken (\(tokenPayload.utf8.count) bytes / MTU \(maxWrite)) — APK semantic: opaque auth token, NOT a redirect URL. Mirror's upload destination is hardcoded to api.nakedfit.net (see Ref/SCAN_WORKFLOW.md, Scenario C). Payload: \(tokenPayload)")
                if tokenPayload.utf8.count > maxWrite {
                    if !done {
                        done = true
                        self.scanStateNotifCallback = nil; self.scanErrorNotifCallback = nil; self.postReceivedCallback = nil
                        cont.resume(returning: "WRITE_FAIL:scanToken too long for MTU: \(tokenPayload.utf8.count) > \(maxWrite)")
                    }
                    return
                }
                if let e = await self.writeChar(cloudTokenChar, data: Data(tokenPayload.utf8)) {
                    if !done {
                        done = true
                        self.scanStateNotifCallback = nil; self.scanErrorNotifCallback = nil; self.postReceivedCallback = nil
                        cont.resume(returning: "WRITE_FAIL:scanToken: \(e.localizedDescription)")
                    }
                    return
                }
                self.log(16, .info, "Scan initiated (alignScale → init → scanToken). Monitoring scanState notifications and HTTP POSTs for 240s.")
            }

            Task {
                // 240s window — empirically the full BLE flow including the
                // on-device CV pipeline (UNDISTORTION → SLAM_LIGHT → DSR2 →
                // POSTPROCESS → BODY_MEAS → BODY_FAT) takes ~105s after
                // alignScale, so 90s was timing out before `.complete` and
                // mislabelling successful runs as errors.
                try? await Task.sleep(nanoseconds: 240_000_000_000)
                guard !done else { return }
                done = true
                writesTask?.cancel()
                self.scanStateNotifCallback = nil
                self.scanErrorNotifCallback = nil
                self.postReceivedCallback = nil
                cont.resume(returning: nil)
            }
        }

        // Belt-and-braces: ensure the writes Task is torn down regardless of which
        // branch resumed the continuation. The post-wait scanState read that used
        // to live here was removed — it produced confusingly-racy values right
        // after .error notifications, and the notifications carry the state info
        // directly. If we need post-mortem state, re-run the diagnostic.
        writesTask?.cancel()
        pendingUserAction = nil

        if let r = result {
            if let body = r.split(separator: ":", maxSplits: 1).first, body == "WRITE_FAIL" {
                let detail = String(r.dropFirst("WRITE_FAIL:".count))
                log(16, .error, "Pre-wait write failure: \(detail)")
                setStatus(16, .fail, detail: detail)
            } else {
                log(16, .info, "Success: \(r)")
                setStatus(16, .pass, detail: r)
            }
        } else if let err = lastScanError {
            let label = ScanError.describe(err)
            let isSentinel = (err == ScanError.invalid.rawValue || err == ScanError.noError.rawValue)
            if isSentinel {
                // scanState reached .error but no real scanError byte was set — that
                // pattern means the rejection came from the device-state layer
                // (mirrorExternalState / DeviceState), not the scan state machine.
                // Our DeviceState pre-flight should have caught this; if we hit this
                // branch, DeviceState was IDLE/INVALID at pre-flight time but the
                // mirror's state shifted before alignScale landed.
                log(16, .error, "scanState reached .error with only sentinel scanError=\(label) — the rejection is at the device-state layer. Re-read mirrorExternalState / mirrorError for specifics, or power-cycle the mirror.")
                setStatus(16, .fail, detail: "scanState=.error with sentinel scanError=\(label); sawAnyScanState=\(sawAnyScanState). Device-state rejection — re-run pre-flight.")
            } else {
                log(16, .error, "Mirror surfaced scanError = \(label) within 90s; no .complete reached")
                setStatus(16, .fail, detail: "scanError=\(label); sawAnyScanState=\(sawAnyScanState)")
            }
        } else {
            log(16, .error, "No notifications resolved within 90s. sawAnyScanState=\(sawAnyScanState)")
            setStatus(16, .fail, detail: "Timeout — no scan progress (sawAnyScanState=\(sawAnyScanState))")
        }
    }

    /// Pre-flight: read `mirrorExternalState` (`82B0745A` / DeviceState enum) and bail
    /// with a specific failure if the device-level state doesn't permit a scan to start.
    /// Returns `true` if the caller should proceed, `false` if `setStatus(16, .fail, …)`
    /// has already been called.
    ///
    /// Per APK ScanInitiationPresenter.checkMirrorState (line 304-359) and
    /// Ref/SCAN_WORKFLOW.md. Permissive on read failures so a missing read doesn't
    /// regress to "everything fails" — we trust the downstream callbacks to surface
    /// any issue if the gate read can't run.
    private func preflightDeviceState() async -> Bool {
        guard let extChar = chars[MirrorUUIDs.mirrorExternalState] else {
            log(16, .warn, "mirrorExternalState char not in chars map — skipping DeviceState gate (run step 4 first). Proceeding without precondition check.")
            return true
        }
        let (data, err) = await readChar(extChar)
        if let err {
            log(16, .warn, "Pre-flight mirrorExternalState read failed: \(err.localizedDescription) — proceeding without DeviceState gate")
            return true
        }
        guard let byte = data?.first else {
            log(16, .warn, "Pre-flight mirrorExternalState returned empty data — proceeding without DeviceState gate")
            return true
        }
        let state = DeviceState(rawValue: byte)
        let stateName = state?.name ?? "unknown(\(byte))"
        log(16, .info, "Pre-flight mirrorExternalState = .\(stateName) (0x\(String(byte, radix: 16)) = \(byte) dec)")

        if let state, state.permitsScanStart {
            return true
        }

        // DeviceState says no. Per APK, branch on the specific value.
        switch state {
        case .error:
            // Read mirrorError for specifics.
            var mirrorErrLabel = "(mirrorError char unavailable)"
            if let errChar = chars[MirrorUUIDs.mirrorError] {
                let (errData, errReadErr) = await readChar(errChar)
                if let errReadErr {
                    mirrorErrLabel = "(mirrorError read failed: \(errReadErr.localizedDescription))"
                } else if let errByte = errData?.first {
                    let errEnum = MirrorError(rawValue: errByte)
                    mirrorErrLabel = ".\(errEnum?.name ?? "unknown(\(errByte))") (0x\(String(errByte, radix: 16)))"
                }
            }
            log(16, .error, "DeviceState = .error. mirrorError = \(mirrorErrLabel). Per APK ScanInitiationPresenter.getMirrorError (line 529-545), this is the device-level error state; alignScale will be rejected. Power-cycle the mirror to clear.")
            setStatus(16, .fail, detail: "DeviceState=.error, mirrorError=\(mirrorErrLabel)")
        case .busy:
            log(16, .error, "DeviceState = .busy. Per APK: maps to ScanError.PROCESSOR_BUSY — mirror is mid-task. Wait or power-cycle.")
            setStatus(16, .fail, detail: "DeviceState=.busy (mirror is mid-task)")
        case .notConfigured:
            log(16, .error, "DeviceState = .notConfigured. Per APK: maps to ScanError.NO_SCANNER_WIFI — mirror's WiFi/cloud isn't configured. Run step 13.")
            setStatus(16, .fail, detail: "DeviceState=.notConfigured (WiFi/cloud unconfigured)")
        case .criticalBattery:
            log(16, .error, "DeviceState = .criticalBattery. Scale battery critically low.")
            setStatus(16, .fail, detail: "DeviceState=.criticalBattery")
        case .active, .updating, .startingUp, .shuttingDown:
            log(16, .error, "DeviceState = .\(stateName). Mirror is mid-operation; not safe to start scan. Wait or power-cycle.")
            setStatus(16, .fail, detail: "DeviceState=.\(stateName) (mid-operation)")
        case .none:
            log(16, .warn, "DeviceState byte \(byte) not in enum (firmware variant?) — proceeding cautiously")
            return true
        case .invalid, .idle:
            // Already returned true above; included for switch exhaustiveness.
            return true
        }
        return false
    }

    // Set by DebugChecklistView when user taps Confirm
    var dryRunConfirmationContinuation: CheckedContinuation<Bool, Never>?

    func confirmDryRun() {
        dryRunConfirmationContinuation?.resume(returning: true)
        dryRunConfirmationContinuation = nil
    }

    /// Gates the transition from alignScale → initDeviceForScan inside
    /// stepDryRunScan, matching the official Naked iOS app's
    /// ScaleAlignFragment.onContinueClick UX. The laser/ROL align pattern
    /// stays on as long as this continuation is pending.
    @Published var alignmentConfirmContinuation: CheckedContinuation<Bool, Never>?

    func confirmAlignment() {
        alignmentConfirmContinuation?.resume(returning: true)
        alignmentConfirmContinuation = nil
    }

    // MARK: - Log export

    /// Same format used by both the AirDrop export file and the `GET /logs` HTTP endpoint —
    /// stays in sync so a polled snapshot is byte-identical to a manually-exported file.
    func buildLogExport() -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let r = demoMode  // capture once for the whole export

        var output = "=== NakedMirror Debug Log ===\n"
        output += "App Version: \(Self.appVersion) (build \(Self.buildNumber))\n"
        output += "Generated: \(iso.string(from: .now))\n"
        if r { output += "Demo mode: ON (IPv4 and SSIDs redacted)\n" }
        output += "Device IP (en0): \(deviceIP.demoRedacted(if: r))\n"
        output += "Listener Port: \(listenerPort)\n"
        output += "Listener Ready: \(listenerReady)\n\n"

        output += "=== Steps ===\n\n"
        for step in steps {
            output += "--- Step \(step.id): \(step.title) [\(step.status.exportTag)] ---\n"
            if !step.detail.isEmpty {
                output += "detail: \(step.detail.demoRedacted(if: r))\n"
            }
            for line in step.log {
                output += "\(iso.string(from: line.timestamp)) \(line.level.exportTag) \(line.message.demoRedacted(if: r))\n"
            }
            output += "\n"
        }

        output += "=== Global Log (chronological) ===\n"
        for line in globalLog {
            output += "\(iso.string(from: line.timestamp)) \(line.level.exportTag) \(line.message.demoRedacted(if: r))\n"
        }
        return output
    }

    func exportLogFile() throws -> URL {
        let output = buildLogExport()
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        let filename = "nakedmirror-debug-v\(Self.appVersion)-\(stamp.string(from: .now)).txt"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try output.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    // MARK: - BLE read/write helpers

    // The previous (buggy) version of readChar/writeChar started an unstructured
    // 10s timeout Task that ran to completion even after the read/write had
    // already resolved via the delegate. A subsequent read/write would replace
    // pendingReadContinuation / pendingWriteContinuation, and the OLD timer
    // could then fire and resolve the NEW continuation with URLError(.timedOut).
    // Step 14's first write tripped step 15's scannerAction write this way.
    // Fix: keep the timeout task as a cancellable handle and cancel it from the
    // delegate the moment the operation actually resolves. Also cancel any
    // in-flight timeout before starting a new read/write, defensively.

    private func readChar(_ char: CBCharacteristic) async -> (Data?, Error?) {
        // Fast-fail if the peripheral isn't actually connected. peripheral.readValue on a
        // disconnected CBPeripheral is a silent no-op — didUpdateValueFor never fires, so
        // we'd otherwise wait the full 10s for our own timeout to fire. With two or three
        // subsequent ops in a step, that adds up to 20-30s of dead time per step.
        guard peripheral?.state == .connected else {
            return (nil, NSError(domain: "DebugChecklistView", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Peripheral not connected (state=\(peripheral?.state.rawValue ?? -1))"]))
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<(Data?, Error?), Never>) in
            pendingReadTimeoutTask?.cancel()
            pendingReadTimeoutTask = nil
            pendingReadContinuation = cont
            peripheral?.readValue(for: char)
            pendingReadTimeoutTask = Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { return }
                if let c = self.pendingReadContinuation {
                    self.pendingReadContinuation = nil
                    self.pendingReadTimeoutTask = nil
                    c.resume(returning: (nil, URLError(.timedOut)))
                }
            }
        }
    }

    private func writeChar(_ char: CBCharacteristic, data: Data) async -> Error? {
        guard peripheral?.state == .connected else {
            return NSError(domain: "DebugChecklistView", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Peripheral not connected (state=\(peripheral?.state.rawValue ?? -1))"])
        }
        return await withCheckedContinuation { (cont: CheckedContinuation<Error?, Never>) in
            pendingWriteTimeoutTask?.cancel()
            pendingWriteTimeoutTask = nil

            let type: CBCharacteristicWriteType = char.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
            if type == .withoutResponse {
                peripheral?.writeValue(data, for: char, type: .withoutResponse)
                cont.resume(returning: nil)
                return
            }
            pendingWriteContinuation = cont
            peripheral?.writeValue(data, for: char, type: .withResponse)
            pendingWriteTimeoutTask = Task {
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                guard !Task.isCancelled else { return }
                if let c = self.pendingWriteContinuation {
                    self.pendingWriteContinuation = nil
                    self.pendingWriteTimeoutTask = nil
                    c.resume(returning: URLError(.timedOut))
                }
            }
        }
    }

    // MARK: - HTTP Listener

    func startListener(port: Int) throws {
        stopListener()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw URLError(.badURL)
        }
        let l = try NWListener(using: params, on: nwPort)
        listener = l
        l.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                if case .ready = state { self?.listenerReady = true }
                if case .failed(let err) = state {
                    self?.log(11, .error, "Listener failed: \(err)")
                    self?.listenerReady = false
                }
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { return }
            conn.start(queue: self.listenerQueue)
            self.receiveRequest(conn, buffer: Data())
            Task { @MainActor in self.listenerConnections.append(conn) }
        }
        l.start(queue: listenerQueue)
    }

    func stopListener() {
        listener?.cancel()
        listener = nil
        listenerConnections.forEach { $0.cancel() }
        listenerConnections = []
        listenerReady = false
    }

    nonisolated private func receiveRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, _ in
            guard let self else { return }
            var buf = buffer
            if let data { buf.append(data) }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let resp = self.processHTTP(buf) {
                    conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                } else if !isComplete {
                    self.receiveRequest(conn, buffer: buf)
                } else {
                    conn.cancel()
                }
            }
        }
    }

    private func processHTTP(_ data: Data) -> Data? {
        let sep = "\r\n\r\n".data(using: .utf8)!
        guard let headerEnd = data.range(of: sep) else { return nil }
        guard let headerStr = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else { return nil }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let reqLine = lines.first else { return nil }
        let parts = reqLine.components(separatedBy: " ")
        guard parts.count >= 2 else { return nil }
        let method = parts[0], path = parts[1]
        let headers: [String: String] = Dictionary(uniqueKeysWithValues:
            lines.dropFirst().compactMap { line -> (String, String)? in
                let kv = line.components(separatedBy: ": ")
                guard kv.count >= 2 else { return nil }
                return (kv[0].lowercased(), kv[1...].joined(separator: ": "))
            })
        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerEnd.upperBound
        guard contentLength == 0 || data.count >= bodyStart + contentLength else { return nil }
        let body = contentLength > 0 ? data[bodyStart ..< bodyStart + contentLength] : Data()

        if method == "GET" && path == "/health" {
            return httpResponse("200 OK", body: "{\"status\":\"ok\",\"version\":\"\(Self.appVersion)\"}")
        }
        if method == "GET" && path == "/logs" {
            return httpResponse("200 OK", body: buildLogExport(), contentType: "text/plain; charset=utf-8")
        }
        if method == "POST" && path.hasPrefix("/upload/") {
            let scanId = String(path.dropFirst("/upload/".count))
            Task { @MainActor in
                self.globalLog.append(LogLine(timestamp: .now, level: .info,
                    message: "POST /upload/\(scanId) — \(body.count) bytes received"))
                self.postReceivedCallback?()
                self.postReceivedCallback = nil
            }
            return httpResponse("200 OK", body: "{\"status\":\"received\",\"scanId\":\"\(scanId)\"}")
        }
        return httpResponse("404 Not Found", body: "{\"error\":\"not_found\"}")
    }

    nonisolated private func httpResponse(_ status: String, body: String,
                                          contentType: String = "application/json") -> Data {
        let bd = body.data(using: .utf8)!
        return "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(bd.count)\r\nConnection: close\r\n\r\n"
            .data(using: .utf8)! + bd
    }

    // MARK: - Utility

    static func localIPAddress() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr = first
        while true {
            let i = ptr.pointee
            if i.ifa_addr.pointee.sa_family == UInt8(AF_INET) && String(cString: i.ifa_name) == "en0" {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                getnameinfo(i.ifa_addr, socklen_t(i.ifa_addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
                return String(cString: host)
            }
            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        return nil
    }
}

// MARK: - CBCentralManagerDelegate

extension DiagnosticEngine: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            if let cont = bleStateContinuation, central.state == .poweredOn {
                bleStateContinuation = nil
                cont.resume(returning: .poweredOn)
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                                     advertisementData: [String: Any], rssi RSSI: NSNumber) {
        Task { @MainActor in
            if !scanResults.contains(where: { $0.0.identifier == peripheral.identifier }) {
                scanResults.append((peripheral, RSSI, advertisementData))
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            peripheral.delegate = self
            isPeripheralConnected = true
            if let cont = connectContinuation {
                connectContinuation = nil
                cont.resume(returning: true)
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            log(2, .error, "didFailToConnect: \(error?.localizedDescription ?? "unknown")")
            if let cont = connectContinuation {
                connectContinuation = nil
                cont.resume(returning: false)
            }
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            let msg = error.map { "error: \($0.localizedDescription)" } ?? "clean"
            globalLog.append(LogLine(timestamp: .now, level: .warn, message: "Peripheral disconnected (\(msg))"))
            chars = [:]
            isPeripheralConnected = false
        }
    }
}

// MARK: - CBPeripheralDelegate

extension DiagnosticEngine: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            if let error {
                log(3, .error, "Service discovery error: \(error.localizedDescription)")
                if let cont = servicesContinuation { servicesContinuation = nil; cont.resume(returning: false) }
                return
            }
            let services = peripheral.services ?? []
            let known: [CBUUID: String] = [
                MirrorUUIDs.scaleService:  "scaleService",
                MirrorUUIDs.mirrorService: "mirrorService",
                MirrorUUIDs.configService: "configService",
            ]
            for svc in services {
                if let label = known[svc.uuid] {
                    log(3, .info, "Service: \(svc.uuid) → \(label)")
                } else {
                    log(3, .warn, "Service: \(svc.uuid) (unexpected)")
                }
            }
            let foundUUIDs = Set(services.map { $0.uuid })
            let missing = Set(known.keys).subtracting(foundUUIDs)
            for uuid in missing {
                log(3, .error, "Service \(known[uuid] ?? uuid.uuidString) MISSING")
            }
            if let cont = servicesContinuation {
                servicesContinuation = nil
                cont.resume(returning: missing.isEmpty)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            if let error {
                log(4, .error, "Char discovery error for \(service.uuid): \(error.localizedDescription)")
            } else {
                for c in service.characteristics ?? [] {
                    chars[c.uuid] = c
                    let name = MirrorUUIDs.friendlyNames[c.uuid] ?? "unknown"
                    var props: [String] = []
                    if c.properties.contains(.read) { props.append("read") }
                    if c.properties.contains(.write) { props.append("write") }
                    if c.properties.contains(.writeWithoutResponse) { props.append("writeNoResp") }
                    if c.properties.contains(.notify) { props.append("notify") }
                    if c.properties.contains(.indicate) { props.append("indicate") }
                    log(4, .info, "\(c.uuid) → \(name) [\(props.joined(separator: ","))]")
                }
            }
            let allDone = peripheral.services?.allSatisfy { svc in
                svc.characteristics != nil
            } ?? false
            if allDone, let cont = charsContinuation {
                charsContinuation = nil
                cont.resume(returning: true)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            if let cont = pendingReadContinuation {
                pendingReadTimeoutTask?.cancel()
                pendingReadTimeoutTask = nil
                pendingReadContinuation = nil
                if let error {
                    cont.resume(returning: (nil, error))
                } else {
                    cont.resume(returning: (characteristic.value, nil))
                }
                return
            }
            // Notification (not a read response). Always include both hex and decimal
            // for single-byte values — without that, our raw-NOTIFY logger and the
            // step-15 decoded scanError logger were emitting the same digits in
            // different bases (raw "11" vs decoded "0x11"), which we mistook for the
            // same byte across multiple sessions. Single-byte values now read as
            // "= XX (0xHH = NN dec)" so the base is unambiguous either way.
            let name = MirrorUUIDs.friendlyNames[characteristic.uuid] ?? characteristic.uuid.uuidString
            let data = characteristic.value ?? Data()
            let hex = data.hexString
            let baseSuffix: String
            if data.count == 1, let b = data.first {
                baseSuffix = " (0x\(String(b, radix: 16, uppercase: false)) = \(b) dec)"
            } else {
                baseSuffix = ""
            }
            globalLog.append(LogLine(timestamp: .now, level: .info, message: "NOTIFY \(name) = \(hex)\(baseSuffix)"))

            if characteristic.uuid == MirrorUUIDs.scanState {
                if let raw = data.first, let state = ScanState(rawValue: raw) {
                    scanStateNotifCallback?(state)
                }
            }
            if characteristic.uuid == MirrorUUIDs.scanError, let raw = data.first {
                scanErrorNotifCallback?(raw)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            pendingWriteTimeoutTask?.cancel()
            pendingWriteTimeoutTask = nil
            if let cont = pendingWriteContinuation {
                pendingWriteContinuation = nil
                cont.resume(returning: error)
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                  didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            if let cont = notifyStateContinuation {
                notifyStateContinuation = nil
                cont.resume(returning: error)
            }
        }
    }
}

// MARK: - Data extension

private extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

private extension CBManagerState {
    var debugDescription: String {
        switch self {
        case .unknown: return ".unknown"
        case .resetting: return ".resetting"
        case .unsupported: return ".unsupported"
        case .unauthorized: return ".unauthorized"
        case .poweredOff: return ".poweredOff"
        case .poweredOn: return ".poweredOn"
        @unknown default: return ".unknown(\(rawValue))"
        }
    }
}

// MARK: - Views

struct DebugChecklistView: View {
    @StateObject private var engine = DiagnosticEngine()
    @State private var showGlobalLog = false
    @State private var showDryRunConfirm = false
    @State private var showWifiSetup = false

    var failedIndex: Int? {
        engine.steps.firstIndex { $0.status == .fail }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let action = engine.pendingUserAction {
                    HStack {
                        Image(systemName: "figure.stand")
                            .font(.title2)
                        Text(action)
                            .font(.title3.weight(.semibold))
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity)
                    .background(Color.yellow)
                    .foregroundColor(.black)
                    .accessibilityAddTraits(.isHeader)
                }

                List {
                    ForEach(engine.steps) { step in
                        StepRow(step: step, engine: engine, showDryRunConfirm: $showDryRunConfirm)
                    }
                }
                .listStyle(.plain)

                Divider()

                GlobalLogPane(engine: engine, isExpanded: $showGlobalLog)
            }
            .navigationTitle("Diagnostics v\(DiagnosticEngine.appVersion)\(engine.demoMode ? " · DEMO" : "")")
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    HStack(spacing: 12) {
                        Button("Reset") { engine.reset() }
                            .foregroundColor(.red)
                        Button {
                            engine.demoMode.toggle()
                        } label: {
                            Image(systemName: engine.demoMode ? "eye.slash.fill" : "eye")
                        }
                        .foregroundColor(engine.demoMode ? .orange : .secondary)
                        .accessibilityLabel(engine.demoMode ? "Disable demo mode" : "Enable demo mode (mask IPs and SSIDs)")
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack {
                        Button {
                            showWifiSetup = true
                        } label: {
                            Image(systemName: "wifi")
                        }
                        .disabled(!engine.isPeripheralConnected)
                        .accessibilityLabel("WiFi setup")

                        if let idx = failedIndex, !engine.isRunningAll {
                            Button("Continue") { engine.continueAnyway(from: idx) }
                                .foregroundColor(.orange)
                        }
                        Button(engine.isRunningAll ? "Running…" : "Run All") {
                            engine.runAll()
                        }
                        .disabled(engine.isRunningAll)
                    }
                }
            }
        }
        .confirmationDialog(
            "This will tell the mirror to perform a scan. Make sure no one is standing in front of the mirror.",
            isPresented: $showDryRunConfirm,
            titleVisibility: .visible
        ) {
            Button("Confirm Scan", role: .destructive) {
                engine.confirmDryRun()
                showDryRunConfirm = false
            }
            Button("Cancel", role: .cancel) {
                showDryRunConfirm = false
            }
        }
        .sheet(isPresented: $showWifiSetup) {
            WifiSetupSheet(engine: engine, isPresented: $showWifiSetup)
        }
    }
}

struct WifiSetupSheet: View {
    @ObservedObject var engine: DiagnosticEngine
    @Binding var isPresented: Bool

    @State private var loading = false
    @State private var loadError: String?
    @State private var networks: [DiscoveredWifiNetwork] = []
    @State private var selected: DiscoveredWifiNetwork?
    @State private var password: String = ""
    @State private var connecting = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("WiFi Setup")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button {
                            Task { await refresh() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(loading || connecting)
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Done") { isPresented = false }
                            .disabled(connecting)
                    }
                }
                .task {
                    if networks.isEmpty {
                        await refresh()
                    }
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        if loading {
            VStack(spacing: 12) {
                ProgressView()
                Text("Reading WiFi networks from mirror…")
                    .foregroundColor(.secondary)
                    .font(.caption)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundColor(.orange)
                Text(loadError)
                    .font(.caption)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                Button("Retry") { Task { await refresh() } }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let selected {
            credentialsForm(for: selected)
        } else {
            networkList
        }
    }

    private var networkList: some View {
        List {
            Section {
                ForEach(networks) { n in
                    Button {
                        password = ""
                        statusMessage = nil
                        errorMessage = nil
                        selected = n
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(n.ssid).foregroundColor(.primary)
                                Text("security \(n.security) · index \(n.mirrorIndex)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: signalIcon(for: n.signal))
                                .foregroundColor(.secondary)
                            Text("\(n.signal)%")
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .frame(width: 36, alignment: .trailing)
                        }
                    }
                }
            } header: {
                Text("Discovered networks (\(networks.count))")
            } footer: {
                Text("Tap a network to enter the password. Credentials are sent directly to the mirror over BLE and are not stored.")
                    .font(.caption2)
            }
        }
    }

    private func credentialsForm(for n: DiscoveredWifiNetwork) -> some View {
        Form {
            Section("Selected network") {
                HStack {
                    Text(n.ssid).bold()
                    Spacer()
                    Text("security \(n.security) · \(n.signal)%")
                        .foregroundColor(.secondary)
                        .font(.caption)
                }
            }
            Section("Password") {
                SecureField("Password", text: $password)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .disabled(connecting)
            }
            Section {
                Button {
                    Task { await doConnect() }
                } label: {
                    HStack {
                        if connecting {
                            ProgressView().padding(.trailing, 6)
                        }
                        Text(connecting ? "Connecting…" : "Connect")
                    }
                }
                .disabled(connecting || password.isEmpty)

                Button("Pick a different network") {
                    selected = nil
                    password = ""
                    statusMessage = nil
                    errorMessage = nil
                }
                .disabled(connecting)
                .foregroundColor(.secondary)
            }
            if let statusMessage {
                Section { Text(statusMessage).foregroundColor(.secondary).font(.caption) }
            }
            if let errorMessage {
                Section { Text(errorMessage).foregroundColor(.red).font(.caption) }
            }
        }
    }

    private func signalIcon(for signal: Int) -> String {
        switch signal {
        case 75...:  return "wifi"
        case 50...74: return "wifi"
        case 25...49: return "wifi.exclamationmark"
        default:     return "wifi.slash"
        }
    }

    private func refresh() async {
        loading = true
        loadError = nil
        defer { loading = false }
        let result = await engine.discoverWifiNetworks()
        switch result {
        case .success(let n):
            networks = n.sorted { $0.signal > $1.signal }
        case .failure(let e):
            loadError = e.localizedDescription
        }
    }

    private func doConnect() async {
        guard let selected else { return }
        connecting = true
        statusMessage = "Writing credentials and polling wifiConnectionStatus (up to 30s)…"
        errorMessage = nil
        defer { connecting = false }
        let result = await engine.connectToWifi(ssid: selected.ssid, security: selected.security, password: password)
        switch result {
        case .connected:
            statusMessage = "Connected — re-run Step 13 (or Run All) to verify."
            errorMessage = nil
        case .badAuth:
            errorMessage = "Wrong password (mirror reported .configuredBadAuth)."
            statusMessage = nil
        case .timedOut(let last):
            errorMessage = "Did not reach .connected within 30s — last seen .\(last?.name ?? "unknown"). Try again, or pick a different network."
            statusMessage = nil
        case .writeError(let m):
            errorMessage = "wifiSetSSID write failed: \(m)"
            statusMessage = nil
        case .missingChars:
            errorMessage = "Required BLE characteristics not found — run Step 4 first."
            statusMessage = nil
        case .discoveryFailed(let m):
            errorMessage = "Network discovery failed: \(m)"
            statusMessage = nil
        }
    }
}

struct StepRow: View {
    let step: Step
    @ObservedObject var engine: DiagnosticEngine
    @Binding var showDryRunConfirm: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: step.status.icon)
                    .foregroundColor(step.status.color)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 2) {
                    Text(step.title)
                        .font(.subheadline.weight(.medium))
                    if !step.detail.isEmpty {
                        Text(step.detail.demoRedacted(if: engine.demoMode))
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Spacer()

                if step.status == .running && step.id == 16 && engine.dryRunConfirmationContinuation != nil {
                    Button("Confirm Scan") {
                        showDryRunConfirm = true
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(.orange)
                } else if step.status == .running && step.id == 16 && engine.alignmentConfirmContinuation != nil {
                    Button("Aligned, continue") {
                        engine.confirmAlignment()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .tint(.green)
                } else {
                    Button("Run") {
                        Task { await engine.runStep(step.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(engine.isRunningAll)
                }

                if !step.log.isEmpty {
                    Button {
                        expanded.toggle()
                    } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }

            if step.id == 16, let summary = engine.lastScanSummary, step.status == .pass {
                ScanResultsCard(summary: summary, redact: engine.demoMode)
                    .padding(.leading, 28)
                    .padding(.top, 4)
            }

            if expanded && !step.log.isEmpty {
                LogScrollView(lines: step.log, redact: engine.demoMode)
                    .frame(maxHeight: 160)
                    .background(Color(.systemGray6))
                    .cornerRadius(6)
                    .padding(.leading, 28)
            }
        }
        .padding(.vertical, 4)
        .animation(.easeInOut(duration: 0.15), value: expanded)
    }
}

struct LogScrollView: View {
    let lines: [LogLine]
    var redact: Bool = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(lines) { line in
                        Text((line.prefix + line.message).demoRedacted(if: redact))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(line.color)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                }
                .padding(6)
            }
            .onChange(of: lines.count) { _, _ in
                if let last = lines.last { proxy.scrollTo(last.id, anchor: .bottom) }
            }
        }
    }
}

struct GlobalLogPane: View {
    @ObservedObject var engine: DiagnosticEngine
    @Binding var isExpanded: Bool
    @State private var shareItem: ShareSheetItem?
    @State private var exportError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation { isExpanded.toggle() }
                } label: {
                    HStack {
                        Text("Global Log (\(engine.globalLog.count) lines)")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    do {
                        let url = try engine.exportLogFile()
                        shareItem = ShareSheetItem(url: url)
                    } catch {
                        exportError = error.localizedDescription
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .foregroundColor(engine.globalLog.isEmpty ? .secondary.opacity(0.4) : .accentColor)
                }
                .buttonStyle(.plain)
                .disabled(engine.globalLog.isEmpty)
                .accessibilityLabel("Share log via AirDrop")

                Button {
                    withAnimation { isExpanded.toggle() }
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color(.systemGray5))

            if isExpanded {
                LogScrollView(lines: engine.globalLog, redact: engine.demoMode)
                    .frame(height: 200)
                    .background(Color(.systemGray6))
            }
        }
        .sheet(item: $shareItem) { item in
            ActivityView(items: [item.url])
        }
        .alert("Could not export log", isPresented: .constant(exportError != nil), actions: {
            Button("OK") { exportError = nil }
        }, message: {
            Text(exportError ?? "")
        })
    }
}

// MARK: - Step 16 results card
//
// Rendered inline under the dry-run step when scanState reached .complete
// AND the mock cloud's /inbox/scans/latest/summary returned a parseable
// payload. In demo mode every numeric value is replaced with "<redacted
// for demo>" so the structure of the response is visible (proves the
// path worked end-to-end) without leaking actual measurements.

struct ScanResultsCard: View {
    let summary: ScanSummary
    let redact: Bool

    private static let regionDisplayOrder: [(label: String, key: String)] = [
        ("Shoulder", "shoulder"),
        ("Chest", "chest"),
        ("Waist", "waist"),
        ("Stomach", "stomach"),
        ("Hips", "hips"),
        ("Upper arm L", "upperArmLeft"),
        ("Upper arm R", "upperArmRight"),
        ("Upper thigh L", "upperThighLeft"),
        ("Upper thigh R", "upperThighRight"),
        ("Lower thigh L", "lowerThighLeft"),
        ("Lower thigh R", "lowerThighRight"),
        ("Calf L", "calfLeft"),
        ("Calf R", "calfRight"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill").foregroundColor(.green)
                Text("Scan results received from mock cloud").font(.caption.weight(.semibold))
            }

            HStack {
                Text("Body fat").font(.caption2).foregroundColor(.secondary)
                Spacer()
                Text(redact
                     ? "<redacted for demo>"
                     : String(format: "%.1f%%", summary.bodyfat))
                    .font(.caption.monospacedDigit())
            }

            Divider()

            ForEach(Self.regionDisplayOrder, id: \.key) { entry in
                measurementRow(label: entry.label, raw: summary.measurements[entry.key])
            }
        }
        .padding(8)
        .background(Color.green.opacity(0.08))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color.green.opacity(0.3), lineWidth: 1)
        )
        .cornerRadius(6)
    }

    @ViewBuilder
    private func measurementRow(label: String, raw: Double?) -> some View {
        if let raw = raw {
            let isUnavailable = raw < 0
            HStack {
                Text(label).font(.caption2).foregroundColor(.secondary)
                Spacer()
                Text(formatted(raw, redacted: redact))
                    .font(.caption.monospacedDigit())
                    .foregroundColor(isUnavailable ? Color.gray : Color.primary)
            }
        }
    }

    private func formatted(_ raw: Double, redacted: Bool) -> String {
        if raw < 0 { return "—" }   // mirror's "couldn't measure" sentinel
        if redacted { return "<redacted for demo>" }
        return String(format: "%.1f cm", raw * 100)  // wire format is meters
    }
}

struct ShareSheetItem: Identifiable {
    let id = UUID()
    let url: URL
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
