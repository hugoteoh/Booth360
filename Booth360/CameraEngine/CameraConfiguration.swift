import Foundation
import AVFoundation

/// 拍摄镜头 / 焦段。
/// 0.5× 与 1× 是物理镜头；0.6×–0.9× 在超广角上用传感器裁切实现——
/// 专为转台构图设的过渡档：比 0.5× 畸变小、比 1× 拍得全，帧率与防抖全部保留。
enum CameraLens: String, CaseIterable, Identifiable, Codable {
    case ultraWide
    case uw0_6
    case uw0_7
    case uw0_8
    case uw0_9
    case wide

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ultraWide: return "超广角 0.5×"
        case .uw0_6: return "0.6×"
        case .uw0_7: return "0.7×"
        case .uw0_8: return "0.8×"
        case .uw0_9: return "0.9×"
        case .wide: return "广角 1×"
        }
    }

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .wide: return .builtInWideAngleCamera
        default: return .builtInUltraWideCamera
        }
    }

    /// 在所选物理镜头上应用的变焦倍率（超广角 ×2 ≈ 主摄 1× 视角）。
    var zoomFactor: CGFloat {
        switch self {
        case .ultraWide, .wide: return 1.0
        case .uw0_6: return 1.2
        case .uw0_7: return 1.4
        case .uw0_8: return 1.6
        case .uw0_9: return 1.8
        }
    }
}

/// 拍摄分辨率。2K 可使用 4K 传感器格式，活动成片再缩到 2K。
enum CaptureResolution: String, CaseIterable, Identifiable, Codable {
    case hd1080
    case qhd2K
    case uhd4K

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .hd1080: return "1080p"
        case .qhd2K: return "2K"
        case .uhd4K: return "4K"
        }
    }

    /// 传感器输出为横向尺寸（宽 > 高），竖拍由 rotation 元数据处理。
    var width: Int32 {
        switch self {
        case .hd1080: return 1920
        case .qhd2K: return 2560
        case .uhd4K: return 3840
        }
    }

    var height: Int32 {
        switch self {
        case .hd1080: return 1080
        case .qhd2K: return 1440
        case .uhd4K: return 2160
        }
    }
}

/// 录制帧率。120/240 枚举就位，Phase 2 起按设备能力开放。
enum CaptureFrameRate: Int, CaseIterable, Identifiable, Codable {
    case fps30 = 30
    case fps60 = 60
    case fps120 = 120
    case fps240 = 240

    var id: Int { rawValue }
    var displayName: String { "\(rawValue) FPS" }
    var doubleValue: Double { Double(rawValue) }
}

/// 相机会话配置。改动任意一项都需要 reconfigure。
struct CameraConfiguration: Equatable {
    var lens: CameraLens = .wide
    var resolution: CaptureResolution = .hd1080
    var frameRate: CaptureFrameRate = .fps60
    var recordsAudio: Bool = true

    static let phase1Default = CameraConfiguration()
}

/// 单次拍摄参数（与会话配置分离：改这些不需要重建会话）。
struct RecordingSettings: Equatable {
    private var countdownDuration: Double
    /// 倒数固定为 3...5 秒之间的半秒档，不影响相机会话配置。
    var countdownSeconds: Double {
        get { countdownDuration }
        set { countdownDuration = Self.normalizedCountdown(newValue) }
    }
    /// 录制时长（到时自动停止）。
    var recordingSeconds: Int

    init(countdownSeconds: Double = 3, recordingSeconds: Int = 15) {
        countdownDuration = Self.normalizedCountdown(countdownSeconds)
        self.recordingSeconds = recordingSeconds
    }

    static let countdownChoices: [Double] = [3, 3.5, 4, 4.5, 5]
    static let durationChoices = [5, 10, 15, 20, 30, 45, 60]
    private static let countdownPreferenceKey = "booth360.capture.countdown"

    static func normalizedCountdown(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return 3 }
        return (min(5, max(3, seconds)) * 2).rounded() / 2
    }

    /// 数字用于菜单与剩余时间，不将剩余的 1 / 2 秒再次归一为设置档位。
    static func countdownLabel(_ seconds: Double) -> String {
        String(format: seconds.rounded() == seconds ? "%.0f" : "%.1f",
               locale: Locale(identifier: "en_US_POSIX"), seconds)
    }

    /// double 读取同时兼容旧 NSNumber(Int) 与新半秒设置；旧 0 / 10 档回落到 3 / 5。
    static func loadCountdownSeconds(defaults: UserDefaults = .standard,
                                     fallback: Double = 3) -> Double {
        guard defaults.object(forKey: countdownPreferenceKey) != nil else {
            return normalizedCountdown(fallback)
        }
        return normalizedCountdown(defaults.double(forKey: countdownPreferenceKey))
    }

    static func storeCountdownSeconds(_ seconds: Double, defaults: UserDefaults = .standard) {
        defaults.set(normalizedCountdown(seconds), forKey: countdownPreferenceKey)
    }
}
