// mycode 自动下载图片分开控制：尺寸档位只管非渐进式，渐进式单独按 KB 上限拉字节段；
// 手动下载和全屏画廊仍拉最大档，不受这两项限制
import Foundation

public enum RGPhotoAutoDownloadSize: String, CaseIterable {
    case size100 = "100"
    case size320 = "320"
    case size800 = "800"
    case size1280 = "1280"
    case size2560 = "2560"

    // mycode 服务器五档上限（长边像素），默认 1280 与原行为一致；
    // 2560 档只有高清发送的图片才有，没有时取不超过上限的最大档；
    // 100 档低于绘制层 200 模糊门槛，选它列表里会被模糊处理
    public var maxDimension: Int {
        switch self {
        case .size100:
            return 100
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

    public static let settingsChanged = Notification.Name("Regram.PhotoAutoDownloadSizeChanged")
}

// mycode 图片档位徽标显示范围：按自动下载档位设置分两段，默认 1280 以下显示
public enum RGPhotoBadgeDisplayRange: String, CaseIterable {
    case below1280 = "below1280"
    case atOrAbove1280 = "atOrAbove1280"

    // mycode 当前档位是否落在所选显示范围；切档位或切范围都靠同一通知即时生效
    public func shouldShow(maxDimension: Int) -> Bool {
        switch self {
        case .below1280:
            return maxDimension < 1280
        case .atOrAbove1280:
            return maxDimension >= 1280
        }
    }
}

// mycode 渐进式图片 KB 上限默认值；只设上限不设范围，用户填多少按多少，
// 下载不超过上限的最大分界段
public enum RGPhotoProgressiveAutoDownloadPolicy {
    public static let defaultMaxKB = 80
}
