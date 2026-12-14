import Foundation
import SwiftData
import AVFoundation
import Observation

/// 拍摄流程状态机。
///
/// idle → countingDown → recording → saving → idle
///
/// 防重复点击：`startTapped()` 只在 idle 且相机 running 时生效，
/// 其余阶段一律忽略（现场嘉宾狂点 Start 也不会出问题）。
@Observable
@MainActor
final class CaptureViewModel {

    enum Phase: Equatable {
        case idle
        case countingDown(Double)
        case recording
        case saving
    }

    /// 成片确认弹层（模板自动处理完成后弹出）。
    struct ReviewPresentation: Identifiable {
        let id = UUID()
        let videoURL: URL
        let playerItem: AVPlayerItem
        let render: RenderedVideo
        let eventName: String
    }

    // MARK: - 状态

    private(set) var phase: Phase = .idle {
        didSet { updateAutomation() }
    }
    private(set) var recordingElapsedSeconds: Int = 0
    /// 最近一次保存成功的片段（仅在未设置当前活动的兜底路径显示）。
    private(set) var lastSavedClip: SourceClip?
    /// 成片确认弹层。
    var review: ReviewPresentation? {
        didSet { updateAutomation() }
    }
    var errorMessage: String?

    var settings = RecordingSettings() {
        didSet { Self.persistSettings(settings) }
    }
    var manualControls = ManualControlState()
    /// 当前活动启用的拍摄模式（拍摄页底部按钮排）。
    private(set) var shotModes: [ShotMode] = []
    var selectedShotModeID: UUID? {
        didSet {
            guard phase == .idle, hub?.guestActive != true,
                  let mode = selectedShotMode,
                  let context = modelContext,
                  let event = EventManager.activeEvent(in: context) else { return }
            event.selectShotMode(mode)
            try? context.save()
        }
    }
    var isEditingShotMode = false {
        didSet { updateAutomation() }
    }
    var isAdjustingColor = false {
        didSet { updateAutomation() }
    }

    var selectedShotMode: ShotMode? {
        shotModes.first { $0.id == selectedShotModeID } ?? shotModes.first
    }

    /// 本次录制实际时长：选中模式的时长优先，否则用页面上的「录 Ns」。
    var effectiveRecordingSeconds: Double {
        recordingShotMode?.recordingSeconds ?? selectedShotMode?.recordingSeconds ?? Double(settings.recordingSeconds)
    }

    let engine: CameraEngine
    let storage: FileStorageService
    /// 模板自动处理引擎（与嘉宾模式同款流程）。
    let processingEngine = VideoProcessingEngine()
    /// 转台起转自动开拍（当前活动开了开关时，待机状态监听）。
    let motionTrigger = MotionTriggerService()
    @ObservationIgnored var uploadQueue: UploadQueue?
    /// 蓝牙转台（当前活动开了旋转开关时：录制开始转、录完停）。
    @ObservationIgnored weak var turntable: TurntableService?
    /// 远程控制桥（电脑控制台看状态 / 远程开拍）。
    @ObservationIgnored weak var hub: RemoteControlHub?

    @ObservationIgnored var modelContext: ModelContext?
    @ObservationIgnored private var countdownTask: Task<Void, Never>?
    @ObservationIgnored private var elapsedTask: Task<Void, Never>?
    @ObservationIgnored private var recordingShotMode: ShotMode?
    @ObservationIgnored private(set) var recordingEvent: EventTemplate?
    @ObservationIgnored private var modesEventID: UUID?
    /// 管理员端自己的相机配置（嘉宾模式会改 engine 配置，退出后据此还原）。
    @ObservationIgnored private var adminConfiguration = CameraConfiguration.phase1Default

    init(engine: CameraEngine, storage: FileStorageService) {
        self.engine = engine
        self.storage = storage
        adminConfiguration = Self.loadConfiguration()
        settings = Self.loadSettings()
        manualControls = ManualControlState.load()
    }

    var isBusy: Bool { phase != .idle || processingEngine.isBusy }
    var captureResolution: CaptureResolution { adminConfiguration.resolution }

    // MARK: - 相机配置

    func configureCamera() async {
        await engine.configure(adminConfiguration)
        engine.applyManualControls(manualControls)
        motionTrigger.onTrigger = { [weak self] in self?.startTapped() }
        updateAutomation()
    }

    func refreshActivityConfiguration() {
        updateAutomation()
    }

