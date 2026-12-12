import Foundation

/// App 内置背景音乐曲目（随安装包打包，新建活动默认选用 music 2.mp3，可自由切换、上传新音乐或取消）。
struct BuiltInMusicTrack: Identifiable, Equatable, Hashable {
    let id: String
    /// Bundle 内不含扩展名的文件名（如 "music 2"）。
    let resourceName: String
    /// 扩展名（如 "mp3"）。
    let fileExtension: String
    /// 展示名（同步到 event.musicDisplayName）。
    let displayName: String
    /// 副标题说明。
    let subtitle: String
    /// 是否为新建活动默认曲目。
    let isDefault: Bool

    var fileName: String { "\(resourceName).\(fileExtension)" }

    /// 兼容 XcodeGen 扁平打包或保留子目录打包两种资源布局。
    func bundleURL() -> URL? {
        let bundles: [Bundle] = [Bundle.main, Bundle(for: BuiltInMusicBundleToken.self)]
        let subdirs: [String?] = [nil, "Music", "Resources/Music"]
        for bundle in bundles {
            for sub in subdirs {
                if let url = bundle.url(forResource: resourceName, withExtension: fileExtension, subdirectory: sub) {
                    return url
                }
            }
        }
        return nil
    }
}

private final class BuiltInMusicBundleToken {}

enum BuiltInMusicLibrary {
    static let allTracks: [BuiltInMusicTrack] = [
        BuiltInMusicTrack(
            id: "music_1",
            resourceName: "music 1",
            fileExtension: "mp3",
            displayName: "music 1.mp3",
            subtitle: "轻快动感节拍",
            isDefault: false
        ),
        BuiltInMusicTrack(
            id: "music_2",
            resourceName: "music 2",
            fileExtension: "mp3",
            displayName: "music 2.mp3",
            subtitle: "默认推荐 · 时尚派对",
            isDefault: true
        ),
        BuiltInMusicTrack(
            id: "music_3",
            resourceName: "music 3",
            fileExtension: "mp3",
            displayName: "music 3.mp3",
            subtitle: "高燃电子律动",
            isDefault: false
        ),
    ]

    static var defaultTrack: BuiltInMusicTrack {
        allTracks.first(where: \.isDefault) ?? allTracks[0]
    }
}
