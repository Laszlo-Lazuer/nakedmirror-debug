import CoreBluetooth

/// BLE protocol map for the Naked Labs mirror, derived from `jadx`-decompiled
/// Naked Android app v1.4.0 build 2047. Authoritative file in the APK is
/// `BLEUtils.java`; per-operation classes under `ble/domain/operations/NakedV1/`
/// confirm characteristic usage and command-byte payloads.
enum MirrorUUIDs {

    // MARK: - GATT services (3, all on the mirror peripheral)
    static let scaleService  = CBUUID(string: "8C43EF91-BD35-4F72-A812-14F8E35395A8")
    static let mirrorService = CBUUID(string: "D916D540-3F4D-4A50-859D-3576B0D45EB1")
    static let configService = CBUUID(string: "E089084D-A260-4AD1-A7E4-5004DB02F16D")

    static var allServices: [CBUUID] { [scaleService, mirrorService, configService] }

    /// What the mirror advertises in its adv packet. Filter by this on `scanForPeripherals`.
    static let advertisedServiceUUID = scaleService

    // MARK: - Action multiplexer (config service, write-only)

    /// Single write characteristic. The byte payload selects the action — see `Command`.
    static let scannerAction = CBUUID(string: "767D14AA-BB8A-4ADD-B294-0F6A5B6608EB")

    enum Command: UInt8 {
        case getWifiNetworks    = 0x31  // 49
        case initDeviceForScan  = 0x32  // 50
        case reboot             = 0x33  // 51
        case alignScale         = 0x35  // 53
        case cancelScan         = 0x36  // 54
        case requestDisconnect  = 0x37  // 55
        case factoryReset       = 0x38  // 56
        case oobeComplete       = 0x39  // 57
        case enableOTANow       = 0x6E  // 110
        case pauseOOBEOTA       = 0x6F  // 111
    }

    // MARK: - Scale service characteristics
    static let scaleConnectionState = CBUUID(string: "13417E1F-DDDB-4301-8D12-B31FC03542A3")
    static let scaleState           = CBUUID(string: "B9F7B7BF-6DF1-485F-A81A-3789A38DCF2F")
    static let scalePosition        = CBUUID(string: "74D4EE0F-D8EF-4958-85E9-0076EBFE7642")
    static let scaleError           = CBUUID(string: "0969458A-C8C2-435D-AFD4-FEFDE2143F39")
    static let scaleBattery         = CBUUID(string: "423ECDE3-FD19-4C13-81B4-097619FB46F8")
    static let scaleCharging        = CBUUID(string: "F1879099-8419-4412-916F-CD8DE382306A")
    static let scaleSerialNumber    = CBUUID(string: "1F717049-2175-4270-BAE5-80C8FC2EC54D")
    static let scaleFirmware        = CBUUID(string: "84834B3D-CE0F-4ADF-871A-FB9637AB2A7A")

    // MARK: - Mirror service characteristics
    static let scanState            = CBUUID(string: "04285A29-0F02-4047-B8C3-EBFD3F9A61D9")
    static let scanError            = CBUUID(string: "508571FE-529B-436E-B31E-F0A575978A47")
    static let mirrorInternalState  = CBUUID(string: "4A10BE90-3F90-40C4-B55A-AE7CD7E4F8B4")
    static let mirrorExternalState  = CBUUID(string: "82B0745A-85F0-400D-A9A5-15FFCF24BF93")
    static let mirrorPosition       = CBUUID(string: "9274251E-10B5-4546-93A0-830498D04126")
    static let mirrorError          = CBUUID(string: "25E29F6F-1F10-43C4-91FE-07B4364C1FB3")
    static let mirrorFriendlyName   = CBUUID(string: "1CE2C4F1-E5B5-4085-A193-8841DCA0049D")
    static let mirrorSerialNumber   = CBUUID(string: "0837198D-0E7C-4F06-BA98-5E0B80746A0E")
    static let mirrorOS             = CBUUID(string: "90E188CE-0CDE-4E68-9309-8C98B9157894")
    static let mirrorFirmware       = CBUUID(string: "D335EFC1-6EB8-4993-B019-2F8B7A035AA8")
    static let deviceHash           = CBUUID(string: "D4CEF245-DC8F-47F6-A558-04272C8E1948")
    static let updateState          = CBUUID(string: "B93FCEC0-890A-4167-B1B6-19A03C962944")

