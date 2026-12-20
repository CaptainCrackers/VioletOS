// Canonical typed capability catalog, unified error model, Codex/HTTP schema generators,
// and macOS-safe path validator for VioletOS emulator & host build capabilities.
// Pure Foundation + Darwin + Security so standalone host tests compile directly with `swiftc`.
import Darwin
import Foundation
import Security

// MARK: - Canonical Identifiers, Lanes, Audiences & Errors

enum CapabilityID: String, CaseIterable, Codable, Sendable {
    case status = "status"
    case start = "start"
    case stop = "stop"
    case reboot = "reboot"
    case hardReset = "hard_reset"
    case powerKey = "power.key"
    case powerWake = "power.wake"
    case powerBattery = "power.battery"
    case screenshot = "screenshot"
    case inputTouch = "input.touch"
    case inputTap = "input.tap"
    case inputSwipe = "input.swipe"
    case inputHome = "input.home"
    case inputText = "input.text"
    case inputKey = "input.key"
    case inputMultitouch = "input.multitouch"
    case accel = "accel"
    case shmStats = "shm.stats"
    case logs = "logs"
    case osStatus = "os.status"
    case osInitfsList = "os.initfs.list"
    case osInitfsPatch = "os.initfs.patch"
    case osApply = "os.apply"
    case osReset = "os.reset"
    case osBuildApp = "os.build_app"
    case diskReset = "disk.reset"
    case appsList = "apps.list"
    case appsBuild = "apps.build"
    case appsInstall = "apps.install"
    case appsHotswap = "apps.hotswap"
    case appsRollback = "apps.rollback"
    case appsLaunch = "apps.launch"
    case appsUninstall = "apps.uninstall"
    case dataPush = "data.push"
    case glassStatus = "glass.status"
    case capabilitiesList = "capabilities.list"
    case uiTree = "ui.tree"
    case uiTap = "ui.tap"
    case uiRegionColor = "ui.region_color"
    case uiMacSendChat = "ui.mac.send_chat"
    case uiMacWindowScreenshot = "ui.mac.window_screenshot"
    case twinStatus = "twin.status"
    case twinSync = "twin.sync"
    case twinResetStock = "twin.reset_stock"
}

enum CapabilityLane: String, Codable, Sendable {
    case lifecycle
    case inputPower
    case ramTransfer
    case build
    case readFast
}

enum CapabilityAudience: String, Codable, Sendable, Hashable {
    case http
    case macChat
    case emulatorBuilder
    case unifiedBuilder
    case ui
}

protocol CapabilityErrorConvertible: Error {
    var asCapabilityError: CapabilityError { get }
}

enum CapabilityPathError: Error, LocalizedError, Equatable, Sendable {
    case invalidPath(String)
    case forbidden(String)
    case notFound(String)
    case payloadTooLarge(String)
    case conflict(String)

    var errorDescription: String? {
        switch self {
        case .invalidPath(let msg),
             .forbidden(let msg),
             .notFound(let msg),
             .payloadTooLarge(let msg),
             .conflict(let msg):
            return msg
        }
    }
}

enum CapabilityError: Error, LocalizedError, Equatable, Sendable {
    case invalidArgument(String)
    case forbidden(String)
    case notFound(String)
    case conflict(String)
    case payloadTooLarge(String)
    case internalError(String)
    case unavailable(String)
    case timeout(String)

    var httpStatus: Int {
        switch self {
        case .invalidArgument: return 400
        case .forbidden: return 403
        case .notFound: return 404
        case .conflict: return 409
        case .payloadTooLarge: return 413
        case .internalError: return 500
        case .unavailable: return 503
        case .timeout: return 504
        }
    }

    var code: String {
        switch self {
        case .invalidArgument: return "invalid_argument"
        case .forbidden: return "forbidden"
        case .notFound: return "not_found"
        case .conflict: return "conflict"
        case .payloadTooLarge: return "payload_too_large"
        case .internalError: return "internal_error"
        case .unavailable: return "unavailable"
        case .timeout: return "timeout"
        }
    }

    var message: String {
        switch self {
        case .invalidArgument(let msg),
             .forbidden(let msg),
             .notFound(let msg),
             .conflict(let msg),
             .payloadTooLarge(let msg),
             .internalError(let msg),
             .unavailable(let msg),
             .timeout(let msg):
            return msg
        }
    }

    var errorDescription: String? { message }

    var httpJSON: [String: Any] {
        [
            "ok": false,
            "errorCode": code,
            "error": message,
        ]
    }

    var httpJSONData: Data {
        (try? JSONSerialization.data(withJSONObject: httpJSON, options: [.sortedKeys]))
            ?? Data("{\"ok\":false,\"errorCode\":\"internal_error\",\"error\":\"Serialization failed\"}".utf8)
    }

    func aiToolPayload() -> [String: Any] {
        let text = String(decoding: httpJSONData, as: UTF8.self)
        return [
            "success": false,
            "contentItems": [
                ["type": "inputText", "text": text]
            ],
        ]
    }

    static func from(_ error: Error) -> CapabilityError {
        if let cap = error as? CapabilityError {
            return cap
        }
        if let conv = error as? CapabilityErrorConvertible {
            return conv.asCapabilityError
        }
        if let pathErr = error as? CapabilityPathError {
            switch pathErr {
            case .invalidPath(let msg): return .invalidArgument(msg)
            case .forbidden(let msg): return .forbidden(msg)
            case .notFound(let msg): return .notFound(msg)
            case .payloadTooLarge(let msg): return .payloadTooLarge(msg)
            case .conflict(let msg): return .conflict(msg)
            }
        }
        let typeName = String(describing: type(of: error))
        let desc = error.localizedDescription
        if typeName == "CPIOError" {
            return .invalidArgument(desc)
        }
        if typeName == "EmulatorOSStoreError" {
            let raw = String(describing: error)
            if raw.hasPrefix("missingStockBundle") {
                return .unavailable(desc)
            }
            if raw.hasPrefix("fileNotFound") {
                return .notFound(desc)
            }
            if raw.hasPrefix("appsBoundMismatch") || raw.hasPrefix("shadowedByExternalRoot") {
                return .conflict(desc)
            }
            return .invalidArgument(desc)
        }
        if typeName == "EmulatorControlError" {
            let raw = String(describing: error)
            if raw.hasPrefix("invalidRequest") { return .invalidArgument(desc) }
            if raw.hasPrefix("notFound") { return .notFound(desc) }
            if raw.hasPrefix("conflict") { return .conflict(desc) }
            if raw.hasPrefix("unavailable") { return .unavailable(desc) }
            return .internalError(desc)
        }
        if typeName == "EmulatorHotSwapError" {
            let raw = String(describing: error)
            if raw.hasPrefix("invalidAppName") || raw.hasPrefix("invalidELF") || raw.hasPrefix("payloadTooLarge") {
                return raw.hasPrefix("payloadTooLarge") ? .payloadTooLarge(desc) : .invalidArgument(desc)
            }
            if raw.hasPrefix("busy") || raw.hasPrefix("alreadyInFlight") {
                return .conflict(desc)
            }
            if raw.hasPrefix("vhspUnavailable") || raw.hasPrefix("notAttached") {
                return .unavailable(desc)
            }
            if raw.hasPrefix("timeout") {
                return .timeout(desc)
            }
            return .internalError(desc)
        }
        if let cocoa = error as? CocoaError {
            if cocoa.code == .fileReadNoSuchFile || cocoa.code == .fileNoSuchFile {
                return .notFound(desc)
            }
            if cocoa.code == .fileReadNoPermission || cocoa.code == .fileWriteNoPermission {
                return .forbidden(desc)
            }
        }
        if let posix = error as? POSIXError {
            switch posix.code {
            case .ENOENT: return .notFound(desc)
            case .EACCES, .EPERM: return .forbidden(desc)
            case .EEXIST: return .conflict(desc)
            case .ETIMEDOUT: return .timeout(desc)
            default: break
            }
        }
        return .internalError(desc)
    }
}

// MARK: - JSON Schema Value & Capability Spec

