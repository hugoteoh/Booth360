import Foundation

/// COS records read by the AI service. The normal QR manifest remains independent.
enum AICloudMetadata {
    struct EventGate: Encodable {
        let schema = 1
        let enabled: Bool
        let themeIds: [String]?

        init(enabled: Bool, themeIds: [String]? = nil) {
            self.enabled = enabled
            self.themeIds = themeIds
        }
    }

    struct AIThemeOption: Codable, Identifiable, Equatable {
        let id: String
        let title: String
        let description: String
        let previewImage: String?
    }

    struct AIThemeCatalogResponse: Decodable {
        let enabled: Bool?
        let defaultThemeIds: [String]?
        let themes: [AIThemeOption]
    }

    static let themesCatalogURL = URL(string: "https://booth360.yanyanle.com/booth360/ai-api/themes")!

    /// 内置兜底清单（与云端最新排序一致，离线或接口暂不可达时仍可勾选）。
    static let fallbackThemes: [AIThemeOption] = [
        AIThemeOption(id: "anime_shonen", title: "日漫少年热血", description: "清晰线稿与赛璐璐光影的日漫角色", previewImage: nil),
        AIThemeOption(id: "toon3d_town", title: "3D 动画小镇", description: "皮克斯/迪士尼风格 3D 动画小镇", previewImage: nil),
        AIThemeOption(id: "toon3d_cute", title: "3D 萌系动画", description: "可爱 Q 弹 3D 萌系动画变身", previewImage: nil),
        AIThemeOption(id: "cyber_crystal", title: "未来透明机能", description: "透明 PVC 与液态银机能战衣，冰蓝舞台", previewImage: nil),
        AIThemeOption(id: "white_angel", title: "纯白羽翼天使", description: "纯白礼服与立体羽毛双翼，曙光云殿", previewImage: nil),
        AIThemeOption(id: "pearl_siren", title: "珠光深海人鱼", description: "珠光银蓝人鱼礼服，阳光水波浅海", previewImage: nil),
        AIThemeOption(id: "firework_gala", title: "红裙烟花盛典", description: "正红亮片晚礼服配跨年烟花夜空举杯", previewImage: nil),
        AIThemeOption(id: "general", title: "古代将军", description: "金甲红披风、古战场与长兵器变身", previewImage: nil),
        AIThemeOption(id: "hanfu", title: "新中式华服", description: "织锦华服、水墨山水与半遮面团扇", previewImage: nil),
        AIThemeOption(id: "astronaut", title: "失重太空人", description: "换上宇航服，环绕进入地球轨道并失重漂浮", previewImage: nil),
        AIThemeOption(id: "awards", title: "颁奖礼", description: "高级定制礼服、黑金舞台与聚光灯", previewImage: nil),
        AIThemeOption(id: "f1", title: "F1 赛车手", description: "红黑赛车服、维修区 F1 赛车与托盔定格", previewImage: nil),
        AIThemeOption(id: "shanghai", title: "上海滩", description: "酒红旗袍、雨夜外滩与折扇", previewImage: nil),
        AIThemeOption(id: "elf", title: "森林精灵", description: "精灵礼服、发光森林与掌心金光", previewImage: nil),
        AIThemeOption(id: "superhero", title: "超级英雄", description: "变身披风英雄，在雨后城市楼顶亮相", previewImage: nil),
        AIThemeOption(id: "surf_female", title: "管浪冲浪（女）", description: "水花蜕变深蓝冲浪服，踏白板驶入碧蓝管浪", previewImage: nil),
        AIThemeOption(id: "golf_tee_off", title: "高尔夫开球", description: "金色果岭潇洒挥杆开球正面收尾", previewImage: nil),
        AIThemeOption(id: "golf_female", title: "高尔夫开球（女）", description: "薄荷绿百褶高尔夫装，金色果岭挥杆正面定格", previewImage: nil),
        AIThemeOption(id: "yunhai_navigator", title: "云海领航员", description: "2D 日系动漫航海领航员", previewImage: nil),
        AIThemeOption(id: "coral_treasure", title: "珊瑚岛寻宝手", description: "皮克斯 3D 寻宝冒险家", previewImage: nil),
        AIThemeOption(id: "coldmist_captain", title: "冷雾海盗船长", description: "加勒比冷雾海盗船长", previewImage: nil),
        AIThemeOption(id: "sunset_helm_captain", title: "落日掌舵男船长", description: "暖金落日掌舵男船长", previewImage: nil),
        AIThemeOption(id: "storm_captain", title: "风暴女船长", description: "暴风海面海盗女船长", previewImage: nil),
        AIThemeOption(id: "treasure_captain", title: "寻宝女船长", description: "红黑海盗女船长与甲板宝箱", previewImage: nil),
    ]

    static func fetchThemeCatalog() async -> (themes: [AIThemeOption], defaultThemeIDs: [String]) {
        var request = URLRequest(url: themesCatalogURL)
        request.timeoutInterval = 10
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                return (fallbackThemes, fallbackThemes.map(\.id))
            }
            let decoded = try JSONDecoder().decode(AIThemeCatalogResponse.self, from: data)
            let themes = decoded.themes.isEmpty ? fallbackThemes : decoded.themes
            let defaults = decoded.defaultThemeIds ?? themes.map(\.id)
            return (themes, defaults)
        } catch {
            return (fallbackThemes, fallbackThemes.map(\.id))
        }
    }

    struct Source: Encodable {
        let schema = 1
        let eventId: String
        let objectKey: String

        init(eventID: UUID, videoID: UUID, fileName: String) {
            eventId = eventID.uuidString.lowercased()
            objectKey = AICloudMetadata.originalObjectKey(videoID, fileName: fileName)
        }
    }

    static func eventKey(_ eventID: UUID) -> String {
        "booth360/ai/events/\(eventID.uuidString.lowercased()).json"
    }

    static func sourceKey(_ videoID: UUID) -> String {
        "booth360/ai/sources/\(videoID.uuidString.lowercased()).json"
    }

    static func originalObjectKey(_ videoID: UUID, fileName: String) -> String {
        "booth360/\(videoID.uuidString.lowercased())/\(fileName)"
    }

    /// Backfill only originals that were uploaded to this COS configuration.
    static func isUploadedToCOS(_ urlString: String?, videoID: UUID, fileName: String, config: COSConfig) -> Bool {
        guard let urlString, let url = URL(string: urlString), url.scheme == "https",
              let host = url.host?.lowercased() else { return false }
        let path = "/\(originalObjectKey(videoID, fileName: fileName))"
        let landing = "/\(originalObjectKey(videoID, fileName: "index.html"))"
        return (host == config.host.lowercased() && url.path == path)
            || (host == config.publicHost.lowercased() && url.path == landing)
    }

    static func putEvent(_ eventID: UUID, enabled: Bool, themeIDs: [String]? = nil, config: COSConfig) async throws {
        try await put(EventGate(enabled: enabled, themeIds: themeIDs), key: eventKey(eventID), config: config)
    }

    static func putSource(_ source: Source, videoID: UUID, config: COSConfig) async throws {
        try await put(source, key: sourceKey(videoID), config: config)
    }

    private static func put(_ value: some Encodable, key: String, config: COSConfig) async throws {
        let data = try JSONEncoder().encode(value)
        try await TencentCOSBackend.putObject(data: data, objectKey: key,
                                             contentType: "application/json", config: config, acl: "private")
    }
}
