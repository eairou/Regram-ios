// MARK: Regram — global default only; an explicit per-video selection wins.
import Foundation

public enum RGVideoQualityPreference: String, CaseIterable {
    case automatic
    case highest
    case lowest
    // MARK: Regram — original file playback (fullscreen only), not an HLS quality tier.
    case original

    public func selectedQuality(available: [Int]) -> Int? {
        let available = Set(available.filter { $0 > 0 })
        guard available.count > 1 else { return nil }
        switch self {
        case .automatic, .original: return nil // MARK: Regram — original bypasses HLS tiers
        case .highest: return available.max()
        case .lowest: return available.min()
        }
    }

    public static let settingsChanged = Notification.Name("Regram.DefaultVideoQualityChanged")
}