    // The mirror reports its device-side battery on the same UUID as the scale battery.
    static var deviceBattery: CBUUID { scaleBattery }

    // MARK: - Config service characteristics
    static let cloudToken           = CBUUID(string: "884811AA-742D-424D-9513-A570379DC255")
    static let configFriendlyName   = CBUUID(string: "BDFB8BDF-30F7-46F7-A48B-28342434174D")
    static let otaUpdate            = CBUUID(string: "4FCAAA0D-BC14-4E65-8CB3-DF55E4486A78")

    // Wifi (config service)
    static let wifiNumNetworks      = CBUUID(string: "6F074DC3-0274-4288-B651-14437E8FF1AD")
    static let wifiNetworkSSIDEnum  = CBUUID(string: "B1D045F1-A9EF-4E2D-8AC6-DB779CD73293")
    static let wifiSetSSID          = CBUUID(string: "62FD7453-D5A7-4E30-96B8-BEDC1651F02A")
    static let wifiCurrentSSID      = CBUUID(string: "EB574928-C356-4CAE-9B92-5787F40821B5")
    static let wifiCurrentSignal    = CBUUID(string: "A29C4D33-DE0E-4E30-9DE0-AA9A55C72B49")
    static let wifiCurrentSecurity  = CBUUID(string: "CD329386-A54A-4263-ADD5-B17E2B37F8BE")
    static let wifiIPAddress        = CBUUID(string: "64B527A6-2C95-41B7-8DA0-934136C8BD11")
    static let wifiMACAddress       = CBUUID(string: "A2F90D8A-DE5F-4304-A075-456F21CC78A9")
    static let wifiConnectionStatus = CBUUID(string: "BDC94304-DEE7-450D-9DE8-AEE56B4AEAE7")

    // EC (electronics) + TT (turntable)
    static let ecSerialNumber       = CBUUID(string: "F4319CFD-1448-485E-99A0-21C7084C7450")
    static let ttSerialNumber       = CBUUID(string: "4F722026-61D6-463F-AE7D-A90BAE26817B")
    static let ecFirmware           = CBUUID(string: "8ACA4A10-4C6C-40EC-A601-0D137AAAC6A1")
    static let ttFirmware           = CBUUID(string: "28216B23-DB9A-4E41-951C-124A12F114AA")

    // OOBE (out-of-box experience) state. APK constant is misleadingly named
    // CHAR_ALIGN_SCALE_UUID but the only operation that uses it is
    // NakedV1CheckOOBEStatesOperation, which reads the byte for OOBE progress.
    static let oobeState            = CBUUID(string: "331E9EAD-191C-4519-9734-3F52C2F393CE")

    // Discovered in GATT on real hardware (mirror "Squirrel Fit", firmware
    // newer than APK v1.4.0). Not present in the decompiled APK at all —
    // labelled here so step 4 doesn't flag them as unknown. Purpose unknown.
    static let firmwareNovelScale   = CBUUID(string: "09F97B9E-84FF-43D6-80E3-840B03067650")
    static let firmwareNovelMirror  = CBUUID(string: "4C3EDA85-5EA6-4B6A-A445-27DE7F5E4DEA")

    // MARK: - Standard descriptor
    static let clientCharacteristicConfig = CBUUID(string: "00002902-0000-1000-8000-00805F9B34FB")