indirect enum JSONSchemaValue: Codable, Equatable, Sendable {
    case object(
        properties: [String: JSONSchemaValue],
        required: [String] = [],
        additionalProperties: Bool? = nil,
        description: String? = nil
    )
    case string(description: String? = nil, enumValues: [String]? = nil, pattern: String? = nil)
    case integer(description: String? = nil, minimum: Int? = nil, maximum: Int? = nil, defaultValue: Int? = nil)
    case boolean(description: String? = nil, defaultValue: Bool? = nil)
    case array(items: JSONSchemaValue, description: String? = nil)

    func toJSONObject() -> [String: Any] {
        switch self {
        case let .object(properties, required, additionalProperties, description):
            var dict: [String: Any] = [
                "type": "object",
                "properties": properties.mapValues { $0.toJSONObject() },
            ]
            if !required.isEmpty {
                dict["required"] = required
            }
            if let additionalProperties {
                dict["additionalProperties"] = additionalProperties
            }
            if let description {
                dict["description"] = description
            }
            return dict
        case let .string(description, enumValues, pattern):
            var dict: [String: Any] = ["type": "string"]
            if let description { dict["description"] = description }
            if let enumValues { dict["enum"] = enumValues }
            if let pattern { dict["pattern"] = pattern }
            return dict
        case let .integer(description, minimum, maximum, defaultValue):
            var dict: [String: Any] = ["type": "integer"]
            if let description { dict["description"] = description }
            if let minimum { dict["minimum"] = minimum }
            if let maximum { dict["maximum"] = maximum }
            if let defaultValue { dict["default"] = defaultValue }
            return dict
        case let .boolean(description, defaultValue):
            var dict: [String: Any] = ["type": "boolean"]
            if let description { dict["description"] = description }
            if let defaultValue { dict["default"] = defaultValue }
            return dict
        case let .array(items, description):
            var dict: [String: Any] = [
                "type": "array",
                "items": items.toJSONObject(),
            ]
            if let description { dict["description"] = description }
            return dict
        }
    }

    private enum CodingKeys: String, CodingKey {
        case type, properties, required, additionalProperties, description
        case enumValues = "enum"
        case pattern, minimum, maximum
        case defaultValue = "default"
        case items
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .object(properties, required, additionalProperties, description):
            try c.encode("object", forKey: .type)
            try c.encode(properties, forKey: .properties)
            if !required.isEmpty { try c.encode(required, forKey: .required) }
            try c.encodeIfPresent(additionalProperties, forKey: .additionalProperties)
            try c.encodeIfPresent(description, forKey: .description)
        case let .string(description, enumValues, pattern):
            try c.encode("string", forKey: .type)
            try c.encodeIfPresent(description, forKey: .description)
            try c.encodeIfPresent(enumValues, forKey: .enumValues)
            try c.encodeIfPresent(pattern, forKey: .pattern)
        case let .integer(description, minimum, maximum, defaultValue):
            try c.encode("integer", forKey: .type)
            try c.encodeIfPresent(description, forKey: .description)
            try c.encodeIfPresent(minimum, forKey: .minimum)
            try c.encodeIfPresent(maximum, forKey: .maximum)
            try c.encodeIfPresent(defaultValue, forKey: .defaultValue)
        case let .boolean(description, defaultValue):
            try c.encode("boolean", forKey: .type)
            try c.encodeIfPresent(description, forKey: .description)
            try c.encodeIfPresent(defaultValue, forKey: .defaultValue)
        case let .array(items, description):
            try c.encode("array", forKey: .type)
            try c.encode(items, forKey: .items)
            try c.encodeIfPresent(description, forKey: .description)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let type = try c.decode(String.self, forKey: .type)
        let description = try c.decodeIfPresent(String.self, forKey: .description)
        switch type {
        case "object":
            let props = try c.decodeIfPresent([String: JSONSchemaValue].self, forKey: .properties) ?? [:]
            let req = try c.decodeIfPresent([String].self, forKey: .required) ?? []
            let addl = try c.decodeIfPresent(Bool.self, forKey: .additionalProperties)
            self = .object(properties: props, required: req, additionalProperties: addl, description: description)
        case "string":
            let ev = try c.decodeIfPresent([String].self, forKey: .enumValues)
            let pat = try c.decodeIfPresent(String.self, forKey: .pattern)
            self = .string(description: description, enumValues: ev, pattern: pat)
        case "integer":
            let mn = try c.decodeIfPresent(Int.self, forKey: .minimum)
            let mx = try c.decodeIfPresent(Int.self, forKey: .maximum)
            let dv = try c.decodeIfPresent(Int.self, forKey: .defaultValue)
            self = .integer(description: description, minimum: mn, maximum: mx, defaultValue: dv)
        case "boolean":
            let dv = try c.decodeIfPresent(Bool.self, forKey: .defaultValue)
            self = .boolean(description: description, defaultValue: dv)
        case "array":
            let items = try c.decode(JSONSchemaValue.self, forKey: .items)
            self = .array(items: items, description: description)
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: c, debugDescription: "Unsupported JSON schema type \(type)")
        }
    }
}

struct CapabilitySpec: Sendable {
    let id: CapabilityID
    let aiToolName: String
    let httpMethod: String
    let httpPath: String
    let actionDiscriminator: String?
    let lane: CapabilityLane
    let audiences: Set<CapabilityAudience>
    let summary: String
    let inputSchema: JSONSchemaValue
    let mutating: Bool

    var httpRoute: (method: String, path: String, actionDiscriminator: String?) {
        (httpMethod, httpPath, actionDiscriminator)
    }

    func codexToolDefinition() -> [String: Any] {
        [
            "type": "function",
            "name": aiToolName,
            "description": summary,
            "inputSchema": inputSchema.toJSONObject(),
        ]
    }
}

// MARK: - Typed Codable IO Structs

struct EmptyCapabilityInput: Codable, Equatable, Sendable {
    init() {}
}

struct AccelLaunchInput: Codable, Equatable, Sendable {
    var accel: String?

    init(accel: String? = nil) {
        self.accel = accel
    }
}

struct AccelControlInput: Codable, Equatable, Sendable {
    var policy: String?
    var accel: String?
    var retryHVF: Bool?
    var action: String?
    var clearFallbackCache: Bool?
    var reboot: Bool?

    init(
        policy: String? = nil,
        accel: String? = nil,
        retryHVF: Bool? = nil,
        action: String? = nil,
        clearFallbackCache: Bool? = nil,
        reboot: Bool? = nil
    ) {
        self.policy = policy
        self.accel = accel
        self.retryHVF = retryHVF
        self.action = action
        self.clearFallbackCache = clearFallbackCache
        self.reboot = reboot
    }
}

struct InputTextInput: Codable, Equatable, Sendable {
    var text: String

    init(text: String) {
        self.text = text
    }
}

struct InputKeyInput: Codable, Equatable, Sendable {
    var code: Int
    var action: Int

    init(code: Int, action: Int = 2) {
        self.code = code
        self.action = action
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.code = try c.decode(Int.self, forKey: .code)
        self.action = (try c.decodeIfPresent(Int.self, forKey: .action)) ?? 2
    }
}

struct AppHotSwapInput: Codable, Equatable, Sendable {
    var name: String
    var binaryPath: String?
    var dataBase64: String?
    var title: String?
    var launch: Bool
    var persist: Bool
    var allowShadow: Bool

    init(
        name: String,
        binaryPath: String? = nil,
        dataBase64: String? = nil,
        title: String? = nil,
        launch: Bool = true,
        persist: Bool = true,
        allowShadow: Bool = true
    ) {
        self.name = name
        self.binaryPath = binaryPath
        self.dataBase64 = dataBase64
        self.title = title
        self.launch = launch
        self.persist = persist
        self.allowShadow = allowShadow
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.binaryPath = try c.decodeIfPresent(String.self, forKey: .binaryPath)
        self.dataBase64 = try c.decodeIfPresent(String.self, forKey: .dataBase64)
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.launch = (try c.decodeIfPresent(Bool.self, forKey: .launch)) ?? true
        self.persist = (try c.decodeIfPresent(Bool.self, forKey: .persist)) ?? true
        self.allowShadow = (try c.decodeIfPresent(Bool.self, forKey: .allowShadow)) ?? true
    }
}

struct AppRollbackInput: Codable, Equatable, Sendable {
    var name: String
    var toStock: Bool
    var launch: Bool
    var persist: Bool

    init(name: String, toStock: Bool = true, launch: Bool = true, persist: Bool = true) {
        self.name = name
        self.toStock = toStock
        self.launch = launch
        self.persist = persist
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.toStock = (try c.decodeIfPresent(Bool.self, forKey: .toStock)) ?? true
        self.launch = (try c.decodeIfPresent(Bool.self, forKey: .launch)) ?? true
        self.persist = (try c.decodeIfPresent(Bool.self, forKey: .persist)) ?? true
    }
}

struct PowerKeyInput: Codable, Equatable, Sendable {
    var action: String
    var holdMs: Int

    init(holdMs: Int = 120) {
        self.action = "key"
        self.holdMs = max(0, min(5000, holdMs))
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.action = (try c.decodeIfPresent(String.self, forKey: .action)) ?? "key"
        let rawHold = (try c.decodeIfPresent(Int.self, forKey: .holdMs)) ?? 120
        self.holdMs = max(0, min(5000, rawHold))
    }
}

struct PowerWakeInput: Codable, Equatable, Sendable {
    var action: String

    init() { self.action = "wake" }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.action = (try c.decodeIfPresent(String.self, forKey: .action)) ?? "wake"
    }
}

struct PowerBatteryInput: Codable, Equatable, Sendable {
    var action: String
    var percent: Int

    init(percent: Int) {
        self.action = "battery"
        self.percent = max(0, min(100, percent))
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.action = (try c.decodeIfPresent(String.self, forKey: .action)) ?? "battery"
        let rawPct = try c.decode(Int.self, forKey: .percent)
        self.percent = max(0, min(100, rawPct))
    }
}

struct ScreenshotInput: Codable, Equatable, Sendable {
    var source: String
    var format: String
    var outputPath: String?

