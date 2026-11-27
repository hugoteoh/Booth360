import Foundation
import SwiftData
import AVFoundation
import UIKit
import Observation

/// 嘉宾模式流程状态机：
/// welcome → countingDown → recording → processing → result →（自动/手动）→ welcome
/// 任何失败 → failed（几秒后自动回 welcome，源视频已落盘不丢）。
@Observable
@MainActor
final class GuestFlowViewModel {

    enum Phase: Equatable {
        case welcome
        case countingDown(Double)
        case recording(remaining: Double)
        case processing
        case result
        case failed(String)
    }

    let event: EventTemplate
    let cameraEngine: CameraEngine
    let storage: FileStorageService
    let uploadQueue: UploadQueue
    let processingEngine = VideoProcessingEngine()
    let motionTrigger = MotionTriggerService()

    private(set) var phase: Phase = .welcome {
        didSet { phaseDidChange() }
    }
    private(set) var resultPlayer: AVPlayer?
    private(set) var currentRender: RenderedVideo?
    private(set) var autoReturnRemaining: Int = 0
    private(set) var selectedShotModeID: UUID
    private var cameraConfigured = false

    var canStartRecording: Bool { cameraConfigured && cameraEngine.status == .running }

    var shotModes: [ShotMode] { event.enabledShotModes }
    var selectedShotMode: ShotMode {
        shotModes.first { $0.id == selectedShotModeID } ?? event.preferredShotMode
    }

    @ObservationIgnored var modelContext: ModelContext?
    /// 存储见底等禁录条件（由界面注入 monitor 判定）。
    @ObservationIgnored var blockedProvider: (() -> Bool)?
    /// 局域网控制桥（状态回写 + 远程开始）。
    @ObservationIgnored weak var hub: RemoteControlHub?
    /// 转台蓝牙控制（活动开了开关且已连接时：录制开始转、结束停）。
    @ObservationIgnored weak var turntable: TurntableService?
    @ObservationIgnored private var flowTask: Task<Void, Never>?
    @ObservationIgnored private var autoReturnTask: Task<Void, Never>?
    @ObservationIgnored private var loopObserver: NSObjectProtocol?

    init(
        event: EventTemplate,
        cameraEngine: CameraEngine,
        storage: FileStorageService,
        uploadQueue: UploadQueue
    ) {
        self.event = event
        self.cameraEngine = cameraEngine
        self.storage = storage
        self.uploadQueue = uploadQueue
        self.selectedShotModeID = event.preferredShotMode.id
    }

    /// 进入嘉宾模式：使用拍摄页选定的分辨率和活动镜头配置。
    func onAppear(modelContext: ModelContext, captureResolution: CaptureResolution) async {
        cameraConfigured = false
        self.modelContext = modelContext
        motionTrigger.onTrigger = { [weak self] in self?.startTapped() }
        hub?.guestActive = true
        phaseDidChange()
        await cameraEngine.configure(event.cameraConfiguration(resolution: captureResolution))
        guard !Task.isCancelled else { return }
        if case .failed(let error) = cameraEngine.status {
            phase = .failed(error.localizedDescription)
            return
        }
        cameraConfigured = true
    }

    /// 退出嘉宾模式：停掉一切进行中的任务。
    func teardown() {
        cameraConfigured = false
        flowTask?.cancel()
        autoReturnTask?.cancel()
        processingEngine.cancel()
        cameraEngine.stopRecording()
        motionTrigger.stop()
        turntable?.sendStop()
        cleanupResult()
        hub?.guestActive = false
        hub?.guestCaptureBusy = false
        hub?.guestPhaseText = "未开启"
    }

    /// 阶段变化时同步 Motion Trigger 与远程状态。
    private func phaseDidChange() {
        switch phase {
        case .countingDown, .recording, .processing: hub?.guestCaptureBusy = true
        default: hub?.guestCaptureBusy = false
        }
        hub?.guestPhaseText = Self.phaseText(phase)
        if phase == .welcome, event.motionTriggerEnabled {
            motionTrigger.start()
        } else {
            motionTrigger.stop()
        }
    }

