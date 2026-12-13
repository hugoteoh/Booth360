import SwiftUI
import UIKit

/// 内存缓存的风格缩略图加载器：
/// 避免 SwiftUI List 在切换开关或拖动排序时取消 AsyncImage 请求导致永久显示占位图标。
private enum ThemePosterCache {
    static let images: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 64
        return cache
    }()

    static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 15
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config)
    }()

    static func image(for urlString: String) -> UIImage? {
        images.object(forKey: urlString as NSString)
    }

    static func load(urlString: String) async -> UIImage? {
        if let cached = image(for: urlString) {
            return cached
        }
        guard let url = URL(string: urlString) else { return nil }
        for attempt in 0..<2 {
            if Task.isCancelled { return nil }
            do {
                let (data, response) = try await session.data(from: url)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      let raw = UIImage(data: data) else {
                    continue
                }
                let thumb = raw.preparingThumbnail(of: CGSize(width: 120, height: 214)) ?? raw
                images.setObject(thumb, forKey: urlString as NSString)
                return thumb
            } catch {
                if Task.isCancelled { return nil }
                if attempt == 0 {
                    try? await Task.sleep(nanoseconds: 350_000_000)
                }
            }
        }
        return nil
    }
}

private struct ThemePosterThumbnail: View {
    let urlString: String?
    @State private var image: UIImage?
    @State private var isLoading = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.2))
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if isLoading {
                ProgressView()
                    .scaleEffect(0.7)
            } else {
                Image(systemName: "sparkles")
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 36, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: urlString) {
            guard let urlString, !urlString.isEmpty else {
                image = nil
                isLoading = false
                return
            }
            if let cached = ThemePosterCache.image(for: urlString) {
                image = cached
                isLoading = false
                return
            }
            isLoading = true
            let loaded = await ThemePosterCache.load(urlString: urlString)
            if !Task.isCancelled {
                image = loaded
                isLoading = false
            }
        }
    }
}

/// 单场活动独立的 AI 风格挑选与排序页：
/// 从云端拉取最新风格列表与封面，支持勾选、拖拽/箭头调整顺序，同步写入 COS 活动配置，
/// 嘉宾微信扫码后将严格按此顺序展示（排在第 1 位的风格默认高亮选中）。
@MainActor
struct AIThemePickerView: View {
    @Bindable var event: EventTemplate

    @Environment(\.modelContext) private var modelContext
    @Environment(UploadQueue.self) private var uploadQueue
    @Environment(EventCloudSync.self) private var eventCloudSync
    @Environment(\.dismiss) private var dismiss

    @State private var catalog: [AICloudMetadata.AIThemeOption] = AICloudMetadata.fallbackThemes
    @State private var defaultIDs: [String] = AICloudMetadata.fallbackThemes.map(\.id)
    @State private var useGlobalDefault: Bool = true
    @State private var selectedIDs: [String] = []
    @State private var editMode: EditMode = .inactive
    @State private var isLoadingCatalog = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var catalogByID: [String: AICloudMetadata.AIThemeOption] {
        Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
    }

    private var orderedSelectedIDs: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for id in selectedIDs where catalogByID[id] != nil && seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    private var selectedThemes: [AICloudMetadata.AIThemeOption] {
        orderedSelectedIDs.compactMap { catalogByID[$0] }
    }

    private var unselectedThemes: [AICloudMetadata.AIThemeOption] {
        let selectedSet = Set(orderedSelectedIDs)
        return catalog.filter { !selectedSet.contains($0.id) }
    }

    private var defaultThemes: [AICloudMetadata.AIThemeOption] {
        var seen = Set<String>()
        var result: [AICloudMetadata.AIThemeOption] = []
        for id in defaultIDs where seen.insert(id).inserted {
            if let option = catalogByID[id] {
                result.append(option)
            }
        }
        return result
    }

