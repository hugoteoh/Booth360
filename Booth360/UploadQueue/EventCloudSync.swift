import Foundation
import SwiftData
import CryptoKit
import Observation

/// 活动云端同步传输层协议（默认使用腾讯云 COS，单元测试注入内存实现）。
protocol EventSyncTransport: Sendable {
    func getData(objectKey: String, config: COSConfig) async throws -> Data?
    func headExists(objectKey: String, config: COSConfig) async throws -> Bool
    func putData(_ data: Data, objectKey: String, contentType: String, config: COSConfig) async throws
    func putFile(at fileURL: URL, objectKey: String, contentType: String, config: COSConfig) async throws
    func downloadFile(objectKey: String, to destinationURL: URL, config: COSConfig) async throws
}

/// 基于现有腾讯云 COS 签名的真实传输实现（私有读/写，存放于 booth360/event-sync/）。
struct COSEventSyncTransport: EventSyncTransport {
    func getData(objectKey: String, config: COSConfig) async throws -> Data? {
        guard let url = COSSigner.signedURL(
            config: config, objectKey: objectKey, method: "get", expiresSeconds: 600
        ) else {
            throw UploadError.network("无法构造同步读取 URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UploadError.network("无有效响应")
        }
        if http.statusCode == 404 { return nil }
        guard (200..<300).contains(http.statusCode) else {
            throw UploadError.serverRejected(
                statusCode: http.statusCode,
                body: String(data: data, encoding: .utf8) ?? ""
            )
        }
        return data
    }

    func headExists(objectKey: String, config: COSConfig) async throws -> Bool {
        guard let url = COSSigner.signedURL(
            config: config, objectKey: objectKey, method: "head", expiresSeconds: 300
        ) else {
            throw UploadError.network("无法构造校验 URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 20
        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UploadError.network("无有效响应")
        }
        if http.statusCode == 404 { return false }
        if (200..<300).contains(http.statusCode) { return true }
        throw UploadError.serverRejected(statusCode: http.statusCode, body: "")
    }

    func putData(_ data: Data, objectKey: String, contentType: String, config: COSConfig) async throws {
        try await TencentCOSBackend.putObject(
            data: data,
            objectKey: objectKey,
            contentType: contentType,
            config: config,
            acl: "private"
        )
    }

    func putFile(at fileURL: URL, objectKey: String, contentType: String, config: COSConfig) async throws {
        guard let url = COSSigner.signedURL(
            config: config,
            objectKey: objectKey,
            method: "put",
            expiresSeconds: 1800,
            extraHeaders: ["x-cos-acl": "private", "cache-control": "no-cache"]
        ) else {
            throw UploadError.network("无法构造素材上传 URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("private", forHTTPHeaderField: "x-cos-acl")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300
        let (body, response) = try await URLSession.shared.upload(for: request, fromFile: fileURL)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw UploadError.serverRejected(
                statusCode: code,
                body: String(data: body, encoding: .utf8) ?? ""
            )
        }
    }

    func downloadFile(objectKey: String, to destinationURL: URL, config: COSConfig) async throws {
        guard let url = COSSigner.signedURL(
            config: config, objectKey: objectKey, method: "get", expiresSeconds: 1800
        ) else {
            throw UploadError.network("无法构造素材下载 URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 300
        let (tempURL, response) = try await URLSession.shared.download(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw UploadError.serverRejected(statusCode: code, body: "")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let staging = destinationURL.appendingPathExtension("part-\(UUID().uuidString.prefix(8))")
        try? fm.removeItem(at: staging)
        try fm.moveItem(at: tempURL, to: staging)
        try? fm.removeItem(at: destinationURL)
        try fm.moveItem(at: staging, to: destinationURL)
    }
}

/// 多手机活动自动云端同步（参数 + 边框/Logo/背景/音乐/片头/片尾 + AI 设置与风格）。
/// - 启动、回前台、进活动页、保存 COS 配置时自动双向同步，无需手动点击；
/// - 编辑活动或导入/移除素材后防抖 1.5 秒自动静默上传；
/// - 所有素材按 SHA-256 内容寻址去重，未改动的文件绝不重复上传或下载。
@MainActor
@Observable
final class EventCloudSync {

    static let indexObjectKey = "booth360/event-sync/index.json"

    struct SyncIndex: Codable, Equatable {
        var schema: Int = 1
        var updatedAt: TimeInterval = 0
        var activeEventId: String?
        var events: [IndexEntry] = []

        struct IndexEntry: Codable, Equatable {
            var id: String
            var name: String
            var updatedAt: TimeInterval
            var deletedAt: TimeInterval?
        }
    }

    struct AssetRef: Codable, Equatable {
        var fileName: String
        var sha256: String
        var size: Int64
        var objectKey: String
    }

    struct EventManifest: Codable, Equatable {
        var schema: Int = 1
        var id: String
        var name: String
        var createdAt: TimeInterval
        var updatedAt: TimeInterval

        var welcomeTitle: String
        var welcomeSubtitle: String
        var autoReturnSeconds: Int

        var aiEnabled: Bool
        var aiThemeIDs: [String]?

        var lensRawValue: String
        var frameRateRawValue: Int
        var countdownSeconds: Int
        var recordingSeconds: Int
        var motionTriggerEnabled: Bool
        var turntableSpinEnabled: Bool

        var effectSettingsBase64: String
        var shotModesBase64: String
        var musicDisplayName: String?

        /// key 为 AssetKind.rawValue（logo / background / overlay / music / overlayVideo / intro / outro）
        var assets: [String: AssetRef]
    }

    private(set) var isSyncing = false
    private(set) var lastSyncDate: Date?
    private(set) var statusMessage: String?
    private(set) var lastError: String?

    private let storage: FileStorageService
    private let transport: EventSyncTransport
    private let configProvider: () -> COSConfig
    private let minAutoInterval: TimeInterval

    private var lastAttemptAt: Date?
    private var debounceTasks: [UUID: Task<Void, Never>] = [:]
    private var activePushTask: Task<Void, Never>?

    init(
        storage: FileStorageService,
        transport: EventSyncTransport = COSEventSyncTransport(),
        configProvider: @escaping () -> COSConfig = { COSConfig.load() },
        minAutoInterval: TimeInterval = 15
    ) {
        self.storage = storage
        self.transport = transport
        self.configProvider = configProvider
        self.minAutoInterval = minAutoInterval
    }

    static func manifestObjectKey(eventID: UUID) -> String {
        "booth360/event-sync/events/\(eventID.uuidString.lowercased())/manifest.json"
    }

    static func assetObjectKey(eventID: UUID, sha256: String, fileName: String) -> String {
        let safeName = sanitizedFileName(fileName)
        let prefix = String(sha256.prefix(12))
        return "booth360/event-sync/events/\(eventID.uuidString.lowercased())/assets/\(prefix)_\(safeName)"
    }

    // MARK: - 自动同步入口

    /// 自动双向同步（App 启动 / 回前台 / 进入活动页 / 保存 COS 配置）。
    func syncAll(context: ModelContext, force: Bool = false) async {
        let config = configProvider()
        guard config.isComplete else { return }
        if isSyncing { return }
        if !force, let last = lastAttemptAt, Date().timeIntervalSince(last) < minAutoInterval {
            return
        }

        isSyncing = true
        lastAttemptAt = Date()
        lastError = nil
        statusMessage = "正在自动同步活动与素材…"
        defer { isSyncing = false }

        do {
            var index = try await loadIndex(config: config) ?? SyncIndex()
            var indexDirty = false

            let localEvents = (try? context.fetch(FetchDescriptor<EventTemplate>())) ?? []
            let hadZeroLocalEvents = localEvents.isEmpty
            var localByID: [UUID: EventTemplate] = Dictionary(uniqueKeysWithValues: localEvents.map { ($0.id, $0) })
            var indexByID: [String: SyncIndex.IndexEntry] = Dictionary(
                uniqueKeysWithValues: index.events.map { ($0.id.lowercased(), $0) }
            )

            var pulledCount = 0
            var pushedCount = 0

            // 1. 拉取云端新增或更新的活动（含全部素材）；若云端已删除且本机无该活动成品则同步清理。
            for entry in index.events {
                guard let uuid = UUID(uuidString: entry.id) else { continue }
                let local = localByID[uuid]

                if let deletedAt = entry.deletedAt {
                    if let local, deletedAt >= local.updatedAt.timeIntervalSince1970 - 0.001,
                       !hasLocalRenders(eventID: uuid, in: context) {
                        EventManager(storage: storage).delete(local, in: context)
                        localByID.removeValue(forKey: uuid)
                    }
                    continue
                }

                let needsPull: Bool
                if let local {
                    needsPull = entry.updatedAt > local.updatedAt.timeIntervalSince1970 + 1.0
                } else {
                    needsPull = true
                }

                if needsPull {
                    if let manifest = try await loadManifest(eventID: uuid, config: config) {
                        try await applyManifest(manifest, existing: local, config: config, in: context)
                        if let refreshed = fetchEvent(id: uuid, in: context) {
                            localByID[uuid] = refreshed
                        }
                        pulledCount += 1
                    }
                }
            }

            // 2. 推送本机新增或更新的活动到云端（旧手机升级后自动补传所有老活动）。
            for (uuid, event) in localByID {
                let key = uuid.uuidString.lowercased()
                let remoteEntry = indexByID[key]
                let localUpdated = event.updatedAt.timeIntervalSince1970

                let needsPush: Bool
                if let remoteEntry {
                    if let deletedAt = remoteEntry.deletedAt, deletedAt >= localUpdated {
                        needsPush = false
                    } else {
                        needsPush = localUpdated > remoteEntry.updatedAt + 1.0
                    }
                } else {
                    needsPush = true
                }

                if needsPush {
                    let manifest = try await uploadEvent(event, config: config)
                    indexByID[key] = SyncIndex.IndexEntry(
                        id: key,
                        name: manifest.name,
                        updatedAt: manifest.updatedAt,
                        deletedAt: nil
                    )
                    indexDirty = true
                    pushedCount += 1
                }
            }

            // 3. 新手机首次同步下来活动后，自动激活云端当前活动（或最新活动）。
            if hadZeroLocalEvents, !localByID.isEmpty, EventManager.activeEventID == nil {
                if let activeStr = index.activeEventId,
                   let activeUUID = UUID(uuidString: activeStr),
                   localByID[activeUUID] != nil {
                    EventManager.activeEventID = activeUUID
                } else if let newest = localByID.values.max(by: { $0.updatedAt < $1.updatedAt }) {
                    EventManager.activeEventID = newest.id
                }
            } else if index.activeEventId == nil, let active = EventManager.activeEventID {
                index.activeEventId = active.uuidString.lowercased()
                indexDirty = true
            }

            if indexDirty {
                index.events = Array(indexByID.values).sorted { $0.updatedAt > $1.updatedAt }
                index.updatedAt = Date().timeIntervalSince1970
                try await saveIndex(index, config: config)
            }

            lastSyncDate = Date()
            if pulledCount > 0 || pushedCount > 0 {
                var parts: [String] = []
                if pulledCount > 0 { parts.append("同步下来 \(pulledCount) 个活动") }
                if pushedCount > 0 { parts.append("上传 \(pushedCount) 个活动") }
                statusMessage = "云端已自动同步（\(parts.joined(separator: "，"))）"
            } else {
                statusMessage = "云端活动已是最新"
            }
            AppLogger.storage.info("活动自动同步完成: pull=\(pulledCount) push=\(pushedCount)")
        } catch {
            lastError = error.localizedDescription
            statusMessage = nil
            AppLogger.storage.error("活动自动同步失败: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 活动改动后防抖 1.5 秒自动静默上传（改名、改边框/音乐/效果/AI 风格都自动触发）。
    func schedulePush(event: EventTemplate, context: ModelContext, immediate: Bool = false) {
        let config = configProvider()
        guard config.isComplete else { return }
        let eventID = event.id
        event.updatedAt = Date()
        try? context.save()

        debounceTasks[eventID]?.cancel()
        debounceTasks[eventID] = Task { @MainActor [weak self] in
            guard let self else { return }
            if !immediate {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            if Task.isCancelled { return }
            guard let latest = self.fetchEvent(id: eventID, in: context) else { return }
            await self.pushSingleEvent(latest)
            self.debounceTasks.removeValue(forKey: eventID)
        }
    }

    /// 立即推送单个活动并更新云端索引（供单测与防抖任务调用）。
    func pushSingleEvent(_ event: EventTemplate) async {
        let config = configProvider()
        guard config.isComplete else { return }
        do {
            let manifest = try await uploadEvent(event, config: config)
            var index = try await loadIndex(config: config) ?? SyncIndex()
            let key = event.id.uuidString.lowercased()
            index.events.removeAll { $0.id.lowercased() == key }
            index.events.insert(
                SyncIndex.IndexEntry(
                    id: key,
                    name: manifest.name,
                    updatedAt: manifest.updatedAt,
                    deletedAt: nil
                ),
                at: 0
            )
            if EventManager.activeEventID == event.id {
                index.activeEventId = key
            }
            index.updatedAt = Date().timeIntervalSince1970
            try await saveIndex(index, config: config)
            lastSyncDate = Date()
            lastError = nil
            statusMessage = "已自动同步「\(manifest.name)」到云端"
        } catch {
            lastError = error.localizedDescription
            AppLogger.storage.error("单活动自动同步失败: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// 切换当前活动时同步云端当前活动指针。
    func syncActiveEvent(_ eventID: UUID?) {
        let config = configProvider()
        guard config.isComplete else { return }
        activePushTask?.cancel()
        activePushTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var index = try await self.loadIndex(config: config) ?? SyncIndex()
                let nextValue = eventID?.uuidString.lowercased()
                if index.activeEventId == nextValue { return }
                index.activeEventId = nextValue
                index.updatedAt = Date().timeIntervalSince1970
                try await self.saveIndex(index, config: config)
            } catch {
                AppLogger.storage.error("同步当前活动指针失败: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// 删除活动时写入云端删除标记，防止旧活动在其他手机被重新拉回。
    func markDeleted(eventID: UUID) async {
        debounceTasks[eventID]?.cancel()
        debounceTasks.removeValue(forKey: eventID)
        let config = configProvider()
        guard config.isComplete else { return }
        do {
            var index = try await loadIndex(config: config) ?? SyncIndex()
            let key = eventID.uuidString.lowercased()
            let now = Date().timeIntervalSince1970
            if let idx = index.events.firstIndex(where: { $0.id.lowercased() == key }) {
                index.events[idx].deletedAt = now
                index.events[idx].updatedAt = now
            } else {
                index.events.append(SyncIndex.IndexEntry(id: key, name: "", updatedAt: now, deletedAt: now))
            }
            if index.activeEventId?.lowercased() == key {
                index.activeEventId = EventManager.activeEventID?.uuidString.lowercased()
            }
            index.updatedAt = now
            try await saveIndex(index, config: config)
            lastSyncDate = Date()
        } catch {
            AppLogger.storage.error("同步活动删除标记失败: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - 内部读写与素材去重

    private func loadIndex(config: COSConfig) async throws -> SyncIndex? {
        guard let data = try await transport.getData(objectKey: Self.indexObjectKey, config: config) else {
            return nil
        }
        return try JSONDecoder().decode(SyncIndex.self, from: data)
    }

    private func saveIndex(_ index: SyncIndex, config: COSConfig) async throws {
        let data = try JSONEncoder().encode(index)
        try await transport.putData(
            data,
            objectKey: Self.indexObjectKey,
            contentType: "application/json",
            config: config
        )
    }

    private func loadManifest(eventID: UUID, config: COSConfig) async throws -> EventManifest? {
        guard let data = try await transport.getData(
            objectKey: Self.manifestObjectKey(eventID: eventID),
            config: config
        ) else {
            return nil
        }
        return try JSONDecoder().decode(EventManifest.self, from: data)
    }

    private func uploadEvent(_ event: EventTemplate, config: COSConfig) async throws -> EventManifest {
        let manager = EventManager(storage: storage)
        let slots: [(EventManager.AssetKind, String?)] = [
            (.logo, event.logoFileName),
            (.background, event.backgroundFileName),
            (.overlay, event.overlayFileName),
            (.music, event.musicFileName),
            (.overlayVideo, event.overlayVideoFileName),
            (.intro, event.introFileName),
            (.outro, event.outroFileName),
        ]

        var assetRefs: [String: AssetRef] = [:]
        for (kind, fileName) in slots {
            guard let fileName, !fileName.isEmpty else { continue }
            let fileURL = manager.assetURL(event: event, fileName: fileName)
            guard FileManager.default.fileExists(atPath: fileURL.path) else { continue }
            let (sha256, size) = try Self.hashAndSize(of: fileURL)
            let objKey = Self.assetObjectKey(eventID: event.id, sha256: sha256, fileName: fileName)
            let alreadyOnCloud = (try? await transport.headExists(objectKey: objKey, config: config)) ?? false
            if !alreadyOnCloud {
                try await transport.putFile(
                    at: fileURL,
                    objectKey: objKey,
                    contentType: Self.mimeType(for: fileName),
                    config: config
                )
            }
            assetRefs[kind.rawValue] = AssetRef(
                fileName: fileName,
                sha256: sha256,
                size: size,
                objectKey: objKey
            )
        }

        let manifest = EventManifest(
            schema: 1,
            id: event.id.uuidString.lowercased(),
            name: event.name,
            createdAt: event.createdAt.timeIntervalSince1970,
            updatedAt: event.updatedAt.timeIntervalSince1970,
            welcomeTitle: event.welcomeTitle,
            welcomeSubtitle: event.welcomeSubtitle,
            autoReturnSeconds: event.autoReturnSeconds,
            aiEnabled: event.aiEnabledCOSHost == config.host,
            aiThemeIDs: event.aiThemeIDs,
            lensRawValue: event.lensRawValue,
            frameRateRawValue: event.frameRateRawValue,
            countdownSeconds: event.countdownSeconds,
            recordingSeconds: event.recordingSeconds,
            motionTriggerEnabled: event.motionTriggerEnabled,
            turntableSpinEnabled: event.turntableSpinEnabled,
            effectSettingsBase64: event.effectSettingsData.base64EncodedString(),
            shotModesBase64: event.shotModesData.base64EncodedString(),
            musicDisplayName: event.musicDisplayName,
            assets: assetRefs
        )

        let data = try JSONEncoder().encode(manifest)
        try await transport.putData(
            data,
            objectKey: Self.manifestObjectKey(eventID: event.id),
            contentType: "application/json",
            config: config
        )
        return manifest
    }

    private func applyManifest(
        _ manifest: EventManifest,
        existing: EventTemplate?,
        config: COSConfig,
        in context: ModelContext
    ) async throws {
        guard let uuid = UUID(uuidString: manifest.id) else { return }
        let manager = EventManager(storage: storage)

        let event: EventTemplate
        if let existing {
            event = existing
        } else {
            event = EventTemplate(
                id: uuid,
                name: manifest.name,
                createdAt: Date(timeIntervalSince1970: manifest.createdAt)
            )
            context.insert(event)
        }

        // 先下载新增或变更的素材到本地活动目录（SHA-256 相同则跳过，零重复下载）
        let allKinds: [EventManager.AssetKind] = [
            .logo, .background, .overlay, .music, .overlayVideo, .intro, .outro
        ]
        var downloadedNames: [EventManager.AssetKind: String] = [:]

        for kind in allKinds {
            if let ref = manifest.assets[kind.rawValue] {
                let safeName = Self.sanitizedFileName(ref.fileName)
                let destURL = manager.assetURL(event: event, fileName: safeName)
                let matchesLocal: Bool
                if FileManager.default.fileExists(atPath: destURL.path),
                   let (localHash, _) = try? Self.hashAndSize(of: destURL),
                   localHash == ref.sha256 {
                    matchesLocal = true
                } else {
                    matchesLocal = false
                }
                if !matchesLocal {
                    try await transport.downloadFile(objectKey: ref.objectKey, to: destURL, config: config)
                }
                downloadedNames[kind] = safeName
            } else {
                // 云端移除了该素材：同步清理本地旧文件
                if let oldName = Self.fileName(for: kind, on: event) {
                    try? FileManager.default.removeItem(at: manager.assetURL(event: event, fileName: oldName))
                }
            }
        }

        // 写回所有配置字段（最后写 updatedAt，防止属性 setter 覆盖时间戳导致循环推送）
        event.name = manifest.name
        event.welcomeTitle = manifest.welcomeTitle
        event.welcomeSubtitle = manifest.welcomeSubtitle
        event.autoReturnSeconds = manifest.autoReturnSeconds
        event.aiEnabledCOSHost = manifest.aiEnabled ? config.host : nil
        if let themeIDs = manifest.aiThemeIDs {
            event.aiThemeIDsData = try? JSONEncoder().encode(themeIDs)
        } else {
            event.aiThemeIDsData = nil
        }

        event.lensRawValue = manifest.lensRawValue
        event.frameRateRawValue = manifest.frameRateRawValue
        event.countdownSeconds = manifest.countdownSeconds
        event.recordingSeconds = manifest.recordingSeconds
        event.motionTriggerEnabled = manifest.motionTriggerEnabled
        event.turntableSpinEnabled = manifest.turntableSpinEnabled

        if let effectData = Data(base64Encoded: manifest.effectSettingsBase64), !effectData.isEmpty {
            event.effectSettingsData = effectData
        }
        if let shotData = Data(base64Encoded: manifest.shotModesBase64) {
            event.shotModesData = shotData
        }

        event.logoFileName = downloadedNames[.logo]
        event.backgroundFileName = downloadedNames[.background]
        event.overlayFileName = downloadedNames[.overlay]
        event.musicFileName = downloadedNames[.music]
        event.musicDisplayName = downloadedNames[.music] != nil ? manifest.musicDisplayName : nil
        event.overlayVideoFileName = downloadedNames[.overlayVideo]
        event.introFileName = downloadedNames[.intro]
        event.outroFileName = downloadedNames[.outro]
        event.updatedAt = Date(timeIntervalSince1970: manifest.updatedAt)

        try? context.save()
    }

    private func fetchEvent(id: UUID, in context: ModelContext) -> EventTemplate? {
        var descriptor = FetchDescriptor<EventTemplate>(predicate: #Predicate { $0.id == id })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    private func hasLocalRenders(eventID: UUID, in context: ModelContext) -> Bool {
        let descriptor = FetchDescriptor<RenderedVideo>(predicate: #Predicate { $0.eventID == eventID })
        return ((try? context.fetchCount(descriptor)) ?? 0) > 0
    }

    private static func fileName(for kind: EventManager.AssetKind, on event: EventTemplate) -> String? {
        switch kind {
        case .logo: return event.logoFileName
        case .background: return event.backgroundFileName
        case .overlay: return event.overlayFileName
        case .music: return event.musicFileName
        case .overlayVideo: return event.overlayVideoFileName
        case .intro: return event.introFileName
        case .outro: return event.outroFileName
        }
    }

    static func hashAndSize(of url: URL) throws -> (String, Int64) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var total: Int64 = 0
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            total += Int64(chunk.count)
            hasher.update(data: chunk)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, total)
    }

    static func sanitizedFileName(_ raw: String) -> String {
        let base = URL(fileURLWithPath: raw).lastPathComponent
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-")
        let cleaned = base.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        let result = String(cleaned)
        return result.isEmpty ? "asset.bin" : result
    }

    static func mimeType(for fileName: String) -> String {
        switch URL(fileURLWithPath: fileName).pathExtension.lowercased() {
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "m4a": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        default: return "application/octet-stream"
        }
    }
}