    /// 按「当前活动」的开关同步自动化：拍摄模式列表、Motion Trigger、转台预连、远程状态。
    private func updateAutomation() {
        let event = modelContext.flatMap { EventManager.activeEvent(in: $0) }

        let modes = event?.enabledShotModes ?? []
        if modes != shotModes {
            shotModes = modes
        }
        if modesEventID != event?.id || selectedShotModeID == nil
            || !modes.contains(where: { $0.id == selectedShotModeID }) {
            modesEventID = event?.id
            selectedShotModeID = event?.preferredShotMode.id
        }

        if phase == .idle, review == nil, !processingEngine.isBusy, !isEditingShotMode, !isAdjustingColor,
           hub?.guestActive != true,
           event?.motionTriggerEnabled == true, engine.status == .running {
            motionTrigger.start()
        } else {
            motionTrigger.stop()
        }

        if event?.turntableSpinEnabled == true {
            turntable?.reconnectRememberedIfNeeded()
        }

        // 电脑控制台的状态行（嘉宾模式开着时由嘉宾流程接管）
        if hub?.guestActive != true {
            hub?.guestPhaseText = Self.phaseText(phase: phase, review: review != nil,
                                                 processing: processingEngine.isBusy)
        }
    }

    /// 编辑器实时回写当前活动；一次录制开始后不再接受参数变更。
    func updateShotMode(_ mode: ShotMode) {
        guard phase == .idle, review == nil, !processingEngine.isBusy,
              hub?.guestActive != true,
              let context = modelContext,
              let event = EventManager.activeEvent(in: context) else { return }
        var library = event.shotModes
        guard let index = library.firstIndex(where: { $0.id == mode.id }) else { return }
        library[index] = mode
        event.shotModes = library
        event.selectShotMode(mode)
        do { try context.save() }
        catch { errorMessage = "保存模式设置失败：\(error.localizedDescription)" }
        updateAutomation()
    }

    private static func phaseText(phase: Phase, review: Bool, processing: Bool) -> String {
        if review { return "确认成片中" }
        if processing { return "处理中" }
        switch phase {
        case .idle: return "待机"
        case .countingDown(let n): return "倒数 \(RecordingSettings.countdownLabel(n))"
        case .recording: return "录制中"
        case .saving: return "保存中"
        }
    }

    func changeLens(_ lens: CameraLens) {
        guard phase == .idle else { return }
        adminConfiguration.lens = lens
        Self.persistConfiguration(adminConfiguration)
        Task { [adminConfiguration] in await engine.configure(adminConfiguration) }
    }

    func changeFrameRate(_ frameRate: CaptureFrameRate) {
        guard phase == .idle else { return }
        adminConfiguration.frameRate = frameRate
        Self.persistConfiguration(adminConfiguration)
        Task { [adminConfiguration] in await engine.configure(adminConfiguration) }
    }

    func changeResolution(_ resolution: CaptureResolution) {
        guard phase == .idle else { return }
        adminConfiguration.resolution = resolution
        Self.persistConfiguration(adminConfiguration)
        Task { [adminConfiguration] in await engine.configure(adminConfiguration) }
    }

    // MARK: - 拍摄页设置持久化
    // 镜头/分辨率/帧率/倒数只在拍摄页调（活动模板不再管这些），重启 App 保持上次选择。

    private enum PersistKey {
        static let lens = "booth360.capture.lens"
        static let resolution = "booth360.capture.resolution"
        static let frameRate = "booth360.capture.frameRate"
        static let recordSeconds = "booth360.capture.recordSeconds"
    }

    private static func loadConfiguration() -> CameraConfiguration {
        var config = CameraConfiguration.phase1Default
        let defaults = UserDefaults.standard
        if let raw = defaults.string(forKey: PersistKey.lens),
           let lens = CameraLens(rawValue: raw) {
            config.lens = lens
        }
        if let raw = defaults.string(forKey: PersistKey.resolution),
           let resolution = CaptureResolution(rawValue: raw) {
            config.resolution = resolution
        }
        if defaults.object(forKey: PersistKey.frameRate) != nil,
           let rate = CaptureFrameRate(rawValue: defaults.integer(forKey: PersistKey.frameRate)) {
            config.frameRate = rate
        }
        return config
    }

    private static func persistConfiguration(_ config: CameraConfiguration) {
        let defaults = UserDefaults.standard
        defaults.set(config.lens.rawValue, forKey: PersistKey.lens)
        defaults.set(config.resolution.rawValue, forKey: PersistKey.resolution)
        defaults.set(config.frameRate.rawValue, forKey: PersistKey.frameRate)
    }

    private static func loadSettings() -> RecordingSettings {
        var settings = RecordingSettings()
        let defaults = UserDefaults.standard
        settings.countdownSeconds = RecordingSettings.loadCountdownSeconds(defaults: defaults)
        if defaults.object(forKey: PersistKey.recordSeconds) != nil {
            settings.recordingSeconds = defaults.integer(forKey: PersistKey.recordSeconds)
        }
        return settings
    }

