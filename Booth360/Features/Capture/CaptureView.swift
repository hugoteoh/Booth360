import SwiftUI
import AVKit

/// 拍摄主界面：全屏预览 + 顶部状态/镜头/帧率 + 底部拍摄控制。
struct CaptureView: View {
    @Bindable var viewModel: CaptureViewModel
    /// 从活动列表启动嘉宾模式（由 RootView 呈现 fullScreenCover）。
    let onLaunchGuestMode: (EventTemplate) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(SystemStatusMonitor.self) private var monitor
    @Environment(UploadQueue.self) private var uploadQueue
    @Environment(RemoteControlHub.self) private var hub
    @Environment(TurntableService.self) private var turntable
    /// 拍完点「处理/预览」直接跳编辑页。
    @State private var editingClip: SourceClip?
    /// 管理员待机时可直接调整当前模式，嘉宾流程不显示此入口。
    @State private var editingShotMode: ShotMode?
    @AppStorage("booth360.activeEventID") private var activeEventIDRaw = ""

    private var engine: CameraEngine { viewModel.engine }
    private var canEditShotMode: Bool {
        viewModel.phase == .idle && !viewModel.processingEngine.isBusy
            && viewModel.review == nil && !hub.guestActive
    }

    var body: some View {
        let activeEvent = EventManager.activeEvent(in: modelContext)
        let previewEvent = viewModel.phase == .idle ? activeEvent : viewModel.recordingEvent

        ZStack {
            Color.black.ignoresSafeArea()

            switch engine.status {
            case .failed(let error):
                cameraUnavailableView(message: error.errorDescription ?? "相机不可用")
            case .idle, .configuring:
                ProgressView("正在启动相机…")
                    .tint(.white)
                    .foregroundStyle(.white)
            default:
                CapturePreviewView(engine: engine, event: previewEvent, storage: viewModel.storage)
                    .ignoresSafeArea()
            }

            VStack {
                topBar
                warningsBanner
                Spacer()
                bottomControls
            }

            if case .countingDown(let remaining) = viewModel.phase {
                CountdownOverlayView(secondsRemaining: remaining) {
                    viewModel.cancelOrStopTapped()
                }
            }

            // 模板自动处理中（拍完 → 出成片前）
            if viewModel.processingEngine.isBusy {
                ZStack {
                    Color.black.opacity(0.6).ignoresSafeArea()
                    VStack(spacing: 18) {
                        ProgressView(value: viewModel.processingEngine.progress)
                            .progressViewStyle(.linear)
                            .frame(width: 220)
                            .tint(.white)
                        Text(viewModel.processingEngine.stage.displayText)
                            .font(.subheadline)
                            .foregroundStyle(.white)
                        Text("\(Int(viewModel.processingEngine.progress * 100))%")
                            .font(.title3.weight(.bold).monospacedDigit())
                            .foregroundStyle(.white)
                        Button("取消") { viewModel.cancelProcessing() }
                            .buttonStyle(.bordered)
                            .tint(.white)
                    }
                    .padding(26)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20))
                }
            }

            // 成片确认（拍摄页内覆盖层，不走系统弹层——弹层在处理结束的瞬间可能被吞掉）
            if let review = viewModel.review {
                CaptureReviewSheet(
                    review: review,
                    onRetake: { viewModel.reviewRetake() },
                    onDone: { viewModel.reviewDone() }
                )
                .transition(.opacity)
                .zIndex(10)
            }