    // MARK: - Expected characteristics (the ones this diagnostic exercises)
    static let expectedCharacteristics: Set<CBUUID> = [
        // mirror service
        scanState, scanError, mirrorError, mirrorInternalState,
        mirrorFriendlyName, deviceHash,
        // scale service
        scaleConnectionState, scaleBattery,
        // config service
        cloudToken, configFriendlyName, scannerAction,
        wifiNumNetworks, wifiNetworkSSIDEnum, wifiConnectionStatus,
    ]

    // MARK: - For NOTIFY hex-blob log interpretation
    static let friendlyNames: [CBUUID: String] = [
        // services
        scaleService:  "scaleService",
        mirrorService: "mirrorService",
        configService: "configService",
        // scale
        scaleConnectionState: "scaleConnectionState",
        scaleState:           "scaleState",
        scalePosition:        "scalePosition",
        scaleError:           "scaleError",
        scaleBattery:         "scaleBattery (= deviceBattery)",
        scaleCharging:        "scaleCharging",
        scaleSerialNumber:    "scaleSerialNumber",
        scaleFirmware:        "scaleFirmware",
        // mirror
        scanState:            "scanState",
        scanError:            "scanError",
        mirrorInternalState:  "mirrorInternalState",
        mirrorExternalState:  "mirrorExternalState",
        mirrorPosition:       "mirrorPosition",
        mirrorError:          "mirrorError",
        mirrorFriendlyName:   "mirrorFriendlyName",
        mirrorSerialNumber:   "mirrorSerialNumber",
        mirrorOS:             "mirrorOS",
        mirrorFirmware:       "mirrorFirmware",
        deviceHash:           "deviceHash",
        updateState:          "updateState",
        // config
        cloudToken:           "scanToken (884811AA — per-scan auth token, NOT an upload URL; mirror upload destination is hardcoded to api.nakedfit.net in firmware)",
        configFriendlyName:   "configFriendlyName",
        scannerAction:        "scannerAction (action multiplexer)",
        otaUpdate:            "otaUpdate",
        wifiNumNetworks:      "wifiNumNetworks",
        wifiNetworkSSIDEnum:  "wifiNetworkSSIDEnum",
        wifiSetSSID:          "wifiSetSSID",
        wifiCurrentSSID:      "wifiCurrentSSID",
        wifiCurrentSignal:    "wifiCurrentSignal",
        wifiCurrentSecurity:  "wifiCurrentSecurity",
        wifiIPAddress:        "wifiIPAddress",
        wifiMACAddress:       "wifiMACAddress",
        wifiConnectionStatus: "wifiConnectionStatus",
        ecSerialNumber:       "ecSerialNumber",
        ttSerialNumber:       "ttSerialNumber",
        ecFirmware:           "ecFirmware",
        ttFirmware:           "ttFirmware",
        oobeState:            "oobeState",
        firmwareNovelScale:   "firmware-novel char in scale service (not in APK v1.4.0)",
        firmwareNovelMirror:  "firmware-novel char in mirror service (not in APK v1.4.0)",
    ]
}

enum ScanState: UInt8 {
    case invalid = 0
    case alignScale, warmingUp, waitingForWeight, countDown, preCheck
    case scanning, postCheck, complete, error, waitStepOff

    var name: String {
        switch self {
        case .invalid:          return "invalid"
        case .alignScale:       return "alignScale"
        case .warmingUp:        return "warmingUp"
        case .waitingForWeight: return "waitingForWeight"
        case .countDown:        return "countDown"
        case .preCheck:         return "preCheck"
        case .scanning:         return "scanning"
        case .postCheck:        return "postCheck"
        case .complete:         return "complete"
        case .error:            return "error"
        case .waitStepOff:      return "waitStepOff"
        }
    }

    var isTerminal: Bool { self == .complete || self == .error }
}

enum ScaleConnectionState: UInt8 {
    case invalid = 0, connected, disconnected

    var name: String {
        switch self {
        case .invalid:      return "invalid"
        case .connected:    return "connected"
        case .disconnected: return "disconnected"
        }
    }
}

