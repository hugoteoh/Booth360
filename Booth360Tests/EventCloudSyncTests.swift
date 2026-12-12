import XCTest
import SwiftData
@testable import Booth360

/// 内存态 COS 传输桩，用于离线验证多手机活动自动双向同步与素材 SHA-256 去重。
private final class InMemorySyncTransport: EventSyncTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var objects: [String: Data] = [:]
    private(set) var putFileCount = 0
    private(set) var downloadFileCount = 0

    func getData(objectKey: String, config: COSConfig) async throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return objects[objectKey]
    }

    func headExists(objectKey: String, config: COSConfig) async throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return objects[objectKey] != nil
    }

    func putData(_ data: Data, objectKey: String, contentType: String, config: COSConfig) async throws {
        lock.lock()
        defer { lock.unlock() }
        objects[objectKey] = data
    }

    func putFile(at fileURL: URL, objectKey: String, contentType: String, config: COSConfig) async throws {
        let data = try Data(contentsOf: fileURL)
        lock.lock()
        defer { lock.unlock() }
        objects[objectKey] = data
        putFileCount += 1
    }

    func downloadFile(objectKey: String, to destinationURL: URL, config: COSConfig) async throws {
        let data: Data? = {
            lock.lock()
            defer { lock.unlock() }
            downloadFileCount += 1
            return objects[objectKey]
        }()
        guard let data else { throw UploadError.serverRejected(statusCode: 404, body: "NotFound") }
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: destinationURL)
    }
}

@MainActor
final class EventCloudSyncTests: XCTestCase {

    private var savedActiveID: UUID?
    private var tempDirs: [URL] = []

    override func setUpWithError() throws {
        savedActiveID = EventManager.activeEventID
        EventManager.activeEventID = nil
    }

    override func tearDownWithError() throws {
        EventManager.activeEventID = savedActiveID
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
    }