            if case .interrupted(let reason) = engine.status {
                interruptedBanner(reason: reason)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: viewModel.review != nil)
        .statusBarHidden()
        .task {
            viewModel.modelContext = modelContext
            viewModel.uploadQueue = uploadQueue
            viewModel.hub = hub
            viewModel.turntable = turntable
            if engine.status == .idle {
                await viewModel.configureCamera()
            }
            viewModel.refreshActivityConfiguration()
        }
        // 电脑控制台「开始拍摄」→ 触发主页快门（嘉宾模式开着时由嘉宾流程响应）
        .onChange(of: hub.startRequestID) { _, _ in
            if !hub.guestActive {
                viewModel.startTapped()
            }
        }
        .onChange(of: activeEventIDRaw) { _, _ in
            closeShotModeEditor()
            viewModel.refreshActivityConfiguration()
        }
        .onChange(of: activeEvent?.updatedAt) { _, _ in
            viewModel.refreshActivityConfiguration()
        }
        .navigationDestination(item: $editingClip) { clip in
            EditView(clip: clip, storage: viewModel.storage)
        }
        .sheet(item: $editingShotMode, onDismiss: {
            viewModel.isEditingShotMode = false
        }) { mode in
            NavigationStack {
                ShotModeEditorView(mode: mode) { updated in
                    guard canEditShotMode else { return }
                    viewModel.updateShotMode(updated)
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { closeShotModeEditor() }
                    }
                }
            }
            .presentationDetents([.large])
        }
        .onChange(of: editingShotMode?.id) { _, modeID in
            viewModel.isEditingShotMode = modeID != nil
        }
        .onChange(of: canEditShotMode) { _, canEdit in
            if !canEdit { closeShotModeEditor() }
        }
        .alert("出错了", isPresented: Binding(
            get: { viewModel.errorMessage != nil },
            set: { if !$0 { viewModel.errorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(viewModel.errorMessage ?? "")
        }
    }

    // MARK: - 顶部栏

    private var topBar: some View {
        HStack(spacing: 10) {
            NavigationLink {
                GalleryView(storage: viewModel.storage)
            } label: {
                Image(systemName: "photo.stack")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.45), in: Circle())
            }

            // 转台蓝牙入口放主页：进场先连转台，图标颜色即连接状态（绿=已连接，红=未连接）
            NavigationLink {
                TurntableSettingsView()
            } label: {
                Image(systemName: turntable.isConnected
                      ? "antenna.radiowaves.left.and.right"
                      : "antenna.radiowaves.left.and.right.slash")
                    .font(.title3)
                    .foregroundStyle(turntable.isConnected ? Color.green : Color.red)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.45), in: Circle())
            }

            Spacer()

            VStack(spacing: 2) {
                Text(engine.activeFormatSummary.isEmpty ? "—" : engine.activeFormatSummary)
                    .font(.caption.weight(.semibold))
                if !engine.stabilizationDescription.isEmpty {
                    Text("防抖 · \(engine.stabilizationDescription)")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.7))
                }
                if engine.didFallBackFrameRate {
                    Text("帧率已降级（镜头不支持所选帧率）")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                }
                if !engine.audioEnabled {
                    Text("无麦克风（静音录制）")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(.black.opacity(0.45), in: Capsule())

            Spacer()

            NavigationLink {
                AdminSettingsView(storage: viewModel.storage, cameraEngine: engine,
                                  onLaunchGuestMode: onLaunchGuestMode)
            } label: {
                Image(systemName: "gearshape")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.45), in: Circle())
            }

            lensAndRateMenu
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    /// 系统警告条（存储/电量/过热）。
    @ViewBuilder
    private var warningsBanner: some View {
        let warnings = monitor.warnings
        if !warnings.isEmpty {
            VStack(spacing: 4) {
                ForEach(warnings) { warning in
                    Label(warning.text, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(warning.isCritical ? .white : .black)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(warning.isCritical ? Color.red : Color.yellow, in: Capsule())
                }
            }
            .padding(.top, 6)
        }
    }

    private var lensAndRateMenu: some View {
        Menu {
            Section("镜头") {
                ForEach(CameraLens.allCases) { lens in
                    Button {
                        viewModel.changeLens(lens)
                    } label: {
                        if engine.currentConfiguration.lens == lens {
                            Label(lens.displayName, systemImage: "checkmark")
                        } else {
                            Text(lens.displayName)
                        }
                    }
                }
            }
            Section("分辨率") {
                ForEach(CaptureResolution.allCases) { resolution in
                    Button {
                        viewModel.changeResolution(resolution)
                    } label: {
                        if engine.currentConfiguration.resolution == resolution {
                            Label(resolution.displayName, systemImage: "checkmark")
                        } else {
                            Text(resolution.displayName)
                        }
                    }
                }
            }
            Section("帧率（设备不支持时自动降级）") {
                ForEach(CaptureFrameRate.allCases) { rate in
                    Button {
                        viewModel.changeFrameRate(rate)
                    } label: {
                        if engine.currentConfiguration.frameRate == rate {
                            Label(rate.displayName, systemImage: "checkmark")
                        } else {
                            Text(rate.displayName)
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "camera.aperture")
                .font(.title3)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.45), in: Circle())
        }
        .disabled(viewModel.isBusy)
    }

    // MARK: - 底部控制

    private var bottomControls: some View {
        VStack(spacing: 14) {
            if let saved = viewModel.lastSavedClip {
                HStack(spacing: 10) {
                    Text("已保存 · \(saved.summaryText)")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(.green.opacity(0.75), in: Capsule())
                    Button {
                        editingClip = saved
                    } label: {
                        Label("处理 / 预览", systemImage: "wand.and.stars")
                            .font(.footnote.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.accentColor, in: Capsule())
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if viewModel.phase == .idle {
                if !viewModel.shotModes.isEmpty {
                    shotModeRow
                    currentShotModeEditorButton
                }
                settingsRow
            }

            recordButton
        }
        .padding(.bottom, 28)
        .animation(.easeInOut(duration: 0.25), value: viewModel.lastSavedClip != nil)
    }

    /// 拍摄模式按钮排（当前活动启用的模式，选中后按该曲线拍摄）。
    private var shotModeRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(viewModel.shotModes) { mode in
                    let selected = viewModel.selectedShotMode?.id == mode.id
                    Button {
                        viewModel.selectedShotModeID = mode.id
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: mode.kind.sfSymbol)
                                .font(.title3)
                            Text(mode.kind.displayName)
                                .font(.caption2.weight(.semibold))
                            Text("\(ShotMode.durationLabel(mode.recordingSeconds))s")
                                .font(.system(size: 9))
                                .opacity(0.7)
                        }
                        .foregroundStyle(.white)
                        .frame(width: 76, height: 64)
                        .background(
                            selected ? AnyShapeStyle(Color.accentColor.opacity(0.85))
                                     : AnyShapeStyle(.black.opacity(0.45)),
                            in: RoundedRectangle(cornerRadius: 14)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(selected ? .white : .clear, lineWidth: 1.5)
                        )
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    @ViewBuilder
    private var currentShotModeEditorButton: some View {
        if let mode = viewModel.selectedShotMode, !hub.guestActive {
            Button {
                guard canEditShotMode else { return }
                viewModel.isEditingShotMode = true
                editingShotMode = mode
            } label: {
                VStack(spacing: 4) {
                    Label("调节当前模式", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.semibold))
                    Text("\(mode.kind.displayName) · 录制 \(ShotMode.durationLabel(mode.recordingSeconds)) 秒")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .background(Color.accentColor.opacity(0.85), in: Capsule())
            }
            .disabled(!canEditShotMode)
            .accessibilityLabel("调节当前\(mode.kind.displayName)模式的时长和倍速")
        }
    }

    private func closeShotModeEditor() {
        editingShotMode = nil
        viewModel.isEditingShotMode = false
    }

    private var settingsRow: some View {
        HStack(spacing: 10) {
            Menu {
                ForEach(RecordingSettings.countdownChoices, id: \.self) { seconds in
                    Button("\(RecordingSettings.countdownLabel(seconds)) 秒") {
                        viewModel.settings.countdownSeconds = seconds
                    }
                }
            } label: {
                pillLabel(
                    icon: "timer",
                    text: "倒数 \(RecordingSettings.countdownLabel(viewModel.settings.countdownSeconds))s"
                )
            }

            // 有模式排时长跟模式走，无模式时才显示「录 Ns」
            if viewModel.shotModes.isEmpty {
                Menu {
                    ForEach(RecordingSettings.durationChoices, id: \.self) { seconds in
                        Button("\(seconds) 秒") {
                            viewModel.settings.recordingSeconds = seconds
                        }
                    }
                } label: {
                    pillLabel(icon: "video.badge.checkmark", text: "录 \(viewModel.settings.recordingSeconds)s")
                }
            }
        }
        .foregroundStyle(.white)
    }

    private func pillLabel(icon: String, text: String) -> some View {
        Label(text, systemImage: icon)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(.black.opacity(0.45), in: Capsule())
    }

    private var recordButton: some View {
        Button {
            if viewModel.phase == .recording {
                viewModel.cancelOrStopTapped()
            } else {
                viewModel.startTapped()
            }
        } label: {
            ZStack {
                Circle()
                    .stroke(.white, lineWidth: 5)
                    .frame(width: 84, height: 84)

                if viewModel.phase == .recording {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.red)
                        .frame(width: 38, height: 38)
                    Text("\(viewModel.recordingElapsedSeconds)s / \(ShotMode.durationLabel(viewModel.effectiveRecordingSeconds))s")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .offset(y: 64)
                } else {
                    Circle()
                        .fill(viewModel.phase == .idle && engine.status == .running ? .red : .gray)
                        .frame(width: 68, height: 68)
                }

                if viewModel.phase == .saving {
                    ProgressView().tint(.white)
                }
            }
        }
        .disabled(viewModel.phase == .saving
                  || !engine.status.isRunningOrRecording
                  || (viewModel.phase == .idle && monitor.blocksNewRecording))
        .animation(.easeInOut(duration: 0.2), value: viewModel.phase)
    }

    // MARK: - 异常态

    private func cameraUnavailableView(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "video.slash")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
            Text("相机不可用")
                .font(.title2.weight(.semibold))
            Text(message)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("重试") {
                Task { await viewModel.configureCamera() }
            }
            .buttonStyle(.borderedProminent)
        }
        .foregroundStyle(.white)
    }

    private func interruptedBanner(reason: String) -> some View {
        VStack {
            Label("相机已暂停：\(reason)", systemImage: "exclamationmark.triangle.fill")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.black)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.yellow, in: Capsule())
                .padding(.top, 60)
            Spacer()
        }
    }
}