    init(source: String = "ram", format: String = "png", outputPath: String? = nil) {
        self.source = source.lowercased()
        self.format = format.lowercased()
        self.outputPath = outputPath
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.source = ((try c.decodeIfPresent(String.self, forKey: .source)) ?? "ram").lowercased()
        self.format = ((try c.decodeIfPresent(String.self, forKey: .format)) ?? "png").lowercased()
        self.outputPath = try c.decodeIfPresent(String.self, forKey: .outputPath)
    }
}

struct TouchInput: Codable, Equatable, Sendable {
    var x: Int
    var y: Int
    var down: Bool

    init(x: Int, y: Int, down: Bool) {
        self.x = x
        self.y = y
        self.down = down
    }
}

struct TapInput: Codable, Equatable, Sendable {
    var x: Int
    var y: Int
    var holdMs: Int

    init(x: Int, y: Int, holdMs: Int = 60) {
        self.x = x
        self.y = y
        self.holdMs = max(10, min(2000, holdMs))
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.x = try c.decode(Int.self, forKey: .x)
        self.y = try c.decode(Int.self, forKey: .y)
        let rawHold = (try c.decodeIfPresent(Int.self, forKey: .holdMs)) ?? 60
        self.holdMs = max(10, min(2000, rawHold))
    }
}

struct SwipeInput: Codable, Equatable, Sendable {
    var x1: Int
    var y1: Int
    var x2: Int
    var y2: Int
    var durationMs: Int

    init(x1: Int, y1: Int, x2: Int, y2: Int, durationMs: Int = 350) {
        self.x1 = x1
        self.y1 = y1
        self.x2 = x2
        self.y2 = y2
        self.durationMs = max(60, min(3000, durationMs))
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.x1 = try c.decode(Int.self, forKey: .x1)
        self.y1 = try c.decode(Int.self, forKey: .y1)
        self.x2 = try c.decode(Int.self, forKey: .x2)
        self.y2 = try c.decode(Int.self, forKey: .y2)
        let rawDur = (try c.decodeIfPresent(Int.self, forKey: .durationMs)) ?? 350
        self.durationMs = max(60, min(3000, rawDur))
    }
}

struct LogsInput: Codable, Equatable, Sendable {
    var source: String
    var tail: Int

    init(source: String = "serial", tail: Int = 200) {
        self.source = source.lowercased()
        self.tail = max(1, min(5000, tail))
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.source = ((try c.decodeIfPresent(String.self, forKey: .source)) ?? "serial").lowercased()
        let rawTail = (try c.decodeIfPresent(Int.self, forKey: .tail)) ?? 200
        self.tail = max(1, min(5000, rawTail))
    }
}

struct InitfsListInput: Codable, Equatable, Sendable {
    var base: String

    init(base: String = "active") {
        self.base = base.lowercased()
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.base = ((try c.decodeIfPresent(String.self, forKey: .base)) ?? "active").lowercased()
    }
}

struct PatchInitfsSetItem: Codable, Equatable, Sendable {
    var path: String
    var sourcePath: String?
    var dataBase64: String?
    var mode: UInt32?

    init(path: String, sourcePath: String? = nil, dataBase64: String? = nil, mode: UInt32? = nil) {
        self.path = path
        self.sourcePath = sourcePath
        self.dataBase64 = dataBase64
        self.mode = mode
    }
}

struct PatchInitfsInput: Codable, Equatable, Sendable {
    var base: String
    var set: [PatchInitfsSetItem]
    var remove: [String]
    var titles: [String: String]
    var reboot: Bool

    init(
        base: String = "active",
        set: [PatchInitfsSetItem] = [],
        remove: [String] = [],
        titles: [String: String] = [:],
        reboot: Bool = true
    ) {
        self.base = base
        self.set = set
        self.remove = remove
        self.titles = titles
        self.reboot = reboot
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.base = (try c.decodeIfPresent(String.self, forKey: .base)) ?? "active"
        self.set = (try c.decodeIfPresent([PatchInitfsSetItem].self, forKey: .set)) ?? []
        self.remove = (try c.decodeIfPresent([String].self, forKey: .remove)) ?? []
        self.titles = (try c.decodeIfPresent([String: String].self, forKey: .titles)) ?? [:]
        self.reboot = (try c.decodeIfPresent(Bool.self, forKey: .reboot)) ?? true
    }
}

struct ApplyOSInput: Codable, Equatable, Sendable {
    var initfsPath: String?
    var imagePath: String?
    var planPath: String?
    var rollbackFloorPath: String?
    var description: String?
    var reboot: Bool

    init(
        initfsPath: String? = nil,
        imagePath: String? = nil,
        planPath: String? = nil,
        rollbackFloorPath: String? = nil,
        description: String? = nil,
        reboot: Bool = true
    ) {
        self.initfsPath = initfsPath
        self.imagePath = imagePath
        self.planPath = planPath
        self.rollbackFloorPath = rollbackFloorPath
        self.description = description
        self.reboot = reboot
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.initfsPath = try c.decodeIfPresent(String.self, forKey: .initfsPath)
        self.imagePath = try c.decodeIfPresent(String.self, forKey: .imagePath)
        self.planPath = try c.decodeIfPresent(String.self, forKey: .planPath)
        self.rollbackFloorPath = try c.decodeIfPresent(String.self, forKey: .rollbackFloorPath)
        self.description = try c.decodeIfPresent(String.self, forKey: .description)
        self.reboot = (try c.decodeIfPresent(Bool.self, forKey: .reboot)) ?? true
    }
}

struct OSResetInput: Codable, Equatable, Sendable {
    var reboot: Bool

    init(reboot: Bool = true) {
        self.reboot = reboot
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.reboot = (try c.decodeIfPresent(Bool.self, forKey: .reboot)) ?? true
    }
}

struct DiskResetInput: Codable, Equatable, Sendable {
    var confirm: Bool
    var reboot: Bool

    init(confirm: Bool = false, reboot: Bool = false) {
        self.confirm = confirm
        self.reboot = reboot
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.confirm = (try c.decodeIfPresent(Bool.self, forKey: .confirm)) ?? false
        self.reboot = (try c.decodeIfPresent(Bool.self, forKey: .reboot)) ?? false
    }
}

struct OSBuildAppInput: Codable, Equatable, Sendable {
    var name: String
    var arch: String
    var offline: Bool
    var patchInitfs: Bool
    var title: String?
    var reboot: Bool
    var hotswap: Bool?

    init(
        name: String,
        arch: String = "aarch64",
        offline: Bool = true,
        patchInitfs: Bool = true,
        title: String? = nil,
        reboot: Bool = true,
        hotswap: Bool? = nil
    ) {
        self.name = name
        self.arch = arch
        self.offline = offline
        self.patchInitfs = patchInitfs
        self.title = title
        self.reboot = reboot
        self.hotswap = hotswap
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.arch = (try c.decodeIfPresent(String.self, forKey: .arch)) ?? "aarch64"
        self.offline = (try c.decodeIfPresent(Bool.self, forKey: .offline)) ?? true
        self.patchInitfs = (try c.decodeIfPresent(Bool.self, forKey: .patchInitfs)) ?? true
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.reboot = (try c.decodeIfPresent(Bool.self, forKey: .reboot)) ?? true
        self.hotswap = try c.decodeIfPresent(Bool.self, forKey: .hotswap)
    }
}

struct AppBuildInput: Codable, Equatable, Sendable {
    var name: String
    var title: String?
    var language: String?
    var workspacePath: String?
    var phoneKey: String?

    init(
        name: String,
        title: String? = nil,
        language: String? = nil,
        workspacePath: String? = nil,
        phoneKey: String? = nil
    ) {
        self.name = name
        self.title = title
        self.language = language
        self.workspacePath = workspacePath
        self.phoneKey = phoneKey
    }
}

struct AppInstallInput: Codable, Equatable, Sendable {
    var name: String
    var title: String?
    var bundlePath: String?
    var binaryPath: String?
    var dataBase64: String?
    var manifestPath: String?
    var manifest: String?
    var launch: Bool
    var reboot: Bool

    init(
        name: String,
        title: String? = nil,
        bundlePath: String? = nil,
        binaryPath: String? = nil,
        dataBase64: String? = nil,
        manifestPath: String? = nil,
        manifest: String? = nil,
        launch: Bool = false,
        reboot: Bool = false
    ) {
        self.name = name
        self.title = title
        self.bundlePath = bundlePath
        self.binaryPath = binaryPath
        self.dataBase64 = dataBase64
        self.manifestPath = manifestPath
        self.manifest = manifest
        self.launch = launch
        self.reboot = reboot
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.title = try c.decodeIfPresent(String.self, forKey: .title)
        self.bundlePath = try c.decodeIfPresent(String.self, forKey: .bundlePath)
        self.binaryPath = try c.decodeIfPresent(String.self, forKey: .binaryPath)
        self.dataBase64 = try c.decodeIfPresent(String.self, forKey: .dataBase64)
        self.manifestPath = try c.decodeIfPresent(String.self, forKey: .manifestPath)
        self.manifest = try c.decodeIfPresent(String.self, forKey: .manifest)
        self.launch = (try c.decodeIfPresent(Bool.self, forKey: .launch)) ?? false
        self.reboot = (try c.decodeIfPresent(Bool.self, forKey: .reboot)) ?? false
    }
}

