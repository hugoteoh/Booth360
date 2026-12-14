import Foundation
import CoreMedia

/// 手动控制的 UI 侧数值（全部为 0…1 或物理值，与具体设备无关）。
struct ManualControlState: Equatable {
    var exposureLocked: Bool = false
    /// ISO（物理值），仅 exposureLocked 时生效。
    var iso: Float = 100
    /// 快门时长（秒），仅 exposureLocked 时生效。如 1/120 = 0.00833。
    var shutterSeconds: Double = 1.0 / 120.0
    /// EV 偏移，自动曝光模式下生效。
    var exposureBias: Float = 0

    var focusLocked: Bool = false
    /// 镜头位置 0（最近）…1（无穷远），仅 focusLocked 时生效。
    var lensPosition: Float = 0.5

    var whiteBalanceLocked: Bool = false
    /// 色温（K），仅 whiteBalanceLocked 时生效。
    var temperature: Float = 5000
    /// 色调 -150…150。
    var tint: Float = 0
}

/// 设备能力范围（从 AVCaptureDevice/Format 提取成纯数据，便于钳制逻辑单测）。
struct ManualControlLimits: Equatable {
    var minISO: Float = 32
    var maxISO: Float = 3200
    var minShutterSeconds: Double = 1.0 / 8000.0
    var maxShutterSeconds: Double = 1.0 / 3.0
    var minExposureBias: Float = -8
    var maxExposureBias: Float = 8
    var maxWhiteBalanceGain: Float = 4
}

/// 纯函数钳制，单测覆盖。所有下发给 AVCaptureDevice 的值必须先经过这里，
/// 否则超范围会直接抛 NSException 崩溃。
enum ControlClamp {
    static func clamp<T: Comparable>(_ value: T, min minValue: T, max maxValue: T) -> T {
        Swift.min(Swift.max(value, minValue), maxValue)
    }

    static func iso(_ value: Float, limits: ManualControlLimits) -> Float {
        clamp(value, min: limits.minISO, max: limits.maxISO)
    }

    static func shutterSeconds(_ value: Double, limits: ManualControlLimits) -> Double {
        clamp(value, min: limits.minShutterSeconds, max: limits.maxShutterSeconds)
    }

    static func exposureBias(_ value: Float, limits: ManualControlLimits) -> Float {
        clamp(value, min: limits.minExposureBias, max: limits.maxExposureBias)
    }

    static func lensPosition(_ value: Float) -> Float {
        clamp(value, min: 0, max: 1)
    }

    static func temperature(_ value: Float) -> Float {
        clamp(value, min: 2500, max: 8000)
    }

    static func tint(_ value: Float) -> Float {
        clamp(value, min: -150, max: 150)
    }

    /// 白平衡增益逐通道钳制到 [1, maxGain]，超范围同样会崩溃。
    static func whiteBalanceGain(_ value: Float, maxGain: Float) -> Float {
        clamp(value, min: 1, max: maxGain)
    }
}

extension ManualControlState {
    /// 常用快门档位（供 UI 选择）。
    static let shutterChoices: [Double] = [
        1.0 / 30, 1.0 / 60, 1.0 / 120, 1.0 / 250, 1.0 / 500, 1.0 / 1000,
    ]

    static func shutterLabel(_ seconds: Double) -> String {
        seconds >= 1 ? String(format: "%.0fs", seconds) : "1/\(Int((1.0 / seconds).rounded()))"
    }

    var hasActiveColorAdjustment: Bool {
        whiteBalanceLocked || abs(exposureBias) >= 0.05
    }

    /// 拍摄主页胶囊按钮上的实时状态标签。
    var colorSummaryBadge: String {
        var parts: [String] = []
        if whiteBalanceLocked {
            parts.append("\(Int(temperature.rounded()))K")
        }
        if abs(exposureBias) >= 0.05 {
            parts.append(String(format: "%+.1fEV", exposureBias))
        }
        return parts.isEmpty ? "色温/曝光" : parts.joined(separator: " · ")
    }

    private enum StorageKey {
        static let wbLocked = "booth360.camera.wbLocked"
        static let temperature = "booth360.camera.temperature"
        static let tint = "booth360.camera.tint"
        static let exposureBias = "booth360.camera.exposureBias"
    }

    static func load(defaults: UserDefaults = .standard) -> ManualControlState {
        var state = ManualControlState()
        state.whiteBalanceLocked = defaults.bool(forKey: StorageKey.wbLocked)
        if defaults.object(forKey: StorageKey.temperature) != nil {
            state.temperature = ControlClamp.temperature(defaults.float(forKey: StorageKey.temperature))
        }
        if defaults.object(forKey: StorageKey.tint) != nil {
            state.tint = ControlClamp.tint(defaults.float(forKey: StorageKey.tint))
        }
        if defaults.object(forKey: StorageKey.exposureBias) != nil {
            state.exposureBias = ControlClamp.clamp(defaults.float(forKey: StorageKey.exposureBias), min: -2.0, max: 2.0)
        }
        return state
    }

    func save(defaults: UserDefaults = .standard) {
        defaults.set(whiteBalanceLocked, forKey: StorageKey.wbLocked)
        defaults.set(ControlClamp.temperature(temperature), forKey: StorageKey.temperature)
        defaults.set(ControlClamp.tint(tint), forKey: StorageKey.tint)
        defaults.set(ControlClamp.clamp(exposureBias, min: -2.0, max: 2.0), forKey: StorageKey.exposureBias)
    }
}

/// 现场一键白平衡预设（AVCaptureDevice 色温数值越低越冷/去黄，越高越暖）。
enum WhiteBalancePreset: String, CaseIterable, Identifiable {
    case auto
    case coolStrong
    case antiYellow
    case neutral
    case daylight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .auto: return "自动"
        case .coolStrong: return "强去黄"
        case .antiYellow: return "去黄灯"
        case .neutral: return "中性白"
        case .daylight: return "日光白"
        }
    }

    var subtitle: String {
        switch self {
        case .auto: return "AWB"
        case .coolStrong: return "3200K"
        case .antiYellow: return "3600K"
        case .neutral: return "4200K"
        case .daylight: return "5200K"
        }
    }

    var temperature: Float? {
        switch self {
        case .auto: return nil
        case .coolStrong: return 3200
        case .antiYellow: return 3600
        case .neutral: return 4200
        case .daylight: return 5200
        }
    }

    /// 轻度正向粉润补偿可中和酒店黄/绿荧光灯的蜡黄肤色。
    var tint: Float {
        switch self {
        case .auto: return 0
        case .coolStrong: return 6
        case .antiYellow: return 4
        case .neutral: return 2
        case .daylight: return 0
        }
    }

    func apply(to state: inout ManualControlState) {
        if let temp = temperature {
            state.whiteBalanceLocked = true
            state.temperature = ControlClamp.temperature(temp)
            state.tint = ControlClamp.tint(tint)
        } else {
            state.whiteBalanceLocked = false
            state.tint = 0
        }
    }

    func matches(_ state: ManualControlState) -> Bool {
        guard let temp = temperature else { return !state.whiteBalanceLocked }
        return state.whiteBalanceLocked
            && abs(state.temperature - temp) < 40
            && abs(state.tint - tint) <= 1.5
    }
}
