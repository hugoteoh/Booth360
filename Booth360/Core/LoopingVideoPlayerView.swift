import SwiftUI
import AVFoundation
import VideoToolbox
import CoreImage
import UIKit
import Observation

/// 播放控制器：使用 AVPlayer 驱动音频/同步，同时通过 AVPlayerItemVideoOutput + CADisplayLink
/// 把解码帧直接绘制到普通 CALayer.contents（彻底规避 iOS 26 上 AVPlayerLayer/VideoPlayer 黑屏 bug）。
@Observable
@MainActor
private final class LoopingPlaybackController {
    let player: AVPlayer
    let videoURL: URL?
    var posterImage: UIImage?
    var hasRenderedVideoFrame = false
    var isPausedByUser = false
    var loadError: String?

    @ObservationIgnored private var videoOutput: AVPlayerItemVideoOutput?
    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var displayTarget: DisplayLinkProxy?
    @ObservationIgnored private weak var targetLayer: CALayer?
    @ObservationIgnored private var loopObserver: NSObjectProtocol?
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var posterTask: Task<Void, Never>?
    @ObservationIgnored private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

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

    func attach(layer: CALayer?) {
        targetLayer = layer
        if let layer, let cg = posterImage?.cgImage, !hasRenderedVideoFrame {
            layer.contents = cg
        }
    }

    func start() {
        LoopingVideoPlayerView.configurePlaybackAudioSession()
        isPausedByUser = false
        loadError = nil

        if let url = videoURL, posterImage == nil, posterTask == nil {
            posterTask = Task { [weak self] in
                let image = await Self.extractPoster(from: url)
                guard !Task.isCancelled, let self else { return }
                self.posterImage = image
                if !self.hasRenderedVideoFrame, let cg = image?.cgImage {
                    self.targetLayer?.contents = cg
                }
            }
        }

        if let item = player.currentItem {
            attachVideoOutputIfNeeded(to: item)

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

        startDisplayLink()
        player.play()
    }

    func stop() {
        player.pause()
        stopDisplayLink()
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

    private func attachVideoOutputIfNeeded(to item: AVPlayerItem) {
        if videoOutput != nil { return }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        item.add(output)
        videoOutput = output
    }

    private func startDisplayLink() {
        stopDisplayLink()
        let proxy = DisplayLinkProxy { [weak self] link in
            self?.renderFrame(for: link)
        }
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 60, preferred: 30)
        link.add(to: .main, forMode: .common)
        displayTarget = proxy
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        displayTarget = nil
    }

    private func renderFrame(for link: CADisplayLink) {
        guard let output = videoOutput, let layer = targetLayer else { return }
        let hostTime = link.timestamp + link.duration
        let itemTime = output.itemTime(forHostTime: hostTime)
        guard itemTime.isValid, itemTime.isNumeric,
              output.hasNewPixelBuffer(forItemTime: itemTime),
              let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil) else {
            return
        }
        if let cgImage = Self.makeCGImage(from: buffer) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = cgImage
            CATransaction.commit()
            if !hasRenderedVideoFrame {
                hasRenderedVideoFrame = true
            }
        }
    }

    private static func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        var cgImage: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage)
        if status == noErr, let cgImage {
            return cgImage
        }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        return ciContext.createCGImage(ciImage, from: ciImage.extent)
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

/// 避免 CADisplayLink 强引用循环的轻量代理。
private final class DisplayLinkProxy: NSObject {
    private let onTick: @MainActor (CADisplayLink) -> Void

    init(onTick: @escaping @MainActor (CADisplayLink) -> Void) {
        self.onTick = onTick
    }

    @objc func tick(_ link: CADisplayLink) {
        MainActor.assumeIsolated {
            onTick(link)
        }
    }
}

/// 硬件解码直绘循环播放器（AVPlayerItemVideoOutput → CALayer.contents）：
/// 1) 绕开 iOS 26 上 AVPlayerLayer / VideoPlayer 仅出声黑屏的系统渲染 bug；
/// 2) 出现时自动暂停底层相机采集会话，退出后自动恢复；
/// 3) 首帧封面秒出垫底，零黑屏闪烁。
@MainActor
struct LoopingVideoPlayerView: View {
    private let videoGravity: AVLayerVideoGravity
    @Environment(CameraEngine.self) private var cameraEngine: CameraEngine?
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

            PixelBufferSurfaceView(
                videoGravity: videoGravity,
                onLayerReady: { layer in
                    controller.attach(layer: layer)
                }
            )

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
        .onAppear {
            cameraEngine?.pauseForPlayback()
            controller.start()
        }
        .onDisappear {
            controller.stop()
            cameraEngine?.resumeAfterPlayback()
        }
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
private struct PixelBufferSurfaceView: UIViewRepresentable {
    let videoGravity: AVLayerVideoGravity
    let onLayerReady: (CALayer?) -> Void

    func makeUIView(context: Context) -> PixelBufferSurfaceUIView {
        let view = PixelBufferSurfaceUIView()
        view.applyGravity(videoGravity)
        onLayerReady(view.layer)
        return view
    }

    func updateUIView(_ uiView: PixelBufferSurfaceUIView, context: Context) {
        uiView.applyGravity(videoGravity)
        onLayerReady(uiView.layer)
    }

    static func dismantleUIView(_ uiView: PixelBufferSurfaceUIView, coordinator: ()) {
        uiView.layer.contents = nil
    }
}

@MainActor
private final class PixelBufferSurfaceUIView: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isUserInteractionEnabled = false
        clipsToBounds = true
        layer.contentsScale = UIScreen.main.scale
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .black
        isUserInteractionEnabled = false
        clipsToBounds = true
        layer.contentsScale = UIScreen.main.scale
    }

    func applyGravity(_ gravity: AVLayerVideoGravity) {
        switch gravity {
        case .resizeAspectFill:
            layer.contentsGravity = .resizeAspectFill
        case .resize:
            layer.contentsGravity = .resize
        default:
            layer.contentsGravity = .resizeAspect
        }
    }
}
