import SwiftUI

/// 管理员设置：嘉宾模式 PIN、上传后端（Mock / 腾讯云 COS）、系统状态。
@MainActor
struct AdminSettingsView: View {
    let storage: FileStorageService
    let cameraEngine: CameraEngine
    let onLaunchGuestMode: (EventTemplate) -> Void

    @Environment(\.modelContext) private var modelContext
    @Environment(SystemStatusMonitor.self) private var monitor
    @Environment(LANControlServer.self) private var lanServer
    @Environment(UploadQueue.self) private var uploadQueue
    @Environment(EventCloudSync.self) private var eventCloudSync
    @State private var pin = PINPadView.storedPIN
    @State private var uploadMode = UploadMode.current
    @State private var cosConfig = COSConfig.load()
    @State private var quickUsername = ""
    @State private var quickPassword = ""
    @State private var isAutoConfiguring = false
    @State private var profile = AccountStore.load()
    @State private var message: String?
    @State private var externalWall = ExternalWallController.shared
    @AppStorage(CapturePreviewSettings.preferenceKey)
    private var showsOverlayInCapturePreview = CapturePreviewSettings.defaultShowsOverlayInCapturePreview

    var body: some View {
        Form {
            Section {
                Toggle("拍摄预览显示活动边框", isOn: $showsOverlayInCapturePreview)
            } header: {
                Text("拍摄预览")
            } footer: {
                Text("预览当前活动启用的边框，便于构图。成片边框由活动模板设置。")
            }

            Section {
                HStack {
                    Text("管理员 PIN")
                    Spacer()
                    TextField("4 位数字", text: $pin)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 110)
                        .onChange(of: pin) { _, newValue in
                            let digits = String(newValue.filter(\.isNumber).prefix(4))
                            pin = digits
                            if digits.count == 4 {
                                UserDefaults.standard.set(digits, forKey: "booth360.adminPIN")
                            }
                        }
                }
            } header: {
                Text("嘉宾模式")
            } footer: {
                Text("嘉宾模式中长按屏幕左上角 2 秒，输入 PIN 退出。默认 1234。现场建议同时开启 iOS「引导式访问」（设置 → 辅助功能）防止误触退出 App。")
            }

            Section {
                Picker("上传方式", selection: $uploadMode) {
                    ForEach(UploadMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .onChange(of: uploadMode) { _, newValue in
                    UploadMode.current = newValue
                    // 打开上传即自动补传所有历史成品，无需手动
                    uploadQueue.enqueueAllPending()
                }

                if uploadMode == .cos {
                    if !cosConfig.isComplete {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("新手机一键配置（无需手填密钥）")
                                .font(.subheadline.weight(.semibold))
                            TextField("炎炎乐排期/后台账号", text: $quickUsername)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                            SecureField("密码", text: $quickPassword)
                            Button {
                                Task { await autoConfigureCompanyCOS() }
                            } label: {
                                HStack {
                                    if isAutoConfiguring { ProgressView().controlSize(.small) }
                                    Text(isAutoConfiguring ? "正在自动配置…" : "一键自动填好 COS 并同步活动")
                                        .fontWeight(.semibold)
                                }
                            }
                            .disabled(isAutoConfiguring || quickUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || quickPassword.isEmpty)
                        }
                        .padding(.vertical, 4)
                    }
                    TextField("Region（如 ap-shanghai）", text: $cosConfig.region)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("Bucket（含 APPID，如 name-1250000000）", text: $cosConfig.bucket)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("SecretId", text: $cosConfig.secretId)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("SecretKey（存入 Keychain）", text: $cosConfig.secretKey)
                    TextField("自定义域名（如 booth360.yanyanle.com）", text: $cosConfig.customDomain)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                    Button("保存 COS 配置") {
                        cosConfig.save()
                        if cosConfig.isComplete {
                            uploadQueue.enqueueAllPending()
                            Task { await eventCloudSync.syncAll(context: modelContext, force: true) }
                            message = "已保存。未上传成品已排队，并正在自动从云端同步全部活动与素材。"
                        } else {
                            message = "已保存，但配置不完整，上传会失败。"
                        }
                    }
                    Toggle("云端大屏（不同网络的大屏用）", isOn: Binding(
                        get: { UploadQueue.cloudWallEnabled },
                        set: { UploadQueue.cloudWallEnabled = $0 }
                    ))
                    if UploadQueue.cloudWallEnabled, cosConfig.isComplete,
                       let wallURL = CloudWallPublisher.pageURLString {
                        LabeledContent("云端大屏地址", value: wallURL)
                            .textSelection(.enabled)
                        if cosConfig.hasCustomDomain {
                            LabeledContent("AI 360 分屏大屏", value: "https://\(cosConfig.publicHost)/booth360/ai-api/wall/")
                                .textSelection(.enabled)
                        }
                    }
                }
            } header: {
                Text("上传 / 二维码")
            } footer: {
                if uploadMode == .cos {
                    Text("视频上传到你的腾讯云 COS 桶（对象键 booth360/<id>/<文件名>），二维码为 7 天有效的预签名下载链接。SecretKey 只存在本机 Keychain。\n\n云端大屏：每次上传完成自动把节目单发布到桶里，任何网络的电脑打开上面地址即可全屏展示（无需与手机同网）；页面公开可读，知道链接的人都能看，活动结束可到 COS 控制台删除 booth360/wall/ 目录下架。")
                } else if uploadMode == .mock {
                    Text("Mock 模式只在本机模拟上传流程（2 秒延时 + 假链接），用于无网/未配置时联调。")
                }
            }

            Section {
                NavigationLink {
                    EventListView(storage: storage, cameraEngine: cameraEngine,
                                  onLaunchGuestMode: onLaunchGuestMode)
                } label: {
                    Label("活动管理", systemImage: "party.popper")
                }
            } header: {
                Text("活动")
            } footer: {
                Text("活动模板保存品牌素材、拍摄模式与效果参数；成品和源片段按当前活动分开管理。转台蓝牙连接入口在拍摄页右上角（绿=已连接，红=未连接）。")
            }

            externalDisplaySection

            Section {
                Toggle("局域网控制（默认常开）", isOn: Binding(
                    get: { lanServer.isRunning },
                    set: { on in
                        LANControlServer.autoStartEnabled = on
                        on ? lanServer.start() : lanServer.stop()
                    }
                ))
                if lanServer.isRunning, let url = lanServer.displayURL {
                    LabeledContent("控制台地址", value: url)
                        .textSelection(.enabled)
                    LabeledContent("大屏展示页", value: "\(url)/wall")
                        .textSelection(.enabled)
                }
                if let error = lanServer.lastError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("Windows 局域网控制")
            } footer: {
                Text("开启后，同一 Wi-Fi 的电脑用浏览器打开「控制台地址」可查看状态、切换活动、远程开始拍摄（操作需 PIN）；打开「大屏展示页」并按 F11 全屏投到大电视——最新视频自动上屏循环播放、嘉宾扫旁边二维码下载（视频走局域网，二维码在上传完成后自动出现）。首次开启 iOS 会请求“本地网络”权限，请允许。现场没有路由器时，手机开「个人热点」让电脑连上来即可。")
            }

            Section {
                TextField("门店 / 团队名称（显示在欢迎页底部）", text: $profile.studioName)
                    .onChange(of: profile.studioName) { _, _ in AccountStore.save(profile) }
                TextField("联系方式（仅本机备查）", text: $profile.contact)
                    .onChange(of: profile.contact) { _, _ in AccountStore.save(profile) }
            } header: {
                Text("运营信息")
            } footer: {
                Text("多台手机配置相同腾讯云 COS 后，所有活动参数、边框、Logo、音乐与 AI 风格会自动静默双向同步。")
            }

            Section("系统状态") {
                LabeledContent("剩余存储", value: String(
                    format: "%.1f GB", Double(monitor.availableBytes) / 1_000_000_000))
                LabeledContent("电量", value: monitor.batteryLevel < 0
                    ? "未知" : "\(Int(monitor.batteryLevel * 100))%")
                LabeledContent("温度状态", value: thermalText)
                ForEach(monitor.warnings) { warning in
                    Label(warning.text, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(warning.isCritical ? .red : .yellow)
                }
            }

            Section("关于") {
                LabeledContent("版本", value: Self.appVersionText)
            }
        }
        .navigationTitle("设置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { monitor.refresh() }
        .alert("提示", isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(message ?? "")
        }
    }

    private var externalDisplaySection: some View {
        Section {
            Toggle("开启独立电视大屏", isOn: Binding(
                get: { externalWall.isEnabled },
                set: { externalWall.isEnabled = $0 }
            ))

            Picker("大屏布局", selection: Binding(
                get: { externalWall.layoutMode },
                set: { externalWall.layoutMode = $0 }
            )) {
                ForEach(ExternalWallLayoutMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }

            LabeledContent("连接状态") {
                Label(externalWall.statusText,
                      systemImage: externalWall.isConnected ? "tv.fill" : "tv")
                    .foregroundStyle(externalWall.isConnected ? Color.green : Color.secondary)
                    .multilineTextAlignment(.trailing)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("1. 将 iPhone 与电视连接到同一 Wi-Fi。")
                Text("2. 打开 iPhone 控制中心，进入「屏幕镜像」并选择电视。")
                Text("3. 返回 Booth360，电视会显示专用视频和二维码画面。")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .padding(.vertical, 4)
        } header: {
            Text("独立电视大屏")
        } footer: {
            Text("电视需支持 AirPlay，无需电视浏览器或电脑。网格仅一条播放，其余显示静态画面，拍摄优先；手机高温时会暂停播放。使用时请保持 Booth360 在前台。")
        }
    }

    private func autoConfigureCompanyCOS() async {
        isAutoConfiguring = true
        defer { isAutoConfiguring = false }
        do {
            let fetched = try await COSConfig.fetchFromCompanyServer(
                username: quickUsername,
                password: quickPassword
            )
            cosConfig = fetched
            quickPassword = ""
            UploadMode.current = .cos
            uploadMode = .cos
            uploadQueue.enqueueAllPending()
            await eventCloudSync.syncAll(context: modelContext, force: true)
            message = "配置成功！已自动填好公司 COS，并同步全部云端活动与素材。"
        } catch {
            message = "自动配置失败：\(error.localizedDescription)"
        }
    }

    /// 真实版本号（构建时由 CI 自动注入，每次构建递增）。
    static var appVersionText: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "v\(short) (build \(build))"
    }

    private var thermalText: String {
        switch monitor.thermalState {
        case .nominal: return "正常"
        case .fair: return "略热"
        case .serious: return "偏高"
        case .critical: return "过热！"
        @unknown default: return "未知"
        }
    }
}
