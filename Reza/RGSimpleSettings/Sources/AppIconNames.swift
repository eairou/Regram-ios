import Foundation

// MARK: Regram
public enum RGAppIconNames {
    // mycode：只保留占用最小的四套矢量图标，默认图标改为絮语；已选被删图标的用户由 canonicalName 回落默认并触发系统重置
    public static let primaryName = "RGConversation"
    public static let alternateName = "RGAzure"
    public static let alternateNames = [
        "RGIris",
        alternateName,
        "RGMint"
    ]
    public static let allNames = [primaryName] + alternateNames

    private static let titleNames = [
        primaryName: "conversation",
        "RGIris": "iris",
        alternateName: "azure",
        "RGMint": "mint"
    ]
    public static func titleKey(_ name: String) -> String { "AppIcon.Name." + (titleNames[name] ?? "conversation") }

    /// UIKit represents the primary icon with nil. Retired artwork falls back to it.
    public static func canonicalName(_ name: String?) -> String? {
        name.flatMap { alternateNames.contains($0) ? $0 : nil }
    }

    public static func isRetiredSystemName(_ name: String?) -> Bool {
        guard let name else { return false }
        return !alternateNames.contains(name)
    }

    public static func previewName(_ name: String?) -> String {
        (canonicalName(name) ?? primaryName) + "Preview"
    }
}

public enum RGAppBadgeNames {
    public static let defaultName = "RGRezaBadge"
    public static let alternateName = "ZhiqiuAppBadge"
    static let legacyHiddenName = "hidden"
    public static let allNames = [defaultName, alternateName]

    public static func titleKey(_ name: String) -> String {
        let style = canonicalName(name)
        let title = style.hasSuffix("AppBadge") ? style.dropLast("AppBadge".count) : style.dropFirst(2).dropLast("Badge".count)
        return "AppBadge.Name." + title.lowercased()
    }

    /// Empty preferences, removed artwork and old backups all resolve to current artwork.
    public static func canonicalName(_ name: String) -> String {
        allNames.contains(name) ? name : defaultName
    }
}