    var body: some View {
        List {
            Section {
                Toggle("跟随全局默认风格", isOn: $useGlobalDefault)
                    .onChange(of: useGlobalDefault) { _, followDefault in
                        if followDefault {
                            editMode = .inactive
                        } else if orderedSelectedIDs.isEmpty {
                            selectedIDs = normalizedIDs(defaultIDs)
                        }
                    }
            } footer: {
                Text(useGlobalDefault
                     ? "当前沿用管理后台默认开启的 \(defaultThemes.count) 个风格与顺序。关闭开关后可为本场活动单独挑选并排序风格。"
                     : "已为本场活动单独排序 \(selectedThemes.count) 个风格。嘉宾扫码后将严格按下方顺序从左到右展示（第 1 个默认选中）。")
            }

            if !useGlobalDefault {
                Section {
                    HStack(spacing: 10) {
                        Button(editMode == .active ? "完成拖动" : "拖动排序") {
                            withAnimation {
                                editMode = (editMode == .active) ? .inactive : .active
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(editMode == .active ? .green : .accentColor)
                        .disabled(selectedThemes.count < 2)

                        Button("全选") {
                            withAnimation {
                                let existing = orderedSelectedIDs
                                let existingSet = Set(existing)
                                let rest = catalog.map(\.id).filter { !existingSet.contains($0) }
                                selectedIDs = existing + rest
                            }
                        }
                        .buttonStyle(.bordered)

                        Button("清空") {
                            withAnimation {
                                editMode = .inactive
                                selectedIDs.removeAll()
                            }
                        }
                        .buttonStyle(.bordered)

                        Spacer()

                        Button {
                            Task { await reloadCatalog() }
                        } label: {
                            if isLoadingCatalog {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(isLoadingCatalog)
                        .accessibilityLabel("刷新云端风格列表")
                    }
                }

                Section {
                    if selectedThemes.isEmpty {
                        Text("尚未选择风格，请从下方列表点按添加。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(selectedThemes.enumerated()), id: \.element.id) { index, theme in
                            selectedThemeRow(theme: theme, index: index, total: selectedThemes.count)
                        }
                        .onMove(perform: moveSelectedThemes)
                    }
                } header: {
                    Text("已选风格 · 嘉宾扫码顺序（\(selectedThemes.count) 个）")
                } footer: {
                    if selectedThemes.count >= 2 {
                        Text("可点右侧 ↑ / ↓ 快速微调，或点「拖动排序」/ 长按任意行自由拖拽换位。")
                    }
                }

                if !unselectedThemes.isEmpty {
                    Section("未选风格 · 点按加入本活动（\(unselectedThemes.count) 个）") {
                        ForEach(unselectedThemes) { theme in
                            Button {
                                withAnimation {
                                    addTheme(theme.id)
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    themeThumb(urlString: theme.previewImage)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(theme.title)
                                            .font(.body.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text(theme.description)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    Spacer()
                                    Image(systemName: "plus.circle.fill")
                                        .font(.title3)
                                        .foregroundStyle(Color.accentColor)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else {
                Section("当前全局默认展示顺序（\(defaultThemes.count) 个）") {
                    ForEach(Array(defaultThemes.enumerated()), id: \.element.id) { index, theme in
                        HStack(spacing: 12) {
                            rankBadge(index: index, highlighted: index == 0)
                            themeThumb(urlString: theme.previewImage)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(theme.title)
                                    .font(.body.weight(.medium))
                                    .foregroundStyle(.primary)
                                Text(theme.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .environment(\.editMode, $editMode)
        .navigationTitle("可选 AI 风格")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task { await saveAndSync() }
                } label: {
                    if isSaving {
                        ProgressView()
                    } else {
                        Text("保存")
                            .fontWeight(.semibold)
                    }
                }
                .disabled(isSaving || (!useGlobalDefault && orderedSelectedIDs.isEmpty))
            }
        }
        .task {
            if let custom = event.aiThemeIDs {
                useGlobalDefault = false
                selectedIDs = deduplicated(custom)
            } else {
                useGlobalDefault = true
            }
            await reloadCatalog()
        }
        .alert("同步失败", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    @ViewBuilder
    private func selectedThemeRow(theme: AICloudMetadata.AIThemeOption, index: Int, total: Int) -> some View {
        HStack(spacing: 10) {
            rankBadge(index: index, highlighted: index == 0)
            themeThumb(urlString: theme.previewImage)
            VStack(alignment: .leading, spacing: 3) {
                Text(theme.title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Text(theme.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 4)
            if editMode != .active {
                HStack(spacing: 6) {
                    Button {
                        withAnimation { moveTheme(id: theme.id, offset: -1) }
                    } label: {
                        Image(systemName: "arrow.up.circle")
                            .font(.title3)
                    }
                    .buttonStyle(.borderless)
                    .disabled(index == 0)
                    .accessibilityLabel("上移\(theme.title)")

                    Button {
                        withAnimation { moveTheme(id: theme.id, offset: 1) }
                    } label: {
                        Image(systemName: "arrow.down.circle")
                            .font(.title3)
                    }
                    .buttonStyle(.borderless)
                    .disabled(index >= total - 1)
                    .accessibilityLabel("下移\(theme.title)")

                    Button {
                        withAnimation { removeTheme(theme.id) }
                    } label: {
                        Image(systemName: "minus.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.red)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("移除\(theme.title)")
                }
            }
        }
        .padding(.vertical, 2)
        .deleteDisabled(true)
    }

    private func rankBadge(index: Int, highlighted: Bool) -> some View {
        Text("\(index + 1)")
            .font(.caption.weight(.bold).monospacedDigit())
            .foregroundStyle(highlighted ? .white : .secondary)
            .frame(width: 22, height: 22)
            .background(
                Circle().fill(highlighted ? Color.accentColor : Color.secondary.opacity(0.18))
            )
    }

    @ViewBuilder
    private func themeThumb(urlString: String?) -> some View {
        ThemePosterThumbnail(urlString: urlString)
    }

    private func deduplicated(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    private func normalizedIDs(_ ids: [String]) -> [String] {
        let valid = Set(catalog.map(\.id))
        return deduplicated(ids).filter { valid.contains($0) }
    }

    private func addTheme(_ id: String) {
        var current = orderedSelectedIDs
        guard !current.contains(id) else { return }
        current.append(id)
        selectedIDs = current
    }

    private func removeTheme(_ id: String) {
        var current = orderedSelectedIDs
        current.removeAll { $0 == id }
        selectedIDs = current
        if selectedIDs.count < 2 {
            editMode = .inactive
        }
    }

    private func moveTheme(id: String, offset: Int) {
        var current = orderedSelectedIDs
        guard let index = current.firstIndex(of: id) else { return }
        let target = index + offset
        guard current.indices.contains(target) else { return }
        current.swapAt(index, target)
        selectedIDs = current
    }

    private func moveSelectedThemes(from source: IndexSet, to destination: Int) {
        var current = orderedSelectedIDs
        current.move(fromOffsets: source, toOffset: destination)
        selectedIDs = current
    }

    private func reloadCatalog() async {
        isLoadingCatalog = true
        defer { isLoadingCatalog = false }
        let fetched = await AICloudMetadata.fetchThemeCatalog()
        catalog = fetched.themes
        defaultIDs = fetched.defaultThemeIDs
        if !useGlobalDefault {
            if selectedIDs.isEmpty && event.aiThemeIDs == nil {
                selectedIDs = normalizedIDs(fetched.defaultThemeIDs)
            } else {
                selectedIDs = normalizedIDs(selectedIDs)
            }
        }
    }

    private func saveAndSync() async {
        isSaving = true
        defer { isSaving = false }
        editMode = .inactive
        let payload: [String]? = useGlobalDefault ? nil : orderedSelectedIDs
        do {
            try await uploadQueue.setAIThemeIDs(payload, for: event)
            eventCloudSync.schedulePush(event: event, context: modelContext, immediate: true)
            dismiss()
        } catch {
            errorMessage = "未能将本活动 AI 风格同步到云端，请检查网络与 COS 设置后重试。"
        }
    }
}