struct AppNameInput: Codable, Equatable, Sendable {
    var name: String

    init(name: String) {
        self.name = name
    }
}

struct DataPushInput: Codable, Equatable, Sendable {
    var relPath: String
    var sourcePath: String?
    var dataBase64: String?

    init(relPath: String, sourcePath: String? = nil, dataBase64: String? = nil) {
        self.relPath = relPath
        self.sourcePath = sourcePath
        self.dataBase64 = dataBase64
    }
}

struct CapabilityManifestItem: Codable, Equatable, Sendable {
    let id: String
    let aiToolName: String
    let method: String
    let path: String
    let actionDiscriminator: String?
    let lane: String
    let audiences: [String]
    let mutating: Bool
    let summary: String
    let inputSchema: JSONSchemaValue
}

struct CapabilityListOutput: Codable, Equatable, Sendable {
    let ok: Bool
    let protocolVersion: Int
    let authRequired: Bool
    let capabilities: [CapabilityManifestItem]
}

// MARK: - Capability Catalog

enum CapabilityCatalog {
    static let protocolVersion = 2

    static let specs: [CapabilitySpec] = [
        CapabilitySpec(
            id: .status,
            aiToolName: "emulator_status",
            httpMethod: "GET",
            httpPath: "/v1/status",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Get live status of the Mac VioletOS emulator (running state, OS layer, boot health, pairing status, supportDir, control socket, and local VioletOS repoPath if available).",
            inputSchema: .object(properties: [:]),
            mutating: false
        ),
        CapabilitySpec(
            id: .start,
            aiToolName: "emulator_start",
            httpMethod: "POST",
            httpPath: "/v1/start",
            actionDiscriminator: nil,
            lane: .lifecycle,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "Start the VioletOS emulator if not already running.",
            inputSchema: .object(properties: [:]),
            mutating: true
        ),
        CapabilitySpec(
            id: .stop,
            aiToolName: "emulator_stop",
            httpMethod: "POST",
            httpPath: "/v1/stop",
            actionDiscriminator: nil,
            lane: .lifecycle,
            audiences: [.http, .macChat, .ui],
            summary: "Stop the running VioletOS emulator cleanly.",
            inputSchema: .object(properties: [:]),
            mutating: true
        ),
        CapabilitySpec(
            id: .reboot,
            aiToolName: "emulator_reboot",
            httpMethod: "POST",
            httpPath: "/v1/reboot",
            actionDiscriminator: nil,
            lane: .lifecycle,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "Start or cleanly reboot the VioletOS emulator (reloading any updated initfs.cpio or qemu64.bin from disk).",
            inputSchema: .object(properties: [:]),
            mutating: true
        ),
        CapabilitySpec(
            id: .hardReset,
            aiToolName: "emulator_hard_reset",
            httpMethod: "POST",
            httpPath: "/v1/hard-reset",
            actionDiscriminator: nil,
            lane: .lifecycle,
            audiences: [.http, .macChat, .ui],
            summary: "Perform an in-memory QMP system_reset on the running VioletOS emulator.",
            inputSchema: .object(properties: [:]),
            mutating: true
        ),
        CapabilitySpec(
            id: .powerKey,
            aiToolName: "emulator_power_key",
            httpMethod: "POST",
            httpPath: "/v1/power",
            actionDiscriminator: "key",
            lane: .inputPower,
            audiences: [.http, .macChat, .ui],
            summary: "Press the emulator hardware power button for holdMs milliseconds.",
            inputSchema: .object(properties: [
                "holdMs": .integer(description: "Hold duration in milliseconds (0..5000)", minimum: 0, maximum: 5000, defaultValue: 120)
            ]),
            mutating: true
        ),
        CapabilitySpec(
            id: .powerWake,
            aiToolName: "emulator_power_wake",
            httpMethod: "POST",
            httpPath: "/v1/power",
            actionDiscriminator: "wake",
            lane: .inputPower,
            audiences: [.http, .macChat, .ui],
            summary: "Wake the emulator screen from sleep.",
            inputSchema: .object(properties: [:]),
            mutating: true
        ),
        CapabilitySpec(
            id: .powerBattery,
            aiToolName: "emulator_power_battery",
            httpMethod: "POST",
            httpPath: "/v1/power",
            actionDiscriminator: "battery",
            lane: .inputPower,
            audiences: [.http, .macChat, .ui],
            summary: "Set the simulated emulator battery level (0..100%).",
            inputSchema: .object(
                properties: [
                    "percent": .integer(description: "Battery percentage (0..100)", minimum: 0, maximum: 100)
                ],
                required: ["percent"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .screenshot,
            aiToolName: "emulator_screenshot",
            httpMethod: "GET",
            httpPath: "/v1/screenshot",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Capture a live 720x1600 PNG screenshot from the running VioletOS emulator framebuffer.",
            inputSchema: .object(properties: [
                "source": .string(description: "Screenshot source (ram or phonelink)", enumValues: ["ram", "phonelink"]),
                "format": .string(description: "Response format (png or json)", enumValues: ["png", "json"]),
                "outputPath": .string(description: "Optional .png path inside temporaryDirectory, supportDir/screenshots, or activeWorkspace/screenshots"),
            ]),
            mutating: false
        ),
        CapabilitySpec(
            id: .inputTouch,
            aiToolName: "emulator_input_touch",
            httpMethod: "POST",
            httpPath: "/v1/input/touch",
            actionDiscriminator: nil,
            lane: .inputPower,
            audiences: [.http, .ui],
            summary: "Send a low-level touch down or up event at pixel coordinates (x, y).",
            inputSchema: .object(
                properties: [
                    "x": .integer(description: "X pixel (0..719)", minimum: 0, maximum: 719),
                    "y": .integer(description: "Y pixel (0..1599)", minimum: 0, maximum: 1599),
                    "down": .boolean(description: "Touch down (true) or release (false)"),
                ],
                required: ["x", "y", "down"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .inputTap,
            aiToolName: "emulator_input_tap",
            httpMethod: "POST",
            httpPath: "/v1/input/tap",
            actionDiscriminator: nil,
            lane: .inputPower,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Tap the emulator screen at pixel coordinates (x, y).",
            inputSchema: .object(
                properties: [
                    "x": .integer(description: "X pixel (0..719)", minimum: 0, maximum: 719),
                    "y": .integer(description: "Y pixel (0..1599)", minimum: 0, maximum: 1599),
                    "holdMs": .integer(description: "Tap hold duration in milliseconds", minimum: 10, maximum: 2000, defaultValue: 60),
                ],
                required: ["x", "y"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .inputSwipe,
            aiToolName: "emulator_input_swipe",
            httpMethod: "POST",
            httpPath: "/v1/input/swipe",
            actionDiscriminator: nil,
            lane: .inputPower,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Swipe across the emulator screen from (x1, y1) to (x2, y2).",
            inputSchema: .object(
                properties: [
                    "x1": .integer(description: "Start X pixel (0..719)", minimum: 0, maximum: 719),
                    "y1": .integer(description: "Start Y pixel (0..1599)", minimum: 0, maximum: 1599),
                    "x2": .integer(description: "End X pixel (0..719)", minimum: 0, maximum: 719),
                    "y2": .integer(description: "End Y pixel (0..1599)", minimum: 0, maximum: 1599),
                    "durationMs": .integer(description: "Swipe duration in milliseconds", minimum: 60, maximum: 3000, defaultValue: 350),
                ],
                required: ["x1", "y1", "x2", "y2"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .inputHome,
            aiToolName: "emulator_input_home",
            httpMethod: "POST",
            httpPath: "/v1/input/home",
            actionDiscriminator: nil,
            lane: .inputPower,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Perform the VioletOS home swipe-up gesture on the emulator.",
            inputSchema: .object(properties: [:]),
            mutating: true
        ),
        CapabilitySpec(
            id: .logs,
            aiToolName: "emulator_logs",
            httpMethod: "GET",
            httpPath: "/v1/logs",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Read recent emulator logs (serial, runtime, qemu, host, or agent).",
            inputSchema: .object(
                properties: [
                    "source": .string(description: "Log source", enumValues: ["serial", "runtime", "qemu", "host", "agent"]),
                    "tail": .integer(description: "Number of trailing lines (1..5000)", minimum: 1, maximum: 5000, defaultValue: 200),
                ],
                required: ["source"]
            ),
            mutating: false
        ),
        CapabilitySpec(
            id: .osStatus,
            aiToolName: "emulator_os_status",
            httpMethod: "GET",
            httpPath: "/v1/os/status",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "Inspect emulator OS layering, stock/override digests, and watchdog boot verification state.",
            inputSchema: .object(properties: [:]),
            mutating: false
        ),
        CapabilitySpec(
            id: .osInitfsList,
            aiToolName: "emulator_os_initfs_list",
            httpMethod: "GET",
            httpPath: "/v1/os/initfs/list",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "List entries inside the active or stock initfs.cpio archive.",
            inputSchema: .object(properties: [
                "base": .string(description: "Archive base (active or stock)", enumValues: ["active", "stock"])
            ]),
            mutating: false
        ),
        CapabilitySpec(
            id: .osInitfsPatch,
            aiToolName: "emulator_os_initfs_patch",
            httpMethod: "POST",
            httpPath: "/v1/os/initfs/patch",
            actionDiscriminator: nil,
            lane: .lifecycle,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "Patch entries inside the mutable initfs.cpio OS override and optionally reboot the emulator cleanly.",
            inputSchema: .object(
                properties: [
                    "base": .string(description: "Base initfs to patch (active or stock)", enumValues: ["active", "stock"]),
                    "set": .array(
                        items: .object(
                            properties: [
                                "path": .string(description: "Guest path inside initfs.cpio, e.g. apps/home"),
                                "sourcePath": .string(description: "Absolute host file path"),
                                "dataBase64": .string(description: "Base64 file payload"),
                                "mode": .integer(description: "Optional POSIX mode"),
                            ],
                            required: ["path"]
                        ),
                        description: "Files to add or replace inside initfs.cpio"
                    ),
                    "remove": .array(items: .string(), description: "Guest paths to remove"),
                    "titles": .object(properties: [:], additionalProperties: true, description: "Optional apps/.home title overrides"),
                    "reboot": .boolean(description: "Reboot emulator immediately if running", defaultValue: true),
                ]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .osApply,
            aiToolName: "emulator_os_apply",
            httpMethod: "POST",
            httpPath: "/v1/os/apply",
            actionDiscriminator: nil,
            lane: .lifecycle,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "Apply custom OS override artifacts (initfs.cpio, qemu64.bin, qemu64.json, rollback-floor) and optionally reboot. From a VioletOS checkout this also readies the same source to send to the owner's Moto G Play 2024 (phoneStaged, phoneNote).",
            inputSchema: .object(properties: [
                "initfsPath": .string(description: "Path to custom initfs.cpio"),
                "imagePath": .string(description: "Path to custom qemu64.bin"),
                "planPath": .string(description: "Path to custom qemu64.json"),
                "rollbackFloorPath": .string(description: "Path to custom rollback-floor"),
                "description": .string(description: "Human-readable description of override"),
                "reboot": .boolean(description: "Reboot emulator immediately if running", defaultValue: true),
            ]),
            mutating: true
        ),
        CapabilitySpec(
            id: .osReset,
            aiToolName: "emulator_os_reset",
            httpMethod: "POST",
            httpPath: "/v1/os/reset",
            actionDiscriminator: nil,
            lane: .lifecycle,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "Reset the emulator OS override back to bundled Stock OS (preserving /data and installed user apps) and optionally reboot.",
            inputSchema: .object(properties: [
                "reboot": .boolean(description: "Reboot emulator immediately if running", defaultValue: true)
            ]),
            mutating: true
        ),
        CapabilitySpec(
            id: .osBuildApp,
            aiToolName: "emulator_os_build_app",
            httpMethod: "POST",
            httpPath: "/v1/os/build-app",
            actionDiscriminator: nil,
            lane: .build,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "Build a single built-in VioletOS app from the local checkout, optionally patch it into initfs.cpio, and reboot cleanly.",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "Built-in app directory name under apps/open/"),
                    "arch": .string(description: "Target architecture", enumValues: ["aarch64", "aarch32"]),
                    "offline": .boolean(description: "Pass --offline to cargo build", defaultValue: true),
                    "patchInitfs": .boolean(description: "Patch built binary into initfs.cpio override", defaultValue: true),
                    "title": .string(description: "Optional apps/.home title override"),
                    "reboot": .boolean(description: "Reboot emulator after patching initfs", defaultValue: true),
                ],
                required: ["name"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .diskReset,
            aiToolName: "emulator_disk_reset",
            httpMethod: "POST",
            httpPath: "/v1/disk/reset",
            actionDiscriminator: nil,
            lane: .lifecycle,
            audiences: [.http, .ui],
            summary: "Factory-reset the emulator virtual disk and emulator-only pairing state (requires confirm=true; never affects physical phones).",
            inputSchema: .object(
                properties: [
                    "confirm": .boolean(description: "Must be true to confirm factory disk wipe"),
                    "reboot": .boolean(description: "Restart emulator if it was running", defaultValue: false),
                ],
                required: ["confirm"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .appsList,
            aiToolName: "emulator_apps_list",
            httpMethod: "GET",
            httpPath: "/v1/apps",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "List built-in ROM apps and user-installed apps on the VioletOS emulator.",
            inputSchema: .object(properties: [:]),
            mutating: false
        ),
        CapabilitySpec(
            id: .appsBuild,
            aiToolName: "emulator_apps_build",
            httpMethod: "POST",
            httpPath: "/v1/apps/build",
            actionDiscriminator: nil,
            lane: .build,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "Build a workspace app (Python or Rust) for VioletOS inside a managed workspace.",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "App package name (1..12 of a-z, 0-9, _, -)", pattern: "^[a-z0-9_-]{1,12}$"),
                    "title": .string(description: "Optional display title"),
                    "language": .string(description: "Optional language hint (python, rust or c)", enumValues: ["python", "rust", "c"]),
                    "workspacePath": .string(description: "Optional managed workspace path"),
                    "phoneKey": .string(description: "Optional target emulator phone key"),
                ],
                required: ["name"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .appsInstall,
            aiToolName: "emulator_apps_install",
            httpMethod: "POST",
            httpPath: "/v1/apps/install",
            actionDiscriminator: nil,
            lane: .ramTransfer,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "Install a user app (VBDL1 bundle, ELF binary, or Python script) onto the running emulator, or patch a built-in ROM app.",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "App package name (1..12 of a-z, 0-9, _, -)", pattern: "^[a-z0-9_-]{1,12}$"),
                    "title": .string(description: "Optional display title"),
                    "bundlePath": .string(description: "Path to pre-packed VBDL1 bundle"),
                    "binaryPath": .string(description: "Path to ELF binary or Python script"),
                    "dataBase64": .string(description: "Base64-encoded binary or script"),
                    "manifestPath": .string(description: "Optional path to manifest.txt"),
                    "manifest": .string(description: "Optional inline manifest text"),
                    "launch": .boolean(description: "Launch app after install", defaultValue: false),
                ],
                required: ["name"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .appsLaunch,
            aiToolName: "emulator_apps_launch",
            httpMethod: "POST",
            httpPath: "/v1/apps/launch",
            actionDiscriminator: nil,
            lane: .inputPower,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Launch an installed or built-in app on the VioletOS emulator.",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "App package name")
                ],
                required: ["name"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .appsUninstall,
            aiToolName: "emulator_apps_uninstall",
            httpMethod: "POST",
            httpPath: "/v1/apps/uninstall",
            actionDiscriminator: nil,
            lane: .ramTransfer,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "Uninstall a user app from the VioletOS emulator.",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "App package name")
                ],
                required: ["name"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .dataPush,
            aiToolName: "emulator_data_push",
            httpMethod: "POST",
            httpPath: "/v1/data/push",
            actionDiscriminator: nil,
            lane: .ramTransfer,
            audiences: [.http, .macChat, .ui],
            summary: "Push a file to /data/<relPath> on the running emulator over shared RAM.",
            inputSchema: .object(
                properties: [
                    "relPath": .string(description: "Relative path under /data/"),
                    "sourcePath": .string(description: "Host source file path"),
                    "dataBase64": .string(description: "Base64 file payload"),
                ],
                required: ["relPath"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .glassStatus,
            aiToolName: "emulator_glass_status",
            httpMethod: "GET",
            httpPath: "/v1/glass/status",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .macChat, .ui],
            summary: "Inspect Violet Glass daemon status.",
            inputSchema: .object(properties: [:]),
            mutating: false
        ),
        CapabilitySpec(
            id: .accel,
            aiToolName: "emulator_accel",
            httpMethod: "POST",
            httpPath: "/v1/accel",
            actionDiscriminator: nil,
            lane: .lifecycle,
            audiences: [.http, .macChat, .ui],
            summary: "Configure emulator accelerator policy (auto|hvf|tcg), clear HVF fallback cache, or retry HVF boot.",
            inputSchema: .object(
                properties: [
                    "policy": .string(description: "Accelerator policy override", enumValues: ["auto", "hvf", "tcg"]),
                    "accel": .string(description: "Alias for policy", enumValues: ["auto", "hvf", "tcg"]),
                    "retryHVF": .boolean(description: "Clear HVF fallback cache and retry booting with HVF"),
                    "clearFallbackCache": .boolean(description: "Clear persisted HVF fallback blacklist"),
                    "reboot": .boolean(description: "Reboot running emulator after updating policy"),
                ]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .inputText,
            aiToolName: "emulator_input_text",
            httpMethod: "POST",
            httpPath: "/v1/input/text",
            actionDiscriminator: nil,
            lane: .inputPower,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Inject UTF-8 text into the focused guest app via the VSHM command ring.",
            inputSchema: .object(
                properties: [
                    "text": .string(description: "UTF-8 text string to inject"),
                ],
                required: ["text"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .inputKey,
            aiToolName: "emulator_input_key",
            httpMethod: "POST",
            httpPath: "/v1/input/key",
            actionDiscriminator: nil,
            lane: .inputPower,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Send a hardware/HID key event via the VSHM command ring.",
            inputSchema: .object(
                properties: [
                    "code": .integer(description: "Key code (e.g. 0x100|HID usage, 0x201 Home, 0x202 Power)"),
                    "action": .integer(description: "0=up, 1=down, 2=tap (default 2)", minimum: 0, maximum: 2, defaultValue: 2),
                ],
                required: ["code"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .inputMultitouch,
            aiToolName: "emulator_input_multitouch",
            httpMethod: "POST",
            httpPath: "/v1/input/multitouch",
            actionDiscriminator: nil,
            lane: .inputPower,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Send up to 6 simultaneous touch contacts via the VSHM display touch ring.",
            inputSchema: .object(
                properties: [
                    "contacts": .array(
                        items: .object(
                            properties: [
                                "id": .integer(description: "Contact ID (0..5)", minimum: 0, maximum: 5),
                                "x": .integer(description: "X pixel (0..719)", minimum: 0, maximum: 719),
                                "y": .integer(description: "Y pixel (0..1599)", minimum: 0, maximum: 1599),
                                "phase": .string(description: "Contact phase (down|move|up|cancel)"),
                            ],
                            required: ["id", "x", "y"]
                        ),
                        description: "Array of simultaneous touch contacts"
                    ),
                ],
                required: ["contacts"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .shmStats,
            aiToolName: "emulator_shm_stats",
            httpMethod: "GET",
            httpPath: "/v1/shm/stats",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Read live VSHM shared-memory ring status, telemetry, and latency stats.",
            inputSchema: .object(properties: [:]),
            mutating: false
        ),
        CapabilitySpec(
            id: .uiTree,
            aiToolName: "emulator_ui_tree",
            httpMethod: "GET",
            httpPath: "/v1/ui/tree",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Read the live VioletOS semantic UI tree (violet.ui_tree.v1), active app, lock/compositor state, and element screen-space bounds.",
            inputSchema: .object(properties: [:]),
            mutating: false
        ),
        CapabilitySpec(
            id: .uiTap,
            aiToolName: "emulator_ui_tap",
            httpMethod: "POST",
            httpPath: "/v1/ui/tap",
            actionDiscriminator: nil,
            lane: .inputPower,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Tap a VioletOS UI element by semantic id, package, or label (resolves live bounds from ui-tree, zero hardcoded coordinates).",
            inputSchema: .object(
                properties: [
                    "element": .string(description: "Semantic element ID (e.g. tile.music, home.agent_key)"),
                    "package": .string(description: "App package name (e.g. music, settings)"),
                    "label": .string(description: "Visible element label"),
                    "holdMs": .integer(description: "Tap hold duration in milliseconds (default 60)", minimum: 10, maximum: 2000, defaultValue: 60),
                ]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .uiRegionColor,
            aiToolName: "emulator_ui_region_color",
            httpMethod: "POST",
            httpPath: "/v1/ui/region-color",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .macChat, .emulatorBuilder, .unifiedBuilder, .ui],
            summary: "Sample inset interior pixels of a semantic UI element or device rect directly from guest.ram framebuffer and return dominant HSV hue/RGB.",
            inputSchema: .object(
                properties: [
                    "element": .string(description: "Semantic element ID (e.g. tile.music)"),
                    "package": .string(description: "App package name (e.g. music)"),
                    "label": .string(description: "Visible element label"),
                    "rect": .array(items: .integer(), description: "Explicit [x, y, w, h] in 720x1600 device pixels"),
                ]
            ),
            mutating: false
        ),
        CapabilitySpec(
            id: .uiMacSendChat,
            aiToolName: "mac_ui_send_chat",
            httpMethod: "POST",
            httpPath: "/v1/ui/mac/send-chat",
            actionDiscriminator: nil,
            lane: .inputPower,
            audiences: [.http, .ui],
            summary: "Send a chat message through Violet Agent's active composer in the background without hijacking mouse, keyboard, or focus.",
            inputSchema: .object(
                properties: [
                    "text": .string(description: "Chat message text to send"),
                    "newChat": .boolean(description: "Start a fresh Mac chat before sending (default false)", defaultValue: false),
                ],
                required: ["text"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .uiMacWindowScreenshot,
            aiToolName: "mac_ui_window_screenshot",
            httpMethod: "GET",
            httpPath: "/v1/ui/mac/window-screenshot",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .ui],
            summary: "Capture Violet Agent's main macOS window PNG via CGWindowListCreateImage in the background without stealing focus.",
            inputSchema: .object(properties: [:]),
            mutating: false
        ),
        CapabilitySpec(
            id: .twinStatus,
            aiToolName: "twin_status",
            httpMethod: "GET",
            httpPath: "/v1/twin/status",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .ui],
            summary: "Read Phone Twin mirroring status, applied generation, pending remote changes, cache stats, and sync metrics.",
            inputSchema: .object(properties: [:]),
            mutating: false
        ),
        CapabilitySpec(
            id: .twinSync,
            aiToolName: "twin_sync",
            httpMethod: "POST",
            httpPath: "/v1/twin/sync",
            actionDiscriminator: nil,
            lane: .ramTransfer,
            audiences: [.http, .ui],
            summary: "Trigger an incremental Phone Twin delta sync from the paired physical Violet phone into Preview.",
            inputSchema: .object(
                properties: [
                    "force": .boolean(description: "Allow syncing even when Preview has unpromoted edits (default false)", defaultValue: false),
                ]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .twinResetStock,
            aiToolName: "twin_reset_stock",
            httpMethod: "POST",
            httpPath: "/v1/twin/reset-stock",
            actionDiscriminator: nil,
            lane: .lifecycle,
            audiences: [.http, .ui],
            summary: "Reset Preview back to stock VioletOS, clearing any Phone Twin mirrored overlay.",
            inputSchema: .object(properties: [:]),
            mutating: true
        ),
        CapabilitySpec(
            id: .appsHotswap,
            aiToolName: "emulator_apps_hotswap",
            httpMethod: "POST",
            httpPath: "/v1/apps/hotswap",
            actionDiscriminator: nil,
            lane: .ramTransfer,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "Live RAM hot-swap a built-in VioletOS app ELF via VHSP (zero reboot) and optionally persist to initfs override.",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "Built-in app name (e.g. home, arcade)"),
                    "binaryPath": .string(description: "Absolute path to AArch64 PIE ELF binary"),
                    "dataBase64": .string(description: "Base64-encoded AArch64 PIE ELF binary"),
                    "title": .string(description: "Optional display title override"),
                    "launch": .boolean(description: "Relaunch app immediately after swapping (default true)", defaultValue: true),
                    "persist": .boolean(description: "Persist patched binary to override/initfs.cpio in background (default true)", defaultValue: true),
                    "allowShadow": .boolean(description: "Allow shadow cutover for foreground apps (default true)", defaultValue: true),
                ],
                required: ["name"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .appsRollback,
            aiToolName: "emulator_apps_rollback",
            httpMethod: "POST",
            httpPath: "/v1/apps/rollback",
            actionDiscriminator: nil,
            lane: .ramTransfer,
            audiences: [.http, .macChat, .unifiedBuilder, .ui],
            summary: "Rollback a hot-swapped built-in app to last-known-good or bundled stock.",
            inputSchema: .object(
                properties: [
                    "name": .string(description: "Built-in app name to rollback"),
                    "toStock": .boolean(description: "Revert to bundled stock instead of last-known-good (default true)", defaultValue: true),
                    "launch": .boolean(description: "Relaunch app after rollback (default true)", defaultValue: true),
                    "persist": .boolean(description: "Persist rollback to override/initfs.cpio (default true)", defaultValue: true),
                ],
                required: ["name"]
            ),
            mutating: true
        ),
        CapabilitySpec(
            id: .capabilitiesList,
            aiToolName: "emulator_capabilities_list",
            httpMethod: "GET",
            httpPath: "/v1/capabilities",
            actionDiscriminator: nil,
            lane: .readFast,
            audiences: [.http, .macChat, .ui],
            summary: "List all emulator control capabilities, HTTP routes, lanes, and input schemas.",
            inputSchema: .object(properties: [:]),
            mutating: false
        ),
    ]

    private static let byID: [CapabilityID: CapabilitySpec] = {
        Dictionary(uniqueKeysWithValues: specs.map { ($0.id, $0) })
    }()

    private static let byToolName: [String: CapabilitySpec] = {
        var map = Dictionary(uniqueKeysWithValues: specs.map { ($0.aiToolName, $0) })
        // Backward-compatible tool name aliases from legacy MacChat prompts:
        if let patchSpec = byID[.osInitfsPatch] {
            map["emulator_os_patch_initfs"] = patchSpec
        }
        if let hotswapSpec = byID[.appsHotswap] {
            map["emulator_hotswap"] = hotswapSpec
        }
        return map
    }()

    static func spec(for id: CapabilityID) -> CapabilitySpec {
        byID[id]!
    }

    static func spec(forToolName name: String) -> CapabilitySpec? {
        byToolName[name]
    }

    static func spec(forHTTPMethod method: String, path: String, actionDiscriminator: String? = nil) -> CapabilitySpec? {
        let upperMethod = method.uppercased()
        if let actionDiscriminator {
            let lowerAction = actionDiscriminator.lowercased()
            return specs.first {
                $0.httpMethod == upperMethod && $0.httpPath == path && $0.actionDiscriminator == lowerAction
            }
        }
        return specs.first {
            $0.httpMethod == upperMethod && $0.httpPath == path && $0.actionDiscriminator == nil
        }
    }

    static func codexTools(for audience: CapabilityAudience) -> [[String: Any]] {
        specs
            .filter { $0.audiences.contains(audience) }
            .map { $0.codexToolDefinition() }
    }

    /// Returns `.unifiedBuilder` when OS workspace modification is permitted, otherwise `.emulatorBuilder`.
    static func builderAudience(canModifyOS: Bool) -> CapabilityAudience {
        canModifyOS ? .unifiedBuilder : .emulatorBuilder
    }

    static func capabilitiesManifest(authRequired: Bool) -> CapabilityListOutput {
        let items = specs.map { spec in
            CapabilityManifestItem(
                id: spec.id.rawValue,
                aiToolName: spec.aiToolName,
                method: spec.httpMethod,
                path: spec.httpPath,
                actionDiscriminator: spec.actionDiscriminator,
                lane: spec.lane.rawValue,
                audiences: spec.audiences.map(\.rawValue).sorted(),
                mutating: spec.mutating,
                summary: spec.summary,
                inputSchema: spec.inputSchema
            )
        }
        return CapabilityListOutput(
            ok: true,
            protocolVersion: protocolVersion,
            authRequired: authRequired,
            capabilities: items
        )
    }

    static func capabilitiesManifestJSON(authRequired: Bool) -> [String: Any] {
        let data = capabilitiesManifestData(authRequired: authRequired)
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? ["ok": true]
    }

    static func capabilitiesManifestData(authRequired: Bool) -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return (try? enc.encode(capabilitiesManifest(authRequired: authRequired)))
            ?? Data("{\"ok\":true,\"protocolVersion\":2,\"capabilities\":[]}".utf8)
    }
}

// MARK: - Path Validator (Red-Team #13, #14, #15)

enum CapabilityPathValidator {
    struct Context: Sendable {
        let supportDirectory: URL
        let activeWorkspace: URL?
        let activePhoneKey: String?
        /// the caller's own folder for screenshots, when it has one
        let screenshotDirectory: URL?
        /// For a caller that reads only its own folders (the typed chat): the only folders a file it names may
        /// lie in. nil: any file the rules below do not refuse.
        let readRoots: [URL]?

        init(supportDirectory: URL, activeWorkspace: URL? = nil, activePhoneKey: String? = nil, screenshotDirectory: URL? = nil,
             readRoots: [URL]? = nil) {
            self.readRoots = readRoots?.map(\.standardizedFileURL)
            self.screenshotDirectory = screenshotDirectory?.standardizedFileURL
            self.supportDirectory = supportDirectory.standardizedFileURL
            self.activeWorkspace = activeWorkspace?.standardizedFileURL
            self.activePhoneKey = activePhoneKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    static func validateAppName(_ name: String) throws -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 12,
              clean != ".", clean != "..",
              clean.utf8.allSatisfy({
                  ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 95 || $0 == 45
              }) else {
            throw CapabilityPathError.invalidPath(
                "Invalid app name '\(name)': expected 1..12 characters of a-z, 0-9, _, -."
            )
        }
        return clean
    }

    static func validateReadableFile(
        at rawPath: String,
        maxBytes: Int,
        context: Context,
        label: String = "path"
    ) throws -> URL {
        let expanded = try sanitizeRawPath(rawPath, label: label)
        try rejectLeafSymlink(at: expanded, label: label)

        let canonical: String
        if let roots = context.readRoots {
            // (the same answer for a file that is not there and one that is: nothing is learned of what lies outside)
            guard let resolved = try? resolveExistingCanonicalPath(expanded, label: label),
                  isInside(resolved, roots: roots, context: context) else {
                throw CapabilityPathError.forbidden("\(label) must be a file in this chat's own folders. Ask the owner to add the file with the + button.")
            }
            canonical = resolved
            try rejectDeniedPath(canonicalPath: canonical, context: context, label: label, own: roots)
        } else {
            canonical = try resolveExistingCanonicalPath(expanded, label: label)
            try rejectDeniedPath(canonicalPath: canonical, context: context, label: label)
        }

        var st = Darwin.stat()
        guard Darwin.lstat(canonical, &st) == 0 else {
            throw CapabilityPathError.notFound("File not found for \(label): \(rawPath)")
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            throw CapabilityPathError.forbidden("Symlink target is forbidden for \(label): \(rawPath)")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw CapabilityPathError.invalidPath("Expected a regular file for \(label): \(rawPath)")
        }
        if st.st_size > Int64(maxBytes) {
            throw CapabilityPathError.payloadTooLarge("File for \(label) exceeds \(maxBytes) bytes.")
        }
        return URL(fileURLWithPath: canonical)
    }

    static func readValidatedFile(
        at rawPath: String,
        maxBytes: Int,
        context: Context,
        label: String = "path"
    ) throws -> Data {
        let url = try validateReadableFile(at: rawPath, maxBytes: maxBytes, context: context, label: label)
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            let err = errno
            if err == ELOOP || err == EACCES || err == EPERM {
                throw CapabilityPathError.forbidden("Cannot open \(label): \(url.path)")
            }
            if err == ENOENT {
                throw CapabilityPathError.notFound("File not found for \(label): \(url.path)")
            }
            throw CapabilityPathError.invalidPath("Failed to open \(label): errno=\(err)")
        }
        defer { Darwin.close(fd) }

        var st = Darwin.stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw CapabilityPathError.invalidPath("Cannot stat \(label): errno=\(errno)")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw CapabilityPathError.invalidPath("Expected a regular file for \(label).")
        }
        // (the file opened is the one that was checked: a folder on the way was not changed for a link meanwhile)
        var opened = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard Darwin.fcntl(fd, F_GETPATH, &opened) == 0, String(cString: opened).lowercased() == url.path.lowercased() else {
            throw CapabilityPathError.forbidden("Cannot open \(label): \(url.path)")
        }
        guard st.st_size <= Int64(maxBytes) else {
            throw CapabilityPathError.payloadTooLarge("File for \(label) exceeds \(maxBytes) bytes.")
        }

        let size = Int(st.st_size)
        if size == 0 {
            return Data()
        }
        var data = Data(count: size)
        var offset = 0
        try data.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < size {
                let n = Darwin.read(fd, base.advanced(by: offset), size - offset)
                if n > 0 {
                    offset += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    throw CapabilityPathError.invalidPath("Read failed for \(label): errno=\(errno)")
                }
            }
        }
        if offset < size {
            data.removeSubrange(offset..<size)
        }
        return data
    }

    static func validateScreenshotOutputURL(_ rawPath: String, context: Context) throws -> URL {
        let expanded = try sanitizeRawPath(rawPath, label: "outputPath")
        guard expanded.lowercased().hasSuffix(".png") else {
            throw CapabilityPathError.invalidPath("Screenshot outputPath must end with .png.")
        }
        try rejectLeafSymlink(at: expanded, label: "outputPath")

        var existingStat = Darwin.stat()
        if Darwin.lstat(expanded, &existingStat) == 0 {
            throw CapabilityPathError.conflict("Screenshot outputPath already exists: \(expanded)")
        }

        let canonicalTarget = try canonicalizeTargetPath(expanded, label: "outputPath")
        // (the caller's own screenshots folder is its own wherever it lies, in a paired phone's folder too)
        try rejectDeniedPath(canonicalPath: canonicalTarget, context: context, label: "outputPath",
                             own: context.screenshotDirectory.map { [$0] } ?? [])

        let lowerTarget = canonicalTarget.lowercased()
        let allowedRoots = screenshotAllowedRoots(context: context)
        let allowed = allowedRoots.contains { matchesPrefix(lowerTarget, rootLower: $0) }
        guard allowed else {
            throw CapabilityPathError.forbidden(
                "Screenshot outputPath must be inside temporaryDirectory, supportDir/screenshots/, activeWorkspace/screenshots/, or the caller's own screenshots folder."
            )
        }
        return URL(fileURLWithPath: canonicalTarget)
    }

    static func writeScreenshotPNG(_ data: Data, to url: URL, context: Context) throws -> URL {
        let validatedURL = try validateScreenshotOutputURL(url.path, context: context)
        let fm = FileManager.default
        let parent = validatedURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let fd = Darwin.open(validatedURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let err = errno
            if err == EEXIST {
                throw CapabilityPathError.conflict("Screenshot output file already exists: \(validatedURL.path)")
            }
            if err == ELOOP || err == EACCES || err == EPERM {
                throw CapabilityPathError.forbidden("Cannot write screenshot to \(validatedURL.path): errno=\(err)")
            }
            throw CapabilityPathError.invalidPath("Failed to create screenshot file: errno=\(err)")
        }
        defer { Darwin.close(fd) }

        var written = 0
        let total = data.count
        var writeErr: Int32 = 0
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while written < total {
                let n = Darwin.write(fd, base.advanced(by: written), total - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    writeErr = errno
                    break
                }
            }
        }
        if writeErr != 0 || written < total {
            Darwin.unlink(validatedURL.path)
            throw CapabilityPathError.invalidPath("Failed to write screenshot bytes: errno=\(writeErr)")
        }
        return validatedURL
    }

    static func validateWorkspacePath(_ rawPath: String, context: Context) throws -> URL {
        let expanded = try sanitizeRawPath(rawPath, label: "workspacePath")
        try rejectLeafSymlink(at: expanded, label: "workspacePath")
        let canonical = try resolveExistingCanonicalPath(expanded, label: "workspacePath")
        try rejectDeniedPath(canonicalPath: canonical, context: context, label: "workspacePath")

        var st = Darwin.stat()
        guard Darwin.lstat(canonical, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw CapabilityPathError.notFound("Workspace directory not found: \(rawPath)")
        }

        let lower = canonical.lowercased()
        let supportCanon = canonicalizeRootPath(context.supportDirectory.path)
        var allowed = false

        let macBuildsRoot = supportCanon + "/mac-builds"
        if matchesPrefix(lower, rootLower: macBuildsRoot) && lower != macBuildsRoot {
            allowed = true
        }

        if let activeKey = context.activePhoneKey, !activeKey.isEmpty {
            let activeWorkspaceRoot = supportCanon + "/phones/" + activeKey.lowercased() + "/workspace"
            if matchesPrefix(lower, rootLower: activeWorkspaceRoot) {
                allowed = true
            }
        }
        if let activeWs = context.activeWorkspace {
            let activeWsCanon = canonicalizeRootPath(activeWs.path)
            if matchesPrefix(lower, rootLower: activeWsCanon) {
                allowed = true
            }
        }

        guard allowed else {
            throw CapabilityPathError.forbidden("workspacePath must reside inside a managed workspace directory.")
        }
        return URL(fileURLWithPath: canonical, isDirectory: true)
    }

    // MARK: - Internal Path Canonicalization & Policy

    private static func sanitizeRawPath(_ rawPath: String, label: String) throws -> String {
        guard !rawPath.contains("\0") else {
            throw CapabilityPathError.invalidPath("Path for \(label) contains NUL byte.")
        }
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw CapabilityPathError.invalidPath("Path for \(label) cannot be empty.")
        }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let components = expanded.split(separator: "/", omittingEmptySubsequences: false)
        if components.contains("..") {
            throw CapabilityPathError.invalidPath("Path traversal ('..') is forbidden for \(label): \(rawPath)")
        }
        guard expanded.hasPrefix("/") else {
            throw CapabilityPathError.invalidPath("Expected an absolute path for \(label): \(rawPath)")
        }
        return expanded
    }

    private static func rejectLeafSymlink(at path: String, label: String) throws {
        var st = Darwin.stat()
        if Darwin.lstat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw CapabilityPathError.forbidden("Symlink leaf is forbidden for \(label): \(path)")
        }
    }

    private static func resolveExistingCanonicalPath(_ path: String, label: String) throws -> String {
        guard let cStr = Darwin.realpath(path, nil) else {
            let err = errno
            if err == ENOENT || err == ENOTDIR {
                throw CapabilityPathError.notFound("Path not found for \(label): \(path)")
            }
            if err == EACCES || err == EPERM {
                throw CapabilityPathError.forbidden("Access denied for \(label): \(path)")
            }
            throw CapabilityPathError.invalidPath("Invalid path for \(label): \(path)")
        }
        defer { Darwin.free(cStr) }
        return String(cString: cStr)
    }

    private static func canonicalizeTargetPath(_ path: String, label: String) throws -> String {
        if let cStr = Darwin.realpath(path, nil) {
            defer { Darwin.free(cStr) }
            return String(cString: cStr)
        }
        var url = URL(fileURLWithPath: path)
        var tail: [String] = []
        while url.path != "/" {
            if let cStr = Darwin.realpath(url.path, nil) {
                defer { Darwin.free(cStr) }
                var resolved = URL(fileURLWithPath: String(cString: cStr))
                for comp in tail.reversed() {
                    resolved.appendPathComponent(comp)
                }
                return resolved.path
            }
            tail.append(url.lastPathComponent)
            url.deleteLastPathComponent()
        }
        throw CapabilityPathError.notFound("Parent directory does not exist for \(label): \(path)")
    }

    private static func canonicalizeRootPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        if let resolved = try? canonicalizeTargetPath(expanded, label: "root") {
            return resolved.lowercased()
        }
        return URL(fileURLWithPath: expanded).standardizedFileURL.path.lowercased()
    }

    private static func matchesPrefix(_ candidateLower: String, rootLower: String) -> Bool {
        let cleanRoot = rootLower.count > 1 && rootLower.hasSuffix("/") ? String(rootLower.dropLast()) : rootLower
        let cleanCand = candidateLower.count > 1 && candidateLower.hasSuffix("/") ? String(candidateLower.dropLast()) : candidateLower
        if cleanRoot == "/" { return cleanCand.hasPrefix("/") }
        return cleanCand == cleanRoot || cleanCand.hasPrefix(cleanRoot + "/")
    }

    private static func screenshotAllowedRoots(context: Context) -> [String] {
        var roots: [String] = [
            canonicalizeRootPath(FileManager.default.temporaryDirectory.path),
            canonicalizeRootPath(context.supportDirectory.appendingPathComponent("screenshots", isDirectory: true).path),
        ]
        if let ws = context.activeWorkspace {
            roots.append(canonicalizeRootPath(ws.appendingPathComponent("screenshots", isDirectory: true).path))
        }
        if let own = context.screenshotDirectory {
            roots.append(canonicalizeRootPath(own.path))
        }
        return roots
    }

    /// Whether a file lies in one of `roots`, and not in a part of the app's own folder that none of them names:
    /// a root around the app's folder (a developer's checkout with the app's folder in it) does not open it.
    private static func isInside(_ canonicalPath: String, roots: [URL], context: Context) -> Bool {
        let lower = canonicalPath.lowercased()
        let around = roots.map { canonicalizeRootPath($0.path) }.filter { lower != $0 && matchesPrefix(lower, rootLower: $0) }
        guard let innermost = around.map(\.count).max() else { return false }
        let support = canonicalizeRootPath(context.supportDirectory.path)
        return !matchesPrefix(lower, rootLower: support) || innermost > support.count
    }

    /// `own`: folders that are the caller's own, so the rule about other phones' folders does not apply in them.
    private static func rejectDeniedPath(canonicalPath: String, context: Context, label: String, own: [URL] = []) throws {
        let lower = canonicalPath.lowercased()
        let home = NSHomeDirectory()
        let deniedRoots: [String] = [
            canonicalizeRootPath("/System"),
            canonicalizeRootPath("/Library"),
            canonicalizeRootPath(home + "/Library/Keychains"),
            canonicalizeRootPath(home + "/Library/Cookies"),
            canonicalizeRootPath(home + "/.ssh"),
            canonicalizeRootPath(home + "/.aws"),
            canonicalizeRootPath(home + "/.gnupg"),
            canonicalizeRootPath(home + "/.chariot"),
            canonicalizeRootPath(context.supportDirectory.appendingPathComponent("pairing-keys.json").path),
            canonicalizeRootPath(context.supportDirectory.appendingPathComponent("emulator").path),
            canonicalizeRootPath(context.supportDirectory.appendingPathComponent("Codex").path),
        ]
        for root in deniedRoots {
            if matchesPrefix(lower, rootLower: root) {
                throw CapabilityPathError.forbidden("Access to sensitive path is forbidden for \(label).")
            }
        }

        if own.contains(where: { matchesPrefix(lower, rootLower: canonicalizeRootPath($0.path)) }) { return }

        // Block sibling `phones/<otherKey>` directories inside supportDirectory.
        let phonesRoot = canonicalizeRootPath(context.supportDirectory.appendingPathComponent("phones", isDirectory: true).path)
        if matchesPrefix(lower, rootLower: phonesRoot) {
            let prefix = phonesRoot + "/"
            if lower.hasPrefix(prefix) {
                let remainder = String(lower.dropFirst(prefix.count))
                let childKey = String(remainder.split(separator: "/", maxSplits: 1).first ?? "")
                if let activeKey = context.activePhoneKey?.lowercased(), !activeKey.isEmpty {
                    if childKey != activeKey {
                        throw CapabilityPathError.forbidden("Access to sibling phone directory is forbidden for \(label).")
                    }
                } else {
                    throw CapabilityPathError.forbidden("Access to paired phone directories is forbidden for \(label).")
                }
            } else {
                throw CapabilityPathError.forbidden("Access to paired phone root is forbidden for \(label).")
            }
        }
    }
}
