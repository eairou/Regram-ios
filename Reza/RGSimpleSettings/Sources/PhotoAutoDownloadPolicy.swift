// mycode 自动下载图片分开控制：尺寸档位只管非渐进式，渐进式单独按 KB 上限拉字节段；
// 手动下载和全屏画廊仍拉最大档，不受这两项限制
import Foundation

public enum RGPhotoAutoDownloadSize: String, CaseIterable {
    case size320 = "320"
    case size800 = "800"
    case size1280 = "1280"
    case size2560 = "2560"

    // mycode 四档上限（长边像素），默认 1280 与原行为一致；
    // 2560 档只有高清发送的图片才有，没有时取不超过上限的最大档。
    // 已取消 100 档：它低于绘制层 200 模糊门槛，不算可用图片
    public var maxDimension: Int {
        switch self {
        case .size320:
            return 320
        case .size800:
            return 800
        case .size1280:
            return 1280
        case .size2560:
            return 2560
        }
    }

    // mycode 存量 100 值归一化到 320（取消 100 档后最低档），无效值回默认 1280；
    // 所有读取档位的地方都走这里，设置界面显示与实际行为一致
    public static func normalized(_ rawValue: String) -> RGPhotoAutoDownloadSize {
        if rawValue == "100" {
            return .size320
        }
        return RGPhotoAutoDownloadSize(rawValue: rawValue) ?? .size1280
    }

    public static let settingsChanged = Notification.Name("Regram.PhotoAutoDownloadSizeChanged")
}

// mycode 图片下载路线：每张图同时有普通档和渐进式档，路线决定只用哪一种档。
// 默认渐进式路线，只用渐进式档按 KB 上限；普通路线只用普通档按尺寸档位
public enum RGPhotoAutoDownloadRoute: String, CaseIterable {
    case progressive = "progressive"
    case normal = "normal"

    // mycode 无效存量值回默认渐进式路线，设置界面显示与实际行为一致
    public static func normalized(_ rawValue: String) -> RGPhotoAutoDownloadRoute {
        return RGPhotoAutoDownloadRoute(rawValue: rawValue) ?? .progressive
    }
}

// mycode 渐进式图片 KB 上限默认值；只设上限不设范围，用户填多少按多少，
// 下载不超过上限的最大分界段
public enum RGPhotoProgressiveAutoDownloadPolicy {
    public static let defaultMaxKB = 50
}

// mycode 渐进式最小分界段排除选项：默认不排除，最小段也算可用图片；
// 排除最小档只排除第一段；排除次小档连第一、二段一起排除。
// 选档、状态、徽标、显示共用这一口径，不再写死前两段不算可用
public enum RGPhotoProgressiveExcludeSmallest: String, CaseIterable {
    case none = "none"
    case smallest = "smallest"
    case secondSmallest = "secondSmallest"

    // mycode 排除的分界段个数；实际排除时至少保留最后一段（全量）
    public var excludedCount: Int {
        switch self {
        case .none:
            return 0
        case .smallest:
            return 1
        case .secondSmallest:
            return 2
        }
    }

    // mycode 无效存量值回默认不排除，设置界面显示与实际行为一致
    public static func normalized(_ rawValue: String) -> RGPhotoProgressiveExcludeSmallest {
        return RGPhotoProgressiveExcludeSmallest(rawValue: rawValue) ?? .none
    }
}
