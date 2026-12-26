# Reza 图标与截图标记

| 应用图标 | 资源名 |
| --- | --- |
| 絮语（默认） | `RGConversation` |
| 鸢尾 | `RGIris` |
| 晴空 | `RGAzure` |
| 薄荷 | `RGMint` |

只保留占用最小的四套矢量图标打包在 `AppIcons.xcassets` 和 `Images.xcassets` 中，减小安装包体积。iPhone 和 iPad 使用相同的 1024px 图标，外观设置使用 256px 预览。已选被删图标（猫、经典、XChat、Telegram 原版等）的用户升级后自动回落默认图标。被删图标的原稿仍在 `Artwork/` 中存档，不进安装包。

- Reza Pro 入口跟随所选图标。登录欢迎页、更新实时活动和手表使用默认图标。
- 默认截图标记是一只从边缘探头、双爪搭在边上的橘猫（`RGRezaBadge`，48 × 28 pt 透明图，原稿在 `Artwork/PeekingTabby.svg`）。原有十款截图标记保留其画面、字标与已选状态。「隐藏」即时清除标记，也可随外观设置备份。截图标记的深浅由应用主题决定。
- 标记的实际外观不依赖窗口的系统主题。保存的应用深色主题、手动切换及独立覆盖窗口均通过 `Window1.updateAppBadgeAppearance` 同步；不修改主窗口的系统外观，也不增加弹窗。

旧款截图标记的矢量轮廓来自 `Artwork/Geometry.json`。

```sh
swift Reza/RGBranding/Tools/generate-assets.swift
python3 build-system/check-reza-branding.py
```

检查脚本可传入 `--compiled-icons-plist` 和 `--compiled-catalog`，核对实际编译结果的 iPhone／iPad 主图标、备用图标和每套默认／深色 rendition。

系统外观槽位参考 Apple 的[图标资源配置](https://developer.apple.com/documentation/xcode/configuring-your-app-icon)。普通图片采用[外观资源变体](https://developer.apple.com/documentation/uikit/providing-images-for-different-appearances)。旧版图标与备份的验证范围见[历史记录](../../docs/icon-backup-rendering-audit.md)。
