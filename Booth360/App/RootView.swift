import SwiftUI
import SwiftData
import UIKit

/// 根视图：管理员端（拍摄 + 活动 + Gallery + 设置）+ 嘉宾模式全屏覆盖 + 局域网控制接线。
struct RootView: View {
    let viewModel: CaptureViewModel
    let storage: FileStorageService
    let uploadQueue: UploadQueue
    let eventCloudSync: EventCloudSync
    let systemMonitor: SystemStatusMonitor
    let remoteHub: RemoteControlHub
    let lanServer: LANControlServer
    let turntable: TurntableService

    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @State private var guestEvent: EventTemplate?

    var body: some View {
        NavigationStack {
            CaptureView(viewModel: viewModel) { event in
                guestEvent = event
            }
        }
        .fullScreenCover(item: $guestEvent) { event in
            GuestModeView(
                event: event,
                captureResolution: viewModel.captureResolution,
                cameraEngine: viewModel.engine,
                storage: storage
            ) {
                guestEvent = nil
                // 退出嘉宾模式后恢复管理员端相机配置
                Task { await viewModel.configureCamera() }
            }
        }
        .environment(viewModel.engine)
        .environment(uploadQueue)
        .environment(eventCloudSync)
        .environment(systemMonitor)
        .environment(remoteHub)
        .environment(lanServer)
        .environment(turntable)
        .preferredColorScheme(.dark)
        // 拍摄现场减少 Home 指示条干扰
        .persistentSystemOverlays(.hidden)
        .task {
            systemMonitor.start()
            uploadQueue.resumePendingOnLaunch()
            wireLANServer()
            ExternalWallController.shared.configure(
                storage: storage, modelContext: modelContext,
                isCaptureBusy: {
                    viewModel.isBusy || remoteHub.guestCaptureBusy || viewModel.engine.status == .recording
                })
            // 拍摄亭现场：屏幕常亮，防止自动锁屏挂起 App（顺带断掉局域网服务器）
            UIApplication.shared.isIdleTimerDisabled = true
            // 局域网控制默认常开：启动即拉起，无需每次手动打开
            if LANControlServer.autoStartEnabled { lanServer.start() }
            // 兜底：为“文件在、记录丢”的孤儿视频补建数据库记录
            await LibraryReconciler.reconcile(storage: storage, context: modelContext)
            // 启动即自动与云端 COS 双向同步活动配置与素材（新手机打开自动拉取，旧手机自动补传）
            await eventCloudSync.syncAll(context: modelContext, force: true)
        }
        // 回到前台时若服务器被系统挂起断掉，自动恢复；并自动检查云端活动同步
        .onChange(of: scenePhase) { _, phase in
            ExternalWallController.shared.setMainSceneActive(phase == .active)
            if phase == .active {
                if LANControlServer.autoStartEnabled, !lanServer.isRunning {
                    lanServer.start()
                }
                Task { await eventCloudSync.syncAll(context: modelContext) }
            }
        }
        .onChange(of: viewModel.isBusy) { _, _ in
            ExternalWallController.shared.enforceCapturePriority()
        }
        .onChange(of: remoteHub.guestCaptureBusy) { _, _ in
            ExternalWallController.shared.enforceCapturePriority()
        }
    }

    // MARK: - 局域网控制接线

    private func wireLANServer() {
        lanServer.handlers = LANControlServer.Handlers(
            status: {
                let pending = (try? modelContext.fetchCount(FetchDescriptor<RenderedVideo>(
                    predicate: #Predicate {
                        $0.uploadStateRawValue == "queued" || $0.uploadStateRawValue == "uploading"
                    }))) ?? 0
                let failed = (try? modelContext.fetchCount(FetchDescriptor<RenderedVideo>(
                    predicate: #Predicate { $0.uploadStateRawValue == "failed" }))) ?? 0
                let activeName = EventManager.activeEvent(in: modelContext)?.name
                return [
                    "guestActive": remoteHub.guestActive,
                    "guestPhase": remoteHub.guestPhaseText,
                    "activeEvent": activeName ?? "",
                    "storageGB": String(format: "%.1f", Double(systemMonitor.availableBytes) / 1_000_000_000),
                    "battery": systemMonitor.batteryLevel < 0
                        ? "未知" : "\(Int(systemMonitor.batteryLevel * 100))%",
                    "uploadsPending": pending,
                    "uploadsFailed": failed,
                ]
            },
            events: {
                let events = (try? modelContext.fetch(FetchDescriptor<EventTemplate>(
                    sortBy: [SortDescriptor(\EventTemplate.updatedAt, order: .reverse)]))) ?? []
                let activeID = EventManager.activeEventID
                return events.map { event in
                    [
                        "id": event.id.uuidString,
                        "name": event.name,
                        "active": event.id == activeID,
                    ]
                }
            },
            activateEvent: { id in
                var descriptor = FetchDescriptor<EventTemplate>(predicate: #Predicate { $0.id == id })
                descriptor.fetchLimit = 1
                guard (try? modelContext.fetch(descriptor).first) != nil else { return false }
                EventManager.activeEventID = id
                // 云端大屏立即切到该活动的节目单
                uploadQueue.republishWall()
                return true
            },
            openGuest: {
                guard guestEvent == nil else { return true }
                guard let active = EventManager.activeEvent(in: modelContext)
                    ?? (try? modelContext.fetch(FetchDescriptor<EventTemplate>()))?.first else {
                    return false
                }
                EventManager.activeEventID = active.id
                guestEvent = active
                return true
            },
            startCapture: {
                // 嘉宾模式开着由嘉宾流程响应，否则主拍摄页响应
                remoteHub.requestStart()
                return true
            },
            renders: {
                // 大屏跟当前活动：只列当前活动的成品（未选活动时显示全部）
                let predicate: Predicate<RenderedVideo>
                if let activeID = EventManager.activeEventID {
                    predicate = #Predicate { $0.hiddenFromWall == false && $0.eventID == activeID }
                } else {
                    predicate = #Predicate { $0.hiddenFromWall == false }
                }
                var descriptor = FetchDescriptor<RenderedVideo>(
                    predicate: predicate,
                    sortBy: [SortDescriptor(\RenderedVideo.createdAt, order: .reverse)])
                // 大屏页自己只取前 8；放宽到 200 供 /gallery 视频总览列全量
                descriptor.fetchLimit = 200
                let items = (try? modelContext.fetch(descriptor)) ?? []
                let formatter = DateFormatter()
                formatter.dateFormat = "HH:mm"
                return items.map { render in
                    [
                        "id": render.id.uuidString,
                        "time": formatter.string(from: render.createdAt),
                        "uploaded": render.uploadState == .done && render.remoteURLString != nil,
                        "state": render.uploadState.displayName,
                        "failed": render.uploadState == .failed,
                    ]
                }
            },
            videoFileURL: { id in
                guard let render = Self.fetchRender(id: id, in: modelContext) else { return nil }
                let url = storage.renderURL(fileName: render.fileName)
                return storage.fileExists(at: url) ? url : nil
            },
            qrPNG: { id in
                guard let render = Self.fetchRender(id: id, in: modelContext),
                      let urlString = render.remoteURLString,
                      let image = QRCodeGenerator.image(for: urlString, sidePixels: 544) else {
                    return nil
                }
                return image.pngData()
            }
        )
    }

    private static func fetchRender(id: UUID, in context: ModelContext) -> RenderedVideo? {
        var descriptor = FetchDescriptor<RenderedVideo>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }
}