    private static func phaseText(_ phase: Phase) -> String {
        switch phase {
        case .welcome: return "等待开始"
        case .countingDown(let n): return "倒数 \(RecordingSettings.countdownLabel(n))"
        case .recording(let r): return "录制中（剩 \(ShotMode.durationLabel(r))s）"
        case .processing: return "处理中"
        case .result: return "展示成品"
        case .failed: return "出错"
        }
    }

    // MARK: - 交互入口

    func selectShotMode(_ mode: ShotMode) {
        guard phase == .welcome, shotModes.contains(where: { $0.id == mode.id }) else { return }
        selectedShotModeID = mode.id
        event.selectShotMode(selectedShotMode)
        try? modelContext?.save()
    }

    /// Start：仅 welcome 且相机就绪时有效（防狂点）。按钮/Motion Trigger/远程控制共用。
    func startTapped() {
        guard phase == .welcome, canStartRecording else { return }
        if blockedProvider?() == true { return }
        startFlow(mode: selectedShotMode)
    }

    /// 倒数阶段取消。
    func cancelCountdown() {
        guard case .countingDown = phase else { return }
        flowTask?.cancel()
        flowTask = nil
        turntable?.sendStop()
        phase = .welcome
    }

    /// 重拍：这条成品作废（记录+成品文件删除，不上大屏；源视频保留），直接重新走流程。
    func retakeTapped() {
        guard phase == .result else { return }
        if let render = currentRender {
            storage.deleteFileIfExists(at: storage.renderURL(fileName: render.fileName))
            modelContext?.delete(render)
            try? modelContext?.save()
            AppLogger.ui.info("嘉宾重拍，作废成品 \(render.fileName, privacy: .public)")
        }
        cleanupResult()
        startFlow(mode: selectedShotMode)
    }

    /// 嘉宾确认满意：此刻才开始上传（上传完成后大屏自动出现二维码）。
    func doneTapped() {
        if let render = currentRender, uploadQueue.isEnabled {
            uploadQueue.enqueue(render)
        }
        backToWelcome()
    }

    // MARK: - 主流程

    private func startFlow(mode: ShotMode) {
        // 拍摄页全局选择优先；从未选过时兼容旧活动，不改写其持久化 Int 字段。
        let countdown = RecordingSettings.loadCountdownSeconds(fallback: Double(event.countdownSeconds))
        let startedAt = ContinuousClock.now
        phase = .countingDown(countdown)
        flowTask = Task { await runFlow(mode: mode, countdown: countdown, startedAt: startedAt) }
    }

    private func runFlow(mode: ShotMode, countdown: Double, startedAt: ContinuousClock.Instant) async {
        guard !Task.isCancelled else { return }
        autoReturnTask?.cancel()
        let totalSeconds = mode.recordingSeconds

        // 1. 倒数（默认「倒数即转」：倒数期间转台加速到匀速）
        var spinning = false
        if countdown > 0 {
            if event.turntableSpinEnabled, turntable?.config.spinAtCountdown == true {
                turntable?.startSpin(recordingSeconds: totalSeconds, leadSeconds: countdown)
                spinning = true
            }
            do {
                try await CountdownSchedule(seconds: countdown).run(startedAt: startedAt) { remaining in
                    phase = .countingDown(remaining)
                }
            } catch {
                // cancelCountdown / teardown 已同步停转，旧任务不再干扰下一轮。
                return
            }
        }
        guard !Task.isCancelled else { return }

        // 2. 录制（自动停止由引擎 maxRecordedDuration 保证）；未在倒数起转的此刻起转
        if event.turntableSpinEnabled, !spinning {
            turntable?.startSpin(recordingSeconds: totalSeconds, leadSeconds: 0)
            spinning = true
        }
        let sourceURL = storage.newSourceClipURL()
        phase = .recording(remaining: totalSeconds)
        let tickTask = Task { [weak self] in
            var remaining = totalSeconds
            while remaining > 0, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, case .recording = self.phase else { return }
                remaining -= 1
                self.phase = .recording(remaining: max(0, remaining))
            }
        }

