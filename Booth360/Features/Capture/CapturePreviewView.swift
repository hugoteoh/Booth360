import SwiftUI
import AVFoundation
import UIKit

/// Shows the same activity frame and crop used for the exported clip.
@MainActor
struct CapturePreviewView: View {
    let engine: CameraEngine
    let event: EventTemplate?
    let storage: FileStorageService

    @AppStorage(CapturePreviewSettings.preferenceKey)
    private var showsOverlayInCapturePreview = CapturePreviewSettings.defaultShowsOverlayInCapturePreview
    @State private var loadedFrame: LoadedFrame?

    private struct FrameSource: Equatable {
        let eventID: UUID
        let fileName: String
        let revision: Date
        let aspect: OutputAspect
    }

    private struct LoadedFrame {
        let source: FrameSource
        let image: CGImage
    }

    private var frameSource: FrameSource? {
        guard showsOverlayInCapturePreview, let event, let fileName = event.overlayFileName else { return nil }
        let settings = event.effectSettings
        guard settings.overlayEnabled else { return nil }
        return FrameSource(eventID: event.id, fileName: fileName, revision: event.updatedAt, aspect: settings.aspect)
    }

    var body: some View {
        let source = frameSource
        let frame = loadedFrame.flatMap { $0.source == source ? $0 : nil }

        GeometryReader { geometry in
            let size = previewSize(in: geometry.size, frame: frame)
            CameraPreviewView(engine: engine)
                .frame(width: size.width, height: size.height)
                .overlay {
                    if let frame {
                        Image(decorative: frame.image, scale: 1)
                            .resizable()
                            .scaledToFill()
                            .frame(width: size.width, height: size.height)
                            .allowsHitTesting(false)
                    }
                }
                .clipped()
                .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
        }
        .onChange(of: source, initial: true) { _, source in
            guard let source, let event,
                  let image = EventManager(storage: storage).loadImage(event: event, fileName: source.fileName)?.cgImage
            else {
                loadedFrame = nil
                return
            }
            loadedFrame = LoadedFrame(source: source, image: image)
        }
    }

    private func previewSize(in bounds: CGSize, frame: LoadedFrame?) -> CGSize {
        guard let frame else { return bounds }
        let ratio = frame.source.aspect.ratio
        // Fit the canvas on screen while both the camera and the artwork fill the canvas.
        return AVMakeRect(
            aspectRatio: CGSize(width: ratio.width, height: ratio.height),
            insideRect: CGRect(origin: .zero, size: bounds)
        ).size
    }
}
