// MARK: Regram — global default only; an explicit per-video selection wins.
import Foundation

public enum RGVideoQualityPreference: String, CaseIterable {
    case automatic
    case highest
    case lowest
    // mycode 原画播原始文件（仅全屏），不是 HLS 画质档位
    case original

    public func selectedQuality(available: [Int]) -> Int? {
        let available = Set(available.filter { $0 > 0 })
        guard available.count > 1 else { return nil }
        switch self {
        case .automatic, .original: return nil // mycode 原画绕过 HLS 档位
        case .highest: return available.max()
        case .lowest: return available.min()
        }
    }

    public static let settingsChanged = Notification.Name("Regram.DefaultVideoQualityChanged")
}
