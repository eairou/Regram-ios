import CoreGraphics

/// The page's scroll offset after a relayout that moved the tabs: a size change (a rotation, a fold, a split-view
/// resize) or a card above them that arrived or grew. A page pinned at its tabs before (within half a point of its
/// pinned offset) stays pinned at the new pinned offset; any other offset stays, clamped to the new content. A nil
/// pinned offset means the page has no tabs.
public func profileContentOffsetAfterRelayout(offset: CGFloat, previousPinnedOffset: CGFloat?, pinnedOffset: CGFloat?, maxOffset: CGFloat) -> CGFloat {
    if let previousPinnedOffset, let pinnedOffset, offset >= previousPinnedOffset - 0.5 {
        return pinnedOffset
    }
    return max(0.0, min(offset, maxOffset))
}

/// mycode：导航栏按钮行的中心位置，单一来源只用公式算，不读返回按钮的实测框——按钮还没布局时框在
/// 顶部（44 高、中心 22），会被误读成锚点，进页后布局完成再切回真实值，整页跳约 30 pt。
/// 公式与稳定后的实测值一致：状态栏下 2 pt 起 60 pt 名义行、44 pt 按钮行居中，中心为状态栏 + 32；
/// 弹窗栏高 68 且内容再下移 8（`ViewController.applyNavigationBarLayout`），中心为状态栏 + 40。
/// 两种情况都等于 navigationHeight - 28（navigationHeight = 状态栏 + barHeight）。
public func profileRowCenterFallback(navigationHeight: CGFloat, barHeight: CGFloat) -> CGFloat {
    return navigationHeight - barHeight + 32.0 + (barHeight - 60.0)
}

/// The bar's height as `ViewController.navigationLayout` chooses it: 68 pt in a modal for a glass controller, which the
/// profile always is (a phone's modal card and the iPad's form sheet alike), else 60 pt.
public func profileBarHeight(presentedInGlassModal: Bool) -> CGFloat {
    return presentedInGlassModal ? 68.0 : 60.0
}