        var clipSaved = false
        do {
            let info = try await cameraEngine.startRecording(to: sourceURL, maxSeconds: totalSeconds)
            tickTask.cancel()
            if spinning { turntable?.sendStop(); spinning = false }

            // 3. 源片入库（先保住素材，处理失败也不丢）
            let clip = SourceClip(
                fileName: info.url.lastPathComponent,
                durationSeconds: info.durationSeconds,
                width: info.width,
                height: info.height,
                frameRate: info.frameRate,
                lensRawValue: info.lens.rawValue,
                eventID: event.id,
                shotMode: mode
            )
            modelContext?.insert(clip)
            try? modelContext?.save()
            clipSaved = true

            // 退出嘉宾模式（teardown）时不再继续后台处理；源片已保住
            if Task.isCancelled { return }

            // 4. 按活动配置处理
            phase = .processing
            let manager = EventManager(storage: storage)
            let overlayImage = manager.loadImage(event: event, fileName: event.overlayFileName)
            let musicURL = manager.musicURL(event: event)
            var settings = event.resolvedEffectSettings(mode: mode, captureResolution: info.captureResolution)
            settings.overlayEnabled = settings.overlayEnabled && overlayImage != nil
            settings.musicEnabled = settings.musicEnabled && musicURL != nil

            let outputURL = storage.newRenderURL()
            let result = try await processingEngine.export(VideoProcessingEngine.RenderRequest(
                sourceURL: info.url,
                settings: settings,
                overlayImage: overlayImage?.cgImage,
                overlayVideoURL: manager.overlayVideoURL(event: event),
                musicURL: musicURL,
                introURL: manager.introURL(event: event),
                outroURL: manager.outroURL(event: event),
                outputURL: outputURL
            ))

            // 5. 成品入库 + 自动进上传队列
            let render = RenderedVideo(
                fileName: result.outputURL.lastPathComponent,
                durationSeconds: result.durationSeconds,
                width: Int(result.renderSize.width),
                height: Int(result.renderSize.height),
                settingsSummary: settings.summaryText,
                sourceClipID: clip.id,
                eventID: event.id
            )
            modelContext?.insert(render)
            try? modelContext?.save()
            currentRender = render
            // 不在此处上传：等嘉宾在预览页点「完成」确认后才开始（重拍则作废）

            // 6. 结果页（循环播放 + 自动返回倒计时）
            startResultPlayback(url: result.outputURL)
            phase = .result
            startAutoReturnCountdown()
        } catch {
            tickTask.cancel()
            if spinning { turntable?.sendStop() }
            if !clipSaved {
                // 录制阶段就失败：清掉半成品文件
                storage.deleteFileIfExists(at: sourceURL)
            }
            if Task.isCancelled { return }
            AppLogger.ui.error("嘉宾流程失败: \(error.localizedDescription, privacy: .public)")
            phase = .failed(error.localizedDescription)
            autoReturnTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                guard let self, !Task.isCancelled, case .failed = self.phase else { return }
                self.backToWelcome()
            }
        }
    }

    // MARK: - 结果页

    private func startResultPlayback(url: URL) {
        let player = AVPlayer(url: url)
        player.allowsExternalPlayback = false
        player.usesExternalPlaybackWhileExternalScreenIsActive = false
        resultPlayer = player
        loopObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: player.currentItem,
            queue: .main
        ) { _ in
            player.seek(to: .zero)
            player.play()
        }
        player.play()
    }

    private func startAutoReturnCountdown() {
        autoReturnRemaining = event.autoReturnSeconds
        autoReturnTask?.cancel()
        autoReturnTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, self.phase == .result else { return }
                self.autoReturnRemaining -= 1
                if self.autoReturnRemaining <= 0 {
                    // 超时未选择 = 默认「完成」（保留并上传，人走了视频照样上大屏）
                    self.doneTapped()
                    return
                }
            }
        }
    }

    private func backToWelcome() {
        cleanupResult()
        autoReturnTask?.cancel()
        phase = .welcome
    }

    private func cleanupResult() {
        resultPlayer?.pause()
        resultPlayer = nil
        if let loopObserver {
            NotificationCenter.default.removeObserver(loopObserver)
        }
        loopObserver = nil
        currentRender = nil
    }
}