enum ScanError: UInt8 {
    case invalid = 0, noError, scaleNotDetected, scaleNotLevel, mirrorNotLevel, processorBusy
    case internalError, batteryLow, batteryCharging, mirrorMovement, lightingConditions
    case scaleAlignment, overloadedWeightCells, improperPose, userMovement, userSteppedOff
    case motorOveruse, noScannerWifi, noCloudConnectivity, userCancellation

    var name: String {
        switch self {
        case .invalid:               return "invalid"
        case .noError:               return "noError"
        case .scaleNotDetected:      return "scaleNotDetected"
        case .scaleNotLevel:         return "scaleNotLevel"
        case .mirrorNotLevel:        return "mirrorNotLevel"
        case .processorBusy:         return "processorBusy"
        case .internalError:         return "internalError"
        case .batteryLow:            return "batteryLow"
        case .batteryCharging:       return "batteryCharging"
        case .mirrorMovement:        return "mirrorMovement"
        case .lightingConditions:    return "lightingConditions"
        case .scaleAlignment:        return "scaleAlignment"
        case .overloadedWeightCells: return "overloadedWeightCells"
        case .improperPose:          return "improperPose"
        case .userMovement:          return "userMovement"
        case .userSteppedOff:        return "userSteppedOff"
        case .motorOveruse:          return "motorOveruse"
        case .noScannerWifi:         return "noScannerWifi"
        case .noCloudConnectivity:   return "noCloudConnectivity"
        case .userCancellation:      return "userCancellation"
        }
    }

    static func describe(_ byte: UInt8) -> String {
        ScanError(rawValue: byte).map { ".\($0.name)" } ?? "UNKNOWN(0x\(String(byte, radix: 16)))"
    }
}

/// Decoded from `mirrorExternalState` (82B0745A). This is the *device-level* state and is
/// independent of any in-progress scan. The Android app's `ScanInitiationPresenter.checkMirrorState`
/// reads this BEFORE issuing `alignScale` and only proceeds on `.idle` or `.invalid` — every other
/// value dispatches a specific error. See `Ref/SCAN_WORKFLOW.md`.
enum DeviceState: UInt8 {
    case invalid = 0, idle, busy, active, updating
    case startingUp, shuttingDown, notConfigured, criticalBattery, error

    var name: String {
        switch self {
        case .invalid:          return "invalid"
        case .idle:             return "idle"
        case .busy:             return "busy"
        case .active:           return "active"
        case .updating:         return "updating"
        case .startingUp:       return "startingUp"
        case .shuttingDown:     return "shuttingDown"
        case .notConfigured:    return "notConfigured"
        case .criticalBattery:  return "criticalBattery"
        case .error:            return "error"
        }
    }

    /// True when alignScale / initDeviceForScan are safe to issue.
    var permitsScanStart: Bool { self == .idle || self == .invalid }
}

/// Decoded from `mirrorError` (25E29F6F). Read when DeviceState == .error to find out why.
enum MirrorError: UInt8 {
    case invalid = 0, noError, noWifi, noInternet, levelIncorrect, internalError

    var name: String {
        switch self {
        case .invalid:          return "invalid"
        case .noError:          return "noError"
        case .noWifi:           return "noWifi"
        case .noInternet:       return "noInternet"
        case .levelIncorrect:   return "levelIncorrect"
        case .internalError:    return "internalError"
        }
    }
}

enum WifiConnectionStatus: UInt8 {
    case invalid = 0
    case connected, connectedNoInternet, configuredBadAuth
    case notConnected, notConfigured, connecting

    var name: String {
        switch self {
        case .invalid:             return "invalid"
        case .connected:           return "connected"
        case .connectedNoInternet: return "connectedNoInternet"
        case .configuredBadAuth:   return "configuredBadAuth"
        case .notConnected:        return "notConnected"
        case .notConfigured:       return "notConfigured"
        case .connecting:          return "connecting"
        }
    }
}