    private static func persistSettings(_ settings: RecordingSettings) {
        let defaults = UserDefaults.standard
        RecordingSettings.storeCountdownSeconds(settings.countdownSeconds, defaults: defaults)
        defaults.set(settings.recordingSeconds, forKey: PersistKey.recordSeconds)
    }

    // MARK: - 拍摄流程

    func startTapped() {
        // 活动可能由列表或 LAN 切换；锁定快照前取当前库，第一拍也使用最新节奏。
        updateAutomation()
        guard phase == .idle, !processingEngine.isBusy, review == nil, !isEditingShotMode,
              hub?.guestActive != true,
              engine.status == .running, engine.currentConfiguration.resolution == captureResolution else { return }
        lastSavedClip = nil
        errorMessage = nil

        recordingEvent = modelContext.flatMap { EventManager.activeEvent(in: $0) }
        recordingShotMode = selectedShotMode

        let schedule = CountdownSchedule(seconds: settings.countdownSeconds)
        let countdown = schedule.durationSeconds
        let countdownStartedAt = ContinuousClock.now
        // 同步离开 idle，堵住 Task 真正启动前的重复点击/自动触发窗口。
        phase = .countingDown(countdown)
        // 转台：默认「倒数即转」——倒数期间加速到匀速，录制第一帧就是稳定环绕
        if countdown > 0, turntableSpinEnabled, turntable?.config.spinAtCountdown == true {
            turntable?.startSpin(recordingSeconds: effectiveRecordingSeconds, leadSeconds: countdown)
            turntableSpinning = true
        }
        countdownTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try await schedule.run(startedAt: countdownStartedAt) { remaining in
                    self.phase = .countingDown(remaining)
                }
            } catch { return }
            guard !Task.isCancelled else { return }
            await self.beginRecording()
        }
    }

    /// 当前活动是否开了「拍摄时蓝牙控制转台旋转」。
    private var turntableSpinEnabled: Bool {
        (recordingEvent ?? modelContext.flatMap { EventManager.activeEvent(in: $0) })?.turntableSpinEnabled == true
    }
    /// 本次拍摄是否已让转台转起来（倒数或录制阶段），用于保证有起必有停。
    @ObservationIgnored private var turntableSpinning = false

    private func stopTurntableIfSpinning() {
        guard turntableSpinning else { return }
        turntableSpinning = false
        turntable?.sendStop()
    }

    /// 倒数阶段可取消；录制阶段调用则提前停止（片段仍会保存）。
    func cancelOrStopTapped() {
        switch phase {
        case .countingDown:
            countdownTask?.cancel()
            countdownTask = nil
            stopTurntableIfSpinning()
            recordingShotMode = nil
            recordingEvent = nil
            phase = .idle
        case .recording:
            engine.stopRecording()
        default:
            break
        }
    }

    private func beginRecording() async {
        defer {
            recordingShotMode = nil
            recordingEvent = nil
            phase = .idle
        }
        let url = storage.newSourceClipURL()
        recordingElapsedSeconds = 0
        // 没在倒数阶段起转（不倒数 / 关了倒数即转）→ 录制开始时起转
        let spinEnabled = turntableSpinEnabled
        if spinEnabled, !turntableSpinning {
            turntable?.startSpin(recordingSeconds: effectiveRecordingSeconds, leadSeconds: 0)
            turntableSpinning = true
        }
        phase = .recording
        startElapsedTicker()

        let freeGB = Double(storage.availableDiskSpaceInBytes()) / 1_000_000_000
        AppLogger.storage.info("录制前可用空间 \(String(format: "%.1f", freeGB), privacy: .public) GB")

        do {
            let info = try await engine.startRecording(to: url, maxSeconds: effectiveRecordingSeconds)
            stopTurntableIfSpinning()
            elapsedTask?.cancel()
            phase = .saving
            let clip = saveClipRecord(info)
            // 有「当前活动」→ 按模板自动处理并弹成片确认（与嘉宾模式同一逻辑）
            if let clip {
                await autoProcessWithActiveEvent(clip: clip, recording: info)
            }
        } catch {
            stopTurntableIfSpinning()
            elapsedTask?.cancel()
            storage.deleteFileIfExists(at: url)
            errorMessage = (error as? CameraError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func startElapsedTicker() {
        elapsedTask?.cancel()
        elapsedTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.phase == .recording else { return }
                self.recordingElapsedSeconds += 1
            }
        }
    }

    @discardableResult
    private func saveClipRecord(_ info: RecordedClipInfo) -> SourceClip? {
        guard let modelContext else {
            AppLogger.storage.error("modelContext 未注入，片段元数据未入库（文件已保留）")
            return nil
        }
        let clip = SourceClip(
            fileName: info.url.lastPathComponent,
            durationSeconds: info.durationSeconds,
            width: info.width,
            height: info.height,
            frameRate: info.frameRate,
            lensRawValue: info.lens.rawValue,
            eventID: recordingEvent?.id,
            shotMode: recordingShotMode
        )
        modelContext.insert(clip)
        do {
            try modelContext.save()
            AppLogger.storage.info("片段已入库: \(clip.fileName, privacy: .public)")
        } catch {
            // 入库失败不丢文件：文件已在 SourceClips/，启动时 LibraryReconciler 会兜底补录
            AppLogger.storage.error("SwiftData 保存失败: \(error.localizedDescription, privacy: .public)")
            errorMessage = "片段文件已保存，但元数据入库失败：\(error.localizedDescription)"
        }
        return clip
    }

    // MARK: - 模板自动处理（拍完 → 处理中 → 成片确认）

    private func autoProcessWithActiveEvent(clip: SourceClip, recording: RecordedClipInfo) async {
        guard let modelContext, let event = recordingEvent else {
            // 没有当前活动：退回"已保存 + 处理/预览"手动入口
            lastSavedClip = clip
            return
        }
        let manager = EventManager(storage: storage)
        let overlayImage = manager.loadImage(event: event, fileName: event.overlayFileName)
        let musicURL = manager.musicURL(event: event)
        var effect = event.resolvedEffectSettings(mode: clip.capturedShotMode, captureResolution: recording.captureResolution)
        effect.overlayEnabled = effect.overlayEnabled && overlayImage != nil
        effect.musicEnabled = effect.musicEnabled && musicURL != nil

        let outputURL = storage.newRenderURL()
        do {
            let result = try await processingEngine.export(VideoProcessingEngine.RenderRequest(
                sourceURL: recording.url,
                settings: effect,
                overlayImage: overlayImage?.cgImage,
                overlayVideoURL: manager.overlayVideoURL(event: event),
                musicURL: musicURL,
                introURL: manager.introURL(event: event),
                outroURL: manager.outroURL(event: event),
                outputURL: outputURL
            ))
            let render = RenderedVideo(
                fileName: result.outputURL.lastPathComponent,
                durationSeconds: result.durationSeconds,
                width: Int(result.renderSize.width),
                height: Int(result.renderSize.height),
                settingsSummary: effect.summaryText,
                sourceClipID: clip.id,
                eventID: event.id
            )
            modelContext.insert(render)
            try? modelContext.save()
            review = ReviewPresentation(
                videoURL: result.outputURL,
                playerItem: AVPlayerItem(url: result.outputURL),
                render: render,
                eventName: event.name
            )
        } catch {
            if (error as? ProcessingError) == .cancelled { return }
            errorMessage = error.localizedDescription
        }
    }

    /// 成片确认：完成（保留；上传功能开着就自动进队列）。
    func reviewDone() {
        guard let review else { return }
        if let uploadQueue, uploadQueue.isEnabled {
            uploadQueue.enqueue(review.render)
        }
        self.review = nil
    }

    /// 成片确认：重拍（作废成品，源片保留）。
    func reviewRetake() {
        guard let review else { return }
        storage.deleteFileIfExists(at: storage.renderURL(fileName: review.render.fileName))
        modelContext?.delete(review.render)
        try? modelContext?.save()
        self.review = nil
    }

    func cancelProcessing() {
        processingEngine.cancel()
    }

    // MARK: - 手动控制

    /// 锁定开关切换时，先接管设备当前实际值，滑杆从现状出发。
    func willToggleLock(exposure: Bool = false, focus: Bool = false, whiteBalance: Bool = false) {
        let snapshot = engine.snapshotCurrentValues(base: manualControls)
        if exposure {
            manualControls.iso = snapshot.iso
            // 吸附到最近的快门档位，保证 Picker 有选中项
            manualControls.shutterSeconds = ManualControlState.shutterChoices.min {
                abs($0 - snapshot.shutterSeconds) < abs($1 - snapshot.shutterSeconds)
            } ?? snapshot.shutterSeconds
        }
        if focus {
            manualControls.lensPosition = snapshot.lensPosition
        }
        if whiteBalance {
            manualControls.temperature = snapshot.temperature
            manualControls.tint = snapshot.tint
        }
    }

    func applyManualControls() {
        manualControls.save()
        engine.applyManualControls(manualControls)
    }

    func toggleWhiteBalanceLock(_ locked: Bool) {
        if locked && !manualControls.whiteBalanceLocked {
            willToggleLock(whiteBalance: true)
        }
        manualControls.whiteBalanceLocked = locked
        applyManualControls()
    }

    func applyWhiteBalancePreset(_ preset: WhiteBalancePreset) {
        preset.apply(to: &manualControls)
        applyManualControls()
    }

    func resetColorControls() {
        manualControls.whiteBalanceLocked = false
        manualControls.temperature = 5000
        manualControls.tint = 0
        manualControls.exposureBias = 0
        applyManualControls()
    }
}
