import SwiftUI
import AVFoundation
import UIKit
import Observation

/// 播放控制器：统一管理 AVPlayer、状态监听、循环重播与首帧封面。
@Observable
@MainActor
private final class LoopingPlaybackController {
    let player: AVPlayer
    let videoURL: URL?
    var posterImage: UIImage?
    var isReadyForDisplay = false
    var isPausedByUser = false
    var loadError: String?

    @ObservationIgnored private var loopObserver: NSObjectProtocol?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var posterTask: Task<Void, Never>?

    init(url: URL) {
        self.videoURL = url
        self.player = Self.makePlayer(item: AVPlayerItem(url: url))
    }

    init(playerItem: AVPlayerItem, fallbackURL: URL?) {
        self.videoURL = fallbackURL
        self.player = Self.makePlayer(item: playerItem)
    }

    private static func makePlayer(item: AVPlayerItem) -> AVPlayer {
        let player = AVPlayer(playerItem: item)
        player.allowsExternalPlayback = false
        player.usesExternalPlaybackWhileExternalScreenIsActive = false
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .none
        return player
    }

    func start() {
        LoopingVideoPlayerView.configurePlaybackAudioSession()
        isPausedByUser = false
        loadError = nil

        if let url = videoURL, posterImage == nil, posterTask == nil {
            posterTask = Task { [weak self] in
                let image = await Self.extractPoster(from: url)
                guard !Task.isCancelled else { return }
                self?.posterImage = image
            }
        }

        if let item = player.currentItem {
            statusObservation?.invalidate()
            statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
                let status = observed.status
                let errText = observed.error?.localizedDescription
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    switch status {
                    case .readyToPlay:
                        if !self.isPausedByUser, self.player.timeControlStatus != .playing {
                            self.player.play()
                        }
                    case .failed:
                        self.loadError = errText ?? "视频解码失败"
                    default:
                        break
                    }
                }
            }

            if let loopObserver {
                NotificationCenter.default.removeObserver(loopObserver)
            }
            loopObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime,
                object: item,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.isPausedByUser else { return }
                    self.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                        Task { @MainActor [weak self] in
                            guard let self, !self.isPausedByUser else { return }
                            self.player.play()
                        }
                    }
                }
            }
        }

        player.play()
    }

    func stop() {
        player.pause()
        posterTask?.cancel()
        posterTask = nil
        statusObservation?.invalidate()
        statusObservation = nil
        if let loopObserver {
            NotificationCenter.default.removeObserver(loopObserver)
        }
        loopObserver = nil
    }

    func togglePlayPause() {
        if isPausedByUser {
            isPausedByUser = false
            LoopingVideoPlayerView.configurePlaybackAudioSession()
            player.play()
        } else {
            isPausedByUser = true
            player.pause()
        }
    }

    private static func extractPoster(from url: URL) async -> UIImage? {
        await Task.detached(priority: .userInitiated) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 720, height: 1280)
            let time = CMTime(seconds: 0.15, preferredTimescale: 600)
            if let cg = try? generator.copyCGImage(at: time, actualTime: nil) {
                return UIImage(cgImage: cg)
            }
            if let cg = try? generator.copyCGImage(at: .zero, actualTime: nil) {
                return UIImage(cgImage: cg)
            }
            return nil
        }.value
    }
}

/// 直接基于底层 AVPlayerLayer 的循环播放器：
/// 绕开 SwiftUI 原生 VideoPlayer（AVPlayerViewController）在 iOS 18/26 上叠加于
/// AVCaptureVideoPreviewLayer 之上的黑屏渲染 bug，同时自带首帧封面垫底与扬声器音频路由。
@MainActor
struct LoopingVideoPlayerView: View {
    private let videoGravity: AVLayerVideoGravity
    @State private var controller: LoopingPlaybackController

    init(url: URL, videoGravity: AVLayerVideoGravity = .resizeAspect) {
        self.videoGravity = videoGravity
        _controller = State(initialValue: LoopingPlaybackController(url: url))
    }

    init(playerItem: AVPlayerItem, fallbackURL: URL? = nil, videoGravity: AVLayerVideoGravity = .resizeAspect) {
        self.videoGravity = videoGravity
        _controller = State(initialValue: LoopingPlaybackController(playerItem: playerItem, fallbackURL: fallbackURL))
    }

    var body: some View {
        ZStack {
            Color.black

            if let posterImage = controller.posterImage, !controller.isReadyForDisplay {
                Image(uiImage: posterImage)
                    .resizable()
                    .aspectRatio(contentMode: videoGravity == .resizeAspectFill ? .fill : .fit)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            PlayerLayerSurfaceView(
                player: controller.player,
                videoGravity: videoGravity,
                isReadyForDisplay: Binding(
                    get: { controller.isReadyForDisplay },
                    set: { controller.isReadyForDisplay = $0 }
                )
            )
            .opacity(controller.isReadyForDisplay || controller.posterImage == nil ? 1 : 0)

            if let loadError = controller.loadError {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2)
                        .foregroundStyle(.yellow)
                    Text(loadError)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
            } else if controller.isPausedByUser {
                Image(systemName: "play.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(.white)
                    .padding(20)
                    .background(.black.opacity(0.45), in: Circle())
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { controller.togglePlayPause() }
        .onAppear { controller.start() }
        .onDisappear { controller.stop() }
    }

    /// 确保播放预览时声音走扬声器且不与底层 AVCaptureSession 冲突。
    static func configurePlaybackAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(
            .playAndRecord,
            mode: .default,
            options: [.defaultToSpeaker, .allowBluetoothA2DP, .mixWithOthers]
        )
        try? session.setActive(true)
    }
}

@MainActor
private struct PlayerLayerSurfaceView: UIViewRepresentable {
    let player: AVPlayer
    let videoGravity: AVLayerVideoGravity
    @Binding var isReadyForDisplay: Bool

    func makeUIView(context: Context) -> PlayerLayerUIView {
        let view = PlayerLayerUIView()
        view.playerLayer.videoGravity = videoGravity
        view.playerLayer.player = player
        context.coordinator.observe(view.playerLayer)
        return view
    }

    func updateUIView(_ uiView: PlayerLayerUIView, context: Context) {
        context.coordinator.isReady = $isReadyForDisplay
        uiView.playerLayer.videoGravity = videoGravity
        if uiView.playerLayer.player !== player {
            uiView.playerLayer.player = player
            context.coordinator.observe(uiView.playerLayer)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(isReady: $isReadyForDisplay)
    }

    static func dismantleUIView(_ uiView: PlayerLayerUIView, coordinator: Coordinator) {
        coordinator.stop()
        uiView.playerLayer.player = nil
    }

    @MainActor
    final class Coordinator {
        var isReady: Binding<Bool>
        private var observation: NSKeyValueObservation?

        init(isReady: Binding<Bool>) {
            self.isReady = isReady
        }

        func observe(_ layer: AVPlayerLayer) {
            stop()
            observation = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] observed, _ in
                let ready = observed.isReadyForDisplay
                Task { @MainActor [weak self] in
                    self?.isReady.wrappedValue = ready
                }
            }
        }

        func stop() {
            observation?.invalidate()
            observation = nil
        }
    }
}

@MainActor
private final class PlayerLayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .black
        isUserInteractionEnabled = false
    }
}
