import SwiftUI

/// 单场活动独立的 AI 风格挑选页：从云端拉取最新风格列表与封面，勾选后同步写入 COS 活动配置。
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
    @State private var selectedIDs: Set<String> = []
    @State private var isLoadingCatalog = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    private var orderedSelectedIDs: [String] {
        catalog.map(\.id).filter { selectedIDs.contains($0) }
    }

    var body: some View {
        List {
            Section {
                Toggle("跟随全局默认风格", isOn: $useGlobalDefault)
                    .onChange(of: useGlobalDefault) { _, followDefault in
                        if !followDefault && selectedIDs.isEmpty {
                            selectedIDs = Set(defaultIDs)
                        }
                    }
            } footer: {
                Text(useGlobalDefault
                     ? "当前沿用管理后台默认开启的 \(defaultIDs.count) 个风格。关闭开关后可为本场活动单独挑选展示的风格。"
                     : "已为本场活动单独选择 \(orderedSelectedIDs.count) 个风格，仅影响本场活动嘉宾扫码页。")
            }

            if !useGlobalDefault {
                Section {
                    HStack(spacing: 16) {
                        Button("全选") {
                            selectedIDs = Set(catalog.map(\.id))
                        }
                        .buttonStyle(.bordered)

                        Button("清空") {
                            selectedIDs.removeAll()
                        }
                        .buttonStyle(.bordered)

                        Spacer()

                        Button {
                            Task { await reloadCatalog() }
                        } label: {
                            if isLoadingCatalog {
                                ProgressView()
                            } else {
                                Label("刷新", systemImage: "arrow.clockwise")
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(isLoadingCatalog)
                    }
                }
            }

            Section(useGlobalDefault ? "当前全局默认包含的风格（\(defaultIDs.count) 个）" : "勾选本活动展示的 AI 风格") {
                ForEach(catalog) { theme in
                    let isChecked = useGlobalDefault
                        ? defaultIDs.contains(theme.id)
                        : selectedIDs.contains(theme.id)
                    Button {
                        guard !useGlobalDefault else { return }
                        if selectedIDs.contains(theme.id) {
                            selectedIDs.remove(theme.id)
                        } else {
                            selectedIDs.insert(theme.id)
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
                            Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                                .opacity(useGlobalDefault ? 0.55 : 1.0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(useGlobalDefault)
                }
            }
        }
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
                selectedIDs = Set(custom)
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
    private func themeThumb(urlString: String?) -> some View {
        if let urlString, let url = URL(string: urlString) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .success(let image):
                    image.resizable().scaledToFill()
                default:
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.secondary.opacity(0.2))
                        .overlay { Image(systemName: "sparkles").foregroundStyle(.secondary) }
                }
            }
            .frame(width: 36, height: 64)
            .clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.2))
                .frame(width: 36, height: 64)
                .overlay { Image(systemName: "sparkles").foregroundStyle(.secondary) }
        }
    }

    private func reloadCatalog() async {
        isLoadingCatalog = true
        defer { isLoadingCatalog = false }
        let fetched = await AICloudMetadata.fetchThemeCatalog()
        catalog = fetched.themes
        defaultIDs = fetched.defaultThemeIDs
        if !useGlobalDefault && selectedIDs.isEmpty && event.aiThemeIDs == nil {
            selectedIDs = Set(fetched.defaultThemeIDs)
        }
    }

    private func saveAndSync() async {
        isSaving = true
        defer { isSaving = false }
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