    private func makePhone(transport: InMemorySyncTransport) throws -> (
        storage: FileStorageService,
        container: ModelContainer,
        context: ModelContext,
        sync: EventCloudSync
    ) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("EventSyncTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        tempDirs.append(root)
        let storage = FileStorageService(rootURL: root)
        try storage.ensureDirectoriesExist()

        let schema = Schema([EventTemplate.self, RenderedVideo.self, SourceClip.self])
        let config = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: schema, configurations: [config])
        let context = ModelContext(container)
        let cos = COSConfig(
            region: "ap-shanghai",
            bucket: "booth360-test-1250000000",
            secretId: "AKIDTEST",
            secretKey: "SECRETTEST",
            customDomain: "booth360.yanyanle.com"
        )
        let sync = EventCloudSync(
            storage: storage,
            transport: transport,
            configProvider: { cos },
            minAutoInterval: 0
        )
        return (storage, container, context, sync)
    }

    func testNewPhoneAutomaticallyPullsEventsAssetsAndSettings() async throws {
        let transport = InMemorySyncTransport()
        let phoneA = try makePhone(transport: transport)
        let phoneB = try makePhone(transport: transport)

        // 手机 A 创建活动 + 导入边框 PNG + 导入音乐 + 调美颜/AI/AI 风格
        let managerA = EventManager(storage: phoneA.storage)
        let eventA = managerA.createEvent(named: "2026 年会晚宴", in: phoneA.context)
        let overlayBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x01, 0x02, 0x03])
        _ = try managerA.importAsset(data: overlayBytes, kind: .overlay, into: eventA)

        let musicTmp = FileManager.default.temporaryDirectory.appendingPathComponent("theme-\(UUID().uuidString).m4a")
        let musicBytes = Data("FAKE_M4A_AUDIO_STREAM_DATA".utf8)
        try musicBytes.write(to: musicTmp)
        defer { try? FileManager.default.removeItem(at: musicTmp) }
        _ = try managerA.importAsset(from: musicTmp, kind: .music, into: eventA)

        var fx = eventA.effectSettings
        fx.beautyEnabled = true
        fx.beautyStrength = 0.72
        fx.overlayEnabled = true
        fx.musicEnabled = true
        fx.musicVolume = 0.85
        eventA.effectSettings = fx
        eventA.motionTriggerEnabled = true
        eventA.turntableSpinEnabled = true
        eventA.aiEnabledCOSHost = "booth360-test-1250000000.cos.ap-shanghai.myqcloud.com"
        eventA.aiThemeIDs = ["anime_shonen", "cyber_crystal", "golf_female"]
        try phoneA.context.save()

        // 手机 A 同步上传到云端
        await phoneA.sync.syncAll(context: phoneA.context, force: true)
        XCTAssertEqual(transport.putFileCount, 2, "边框与音乐应各上传一次")

        // 手机 B（全新空手机）启动自动同步
        EventManager.activeEventID = nil
        await phoneB.sync.syncAll(context: phoneB.context, force: true)

        let pulledEvents = try phoneB.context.fetch(FetchDescriptor<EventTemplate>())
        XCTAssertEqual(pulledEvents.count, 1)
        let eventB = try XCTUnwrap(pulledEvents.first)
        XCTAssertEqual(eventB.id, eventA.id, "多手机必须共享相同活动 UUID")
        XCTAssertEqual(eventB.name, "2026 年会晚宴")
        XCTAssertTrue(eventB.effectSettings.beautyEnabled)
        XCTAssertEqual(eventB.effectSettings.beautyStrength, 0.72, accuracy: 0.001)
        XCTAssertTrue(eventB.effectSettings.overlayEnabled)
        XCTAssertTrue(eventB.effectSettings.musicEnabled)
        XCTAssertEqual(eventB.effectSettings.musicVolume, 0.85, accuracy: 0.001)
        XCTAssertTrue(eventB.motionTriggerEnabled)
        XCTAssertTrue(eventB.turntableSpinEnabled)
        XCTAssertEqual(eventB.aiEnabledCOSHost, eventA.aiEnabledCOSHost)
        XCTAssertEqual(eventB.aiThemeIDs, ["anime_shonen", "cyber_crystal", "golf_female"])
        XCTAssertEqual(eventB.musicDisplayName, musicTmp.lastPathComponent)
        XCTAssertEqual(EventManager.activeEventID, eventA.id, "新手机首次同步后应自动选中当前活动")

        // 校验本地落地的边框与音乐二进制完全一致
        let managerB = EventManager(storage: phoneB.storage)
        let pulledOverlay = try Data(contentsOf: managerB.assetURL(event: eventB, fileName: try XCTUnwrap(eventB.overlayFileName)))
        let pulledMusic = try Data(contentsOf: managerB.assetURL(event: eventB, fileName: try XCTUnwrap(eventB.musicFileName)))
        XCTAssertEqual(pulledOverlay, overlayBytes)
        XCTAssertEqual(pulledMusic, musicBytes)

        // 手机 A 只改活动名称（不动边框和音乐），再次同步：素材应 100% SHA-256 命中去重，零重复上传/下载
        let putsBefore = transport.putFileCount
        let downloadsBefore = transport.downloadFileCount
        eventA.name = "2026 品牌盛典"
        eventA.updatedAt = Date().addingTimeInterval(5)
        try phoneA.context.save()

        await phoneA.sync.pushSingleEvent(eventA)
        XCTAssertEqual(transport.putFileCount, putsBefore, "未修改的边框与音乐不应重复上传")

        await phoneB.sync.syncAll(context: phoneB.context, force: true)
        XCTAssertEqual(transport.downloadFileCount, downloadsBefore, "SHA-256 一致的本地素材不应重复下载")
        XCTAssertEqual(eventB.name, "2026 品牌盛典")
    }

    func testCloudDeletionPropagatesOnlyWhenPhoneHasNoLocalRenders() async throws {
        let transport = InMemorySyncTransport()
        let phoneA = try makePhone(transport: transport)
        let phoneB = try makePhone(transport: transport)

        let managerA = EventManager(storage: phoneA.storage)
        let eventA = managerA.createEvent(named: "临时测试活动", in: phoneA.context)
        try phoneA.context.save()

        await phoneA.sync.syncAll(context: phoneA.context, force: true)
        await phoneB.sync.syncAll(context: phoneB.context, force: true)
        XCTAssertEqual(try phoneB.context.fetch(FetchDescriptor<EventTemplate>()).count, 1)

        // 手机 A 删除该活动并写入墓碑
        managerA.delete(eventA, in: phoneA.context)
        await phoneA.sync.markDeleted(eventID: eventA.id)

        // 手机 B 无该活动成品 -> 自动同步清理
        await phoneB.sync.syncAll(context: phoneB.context, force: true)
        XCTAssertEqual(try phoneB.context.fetch(FetchDescriptor<EventTemplate>()).count, 0)
    }
}
