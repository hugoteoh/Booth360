import SwiftUI
import SwiftData
import AVFoundation
import UniformTypeIdentifiers

/// 活动背景音乐选择页：内置 3 首音乐一键试听与选用 + 从文件上传新音乐 + 取消音乐。
@MainActor
struct MusicPickerView: View {
    @Bindable var event: EventTemplate
    let storage: FileStorageService
    /// 选中、上传或取消音乐后的回调（同步刷新 EventEditView 的 effectDraft 与云端同步）。
    let onMusicChanged: (Bool) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(EventCloudSync.self) private var eventCloudSync

    @State private var playingTrackID: String?
    @State private var audioPlayer: AVAudioPlayer?
    @State private var importerPresented = false
    @State private var errorMessage: String?

    private var manager: EventManager { EventManager(storage: storage) }

    private var isCustomMusicActive: Bool {
        guard let display = event.musicDisplayName, event.musicFileName != nil else { return false }
        return !BuiltInMusicLibrary.allTracks.contains(where: { $0.displayName == display })
    }

    var body: some View {
        List {
            Section {
                ForEach(BuiltInMusicLibrary.allTracks) { track in
                    let isSelected = event.musicFileName != nil && event.musicDisplayName == track.displayName
                    let isPlaying = playingTrackID == track.id
                    HStack(spacing: 12) {
                        Button {
                            selectBuiltIn(track)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(track.displayName)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(.primary)
                                        if track.isDefault {
                                            Text("默认")
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1)
                                                .background(Color.accentColor.opacity(0.18), in: Capsule())
                                                .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                    Text(track.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            togglePreview(track)
                        } label: {
                            Image(systemName: isPlaying ? "stop.circle.fill" : "play.circle.fill")
                                .font(.title2)
                                .foregroundStyle(isPlaying ? Color.orange : Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(isPlaying ? "停止试听\(track.displayName)" : "试听\(track.displayName)")
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("内置背景音乐")
            } footer: {
                Text("新建活动默认使用 music 2.mp3。点击曲目名称即可选用，点右侧播放键可先试听。")
            }

            Section {
                if isCustomMusicActive, let customName = event.musicDisplayName {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(customName)
                                .font(.body.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("已上传自定义音乐")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if let url = manager.musicURL(event: event) {
                            let isPlayingCustom = playingTrackID == "__custom__"
                            Button {
                                togglePreviewURL(url, id: "__custom__")
                            } label: {
                                Image(systemName: isPlayingCustom ? "stop.circle.fill" : "play.circle.fill")
                                    .font(.title2)
                                    .foregroundStyle(isPlayingCustom ? Color.orange : Color.accentColor)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                Button {
                    stopPreview()
                    importerPresented = true
                } label: {
                    Label("上传新音乐（从文件选择）", systemImage: "square.and.arrow.up")
                }
            } header: {
                Text("自定义音乐")
            } footer: {
                Text("支持 MP3 / M4A / WAV 等音频格式，导入后会自动云端同步到其他手机。")
            }

            if event.musicFileName != nil {
                Section {
                    Button(role: .destructive) {
                        cancelMusic()
                    } label: {
                        Label("取消背景音乐（本活动不使用音乐）", systemImage: "speaker.slash")
                    }
                }
            }
        }
        .navigationTitle("背景音乐")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            stopPreview()
        }
        .fileImporter(
            isPresented: $importerPresented,
            allowedContentTypes: [.audio]
        ) { result in
            importCustomAudio(result)
        }
        .alert("出错了", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func selectBuiltIn(_ track: BuiltInMusicTrack) {
        do {
            _ = try manager.applyBuiltInMusic(track, to: event)
            try? modelContext.save()
            onMusicChanged(true)
            eventCloudSync.schedulePush(event: event, context: modelContext, immediate: true)
        } catch {
            errorMessage = "无法加载内置音乐：\(error.localizedDescription)"
        }
    }

    private func importCustomAudio(_ result: Result<URL, Error>) {
        switch result {
        case .success(let url):
            let didAccess = url.startAccessingSecurityScopedResource()
            defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
            do {
                _ = try manager.importAsset(from: url, kind: .music, into: event)
                var fx = event.effectSettings
                fx.musicEnabled = true
                event.effectSettings = fx
                try? modelContext.save()
                onMusicChanged(true)
                eventCloudSync.schedulePush(event: event, context: modelContext, immediate: true)
            } catch {
                errorMessage = "导入音乐失败：\(error.localizedDescription)"
            }
        case .failure(let error):
            errorMessage = "选择文件失败：\(error.localizedDescription)"
        }
    }

    private func cancelMusic() {
        stopPreview()
        manager.removeAsset(kind: .music, from: event)
        var fx = event.effectSettings
        fx.musicEnabled = false
        event.effectSettings = fx
        try? modelContext.save()
        onMusicChanged(false)
        eventCloudSync.schedulePush(event: event, context: modelContext, immediate: true)
    }

    private func togglePreview(_ track: BuiltInMusicTrack) {
        guard let url = track.bundleURL() else {
            errorMessage = "安装包中未找到 \(track.displayName)"
            return
        }
        togglePreviewURL(url, id: track.id)
    }

    private func togglePreviewURL(_ url: URL, id: String) {
        if playingTrackID == id {
            stopPreview()
            return
        }
        stopPreview()
        // 复用与底层 AVCaptureSession 兼容的 .playAndRecord + 扬声器混音配置，
        // 避免后台相机运行或通话/投屏占线时 setCategory(.playback) 抛出 OSStatus 561017449 (!pri)。
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(
                .playAndRecord,
                mode: .default,
                options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers]
            )
            try session.setActive(true)
        } catch {
            // 若设备当前被更高优先级音频会话占用，回退为混音播放且不中断试听
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? session.setActive(true)
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.numberOfLoops = -1
            player.volume = 1.0
            player.prepareToPlay()
            guard player.play() else {
                errorMessage = "试听未能启动播放，请检查手机静音开关或关闭正在进行的语音/通话后重试。"
                return
            }
            audioPlayer = player
            playingTrackID = id
        } catch {
            errorMessage = "试听失败：\(error.localizedDescription)"
        }
    }

    private func stopPreview() {
        audioPlayer?.stop()
        audioPlayer = nil
        playingTrackID = nil
    }
}