/// 成片确认弹层：模板自动处理后的最后一步——循环播放，重拍或完成。
private struct CaptureReviewSheet: View {
    let review: CaptureViewModel.ReviewPresentation
    let onRetake: () -> Void
    let onDone: () -> Void

    @State private var player: AVPlayer?
    @State private var loopObserver: NSObjectProtocol?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 14) {
                Text("成片预览 · \(review.eventName)")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.top, 18)

                VideoPlayer(player: player)
                    .aspectRatio(9.0 / 16.0, contentMode: .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .padding(.horizontal, 18)

                Text(review.render.settingsSummary)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))

                HStack(spacing: 16) {
                    Button {
                        onRetake()
                    } label: {
                        Label("重拍", systemImage: "arrow.counterclockwise")
                            .font(.headline)
                            .frame(width: 140, height: 52)
                            .background(.white.opacity(0.15), in: Capsule())
                            .foregroundStyle(.white)
                    }
                    Button {
                        onDone()
                    } label: {
                        Label("完成", systemImage: "checkmark")
                            .font(.headline)
                            .frame(width: 140, height: 52)
                            .background(Color.accentColor, in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
                .padding(.bottom, 24)
            }
        }
        .onAppear {
            let player = AVPlayer(playerItem: review.playerItem)
            player.allowsExternalPlayback = false
            player.usesExternalPlaybackWhileExternalScreenIsActive = false
            self.player = player
            loopObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: review.playerItem,
                queue: .main
            ) { _ in
                player.seek(to: .zero)
                player.play()
            }
            player.play()
        }
        .onDisappear {
            player?.pause()
            if let loopObserver {
                NotificationCenter.default.removeObserver(loopObserver)
            }
            loopObserver = nil
        }
    }
}
