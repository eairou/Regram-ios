import Foundation
import UIKit
import Postbox
import SwiftSignalKit
import Display
import AVFoundation
import ImageIO
import TelegramCore
import WebPBinding
import TelegramUIPreferences
import MediaResources
import AccountContext
import Tuples
import ImageBlur
import FastBlur
import TinyThumbnail
import ImageTransparency
import AppBundle
import MusicAlbumArtResources
import RangeSet
import Accelerate
import ImageCompression
import LegacyImpl
import HLSPlayback
import RGSimpleSettings // mycode 图片路线与限制总开关

private enum ResourceFileData {
    case data(Data)
    case file(path: String, size: Int)
}

// mycode 渐进式判定与上游 progressiveImageRepresentation 的关系：上游要求分界点多于一个，
// 单分界点渐进式会被上游当普通图片。档位规格里只要带正数分界点就是渐进式，
// 选档、状态、徽标、显示统一走这里，不再各用各的口径。
private func rgProgressiveRepresentation(_ representations: [TelegramMediaImageRepresentation]) -> TelegramMediaImageRepresentation? {
    return representations.first(where: { representation in
        return representation.progressiveSizes.contains(where: { $0 > 0 })
    })
}

// mycode 当前图片路线与限制总开关，选档/状态/徽标/显示共用同一口径
private var rgPhotoRoute: RGPhotoAutoDownloadRoute {
    return RGPhotoAutoDownloadRoute.normalized(RGSimpleSettings.shared.photoAutoDownloadRoute)
}
private var rgPhotoLimitEnabled: Bool {
    return RGSimpleSettings.shared.photoAutoDownloadLimitEnabled
}
// mycode 路线下的渐进式档：普通路线不用渐进式档；关闭限制走原代码口径（分界点多于一个才算）
private func rgRouteProgressiveRepresentation(_ representations: [TelegramMediaImageRepresentation]) -> TelegramMediaImageRepresentation? {
    if !rgPhotoLimitEnabled {
        return representations.first(where: { $0.progressiveSizes.filter({ $0 > 0 }).count > 1 })
    }
    if rgPhotoRoute == .normal {
        return nil
    }
    return rgProgressiveRepresentation(representations)
}

// mycode 渐进式分界点去重排序，只认正数
private func rgProgressiveBoundaries(_ representation: TelegramMediaImageRepresentation) -> [Int64] {
    return Array(Set(representation.progressiveSizes.map { Int64($0) }.filter { $0 > 0 })).sorted()
}

// mycode 可用口径只有一条：长边大于 200 即非模糊可用，选档、状态、徽标、绘制模糊门槛共用，
// 320×180 这类宽图下完不再被绘制层二次模糊
private func rgIsUsableRepresentation(_ representation: TelegramMediaImageRepresentation) -> Bool {
    return max(representation.dimensions.width, representation.dimensions.height) > 200
}

// mycode 渐进式可用分界段就是全部分界段，不再排除最小段，最小段也算可用图片。
// 选档、状态、徽标、显示共用这里
private func rgUsableProgressiveBoundaries(_ representation: TelegramMediaImageRepresentation) -> [Int64] {
    return rgProgressiveBoundaries(representation)
}

// mycode 从头连续已下载的字节数
private func rgPrefixBytes(_ ranges: RangeSet<Int64>) -> Int64 {
    var prefixBytes: Int64 = 0
    for range in ranges.ranges where range.lowerBound <= 0 {
        prefixBytes = max(prefixBytes, range.upperBound)
    }
    return prefixBytes
}

// mycode 渐进式从头连续字节信号：只订一条区间状态，不逐分界段订取图信号读 Data。
// 同步加载时先查一次完整文件或种子段是否已在本地，首帧就能显示已缓存段，
// 异步区间状态随后校正；完整文件在但区间为空（meta 已清）时按全量认
private func rgProgressivePrefixSignal(mediaBox: MediaBox, representation: TelegramMediaImageRepresentation, totalByteSize: Int64, seedBoundary: Int64?, synchronousLoad: Bool) -> Signal<Int64, NoError> {
    let rgSeedPrefix: Int64
    if synchronousLoad {
        if mediaBox.completedResourcePath(representation.resource) != nil {
            rgSeedPrefix = totalByteSize
        } else if let seedBoundary = seedBoundary, seedBoundary > 0, mediaBox.internal_resourceDataIsCached(id: representation.resource.id, size: totalByteSize, in: 0 ..< seedBoundary) {
            rgSeedPrefix = seedBoundary
        } else {
            rgSeedPrefix = 0
        }
    } else {
        rgSeedPrefix = 0
    }
    let rgSignal: Signal<Int64, NoError> = Signal { subscriber in
        subscriber.putNext(rgSeedPrefix)
        let rgRangesDisposable = mediaBox.resourceRangesStatus(representation.resource).start(next: { ranges in
            var rgPrefix = rgPrefixBytes(ranges)
            if ranges.isEmpty && rgPrefix == 0 && mediaBox.completedResourcePath(representation.resource) != nil {
                rgPrefix = totalByteSize
            }
            subscriber.putNext(rgPrefix)
        }, error: subscriber.putError, completed: subscriber.putCompletion)
        return rgRangesDisposable
    }
    return rgSignal |> distinctUntilChanged
}

// mycode 本地完整文件的实际字节数，徽标 KB 用实际本地值，不用服务器声明大小冒充
private func rgLocalFileByteSize(_ path: String) -> Int64? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: path)
    return (attributes?[.size] as? NSNumber)?.int64Value
}

public func largestRepresentationForPhoto(_ photo: TelegramMediaImage, maxSize: PixelDimensions = PixelDimensions(width: 1280, height: 1280)) -> TelegramMediaImageRepresentation? {
    if let progressiveRepresentation = rgProgressiveRepresentation(photo.representations) {
        return progressiveRepresentation
    }
    return photo.representationForDisplayAtSize(maxSize)
}

// mycode 自动下载图片选档分开控制，普通与渐进式各自判断：
// 非渐进式按尺寸档位上限取长边不超过上限的最大可用档；可用指非高斯模糊图，
// 长边大于 200，100 档一类模糊小图不算可用、永不作为自动下载目标。
// 渐进式不看尺寸档位，按 KB 上限取不超过上限的最大分界段（1KB 按 1024 字节算）。
// 超限开关关：限制内无可用返回 nil 不下载、绝不超限；
// 超限开关开：限制内有可用下限制内最大，限制内无可用下限制外最小可用。
// 手动下载与全屏画廊不走这里，仍拉最大档。
public func rgAutoDownloadRepresentationForPhoto(_ photo: TelegramMediaImage, maxDimension: Int, progressiveMaxKB: Int = 50, allowOverLimitLowest: Bool = false) -> (representation: TelegramMediaImageRepresentation, range: Range<Int64>?)? {
    // mycode 关闭限制走原代码：渐进式档（分界点多于一个）整档，否则 1280 显示档，全量下载
    if !rgPhotoLimitEnabled {
        if let progressiveRepresentation = rgRouteProgressiveRepresentation(photo.representations) {
            return (progressiveRepresentation, nil)
        }
        if let representation = photo.representationForDisplayAtSize(PixelDimensions(width: 1280, height: 1280)) {
            return (representation, nil)
        }
        return nil
    }
    // mycode 渐进式路线只用渐进式档按 KB 上限；没有渐进式档就没有可用资源
    if rgPhotoRoute == .progressive {
        // mycode 渐进式档本身长边不大于 200 也是模糊图，不算可用资源
        guard let progressiveRepresentation = rgProgressiveRepresentation(photo.representations), rgIsUsableRepresentation(progressiveRepresentation) else {
            return nil
        }
        // mycode 上限内取最大可用分界段，最小段也算可用；
        // 单分界点同样按渐进式走 KB 上限
        let boundaries = rgUsableProgressiveBoundaries(progressiveRepresentation)
        guard !boundaries.isEmpty else {
            return nil
        }
        let limitBytes = Int64(max(progressiveMaxKB, 0)) * 1024
        if let boundary = boundaries.last(where: { $0 <= limitBytes }) {
            return (progressiveRepresentation, 0 ..< boundary)
        }
        if allowOverLimitLowest, let boundary = boundaries.first {
            return (progressiveRepresentation, 0 ..< boundary)
        }
        return nil
    }
    // mycode 普通路线只用普通档：带分界点的渐进式档不参与；
    // 只认可用档，长边大于 200 的非模糊图，模糊小图不参与选档
    let representations = photo.representations.filter { rgIsUsableRepresentation($0) && !$0.progressiveSizes.contains(where: { $0 > 0 }) }
    let withinLimit = representations.filter { max($0.dimensions.width, $0.dimensions.height) <= Int32(maxDimension) }
    if let representation = withinLimit.max(by: { max($0.dimensions.width, $0.dimensions.height) < max($1.dimensions.width, $1.dimensions.height) }) {
        return (representation, nil)
    }
    if allowOverLimitLowest, let representation = representations.min(by: { max($0.dimensions.width, $0.dimensions.height) < max($1.dimensions.width, $1.dimensions.height) }) {
        return (representation, nil)
    }
    return nil
}

// mycode 候选是否不小于所选质量：同路线渐进式看字节段是否达到所选段，
// 其余情况（普通同路线、跨路线）看实际长边是否不小于所选档长边。
// 小于所选质量的候选只显示兜底，不挡下载、状态不算 Local
private func rgPhotoCandidateMeetsSelected(dimension: Int32, byteSize: Int64?, isProgressive: Bool, capped: (representation: TelegramMediaImageRepresentation, range: Range<Int64>?)?) -> Bool {
    guard let capped = capped else {
        return true
    }
    if let range = capped.range, isProgressive {
        return (byteSize ?? 0) >= range.upperBound
    }
    return dimension >= max(capped.representation.dimensions.width, capped.representation.dimensions.height)
}

// mycode 未达标结果短时共用：节点、预取、显示信号同一时刻会对同一张图重复扫盘，
// 1 秒内未达标直接复用，不再逐档 stat 和读 meta。只缓存未达标：
// 期间下完最多多发一次本地可完成的拉取，清缓存后未达标仍然成立，不会误挡下载
private let rgPhotoNotCachedLock = NSLock()
private var rgPhotoNotCachedUntil: [String: TimeInterval] = [:]

private func rgPhotoNotCachedKey(mediaBox: MediaBox, photo: TelegramMediaImage, capped: (representation: TelegramMediaImageRepresentation, range: Range<Int64>?)) -> String {
    // mycode 身份含全部档位资源、长边和渐进式标记，换图或换所选档不会串结果
    let representationsKey = photo.representations.map { representation in
        return "\(representation.resource.id.stringRepresentation):\(max(representation.dimensions.width, representation.dimensions.height)):\(representation.progressiveSizes.contains(where: { $0 > 0 }) ? 1 : 0)"
    }.joined(separator: ",")
    return "\(ObjectIdentifier(mediaBox))|\(representationsKey)|\(capped.representation.resource.id.stringRepresentation):\(max(capped.representation.dimensions.width, capped.representation.dimensions.height)):\(capped.range?.upperBound ?? -1)"
}

// mycode 已有不小于所选质量的可用图在本地就不再下载：跨路线也认账，
// 小于所选质量的本地图不挡下载。只查本地，不触发下载，自动入口下单前都先问这里。
// 扫描收口：先查所选档、再按长边从大到小查其它档，任一达标立即返回；
// 普通档达标只看长边和完整文件存在，不再二次 stat 读文件大小；
// 渐进式只查一次目标段（所选段或最小可用段），meta 只读一遍，不再逐分界段试
public func rgPhotoAutoDownloadIsAlreadyCached(mediaBox: MediaBox, photo: TelegramMediaImage, capped: (representation: TelegramMediaImageRepresentation, range: Range<Int64>?)) -> Bool {
    let rgKey = rgPhotoNotCachedKey(mediaBox: mediaBox, photo: photo, capped: capped)
    let rgNow = Date().timeIntervalSinceReferenceDate
    rgPhotoNotCachedLock.lock()
    let rgCachedUntil = rgPhotoNotCachedUntil[rgKey]
    rgPhotoNotCachedLock.unlock()
    if let rgCachedUntil = rgCachedUntil, rgCachedUntil > rgNow {
        return false
    }
    let rgResult = rgPhotoAutoDownloadIsAlreadyCachedUncached(mediaBox: mediaBox, photo: photo, capped: capped)
    if !rgResult {
        rgPhotoNotCachedLock.lock()
        if rgPhotoNotCachedUntil.count > 512 {
            rgPhotoNotCachedUntil = rgPhotoNotCachedUntil.filter { $0.value > rgNow }
            if rgPhotoNotCachedUntil.count > 512 {
                rgPhotoNotCachedUntil.removeAll()
            }
        }
        rgPhotoNotCachedUntil[rgKey] = rgNow + 1.0
        rgPhotoNotCachedLock.unlock()
    }
    return rgResult
}

private func rgPhotoAutoDownloadIsAlreadyCachedUncached(mediaBox: MediaBox, photo: TelegramMediaImage, capped: (representation: TelegramMediaImageRepresentation, range: Range<Int64>?)) -> Bool {
    let rgSelectedDimension = max(capped.representation.dimensions.width, capped.representation.dimensions.height)
    // mycode 单档达标判定：渐进式有字节段时只查所选段是否已在本地一遍，
    // 无字节段时看长边达标且最小可用段已缓存；普通档看长边达标且完整文件存在
    func rgRepresentationMeets(_ representation: TelegramMediaImageRepresentation) -> Bool {
        guard rgIsUsableRepresentation(representation) else {
            return false
        }
        let dimension = max(representation.dimensions.width, representation.dimensions.height)
        if representation.progressiveSizes.contains(where: { $0 > 0 }) {
            let boundaries = rgProgressiveBoundaries(representation)
            let totalSize = boundaries.last ?? representation.resource.size ?? 0
            if let range = capped.range {
                // mycode 从头连续字节已覆盖所选段即达标，一次查完，不逐分界段读 meta
                return range.upperBound > 0 && mediaBox.internal_resourceDataIsCached(id: representation.resource.id, size: totalSize, in: 0 ..< range.upperBound)
            }
            guard dimension >= rgSelectedDimension else {
                return false
            }
            if let smallestBoundary = rgUsableProgressiveBoundaries(representation).first {
                return mediaBox.internal_resourceDataIsCached(id: representation.resource.id, size: totalSize, in: 0 ..< smallestBoundary)
            }
            return mediaBox.completedResourcePath(representation.resource) != nil
        }
        return dimension >= rgSelectedDimension && mediaBox.completedResourcePath(representation.resource) != nil
    }
    // mycode 所选档最可能已下完，先查它，达标直接返回不扫其它档
    if rgRepresentationMeets(capped.representation) {
        return true
    }
    // mycode 其它档按长边从大到小查，跨路线大图先命中；同一资源只查一次，
    // 所选档资源已查过不再重复 stat 或读 meta
    var rgCheckedKeys = Set<String>(["\(capped.representation.resource.id.stringRepresentation):\(capped.representation.progressiveSizes.contains(where: { $0 > 0 }) ? 1 : 0)"])
    let rgOthers = photo.representations.sorted(by: { lhs, rhs in
        return max(lhs.dimensions.width, lhs.dimensions.height) > max(rhs.dimensions.width, rhs.dimensions.height)
    })
    for representation in rgOthers {
        let rgKey = "\(representation.resource.id.stringRepresentation):\(representation.progressiveSizes.contains(where: { $0 > 0 }) ? 1 : 0)"
        guard rgCheckedKeys.insert(rgKey).inserted else {
            continue
        }
        if rgRepresentationMeets(representation) {
            return true
        }
    }
    return false
}

// mycode 还没下到可用图时徽标是否标 **：只在渐进式路线且限制开时标，
// 表示当前路线还没下载；已下到可用图时星号按实际来源，不走这里
public func rgPhotoIsProgressive(_ photo: TelegramMediaImage) -> Bool {
    return rgPhotoLimitEnabled && rgPhotoRoute == .progressive && rgProgressiveRepresentation(photo.representations) != nil
}

// mycode 图片设置变化信号：首发一次，之后下载指纹变了才再发，
// 只改徽标全显不重建网格/缩略图信号。订阅方用 mapToSignal 重建即作废旧拉取
private func rgPhotoSettingsRebuildSignal() -> Signal<Void, NoError> {
    return Signal { subscriber in
        var fingerprint = RGSimpleSettings.shared.rgPhotoAutoDownloadFingerprint
        subscriber.putNext(Void())
        let observer = NotificationCenter.default.addObserver(forName: RGPhotoAutoDownloadSize.settingsChanged, object: nil, queue: .main) { _ in
            let nextFingerprint = RGSimpleSettings.shared.rgPhotoAutoDownloadFingerprint
            if nextFingerprint != fingerprint {
                fingerprint = nextFingerprint
                subscriber.putNext(Void())
            }
        }
        return ActionDisposable {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

private let progressiveRangeMap: [(Int, [Int])] = [
    (100, [0]),
    (400, [3]),
    (600, [4]),
    (Int(Int32.max), [2, 3, 4])
]

public func representationFetchRangeForDisplayAtSize(representation: TelegramMediaImageRepresentation, dimension: Int?) -> Range<Int64>? {
    // mycode 单分界点渐进式同样给出字节段（即全量），与选档和状态口径一致
    if representation.progressiveSizes.count == 1, let boundary = rgProgressiveBoundaries(representation).first {
        return 0 ..< boundary
    }
    if representation.progressiveSizes.count > 1, let dimension = dimension {
        var largestByteSize = Int64(representation.progressiveSizes[0])
        for (maxDimension, byteSizes) in progressiveRangeMap {
            largestByteSize = Int64(representation.progressiveSizes[min(representation.progressiveSizes.count - 1, byteSizes.last!)])
            if maxDimension >= dimension {
                break
            }
        }
        return 0 ..< largestByteSize
    }
    return nil
}

// mycode 按当前设置选自动下载档：rg 参数传了就用传的值（长按 preview 传真实限制），
// 没传就现读设置。限制总开关是总门，不再靠 rg 参数是否为 nil 决定要不要限制，
// 没传参数的调用（保密图、通知、置顶缩略图等）同样只拉所选档
private func rgCurrentCappedRepresentation(_ photo: TelegramMediaImage, rgThumbnailMaxDimension: Int?, rgThumbnailProgressiveMaxKB: Int?, rgThumbnailAllowOverLimitLowest: Bool?) -> (representation: TelegramMediaImageRepresentation, range: Range<Int64>?)? {
    return rgAutoDownloadRepresentationForPhoto(photo, maxDimension: rgThumbnailMaxDimension ?? RGPhotoAutoDownloadSize.normalized(RGSimpleSettings.shared.photoAutoDownloadSize).maxDimension, progressiveMaxKB: rgThumbnailProgressiveMaxKB ?? Int(RGSimpleSettings.shared.photoProgressiveAutoDownloadMaxKB), allowOverLimitLowest: rgThumbnailAllowOverLimitLowest ?? RGSimpleSettings.shared.photoAutoDownloadAllowOverLimitLowest)
}

public func chatMessagePhotoDatas(postbox: Postbox, userLocation: MediaResourceUserLocation, customUserContentType: MediaResourceUserContentType? = nil, photoReference: ImageMediaReference, fullRepresentationSize: CGSize = CGSize(width: 1280.0, height: 1280.0), autoFetchFullSize: Bool = false, tryAdditionalRepresentations: Bool = false, synchronousLoad: Bool = false, useMiniThumbnailIfAvailable: Bool = false, forceThumbnail: Bool = false, automaticFetch: Bool = true, rgThumbnailMaxDimension: Int? = nil, rgThumbnailProgressiveMaxKB: Int? = nil, rgThumbnailAllowOverLimitLowest: Bool? = nil, rgBypassPhotoLimit: Bool = false, rgCacheClearHandledExternally: Bool = false) -> Signal<Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, NoError> {
    // mycode 限制开时所有自动拉取只拉所选档：rg 参数 nil 现读设置，0,0 表示显示层不拉，
    // rgBypassPhotoLimit 只给手动/画廊/Story/视频封面等明确例外调用
    return chatMessagePhotoDatas(mediaBox: postbox.mediaBox, userLocation: userLocation, customUserContentType: customUserContentType, photoReference: photoReference, fullRepresentationSize: fullRepresentationSize, autoFetchFullSize: autoFetchFullSize, tryAdditionalRepresentations: tryAdditionalRepresentations, synchronousLoad: synchronousLoad, useMiniThumbnailIfAvailable: useMiniThumbnailIfAvailable, forceThumbnail: forceThumbnail, automaticFetch: automaticFetch, rgThumbnailMaxDimension: rgThumbnailMaxDimension, rgThumbnailProgressiveMaxKB: rgThumbnailProgressiveMaxKB, rgThumbnailAllowOverLimitLowest: rgThumbnailAllowOverLimitLowest, rgBypassPhotoLimit: rgBypassPhotoLimit, rgCacheClearHandledExternally: rgCacheClearHandledExternally)
}

func chatMessagePhotoDatas(mediaBox: MediaBox, userLocation: MediaResourceUserLocation, customUserContentType: MediaResourceUserContentType? = nil, photoReference: ImageMediaReference, fullRepresentationSize: CGSize = CGSize(width: 1280.0, height: 1280.0), autoFetchFullSize: Bool = false, tryAdditionalRepresentations: Bool = false, synchronousLoad: Bool = false, useMiniThumbnailIfAvailable: Bool = false, forceThumbnail: Bool = false, automaticFetch: Bool = true, rgThumbnailMaxDimension: Int? = nil, rgThumbnailProgressiveMaxKB: Int? = nil, rgThumbnailAllowOverLimitLowest: Bool? = nil, rgBypassPhotoLimit: Bool = false, rgCacheClearHandledExternally: Bool = false) -> Signal<Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, NoError> {
    // mycode 受限制的显示信号订阅清缓存通知：节点已有一条清缓存订阅并会重建显示/状态/徽标时传外置标记，这里不再重复订阅广播，每节点只剩一条。
    // 其余调用保持原样订阅，缓存被清后整条信号重建，
    // 重新读本地状态，已清掉的图退回模糊预览，不再靠旧数据一直显示。
    // 例外调用（画廊/Story/封面）保持原行为不重建
    if rgPhotoLimitEnabled && !rgBypassPhotoLimit && !rgCacheClearHandledExternally {
        return mediaBox.didRemoveResources
        |> mapToSignal { _ -> Signal<Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, NoError> in
            return chatMessagePhotoDatasInternal(mediaBox: mediaBox, userLocation: userLocation, customUserContentType: customUserContentType, photoReference: photoReference, fullRepresentationSize: fullRepresentationSize, autoFetchFullSize: autoFetchFullSize, tryAdditionalRepresentations: tryAdditionalRepresentations, synchronousLoad: synchronousLoad, useMiniThumbnailIfAvailable: useMiniThumbnailIfAvailable, forceThumbnail: forceThumbnail, automaticFetch: automaticFetch, rgThumbnailMaxDimension: rgThumbnailMaxDimension, rgThumbnailProgressiveMaxKB: rgThumbnailProgressiveMaxKB, rgThumbnailAllowOverLimitLowest: rgThumbnailAllowOverLimitLowest, rgBypassPhotoLimit: rgBypassPhotoLimit)
        }
    }
    return chatMessagePhotoDatasInternal(mediaBox: mediaBox, userLocation: userLocation, customUserContentType: customUserContentType, photoReference: photoReference, fullRepresentationSize: fullRepresentationSize, autoFetchFullSize: autoFetchFullSize, tryAdditionalRepresentations: tryAdditionalRepresentations, synchronousLoad: synchronousLoad, useMiniThumbnailIfAvailable: useMiniThumbnailIfAvailable, forceThumbnail: forceThumbnail, automaticFetch: automaticFetch, rgThumbnailMaxDimension: rgThumbnailMaxDimension, rgThumbnailProgressiveMaxKB: rgThumbnailProgressiveMaxKB, rgThumbnailAllowOverLimitLowest: rgThumbnailAllowOverLimitLowest, rgBypassPhotoLimit: rgBypassPhotoLimit)
}

private func chatMessagePhotoDatasInternal(mediaBox: MediaBox, userLocation: MediaResourceUserLocation, customUserContentType: MediaResourceUserContentType? = nil, photoReference: ImageMediaReference, fullRepresentationSize: CGSize = CGSize(width: 1280.0, height: 1280.0), autoFetchFullSize: Bool = false, tryAdditionalRepresentations: Bool = false, synchronousLoad: Bool = false, useMiniThumbnailIfAvailable: Bool = false, forceThumbnail: Bool = false, automaticFetch: Bool = true, rgThumbnailMaxDimension: Int? = nil, rgThumbnailProgressiveMaxKB: Int? = nil, rgThumbnailAllowOverLimitLowest: Bool? = nil, rgBypassPhotoLimit: Bool = false) -> Signal<Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, NoError> {
    // mycode 限制总门：开着且不是例外调用时，自动拉取只拉所选档/段，
    // autoFetchFullSize 和最小档兜底都不能绕过；0,0 是列表显示层不拉，只读本地；
    // automaticFetch 关一律零拉取（存储页等只读本地的调用）。
    // 所选档为空（限制内无可用且不许超限）同样零拉取，只读本地和内嵌预览
    let rgGateEnabled = rgPhotoLimitEnabled && !rgBypassPhotoLimit
    let rgDisplayOnly = rgThumbnailMaxDimension == 0 && rgThumbnailProgressiveMaxKB == 0
    // mycode 0,0 只表示显示层不拉取，不表示没有所选档：所选档仍按当前设置算，
    // 取图范围要纳入所选段和已缓存可用段只读本地，否则所选段下完也显示不出
    let rgSelected = rgGateEnabled ? rgCurrentCappedRepresentation(photoReference.media, rgThumbnailMaxDimension: rgDisplayOnly ? nil : rgThumbnailMaxDimension, rgThumbnailProgressiveMaxKB: rgDisplayOnly ? nil : rgThumbnailProgressiveMaxKB, rgThumbnailAllowOverLimitLowest: rgDisplayOnly ? nil : rgThumbnailAllowOverLimitLowest) : nil
    let rgCapped = rgDisplayOnly ? nil : rgSelected
    // mycode 所选档拉取随显示信号存活；已有不小于所选档的完整缓存时不重复拉
    let rgCappedFetchSignal: Signal<FetchResourceSourceType, FetchResourceError>?
    if automaticFetch, let rgCapped = rgCapped, !rgPhotoAutoDownloadIsAlreadyCached(mediaBox: mediaBox, photo: photoReference.media, capped: rgCapped) {
        rgCappedFetchSignal = fetchedMediaResource(mediaBox: mediaBox, userLocation: userLocation, userContentType: customUserContentType ?? .image, reference: photoReference.resourceReference(rgCapped.representation.resource), range: rgCapped.range.map { ($0, .default) }, statsCategory: .image)
    } else {
        rgCappedFetchSignal = nil
    }
    // mycode 单分界点渐进式也走渐进式显示链路，与选档、状态、徽标同一判定；
    // 受限制时按路线决定走不走渐进式显示，例外和关限制保持上游判定
    if !forceThumbnail, let progressiveRepresentation = (rgGateEnabled ? rgRouteProgressiveRepresentation(photoReference.media.representations) : rgProgressiveRepresentation(photoReference.media.representations)) {
        let boundaries = rgProgressiveBoundaries(progressiveRepresentation)
        let thumbnailByteSize = boundaries.first ?? 0
        let totalByteSize = boundaries.last ?? 0
        var imageSizes: [Int64] = []
        var largestByteSize = thumbnailByteSize
        for (maxDimension, byteSizes) in progressiveRangeMap {
            if Int(fullRepresentationSize.width) > 100 && maxDimension <= 100 {
                continue
            }
            for sizeIndex in byteSizes where sizeIndex < progressiveRepresentation.progressiveSizes.count {
                let size = Int64(progressiveRepresentation.progressiveSizes[sizeIndex])
                if size > 0 {
                    imageSizes.append(size)
                }
            }
            if let lastIndex = byteSizes.last, lastIndex < progressiveRepresentation.progressiveSizes.count {
                largestByteSize = Int64(progressiveRepresentation.progressiveSizes[lastIndex])
            } else if let lastBoundary = boundaries.last {
                largestByteSize = lastBoundary
            }
            if maxDimension >= Int(fullRepresentationSize.width) {
                break
            }
        }
        if imageSizes.isEmpty {
            imageSizes.append(largestByteSize)
        }
        if rgGateEnabled {
            // mycode 取图范围只认可用分界段：所选段和已缓存的任一可用段都只读本地，
            // 最小段也算可用图。0,0 显示层也一样纳入所选段，
            // 自动入口下完所选段画面立即刷新，不用滚走再滚回
            imageSizes = rgUsableProgressiveBoundaries(progressiveRepresentation)
            if let selectedRange = rgSelected?.range {
                imageSizes.append(selectedRange.upperBound)
            }
        }
        // mycode 去重排序，取图时挑已完整的最大段；兜底保证至少有全量段可读
        imageSizes = Array(Set(imageSizes.filter { $0 > 0 })).sorted()
        if imageSizes.isEmpty {
            imageSizes = [totalByteSize]
        }
        if largestByteSize <= 0 {
            largestByteSize = totalByteSize
        }
        let miniThumbnailData = photoReference.media.immediateThumbnailData.flatMap(decodeTinyThumbnail)
        // mycode 最小段也算可用图，受限制时网格小尺寸也拿它当可用图；
        // 关限制和例外保持上游缩略图口径
        let smallestDisplayableSize: Int64
        if rgGateEnabled || Int(fullRepresentationSize.width) > 100 {
            smallestDisplayableSize = rgUsableProgressiveBoundaries(progressiveRepresentation).first ?? 0
        } else {
            smallestDisplayableSize = 0
        }
        // mycode 显示只读需要档的 Data：先用元数据挑档，普通候选只订完整状态和大小、
        // 渐进式只订一条区间状态算从头连续字节，挑中哪档才读哪档文件，
        // 不再把每一档和每个分界段的 Data 都读进内存再挑。挑档口径与原来一致：
        // 渐进式路线下本地普通可用图作跨路线候选，达标认账显示，
        // 小于所选档只兜底显示、不挡所选段下载。只读本地，不触发下载
        let rgNormalCandidateSignals: [Signal<(Int32, String?, Int64), NoError>] = rgGateEnabled ? photoReference.media.representations.filter({ rgIsUsableRepresentation($0) && !$0.progressiveSizes.contains(where: { $0 > 0 }) }).map({ representation in
            return mediaBox.resourceData(representation.resource, option: .complete(waitUntilFetchStatus: false), attemptSynchronously: synchronousLoad)
            |> distinctUntilChanged(isEqual: { lhs, rhs in lhs.complete == rhs.complete && lhs.size == rhs.size })
            |> map { data -> (Int32, String?, Int64) in
                let dimension = max(representation.dimensions.width, representation.dimensions.height)
                if data.complete && data.size > 0 {
                    return (dimension, data.path, data.size)
                }
                return (dimension, nil, 0)
            }
        }) : []
        let rgProgressiveDimension = max(progressiveRepresentation.dimensions.width, progressiveRepresentation.dimensions.height)
        let rgPrefixSignal = rgProgressivePrefixSignal(mediaBox: mediaBox, representation: progressiveRepresentation, totalByteSize: totalByteSize, seedBoundary: rgSelected?.range?.upperBound ?? imageSizes.last, synchronousLoad: synchronousLoad)
        // mycode 挑档结果：种类 0 无可用图、1 普通档、2 渐进式段，带长边、字节、路径和达标标记
        // mycode 拆成中间信号并显式标注类型，避免整条链一起推断超时
        let rgChoiceSignal: Signal<(Int, Int32, Int64, String?, Bool, Bool), NoError> = combineLatest(rgPrefixSignal, combineLatest(rgNormalCandidateSignals))
        |> map { rgPrefix, normalResults -> (Int, Int32, Int64, String?, Bool, Bool) in
            // mycode 挑已完整覆盖的最大可用段；普通候选长边更大时显示普通候选，
            // 长边相同时优先当前路线的渐进式段
            let rgBestSize = imageSizes.filter({ $0 >= smallestDisplayableSize && $0 <= rgPrefix }).max() ?? 0
            var rgNormalBestDimension: Int32 = 0
            var rgNormalBestPath: String?
            var rgNormalBestByteSize: Int64 = 0
            for (dimension, path, byteSize) in normalResults {
                if path != nil && dimension > rgNormalBestDimension {
                    rgNormalBestDimension = dimension
                    rgNormalBestPath = path
                    rgNormalBestByteSize = byteSize
                }
            }
            let rgNormalMeetsSelected = rgNormalBestPath != nil && rgPhotoCandidateMeetsSelected(dimension: rgNormalBestDimension, byteSize: rgNormalBestByteSize, isProgressive: false, capped: rgSelected)
            let rgProgressiveMeetsSelected = rgBestSize > 0 && rgPhotoCandidateMeetsSelected(dimension: rgProgressiveDimension, byteSize: rgBestSize, isProgressive: true, capped: rgSelected)
            // mycode 达标候选优先显示，达标里实际最大图优先：画廊下完的普通大图
            // 长边大于渐进式段时显示大图，不能路线优先停在限制档；
            // 长边相同优先当前路线渐进式段，都未达标挑长边大的兜底
            let rgNormalWins: Bool = rgBestSize == 0 || (rgNormalMeetsSelected && !rgProgressiveMeetsSelected) || (rgNormalMeetsSelected == rgProgressiveMeetsSelected && rgNormalBestDimension > rgProgressiveDimension)
            if let rgNormalBestPath = rgNormalBestPath, rgNormalWins {
                return (1, rgNormalBestDimension, rgNormalBestByteSize, rgNormalBestPath, rgNormalMeetsSelected, false)
            }
            if rgBestSize > 0 {
                return (2, rgProgressiveDimension, rgBestSize, nil, rgProgressiveMeetsSelected, rgBestSize == imageSizes.last)
            }
            let rgEmptyChoice: (Int, Int32, Int64, String?, Bool, Bool) = (0, 0, 0, nil, false, false)
            return rgEmptyChoice
        }
        // mycode 挑中同一档不重复读 Data：下载途中区间变大但没跨过下一分界段时不重读
        let rgDistinctChoiceSignal: Signal<(Int, Int32, Int64, String?, Bool, Bool), NoError> = rgChoiceSignal
        |> distinctUntilChanged(isEqual: { lhs, rhs in
            return lhs.0 == rhs.0 && lhs.1 == rhs.1 && lhs.2 == rhs.2 && lhs.3 == rhs.3 && lhs.4 == rhs.4 && lhs.5 == rhs.5
        })
        let rgChoiceDataSignal: Signal<(Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, Bool), NoError> = rgDistinctChoiceSignal
        |> mapToSignal { rgChoice -> Signal<(Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, Bool), NoError> in
            // mycode 只读挑中档的 Data，其余档只看过元数据
            if rgChoice.0 == 1, let rgPath = rgChoice.3 {
                let rgData: Data? = try? Data(contentsOf: URL(fileURLWithPath: rgPath), options: [])
                if let rgData = rgData, !rgData.isEmpty {
                    // mycode 达标即完成信号并释放各档订阅：和原有完整文件 Local 后完成同一方式，
                    // 不长期占 fileContext，存储清理才能删文件，索引保留到清理时才删，
                    // 清理列表计入用量、点开媒体可见。切设置/清缓存靠外层重建信号刷新
                    return .single((Tuple4(nil, rgData, rgChoice.4 ? .full : .medium, rgChoice.4), rgGateEnabled && rgChoice.4))
                }
                return .single((Tuple4(miniThumbnailData, nil, .blurred, false), false))
            }
            if rgChoice.0 == 2 {
                return mediaBox.resourceData(progressiveRepresentation.resource, size: totalByteSize, in: 0 ..< rgChoice.2, mode: .incremental, notifyAboutIncomplete: true, attemptSynchronously: synchronousLoad)
                |> map { (data, _) -> (Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, Bool) in
                    if !data.isEmpty {
                        // mycode 小于所选段的可用段只兜底显示，质量标 medium 不冒充已达标；
                        // 所选段达标或关限制下到最大段即完成，释放取图订阅，不占 fileContext
                        let rgShouldComplete = (rgChoice.5 && !rgGateEnabled) || (rgGateEnabled && rgChoice.4)
                        return (Tuple4(nil, data, rgGateEnabled && !rgChoice.4 ? .medium : .full, rgChoice.5), rgShouldComplete)
                    }
                    return (Tuple4(miniThumbnailData, nil, .blurred, false), false)
                }
            }
            return .single((Tuple4(miniThumbnailData, nil, .blurred, false), false))
        }
        let rgDisplaySignal: Signal<Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, NoError> = rgChoiceDataSignal
        |> take(until: { value -> SignalTakeAction in
            return SignalTakeAction(passthrough: true, complete: value.1)
        })
        |> map { value -> Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool> in
            return value.0
        }

        return Signal { subscriber in
            let dataDisposable = rgDisplaySignal.start(next: subscriber.putNext, error: subscriber.putError, completed: subscriber.putCompletion)
            var fetchDisposable: Disposable?
            if rgGateEnabled {
                // mycode 受限制时只拉所选段：autoFetchFullSize 不再拉显示尺寸段，
                // useMiniThumbnailIfAvailable 不再无门控拉第一段，0,0 和所选段为空零拉取
                fetchDisposable = rgCappedFetchSignal?.start()
            } else if automaticFetch {
                if autoFetchFullSize {
                    fetchDisposable = fetchedMediaResource(mediaBox: mediaBox, userLocation: userLocation, userContentType: customUserContentType ?? .image, reference: photoReference.resourceReference(progressiveRepresentation.resource), range: (0 ..< largestByteSize, .default), statsCategory: .image).start()
                } else if useMiniThumbnailIfAvailable {
                    fetchDisposable = fetchedMediaResource(mediaBox: mediaBox, userLocation: userLocation, userContentType: customUserContentType ?? .image, reference: photoReference.resourceReference(progressiveRepresentation.resource), range: (0 ..< thumbnailByteSize, .default), statsCategory: .image).start()
                }
            }

            return ActionDisposable {
                dataDisposable.dispose()
                fetchDisposable?.dispose()
            }
        }
    }

    if !forceThumbnail || photoReference.media.immediateThumbnailData == nil, let smallestRepresentation = smallestImageRepresentation(photoReference.media.representations), let largestRepresentation = photoReference.media.representationForDisplayAtSize(PixelDimensions(width: Int32(fullRepresentationSize.width), height: Int32(fullRepresentationSize.height))), let fullRepresentation = largestImageRepresentation(photoReference.media.representations) {
        let maybeFullSize = mediaBox.resourceData(largestRepresentation.resource, option: .complete(waitUntilFetchStatus: false), attemptSynchronously: synchronousLoad)
        // mycode 显示档与最大档同一资源时只订一次元数据，不重复 stat 同一文件
        let rgMaybePair: Signal<(MediaResourceData, MediaResourceData), NoError>
        if largestRepresentation.resource.id == fullRepresentation.resource.id {
            rgMaybePair = maybeFullSize |> map { data -> (MediaResourceData, MediaResourceData) in
                return (data, data)
            }
        } else {
            rgMaybePair = combineLatest(maybeFullSize, mediaBox.resourceData(fullRepresentation.resource, option: .complete(waitUntilFetchStatus: false), attemptSynchronously: synchronousLoad))
        }
        let signal = rgMaybePair
        |> take(1)
        |> mapToSignal { rgPair -> Signal<Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, NoError> in
            let maybeData = rgPair.0
            let maybeLargestData = rgPair.1
            if maybeData.complete {
                let loadedData: Data? = try? Data(contentsOf: URL(fileURLWithPath: maybeData.path), options: [])
                return .single(Tuple(nil, loadedData, .full, true))
            } else if maybeLargestData.complete {
                let loadedData: Data? = try? Data(contentsOf: URL(fileURLWithPath: maybeLargestData.path), options: [])
                return .single(Tuple(nil, loadedData, .full, true))
            } else {
                let decodedThumbnailData = photoReference.media.immediateThumbnailData.flatMap(decodeTinyThumbnail)
                let fetchedThumbnail: Signal<FetchResourceSourceType, FetchResourceError>
                if rgGateEnabled || !automaticFetch || decodedThumbnailData != nil {
                    // mycode 受限制时最小档兜底不下载：只拉所选档（见下面 fullSizeData），
                    // 所选档为空和 0,0 显示层零拉取，只读本地已缓存的档和内嵌预览；
                    // automaticFetch 关同样零拉取。关限制和例外调用保持上游兜底
                    fetchedThumbnail = .complete()
                } else {
                    fetchedThumbnail = fetchedMediaResource(mediaBox: mediaBox, userLocation: userLocation, userContentType: customUserContentType ?? .image, reference: photoReference.resourceReference(smallestRepresentation.resource), statsCategory: .image)
                }
                let fetchedFullSize = fetchedMediaResource(mediaBox: mediaBox, userLocation: userLocation, userContentType: customUserContentType ?? .image, reference: photoReference.resourceReference(largestRepresentation.resource), statsCategory: .image)
                
                // mycode 候选只订元数据挑档：普通档看完整状态和大小、渐进式看一条区间状态，
                // 挑中哪档才读哪档 Data，不再全档读 Data。元组依次是路径、渐进式段、质量、长边、是否渐进式、字节数
                let anyThumbnail: [Signal<(String?, Int64, ChatMessagePhotoQuality, Int32, Bool, Int64), NoError>]
                if tryAdditionalRepresentations || rgGateEnabled {
                    // mycode 受限制时一律监听各档本地完成状态（只读本地不下载）：
                    // 所选小档下完画面立即刷新，保密图这类没开 tryAdditional 的也一样。
                    // 普通路线下本地渐进式可用段也作跨路线候选：达标认账显示，
                    // 小于所选档只兜底。持续监听不 take(1)，带长边和来源供下面挑最高候选
                    var rgThumbnailSignals: [Signal<(String?, Int64, ChatMessagePhotoQuality, Int32, Bool, Int64), NoError>] = photoReference.media.representations.filter({ representation in
                        return representation != largestRepresentation && !(rgGateEnabled && representation.progressiveSizes.contains(where: { $0 > 0 }))
                    }).map({ representation -> Signal<(String?, Int64, ChatMessagePhotoQuality, Int32, Bool, Int64), NoError> in
                        return mediaBox.resourceData(representation.resource)
                        // mycode 只在完整状态或大小变化时往下发，避免下载途中反复刷画面
                        |> distinctUntilChanged(isEqual: { lhs, rhs in lhs.complete == rhs.complete && lhs.size == rhs.size })
                        |> map { data -> (String?, Int64, ChatMessagePhotoQuality, Int32, Bool, Int64) in
                            let longEdge = max(representation.dimensions.width, representation.dimensions.height)
                            let rgPath: String? = data.complete && data.size != 0 ? data.path : nil
                            // mycode 可用即非模糊：长边大于 200 的档按可用图显示，达标标 full
                            if rgIsUsableRepresentation(representation) {
                                let rgMeetsSelected = rgGateEnabled && rgPhotoCandidateMeetsSelected(dimension: longEdge, byteSize: data.size, isProgressive: false, capped: rgSelected)
                                return (rgPath, 0, rgMeetsSelected ? .full : .medium, longEdge, false, data.size)
                            } else {
                                return (rgPath, 0, .blurred, longEdge, false, data.size)
                            }
                        }
                    })
                    if rgGateEnabled, let rgProgressiveRepresentation = rgProgressiveRepresentation(photoReference.media.representations), rgIsUsableRepresentation(rgProgressiveRepresentation) {
                        let rgBoundaries = rgUsableProgressiveBoundaries(rgProgressiveRepresentation)
                        let rgTotalSize = rgProgressiveBoundaries(rgProgressiveRepresentation).last ?? 0
                        let rgDimension = max(rgProgressiveRepresentation.dimensions.width, rgProgressiveRepresentation.dimensions.height)
                        if !rgBoundaries.isEmpty, rgTotalSize > 0 {
                            // mycode 渐进式候选只订一条区间状态算最大已覆盖段，不逐段读 Data
                            rgThumbnailSignals.append(rgProgressivePrefixSignal(mediaBox: mediaBox, representation: rgProgressiveRepresentation, totalByteSize: rgTotalSize, seedBoundary: rgBoundaries.first, synchronousLoad: synchronousLoad)
                            |> map { rgPrefix -> (String?, Int64, ChatMessagePhotoQuality, Int32, Bool, Int64) in
                                let rgBestSize = rgBoundaries.filter({ $0 <= rgPrefix }).max() ?? 0
                                let rgMeetsSelected = rgBestSize > 0 && rgPhotoCandidateMeetsSelected(dimension: rgDimension, byteSize: rgBestSize, isProgressive: true, capped: rgSelected)
                                return (nil, rgBestSize, rgMeetsSelected ? .full : .medium, rgDimension, true, rgBestSize)
                            })
                        }
                    }
                    anyThumbnail = rgThumbnailSignals
                } else {
                    anyThumbnail = []
                }
                
                // mycode 主缩略图带质量一起发：内嵌小预览是模糊图，
                // 最小档本身是可用档（如 320×180）时下完按可用图显示，不再标模糊
                let mainThumbnail = Signal<(Data, ChatMessagePhotoQuality)?, NoError> { subscriber in
                    if let decodedThumbnailData = decodedThumbnailData {
                        subscriber.putNext((decodedThumbnailData, .blurred))
                        subscriber.putCompletion()
                        return EmptyDisposable
                    } else {
                        let fetchedDisposable = fetchedThumbnail.start()
                        let thumbnailDisposable = (mediaBox.resourceData(smallestRepresentation.resource, attemptSynchronously: synchronousLoad) |> distinctUntilChanged(isEqual: { lhs, rhs in lhs.complete == rhs.complete && lhs.size == rhs.size })).start(next: { next in // mycode 状态没变不重复读最小档 Data
                            if next.size == 0 {
                                subscriber.putNext(nil)
                            } else if let data = try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []) {
                                subscriber.putNext((data, rgIsUsableRepresentation(smallestRepresentation) && next.complete ? .medium : .blurred))
                            } else {
                                subscriber.putNext(nil)
                            }
                        }, error: subscriber.putError, completed: subscriber.putCompletion)

                        return ActionDisposable {
                            fetchedDisposable.dispose()
                            thumbnailDisposable.dispose()
                        }
                    }
                }
                
                // mycode 拆成中间信号并显式标注类型，避免整条链一起推断超时
                let rgThumbnailCandidateSignal: Signal<(String?, Int64, ChatMessagePhotoQuality, Int32, Bool, Int64)?, NoError> = combineLatest(anyThumbnail)
                |> map { thumbnails -> (String?, Int64, ChatMessagePhotoQuality, Int32, Bool, Int64)? in
                    // mycode 达标候选优先显示，达标里实际最大图优先：长边大、字节大优先，
                    // 当前路线只作 tie-break。不能路线优先，否则普通路线点开画廊
                    // 下完渐进式大图返回，列表还停在普通限制档图；
                    // 没有可用候选才退回最小缩略图/内嵌模糊预览
                    let sortedThumbnails = thumbnails.sorted(by: { lhs, rhs in
                        // mycode 达标（full）候选优先于未达标兜底，再比长边和来源
                        let lhsMeets = lhs.2 == .full
                        let rhsMeets = rhs.2 == .full
                        if lhsMeets != rhsMeets {
                            return lhsMeets
                        }
                        if lhs.3 != rhs.3 {
                            return lhs.3 > rhs.3
                        }
                        if lhs.5 != rhs.5 {
                            return lhs.5 > rhs.5
                        }
                        return !lhs.4 && rhs.4
                    })
                    for rgCandidate in sortedThumbnails where rgCandidate.3 > 200 {
                        if rgCandidate.0 != nil || rgCandidate.1 > 0 {
                            return rgCandidate
                        }
                    }
                    return nil
                }
                // mycode 挑中同一档不重复读 Data
                let rgDistinctThumbnailCandidateSignal: Signal<(String?, Int64, ChatMessagePhotoQuality, Int32, Bool, Int64)?, NoError> = rgThumbnailCandidateSignal
                |> distinctUntilChanged(isEqual: { lhs, rhs in
                    return lhs?.0 == rhs?.0 && lhs?.1 == rhs?.1 && lhs?.2 == rhs?.2 && lhs?.3 == rhs?.3 && lhs?.4 == rhs?.4 && lhs?.5 == rhs?.5
                })
                let thumbnail: Signal<(Data, ChatMessagePhotoQuality)?, NoError> = rgDistinctThumbnailCandidateSignal
                |> mapToSignal { rgCandidate -> Signal<(Data, ChatMessagePhotoQuality)?, NoError> in
                    // mycode 只读挑中档的 Data，其余档只看过元数据；读不到退回主缩略图
                    guard let rgCandidate = rgCandidate else {
                        return mainThumbnail
                    }
                    if let rgPath = rgCandidate.0 {
                        if let rgData = try? Data(contentsOf: URL(fileURLWithPath: rgPath), options: []), !rgData.isEmpty {
                            return .single((rgData, rgCandidate.2))
                        }
                        return mainThumbnail
                    }
                    if rgCandidate.1 > 0, let rgProgressiveRepresentation = rgProgressiveRepresentation(photoReference.media.representations) {
                        let rgTotalSize = rgProgressiveBoundaries(rgProgressiveRepresentation).last ?? rgCandidate.1
                        return mediaBox.resourceData(rgProgressiveRepresentation.resource, size: rgTotalSize, in: 0 ..< rgCandidate.1, mode: .incremental, notifyAboutIncomplete: true, attemptSynchronously: synchronousLoad)
                        |> mapToSignal { (data, _) -> Signal<(Data, ChatMessagePhotoQuality)?, NoError> in
                            if !data.isEmpty {
                                return .single((data, rgCandidate.2))
                            }
                            return mainThumbnail
                        }
                    }
                    return mainThumbnail
                }
                
                let fullSizeData: Signal<Tuple2<Data?, Bool>, NoError>
                
                if !rgGateEnabled && automaticFetch && autoFetchFullSize && !useMiniThumbnailIfAvailable {
                    // mycode 关限制/例外才按上游 autoFetchFullSize 拉显示档；
                    // 受限制时只拉所选档，在下面整条信号外层启动，不受缩略图结果影响；
                    // automaticFetch 关零拉取，只读本地
                    fullSizeData = Signal<Tuple2<Data?, Bool>, NoError> { subscriber in
                        let fetchedFullSizeDisposable = fetchedFullSize.start()
                        let fullSizeDisposable = (mediaBox.resourceData(largestRepresentation.resource, option: .complete(waitUntilFetchStatus: false), attemptSynchronously: synchronousLoad) |> distinctUntilChanged(isEqual: { lhs, rhs in lhs.complete == rhs.complete && lhs.size == rhs.size })).start(next: { next in // mycode 状态没变不重复读显示档 Data
                            subscriber.putNext(Tuple(next.size == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []), next.complete))
                        }, error: subscriber.putError, completed: subscriber.putCompletion)
                        
                        return ActionDisposable {
                            fetchedFullSizeDisposable.dispose()
                            fullSizeDisposable.dispose()
                        }
                    }
                } else {
                    fullSizeData = mediaBox.resourceData(largestRepresentation.resource, option: .complete(waitUntilFetchStatus: false), attemptSynchronously: synchronousLoad)
                    |> distinctUntilChanged(isEqual: { lhs, rhs in lhs.complete == rhs.complete && lhs.size == rhs.size }) // mycode 状态没变不重复读显示档 Data
                    |> map { next -> Tuple2<Data?, Bool> in
                        return Tuple(next.size == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []), next.complete)
                    }
                }
                
                // mycode 显式标注信号类型，空值分支首元素按 Data? 推断
                let rgDisplaySignal: Signal<Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, NoError> = thumbnail
                |> mapToSignal { thumbnailData -> Signal<Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, NoError> in
                    if let (thumbnailData, thumbnailQuality) = thumbnailData {
                        return fullSizeData
                        |> map { value -> Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool> in
                            return Tuple(thumbnailData, value._0, value._1 ? .full : thumbnailQuality, value._1)
                        }
                    } else {
                        return .single(Tuple(nil, nil, .none, false))
                    }
                }
                // mycode 受限制时达标（full）即完成并释放各档取图订阅，和原有完整文件
                // 下载完信号完成同一方式，不长期占 fileContext，存储清理可删、
                // 清理前索引保留计入用量且媒体列表可见。关限制保持原行为
                |> take(until: { value -> SignalTakeAction in
                    return SignalTakeAction(passthrough: true, complete: rgGateEnabled && value._2 == .full)
                })
                // mycode 所选档拉取独立于缩略图结果启动：没有内嵌预览时缩略图先发空值，
                // 拉取也不能被挡住；保密图、通知、preview 都走这一条，只拉所选档
                if let rgCappedFetchSignal = rgCappedFetchSignal {
                    return Signal { subscriber in
                        let rgFetchDisposable = rgCappedFetchSignal.start()
                        let rgDataDisposable = rgDisplaySignal.start(next: subscriber.putNext, error: subscriber.putError, completed: subscriber.putCompletion)
                        return ActionDisposable {
                            rgDataDisposable.dispose()
                            rgFetchDisposable.dispose()
                        }
                    }
                }
                return rgDisplaySignal
            }
        }
        |> distinctUntilChanged(isEqual: { lhs, rhs in
            if (lhs._0 == nil && lhs._1 == nil) && (rhs._0 == nil && rhs._1 == nil) {
                return true
            } else {
                return false
            }
        })
        
        return signal
    } else if let decodedThumbnailData = photoReference.media.immediateThumbnailData.flatMap(decodeTinyThumbnail) {
        return .single(Tuple(decodedThumbnailData, nil, .blurred, false))
    } else {
        return .never()
    }
}

public func chatMessageFileDatas(account: Account, userLocation: MediaResourceUserLocation, fileReference: FileMediaReference, pathExtension: String? = nil, progressive: Bool = false, fetched: Bool = false) -> Signal<Tuple3<Data?, String?, Bool>, NoError> {
    let thumbnailResource = fetched ? nil : smallestImageRepresentation(fileReference.media.previewRepresentations)?.resource
    let fullSizeResource = fileReference.media.resource
    
    let maybeFullSize = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(fullSizeResource), pathExtension: pathExtension)
    let decodedThumbnailData = fileReference.media.immediateThumbnailData.flatMap(decodeTinyThumbnail)
    
    let signal = maybeFullSize
    |> take(1)
    |> mapToSignal { maybeData -> Signal<Tuple3<Data?, String?, Bool>, NoError> in
        if maybeData.isComplete {
            return .single(Tuple(nil, maybeData.path, true))
        } else {
            let fetchedThumbnail: Signal<FetchResourceSourceType, FetchResourceError>
            if !fetched, let _ = decodedThumbnailData {
                fetchedThumbnail = .single(.local)
            } else if let thumbnailResource = thumbnailResource {
                fetchedThumbnail = TelegramEngine(account: account).resources.fetch(reference: fileReference.resourceReference(thumbnailResource), userLocation: userLocation, userContentType: MediaResourceUserContentType(file: fileReference.media), statsCategory: statsCategoryForFileWithAttributes(fileReference.media.attributes))
            } else {
                fetchedThumbnail = .complete()
            }
            
            let thumbnail: Signal<Data?, NoError>
            if !fetched, let decodedThumbnailData = decodedThumbnailData {
                thumbnail = .single(decodedThumbnailData)
            } else if let thumbnailResource = thumbnailResource {
                thumbnail = Signal { subscriber in
                    let fetchedDisposable = fetchedThumbnail.start()
                    let thumbnailDisposable = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(thumbnailResource), pathExtension: pathExtension).start(next: { next in
                        if next.availableSize != 0, let data = try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []) {
                            subscriber.putNext(data)
                        } else {
                            subscriber.putNext(nil)
                        }
                    }, error: subscriber.putError, completed: subscriber.putCompletion)
                    
                    return ActionDisposable {
                        fetchedDisposable.dispose()
                        thumbnailDisposable.dispose()
                    }
                }
            } else {
                thumbnail = .single(nil)
            }
            
            let fullSizeDataAndPath = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(fullSizeResource), waitUntilFetchStatus: false, incremental: progressive) |> map { next -> Tuple2<String?, Bool> in
                return Tuple(next.availableSize == 0 ? nil : next.path, next.isComplete)
            }
            
            return thumbnail
            |> mapToSignal { thumbnailData in
                return fullSizeDataAndPath
                |> map { value -> Tuple3<Data?, String?, Bool> in
                    return Tuple3<Data?, String?, Bool>(thumbnailData, value._0, value._1)
                }
            }
        }
    }
    |> filter({ $0._0 != nil || $0._1 != nil })
    
    return signal
}

private let thumbnailGenerationMimeTypes: Set<String> = Set([
    "image/jpeg",
    "image/jpg",
    "image/png",
    "image/gif",
    "image/heic"
])

private func chatMessageImageFileThumbnailDatas(account: Account, userLocation: MediaResourceUserLocation, fileReference: FileMediaReference, pathExtension: String? = nil, progressive: Bool = false, autoFetchFullSizeThumbnail: Bool = false) -> Signal<Tuple3<Data?, String?, Bool>, NoError> {
    let thumbnailRepresentation = smallestImageRepresentation(fileReference.media.previewRepresentations)
    let thumbnailResource = thumbnailRepresentation?.resource
    let decodedThumbnailData = fileReference.media.immediateThumbnailData.flatMap(decodeTinyThumbnail)
    
    if !thumbnailGenerationMimeTypes.contains(fileReference.media.mimeType) {
        if let decodedThumbnailData = decodedThumbnailData {
            if autoFetchFullSizeThumbnail, let thumbnailRepresentation = thumbnailRepresentation, (thumbnailRepresentation.dimensions.width > 200 || thumbnailRepresentation.dimensions.height > 200) {
                return Signal { subscriber in
                    let fetchedDisposable = TelegramEngine(account: account).resources.fetch(reference: fileReference.resourceReference(thumbnailRepresentation.resource), userLocation: userLocation, userContentType: MediaResourceUserContentType(file: fileReference.media), statsCategory: .video).start()
                    let thumbnailDisposable = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(thumbnailRepresentation.resource), attemptSynchronously: false).start(next: { next in
                        let data: Data? = next.availableSize == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: [])
                        subscriber.putNext(Tuple(data ?? decodedThumbnailData, nil, false))
                    }, error: subscriber.putError, completed: subscriber.putCompletion)
                    
                    return ActionDisposable {
                        fetchedDisposable.dispose()
                        thumbnailDisposable.dispose()
                    }
                }
            } else {
                return .single(Tuple(decodedThumbnailData, nil, false))
            }
        } else if let thumbnailResource = thumbnailResource {
            let fetchedThumbnail: Signal<FetchResourceSourceType, FetchResourceError> = TelegramEngine(account: account).resources.fetch(reference: fileReference.resourceReference(thumbnailResource), userLocation: userLocation, userContentType: MediaResourceUserContentType(file: fileReference.media))
            return Signal { subscriber in
                let fetchedDisposable = fetchedThumbnail.start()
                let thumbnailDisposable = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(thumbnailResource), pathExtension: pathExtension).start(next: { next in
                    if next.availableSize != 0, let data = try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []) {
                        subscriber.putNext(Tuple(data, nil, false))
                    } else {
                        subscriber.putNext(Tuple(nil, nil, false))
                    }
                }, error: subscriber.putError, completed: subscriber.putCompletion)
                
                return ActionDisposable {
                    fetchedDisposable.dispose()
                    thumbnailDisposable.dispose()
                }
            }
        } else {
            return .single(Tuple(nil, nil, false))
        }
    }
    
    let fullSizeResource: MediaResource = fileReference.media.resource
    
    let maybeFullSize = TelegramEngine(account: account).resources.cachedRepresentation(resource: EngineMediaResource(fullSizeResource), representation: CachedScaledImageRepresentation(size: CGSize(width: 180.0, height: 180.0), mode: .aspectFit), complete: false, fetch: false)
    let fetchedFullSize = TelegramEngine(account: account).resources.cachedRepresentation(resource: EngineMediaResource(fullSizeResource), representation: CachedScaledImageRepresentation(size: CGSize(width: 180.0, height: 180.0), mode: .aspectFit), complete: false, fetch: true)
    
    let signal = maybeFullSize
    |> take(1)
    |> mapToSignal { maybeData -> Signal<Tuple3<Data?, String?, Bool>, NoError> in
        if maybeData.isComplete {
            return .single(Tuple(nil, maybeData.path, true))
        } else {
            let fetchedThumbnail: Signal<FetchResourceSourceType, FetchResourceError>
            if let _ = fileReference.media.immediateThumbnailData {
                fetchedThumbnail = .complete()
            } else if let thumbnailResource = thumbnailResource {
                fetchedThumbnail = TelegramEngine(account: account).resources.fetch(reference: fileReference.resourceReference(thumbnailResource), userLocation: userLocation, userContentType: MediaResourceUserContentType(file: fileReference.media))
            } else {
                fetchedThumbnail = .complete()
            }
            
            let thumbnail: Signal<Data?, NoError>
            if let decodedThumbnailData = decodedThumbnailData {
                thumbnail = .single(decodedThumbnailData)
            } else if let thumbnailResource = thumbnailResource {
                thumbnail = Signal { subscriber in
                    let fetchedDisposable = fetchedThumbnail.start()
                    let thumbnailDisposable = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(thumbnailResource), pathExtension: pathExtension).start(next: { next in
                        if next.availableSize != 0, let data = try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []) {
                            subscriber.putNext(data)
                        } else {
                            subscriber.putNext(nil)
                        }
                    }, error: subscriber.putError, completed: subscriber.putCompletion)
                    
                    return ActionDisposable {
                        fetchedDisposable.dispose()
                        thumbnailDisposable.dispose()
                    }
                }
            } else {
                thumbnail = .single(nil)
            }
            
            let fullSizeDataAndPath = fetchedFullSize
            |> map { next -> Tuple2<String?, Bool>in
                return Tuple(next.availableSize == 0 ? nil : next.path, next.isComplete)
            }
            
            return thumbnail
            |> mapToSignal { thumbnailData in
                return fullSizeDataAndPath
                |> map { value in
                    return Tuple(thumbnailData, value._0, value._1)
                }
            }
        }
    } |> filter({ $0._0 != nil || $0._1 != nil })
    
    return signal
}

// A fetch waits for the server for as long as it takes, but a range fetch turns a failure into completion and stops.
// A failure is never terminal: while the range still has bytes missing when the fetch ends, the fetch is started
// again after 2 s, 4 s, 6 s, … at most 30 s.
public func fetchedResourceRangeUntilOnDisk(mediaBox: MediaBox, resource: MediaResource, range: Range<Int64>, fetch: Signal<FetchResourceSourceType, FetchResourceError>) -> Signal<Never, NoError> {
    let isOnDisk: Signal<Never, FetchResourceError> = mediaBox.resourceRangesStatus(resource)
    |> take(1)
    |> castError(FetchResourceError.self)
    |> mapToSignal { ranges -> Signal<Never, FetchResourceError> in
        return ranges.isSuperset(of: RangeSet(range)) ? .complete() : .fail(.generic)
    }
    return (fetch |> ignoreValues |> then(isOnDisk))
    |> retry(2.0, maxDelay: 30.0, onQueue: Queue.concurrentDefaultQueue())
}

private func fileQualityPreloadData(postbox: Postbox, playlistFile: FileMediaReference, videoFile: FileMediaReference, userLocation: MediaResourceUserLocation, autofetchPlaylist: Bool, isOnce: Bool) -> Signal<(FileMediaReference, Range<Int64>)?, NoError> {
    let playlistData: Signal<Range<Int64>?, NoError> = Signal { subscriber in
        var fetchDisposable: Disposable?
        if autofetchPlaylist {
            // A failure is never terminal: a failed fetch is started again after 2 s, 4 s, 6 s, … at most 30 s.
            fetchDisposable = (freeMediaFileResourceInteractiveFetched(postbox: postbox, userLocation: userLocation, fileReference: playlistFile, resource: playlistFile.media.resource)
            |> retry(2.0, maxDelay: 30.0, onQueue: Queue.concurrentDefaultQueue())).start()
        }
        let dataDisposable = postbox.mediaBox.resourceData(playlistFile.media.resource).start(next: { data in
            if !data.complete {
                if isOnce {
                    subscriber.putNext(nil)
                    subscriber.putCompletion()
                }
                return
            }
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: data.path)), let text = String(data: data, encoding: .utf8), let playlist = try? HLSMediaPlaylist.parse(text) else {
                subscriber.putNext(nil)
                subscriber.putCompletion()
                return
            }
            subscriber.putNext(playlist.firstFrameRange())
            subscriber.putCompletion()
        })
        
        return ActionDisposable {
            fetchDisposable?.dispose()
            dataDisposable.dispose()
        }
    }
    
    return playlistData
    |> map { range -> (FileMediaReference, Range<Int64>)? in
        guard let range else {
            return nil
        }
        return (videoFile, range)
    }
}

private func minimizedHLSQuality(hlsFiles: [(playlist: TelegramMediaFile, video: TelegramMediaFile)]) -> (playlist: TelegramMediaFile, file: TelegramMediaFile)? {
    let sortedQualities = hlsFiles
    for (playlist, video) in sortedQualities {
        guard let dimensions = video.dimensions else {
            continue
        }
        
        if max(dimensions.width, dimensions.height) >= 600 {
            return (playlist, video)
        }
    }
    if let (playlist, video) = hlsFiles.first {
        return (playlist, video)
    }
    return nil
}

private func chatMessageVideoDatas(postbox: Postbox, userLocation: MediaResourceUserLocation, customUserContentType: MediaResourceUserContentType? = nil, fileReference: FileMediaReference, hlsFiles: [(playlist: TelegramMediaFile, video: TelegramMediaFile)] = [], previewSourceFileReference: FileMediaReference?, alternativeFileAndRange: Signal<(TelegramMediaFile, Range<Int64>), NoError>? = nil, thumbnailSize: Bool = false, onlyFullSize: Bool = false, useLargeThumbnail: Bool = false, synchronousLoad: Bool = false, autoFetchFullSizeThumbnail: Bool = false, forceThumbnail: Bool = false, preferredHLSQualityFileId: Int64? = nil, rgDisableHLSPreload: Bool = false) -> Signal<Tuple3<Data?, Tuple2<Data, String>?, Bool>, NoError> { //mycode
    //mycode 聊天里禁用 HLS 预加载（用不到，省流量和性能）：跳过下面的预加载抽帧，
    //走非 HLS 缩略图逻辑（服务器缩略图，没缓存时向服务器拉取）
    if !hlsFiles.isEmpty && !rgDisableHLSPreload {
        var possibleFiles: [TelegramMediaFile] = [fileReference.media]
        
        let filteredHlsFiles = hlsFiles.filter { hlsFile in
            guard let dimensions = hlsFile.video.dimensions else {
                return false
            }
            if !thumbnailSize && hlsFiles.count > 1 {
                if max(dimensions.width, dimensions.height) < 200 {
                    return false
                }
            }
            return true
        }
        
        for item in filteredHlsFiles {
            possibleFiles.append(item.video)
        }
        var possibleReadyFiles: [Signal<MediaResourceData, NoError>] = []
        for possibleFile in possibleFiles {
            if possibleFile.fileId == fileReference.media.fileId {
                possibleReadyFiles.append(
                    postbox.mediaBox.cachedResourceRepresentation(possibleFile.resource, representation: CachedVideoFirstFrameRepresentation(), complete: false, fetch: false, attemptSynchronously: synchronousLoad)
                    |> take(1)
                )
            } else {
                possibleReadyFiles.append(
                    postbox.mediaBox.cachedResourceRepresentation(possibleFile.resource, representation: CachedVideoPrefixFirstFrameRepresentation(prefixLength: 0), complete: false, fetch: false, attemptSynchronously: synchronousLoad)
                    |> take(1)
                )
            }
        }
        return combineLatest(possibleReadyFiles)
        |> mapToSignal { possibleReadyFiles -> Signal<Tuple3<Data?, Tuple2<Data, String>?, Bool>, NoError> in
            for possibleReadyFile in possibleReadyFiles {
                if possibleReadyFile.complete {
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: possibleReadyFile.path), options: .mappedIfSafe) {
                        return .single(Tuple(nil, Tuple(data, possibleReadyFile.path), true))
                    }
                }
            }

            let previewPrefixes: Signal<[(FileMediaReference, Range<Int64>)?], NoError> = combineLatest(hlsFiles.map { hlsFile in
                return fileQualityPreloadData(postbox: postbox, playlistFile: fileReference.withMedia(hlsFile.playlist), videoFile: fileReference.withMedia(hlsFile.video), userLocation: userLocation, autofetchPlaylist: false, isOnce: true)
                |> take(1)
            })

            let loadSignal = previewPrefixes
            |> mapToSignal { previewPrefixes -> Signal<Tuple3<Data?, Tuple2<Data, String>?, Bool>, NoError> in
                let possibleReadyPrefixes = previewPrefixes.compactMap { possiblePrefix -> Signal<MediaResourceData, NoError>? in
                    guard let possiblePrefix, possiblePrefix.1.lowerBound == 0 else {
                        return nil
                    }
                    
                    return postbox.mediaBox.cachedResourceRepresentation(possiblePrefix.0.media.resource, representation: CachedVideoPrefixFirstFrameRepresentation(prefixLength: Int32(possiblePrefix.1.upperBound)), complete: false, fetch: false, attemptSynchronously: synchronousLoad)
                    |> take(1)
                }

                return combineLatest(possibleReadyPrefixes)
                |> mapToSignal { possibleReadyPrefixes -> Signal<Tuple3<Data?, Tuple2<Data, String>?, Bool>, NoError> in
                    for possibleReadyPrefix in possibleReadyPrefixes {
                        if possibleReadyPrefix.complete {
                            if let data = try? Data(contentsOf: URL(fileURLWithPath: possibleReadyPrefix.path), options: .mappedIfSafe) {
                                return .single(Tuple(nil, Tuple(data, possibleReadyPrefix.path), true))
                            }
                        }
                    }

                    // The quality the chat preload fetches, when it runs, so the first frame comes from bytes it fetches
                    // anyway; else the smallest quality with a side of at least 600.
                    let preferred = preferredHLSQualityFileId.flatMap { id in
                        return hlsFiles.first(where: { $0.video.fileId.id == id }).map { (playlist: $0.playlist, file: $0.video) }
                    }
                    guard let (playlist, video) = preferred ?? minimizedHLSQuality(hlsFiles: hlsFiles) else {
                        return .single(Tuple(nil, nil, true))
                    }
                    
                    return fileQualityPreloadData(postbox: postbox, playlistFile: fileReference.withMedia(playlist), videoFile: fileReference.withMedia(video), userLocation: userLocation, autofetchPlaylist: true, isOnce: false)
                    |> mapToSignal { preloadData -> Signal<Tuple3<Data?, Tuple2<Data, String>?, Bool>, NoError> in
                        guard let preloadData else {
                            return .never()
                        }
                        return Signal { subscriber in
                            let fetchedFilePrefix = fetchedResourceRangeUntilOnDisk(mediaBox: postbox.mediaBox, resource: video.resource, range: preloadData.1, fetch: fetchedMediaResource(mediaBox: postbox.mediaBox, userLocation: userLocation, userContentType: .video, reference: fileReference.withMedia(video).resourceReference(video.resource), range: (preloadData.1, .default), statsCategory: .image)).start()
                            let fetchedFrame = postbox.mediaBox.cachedResourceRepresentation(preloadData.0.media.resource, representation: CachedVideoPrefixFirstFrameRepresentation(prefixLength: Int32(preloadData.1.upperBound)), complete: true, fetch: true, attemptSynchronously: false).start(next: { resourceData in
                                if resourceData.complete {
                                    if resourceData.complete {
                                        if let data = try? Data(contentsOf: URL(fileURLWithPath: resourceData.path), options: .mappedIfSafe) {
                                            subscriber.putNext(Tuple(nil, Tuple(data, resourceData.path), true))
                                            subscriber.putCompletion()
                                        }
                                    }
                                }
                            })
                            
                            return ActionDisposable {
                                fetchedFilePrefix.dispose()
                                fetchedFrame.dispose()
                            }
                        }
                    }
                }
            }
            
            var resultSignal: Signal<Tuple3<Data?, Tuple2<Data, String>?, Bool>, NoError> = .complete()
            if let decodedThumbnailData = fileReference.media.immediateThumbnailData.flatMap(decodeTinyThumbnail) {
                resultSignal = .single(Tuple(decodedThumbnailData, nil, false))
            }
            resultSignal = resultSignal |> then(loadSignal)
            
            return resultSignal
        }
    }
    
    let fullSizeResource = fileReference.media.resource
    var reducedSizeResource: MediaResource?
    if let videoThumbnail = fileReference.media.videoThumbnails.first {
        reducedSizeResource = videoThumbnail.resource
    }
    
    var previewSourceFullSizeResource: MediaResource?
    if let previewSourceFileReference {
        previewSourceFullSizeResource = previewSourceFileReference.media.resource
    }
    
    var thumbnailRepresentation: TelegramMediaImageRepresentation?
    if thumbnailRepresentation == nil {
        thumbnailRepresentation = useLargeThumbnail ? largestImageRepresentation(fileReference.media.previewRepresentations) : smallestImageRepresentation(fileReference.media.previewRepresentations)
    }
    
    let thumbnailResource = thumbnailRepresentation?.resource
    
    let maybePreviewSourceFullSize: Signal<MediaResourceData, NoError>
    if let previewSourceFullSizeResource {
        maybePreviewSourceFullSize = postbox.mediaBox.cachedResourceRepresentation(previewSourceFullSizeResource, representation: thumbnailSize ? CachedScaledVideoFirstFrameRepresentation(size: CGSize(width: 160.0, height: 160.0)) : CachedVideoFirstFrameRepresentation(), complete: false, fetch: false, attemptSynchronously: synchronousLoad)
    } else {
        maybePreviewSourceFullSize = .single(MediaResourceData(path: "", offset: 0, size: 0, complete: false))
    }
    
    let maybeFullSize = postbox.mediaBox.cachedResourceRepresentation(fullSizeResource, representation: thumbnailSize ? CachedScaledVideoFirstFrameRepresentation(size: CGSize(width: 160.0, height: 160.0)) : CachedVideoFirstFrameRepresentation(), complete: false, fetch: false, attemptSynchronously: synchronousLoad)
    
    let fetchedFullSize = postbox.mediaBox.cachedResourceRepresentation(fullSizeResource, representation: thumbnailSize ? CachedScaledVideoFirstFrameRepresentation(size: CGSize(width: 160.0, height: 160.0)) : CachedVideoFirstFrameRepresentation(), complete: false, fetch: !rgDisableHLSPreload, attemptSynchronously: synchronousLoad) //mycode 不为 HLS 缩略图下载原始文件前缀
    var fetchedReducedSize: Signal<MediaResourceData, NoError> = .single(MediaResourceData(path: "", offset: 0, size: 0, complete: false))
    if let reducedSizeResource = reducedSizeResource {
        fetchedReducedSize = postbox.mediaBox.cachedResourceRepresentation(reducedSizeResource, representation: thumbnailSize ? CachedScaledVideoFirstFrameRepresentation(size: CGSize(width: 160.0, height: 160.0)) : CachedVideoFirstFrameRepresentation(), complete: false, fetch: !rgDisableHLSPreload, attemptSynchronously: synchronousLoad) //mycode
    }
    
    let signal = combineLatest(
        maybePreviewSourceFullSize,
        maybeFullSize
    )
    |> map { maybePreviewSourceFullSize, maybeFullSize -> MediaResourceData in
        if maybePreviewSourceFullSize.complete {
            return maybePreviewSourceFullSize
        } else {
            return maybeFullSize
        }
    }
    |> take(1)
    |> mapToSignal { maybeData -> Signal<Tuple3<Data?, Tuple2<Data, String>?, Bool>, NoError> in
        if maybeData.complete && !forceThumbnail {
            let loadedData: Data? = try? Data(contentsOf: URL(fileURLWithPath: maybeData.path), options: [])
            return .single(Tuple(nil, loadedData == nil ? nil : Tuple(loadedData!, maybeData.path), true))
        } else {
            let thumbnail: Signal<Data?, NoError>
            if onlyFullSize {
                thumbnail = .single(nil)
            } else if let decodedThumbnailData = fileReference.media.immediateThumbnailData.flatMap(decodeTinyThumbnail) {
                if autoFetchFullSizeThumbnail, let thumbnailRepresentation = thumbnailRepresentation, (thumbnailRepresentation.dimensions.width > 200 || thumbnailRepresentation.dimensions.height > 200) {
                    thumbnail = Signal { subscriber in
                        let fetchedDisposable = fetchedMediaResource(mediaBox: postbox.mediaBox, userLocation: userLocation, userContentType: customUserContentType ?? MediaResourceUserContentType(file: fileReference.media), reference: fileReference.resourceReference(thumbnailRepresentation.resource), statsCategory: .video).start()
                        let thumbnailDisposable = postbox.mediaBox.resourceData(thumbnailRepresentation.resource, attemptSynchronously: synchronousLoad).start(next: { next in
                            let data: Data? = next.size == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: [])
                            if let data {
                                subscriber.putNext(data)
                            } else {
                                subscriber.putNext(decodedThumbnailData)
                            }
                        }, error: subscriber.putError, completed: subscriber.putCompletion)
                        
                        return ActionDisposable {
                            fetchedDisposable.dispose()
                            thumbnailDisposable.dispose()
                        }
                    }
                } else {
                    thumbnail = .single(decodedThumbnailData)
                }
            } else if let thumbnailResource = thumbnailResource {
                if autoFetchFullSizeThumbnail, let thumbnailRepresentation = thumbnailRepresentation, (thumbnailRepresentation.dimensions.width > 200 || thumbnailRepresentation.dimensions.height > 200) {
                    thumbnail = Signal { subscriber in
                        let fetchedDisposable = fetchedMediaResource(mediaBox: postbox.mediaBox, userLocation: userLocation, userContentType: customUserContentType ?? MediaResourceUserContentType(file: fileReference.media), reference: fileReference.resourceReference(thumbnailRepresentation.resource), statsCategory: .video).start()
                        let thumbnailDisposable = postbox.mediaBox.resourceData(thumbnailRepresentation.resource, attemptSynchronously: synchronousLoad).start(next: { next in
                            let data: Data? = next.size == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: [])
                            if let data {
                                subscriber.putNext(data)
                            } else {
                                subscriber.putNext(nil)
                            }
                        }, error: subscriber.putError, completed: subscriber.putCompletion)
                        
                        return ActionDisposable {
                            fetchedDisposable.dispose()
                            thumbnailDisposable.dispose()
                        }
                    }
                } else {
                    thumbnail = Signal { subscriber in
                        let fetchedDisposable = fetchedMediaResource(mediaBox: postbox.mediaBox, userLocation: userLocation, userContentType: customUserContentType ?? MediaResourceUserContentType(file: fileReference.media), reference: fileReference.resourceReference(thumbnailResource), statsCategory: .video).start()
                        let thumbnailDisposable = postbox.mediaBox.resourceData(thumbnailResource, attemptSynchronously: synchronousLoad).start(next: { next in
                            subscriber.putNext(next.size == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []))
                        }, error: subscriber.putError, completed: subscriber.putCompletion)
                        
                        return ActionDisposable {
                            fetchedDisposable.dispose()
                            thumbnailDisposable.dispose()
                        }
                    }
                }
            } else {
                thumbnail = .single(nil)
            }
            
            let fullSizeDataAndPath = Signal<MediaResourceData, NoError> { subscriber in
                let dataDisposable = fetchedFullSize.start(next: { next in
                    subscriber.putNext(next)
                }, completed: {
                    subscriber.putCompletion()
                })
                //let fetchedDisposable = fetchedPartialVideoThumbnailData(postbox: postbox, fileReference: fileReference).start()
                return ActionDisposable {
                    dataDisposable.dispose()
                    //fetchedDisposable.dispose()
                }
            }
            |> map { next -> Tuple2<Tuple2<Data, String>?, Bool> in
                let data = next.size == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: .mappedIfSafe)
                return Tuple(data == nil ? nil : Tuple(data!, next.path), next.complete)
            }
            
            let reducedSizeDataAndPath = Signal<MediaResourceData, NoError> { subscriber in
                let dataDisposable = fetchedReducedSize.start(next: { next in
                    subscriber.putNext(next)
                }, completed: {
                    subscriber.putCompletion()
                })
                return ActionDisposable {
                    dataDisposable.dispose()
                }
            }
            |> map { next -> Tuple2<Tuple2<Data, String>?, Bool> in
                let data = next.size == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: .mappedIfSafe)
                return Tuple(data == nil ? nil : Tuple(data!, next.path), next.complete)
            }
            
            return thumbnail
            |> mapToSignal { thumbnailData in
                if synchronousLoad, let thumbnailData = thumbnailData {
                    return .single(Tuple(thumbnailData, nil, false))
                    |> then(
                        combineLatest(fullSizeDataAndPath, reducedSizeDataAndPath)
                        |> map { fullSize, reducedSize in
                            if !fullSize._1 && reducedSize._1 {
                                return Tuple(thumbnailData, reducedSize._0, false)
                            }
                            return Tuple(thumbnailData, fullSize._0, fullSize._1)
                        }
                    )
                } else {
                    return combineLatest(fullSizeDataAndPath, reducedSizeDataAndPath)
                    |> map { fullSize, reducedSize in
                        if !fullSize._1 && reducedSize._1 {
                            return Tuple(thumbnailData, reducedSize._0, false)
                        }
                        return Tuple(thumbnailData, fullSize._0, fullSize._1)
                    }
                }
            }
        }
    } |> filter({
        if onlyFullSize {
            return $0._1 != nil || $0._2
        } else {
            return true//$0.0 != nil || $0.1 != nil || $0.2
        }
    })
    
    return signal
}

public func chatMessagePhoto(postbox: Postbox, userLocation: MediaResourceUserLocation, userContentType customUserContentType: MediaResourceUserContentType? = nil, photoReference: ImageMediaReference, synchronousLoad: Bool = false, highQuality: Bool = false, rgThumbnailMaxDimension: Int? = nil, rgThumbnailProgressiveMaxKB: Int? = nil, rgThumbnailAllowOverLimitLowest: Bool? = nil, rgBypassPhotoLimit: Bool = false, rgCacheClearHandledExternally: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    // mycode 默认受限制总门管：没传 rg 参数现读设置只拉所选档，0,0 只读本地，
    // 例外调用（Story/视频封面/画廊/壁纸等）显式传 rgBypassPhotoLimit
    return chatMessagePhotoInternal(photoData: chatMessagePhotoDatas(postbox: postbox, userLocation: userLocation, customUserContentType: customUserContentType, photoReference: photoReference, tryAdditionalRepresentations: true, synchronousLoad: synchronousLoad, rgThumbnailMaxDimension: rgThumbnailMaxDimension, rgThumbnailProgressiveMaxKB: rgThumbnailProgressiveMaxKB, rgThumbnailAllowOverLimitLowest: rgThumbnailAllowOverLimitLowest, rgBypassPhotoLimit: rgBypassPhotoLimit, rgCacheClearHandledExternally: rgCacheClearHandledExternally), synchronousLoad: synchronousLoad)
    |> map { _, _, generate in
        return generate
    }
}

public func chatMessagePhoto(mediaBox: MediaBox, userLocation: MediaResourceUserLocation, userContentType customUserContentType: MediaResourceUserContentType? = nil, photoReference: ImageMediaReference, synchronousLoad: Bool = false, highQuality: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    return chatMessagePhotoInternal(photoData: chatMessagePhotoDatas(mediaBox: mediaBox, userLocation: userLocation, customUserContentType: customUserContentType, photoReference: photoReference, tryAdditionalRepresentations: true, synchronousLoad: synchronousLoad), synchronousLoad: synchronousLoad)
    |> map { _, _, generate in
        return generate
    }
}

public enum ChatMessagePhotoQuality {
    case none
    case blurred
    case medium
    case full
}

public func chatMessagePhotoInternal(photoData: Signal<Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, NoError>, synchronousLoad: Bool = false) -> Signal<(() -> CGSize?, ChatMessagePhotoQuality, (TransformImageArguments) -> DrawingContext?), NoError> {
    return photoData
    |> map { value in
        let thumbnailData = value._0
        let fullSizeData = value._1
        let quality = value._2
        let fullSizeComplete = value._3
        return ({
            return nil
        }, quality, { arguments in            
            let drawingRect = arguments.drawingRect
            var fittedSize = arguments.imageSize
            if abs(fittedSize.width - arguments.boundingSize.width).isLessThanOrEqualTo(CGFloat(1.0)) {
                fittedSize.width = arguments.boundingSize.width
            }
            if abs(fittedSize.height - arguments.boundingSize.height).isLessThanOrEqualTo(CGFloat(1.0)) {
                fittedSize.height = arguments.boundingSize.height
            }
            
            let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
            
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if let fullSizeData = fullSizeData {
                if fullSizeComplete {
                    let options = NSMutableDictionary()
                    options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                    if let imageSource = CGImageSourceCreateWithData(fullSizeData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                } else {
                    let imageSource = CGImageSourceCreateIncremental(nil)
                    CGImageSourceUpdateData(imageSource, fullSizeData as CFData, fullSizeComplete)
                    
                    let options = NSMutableDictionary()
                    options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                    if let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                }
            }
            
            var thumbnailImage: CGImage?
            if let thumbnailData = thumbnailData, let imageSource = CGImageSourceCreateWithData(thumbnailData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                thumbnailImage = image
            }
            
            if quality == .blurred && fullSizeImage != nil {
                thumbnailImage = fullSizeImage
                fullSizeImage = nil
            }
                        
            var blurredThumbnailImage: UIImage?
            if let thumbnailImage = thumbnailImage {
                let thumbnailSize = CGSize(width: thumbnailImage.width, height: thumbnailImage.height)
                
                // mycode 绘制模糊门槛与可用判定一致：长边大于 200 即不模糊，
                // 320×180 这类宽图下完直接清晰显示，不再要求宽高都大于 200
                if max(thumbnailSize.width, thumbnailSize.height) > 200.0 {
                    blurredThumbnailImage = UIImage(cgImage: thumbnailImage)
                } else {
                    let initialThumbnailContextFittingSize = fittedSize.fitted(CGSize(width: 90.0, height: 90.0))
                    
                    let thumbnailContextSize = thumbnailSize.aspectFitted(initialThumbnailContextFittingSize)
                    if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) {
                        thumbnailContext.withFlippedContext { c in
                            c.draw(thumbnailImage, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                        }
                        telegramFastBlurMore(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                        
                        var thumbnailContextFittingSize = CGSize(width: floor(arguments.drawingSize.width * 0.5), height: floor(arguments.drawingSize.width * 0.5))
                        if thumbnailContextFittingSize.width < 150.0 || thumbnailContextFittingSize.height < 150.0 {
                            thumbnailContextFittingSize = thumbnailContextFittingSize.aspectFilled(CGSize(width: 150.0, height: 150.0))
                        }
                        
                        if thumbnailContextFittingSize.width > thumbnailContextSize.width {
                            let additionalContextSize = thumbnailContextFittingSize
                            if let additionalBlurContext = DrawingContext(size: additionalContextSize, scale: 1.0) {
                                additionalBlurContext.withFlippedContext { c in
                                    c.interpolationQuality = .default
                                    if let image = thumbnailContext.generateImage()?.cgImage {
                                        c.draw(image, in: CGRect(origin: CGPoint(), size: additionalContextSize))
                                    }
                                }
                                imageFastBlur(Int32(additionalContextSize.width), Int32(additionalContextSize.height), Int32(additionalBlurContext.bytesPerRow), additionalBlurContext.bytes)
                                blurredThumbnailImage = additionalBlurContext.generateImage()
                            }
                        } else {
                            blurredThumbnailImage = thumbnailContext.generateImage()
                        }
                    }
                }
            }
            
            if let blurredThumbnailImage = blurredThumbnailImage, fullSizeImage == nil, arguments.corners.isEmpty {
                guard let context = DrawingContext(size: blurredThumbnailImage.size, scale: blurredThumbnailImage.scale, clear: true) else {
                    return nil
                }
                context.withFlippedContext { c in
                    c.setBlendMode(.copy)
                    if let cgImage = blurredThumbnailImage.cgImage {
                        c.interpolationQuality = .none
                        drawImage(context: c, image: cgImage, orientation: imageOrientation, in: CGRect(origin: CGPoint(), size: blurredThumbnailImage.size))
                        c.setBlendMode(.normal)
                    }
                }
                return context
            }
            
            guard let context = DrawingContext(size: arguments.drawingSize, scale: arguments.scale ?? 0.0, clear: true) else {
                return nil
            }
            
            context.withFlippedContext { c in
                c.setBlendMode(.copy)
                if thumbnailImage == nil && fullSizeImage == nil {
                    let color = arguments.emptyColor ?? UIColor.white
                    c.setFillColor(color.cgColor)
                    c.fill(drawingRect)
                } else {
                    if arguments.imageSize.width < arguments.boundingSize.width || arguments.imageSize.height < arguments.boundingSize.height {
                        let blurSourceImage = thumbnailImage ?? fullSizeImage
                        
                        if let fullSizeImage = blurSourceImage {
                            let thumbnailSize = CGSize(width: fullSizeImage.width, height: fullSizeImage.height)
                            
                            var sideBlurredImage: UIImage?
                            let initialThumbnailContextFittingSize = fittedSize.fitted(CGSize(width: 100.0, height: 100.0))
                            
                            let thumbnailContextSize = thumbnailSize.aspectFitted(initialThumbnailContextFittingSize)
                            guard let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) else {
                                return
                            }
                            thumbnailContext.withFlippedContext { c in
                                c.interpolationQuality = .none
                                c.draw(fullSizeImage, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                            }
                            imageFastBlur(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                            
                            var thumbnailContextFittingSize = CGSize(width: floor(arguments.drawingSize.width * 0.5), height: floor(arguments.drawingSize.width * 0.5))
                            if thumbnailContextFittingSize.width < 150.0 || thumbnailContextFittingSize.height < 150.0 {
                                thumbnailContextFittingSize = thumbnailContextFittingSize.aspectFilled(CGSize(width: 150.0, height: 150.0))
                            }
                            
                            if thumbnailContextFittingSize.width > thumbnailContextSize.width {
                                let additionalContextSize = thumbnailContextFittingSize
                                if let additionalBlurContext = DrawingContext(size: additionalContextSize, scale: 1.0) {
                                    additionalBlurContext.withFlippedContext { c in
                                        c.interpolationQuality = .default
                                        if let image = thumbnailContext.generateImage()?.cgImage {
                                            c.draw(image, in: CGRect(origin: CGPoint(), size: additionalContextSize))
                                        }
                                    }
                                    imageFastBlur(Int32(additionalContextSize.width), Int32(additionalContextSize.height), Int32(additionalBlurContext.bytesPerRow), additionalBlurContext.bytes)
                                    sideBlurredImage = additionalBlurContext.generateImage()
                                }
                            } else {
                                sideBlurredImage = thumbnailContext.generateImage()
                            }
                                
                                
                            if let blurredImage = sideBlurredImage {
                                let filledSize = thumbnailSize.aspectFilled(arguments.drawingRect.size)
                                c.interpolationQuality = .medium
                                c.draw(blurredImage.cgImage!, in: CGRect(origin: CGPoint(x:arguments.drawingRect.minX + (arguments.drawingRect.width - filledSize.width) / 2.0, y: arguments.drawingRect.minY + (arguments.drawingRect.height - filledSize.height) / 2.0), size: filledSize))
                                c.setBlendMode(.normal)
                                c.setFillColor((arguments.emptyColor ?? UIColor.white).withAlphaComponent(0.05).cgColor)
                                c.fill(arguments.drawingRect)
                                c.setBlendMode(.copy)
                            }
                        } else {
                            c.setFillColor((arguments.emptyColor ?? UIColor.white).cgColor)
                            c.fill(arguments.drawingRect)
                        }
                    }
                    
                    c.setBlendMode(.copy)
                    if let blurredThumbnailImage = blurredThumbnailImage, let cgImage = blurredThumbnailImage.cgImage {
                        c.interpolationQuality = .low
                        drawImage(context: c, image: cgImage, orientation: imageOrientation, in: fittedRect)
                        c.setBlendMode(.normal)
                    }
                    
                    if let fullSizeImage = fullSizeImage {
                        c.interpolationQuality = .medium
                        drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                    }
                }
            }
            
            addCorners(context, arguments: arguments)
            
            return context
        })
    }
}

// mycode 置顶/引用缩略图切图片设置立即作废旧拉取、按新设置重建，
// 不等节点复用或重进聊天；只改徽标全显不重建
private func chatMessagePhotoThumbnailDatas(account: Account, userLocation: MediaResourceUserLocation, photoReference: ImageMediaReference, onlyFullSize: Bool = false, forceThumbnail: Bool = false) -> Signal<Tuple3<(Data, Bool)?, Data?, Bool>, NoError> {
    return rgPhotoSettingsRebuildSignal()
    |> mapToSignal { _ -> Signal<Tuple3<(Data, Bool)?, Data?, Bool>, NoError> in
        return chatMessagePhotoThumbnailDatasInternal(account: account, userLocation: userLocation, photoReference: photoReference, onlyFullSize: onlyFullSize, forceThumbnail: forceThumbnail)
    }
}

private func chatMessagePhotoThumbnailDatasInternal(account: Account, userLocation: MediaResourceUserLocation, photoReference: ImageMediaReference, onlyFullSize: Bool = false, forceThumbnail: Bool = false) -> Signal<Tuple3<(Data, Bool)?, Data?, Bool>, NoError> {
    // mycode 置顶/引用缩略图同样受限制总门管，不再无门控拉最小档加 1280 档：
    // 剧透（forceThumbnail）只用内嵌预览，零下载也不读本地清晰图；
    // 限制开只拉所选档/段，所选档为空只读本地可用图和内嵌预览；
    // 关限制保持上游拉最小档加 1280 缩放图的原行为
    let rgEmbeddedThumbnailData = photoReference.media.immediateThumbnailData.flatMap(decodeTinyThumbnail)
    // mycode 显式标注元组类型，避免多处返回一起推断超时
    let rgEmbeddedTuple: Tuple3<(Data, Bool)?, Data?, Bool> = Tuple(rgEmbeddedThumbnailData.map { ($0, true) }, nil, false)
    if forceThumbnail {
        return .single(rgEmbeddedTuple)
    }
    if rgPhotoLimitEnabled {
        let rgCapped = rgCurrentCappedRepresentation(photoReference.media, rgThumbnailMaxDimension: nil, rgThumbnailProgressiveMaxKB: nil, rgThumbnailAllowOverLimitLowest: nil)
        // mycode 本地候选与所选档一起只读监听元数据挑档，挑中才读一档 Data，
        // 不再全档读 Data：达标候选认账显示且不下载，
        // 小于所选质量的候选只兜底显示、所选档照常下载，下完自动切换。
        // 无当前路线档不跨路线下载，只读本地候选和内嵌预览。
        // 元组依次是长边、字节数、是否渐进式、普通档路径、渐进式段
        var rgCandidateSignals: [Signal<(Int32, Int64, Bool, String?, Int64), NoError>] = []
        for representation in photoReference.media.representations where rgIsUsableRepresentation(representation) && !representation.progressiveSizes.contains(where: { $0 > 0 }) {
            let rgDimension = max(representation.dimensions.width, representation.dimensions.height)
            rgCandidateSignals.append(account.postbox.mediaBox.resourceData(representation.resource, option: .complete(waitUntilFetchStatus: false))
            |> distinctUntilChanged(isEqual: { lhs, rhs in lhs.complete == rhs.complete && lhs.size == rhs.size })
            |> map { next -> (Int32, Int64, Bool, String?, Int64) in
                if next.complete && next.size > 0 {
                    return (rgDimension, next.size, false, next.path, 0)
                }
                return (rgDimension, 0, false, nil, 0)
            })
        }
        let rgProgressiveRepresentation = rgProgressiveRepresentation(photoReference.media.representations)
        if let rgProgressiveRepresentation = rgProgressiveRepresentation, rgIsUsableRepresentation(rgProgressiveRepresentation) {
            let rgDimension = max(rgProgressiveRepresentation.dimensions.width, rgProgressiveRepresentation.dimensions.height)
            let rgBoundaries = rgUsableProgressiveBoundaries(rgProgressiveRepresentation)
            let rgTotalSize = rgProgressiveBoundaries(rgProgressiveRepresentation).last ?? 0
            if !rgBoundaries.isEmpty, rgTotalSize > 0 {
                // mycode 渐进式候选只订一条区间状态算最大已覆盖段，不逐段读 Data
                rgCandidateSignals.append(rgProgressivePrefixSignal(mediaBox: account.postbox.mediaBox, representation: rgProgressiveRepresentation, totalByteSize: rgTotalSize, seedBoundary: nil, synchronousLoad: false)
                |> map { rgPrefix -> (Int32, Int64, Bool, String?, Int64) in
                    let rgBestSize = rgBoundaries.filter({ $0 <= rgPrefix }).max() ?? 0
                    return (rgDimension, rgBestSize, true, nil, rgBestSize)
                })
            }
        }
        guard !rgCandidateSignals.isEmpty else {
            return .single(rgEmbeddedTuple)
        }
        let rgRouteIsProgressive = rgPhotoRoute == .progressive
        // mycode 拆成中间信号并显式标注类型，避免整条链一起推断超时
        let rgBestCandidateSignal: Signal<(Int32, Int64, Bool, String?, Int64)?, NoError> = combineLatest(rgCandidateSignals)
        |> map { candidates -> (Int32, Int64, Bool, String?, Int64)? in
            var rgBest: (Int32, Int64, Bool, String?, Int64)?
            for rgCandidate in candidates {
                guard rgCandidate.3 != nil || rgCandidate.4 > 0 else {
                    continue
                }
                if let current = rgBest {
                    // mycode 达标候选优先，再优先当前路线来源、长边和字节数
                    let rgCurrentMeets = rgPhotoCandidateMeetsSelected(dimension: current.0, byteSize: current.1, isProgressive: current.2, capped: rgCapped)
                    let rgCandidateMeets = rgPhotoCandidateMeetsSelected(dimension: rgCandidate.0, byteSize: rgCandidate.1, isProgressive: rgCandidate.2, capped: rgCapped)
                    if rgCurrentMeets && !rgCandidateMeets {
                        continue
                    }
                    if rgCurrentMeets == rgCandidateMeets {
                        let rgCurrentRoute = current.2 == rgRouteIsProgressive
                        let rgCandidateRoute = rgCandidate.2 == rgRouteIsProgressive
                        if rgCurrentRoute && !rgCandidateRoute {
                            continue
                        }
                        if rgCurrentRoute == rgCandidateRoute && (rgCandidate.0 < current.0 || (rgCandidate.0 == current.0 && rgCandidate.1 <= current.1)) {
                            continue
                        }
                    }
                }
                rgBest = rgCandidate
            }
            return rgBest
        }
        // mycode 挑中同一档不重复读 Data
        let rgDistinctBestCandidateSignal: Signal<(Int32, Int64, Bool, String?, Int64)?, NoError> = rgBestCandidateSignal
        |> distinctUntilChanged(isEqual: { lhs, rhs in
            return lhs?.0 == rhs?.0 && lhs?.1 == rhs?.1 && lhs?.2 == rhs?.2 && lhs?.3 == rhs?.3 && lhs?.4 == rhs?.4
        })
        let rgDataSignal: Signal<Tuple3<(Data, Bool)?, Data?, Bool>, NoError> = rgDistinctBestCandidateSignal
        |> mapToSignal { rgBest -> Signal<Tuple3<(Data, Bool)?, Data?, Bool>, NoError> in
            // mycode 只读挑中档的 Data，其余档只看过元数据；读不到退回内嵌预览
            guard let rgBest = rgBest else {
                return .single(rgEmbeddedTuple)
            }
            let rgMeetsSelected = rgPhotoCandidateMeetsSelected(dimension: rgBest.0, byteSize: rgBest.1, isProgressive: rgBest.2, capped: rgCapped)
            if let rgPath = rgBest.3 {
                if let rgData = try? Data(contentsOf: URL(fileURLWithPath: rgPath), options: []), !rgData.isEmpty {
                    return .single(Tuple(nil, rgData, rgMeetsSelected))
                }
                return .single(rgEmbeddedTuple)
            }
            if rgBest.4 > 0, let rgProgressiveRepresentation = rgProgressiveRepresentation {
                let rgTotalSize = rgProgressiveBoundaries(rgProgressiveRepresentation).last ?? rgBest.4
                return account.postbox.mediaBox.resourceData(rgProgressiveRepresentation.resource, size: rgTotalSize, in: 0 ..< rgBest.4, mode: .incremental, notifyAboutIncomplete: true)
                |> map { (data, _) -> Tuple3<(Data, Bool)?, Data?, Bool> in
                    if !data.isEmpty {
                        return Tuple(nil, data, rgMeetsSelected)
                    }
                    return rgEmbeddedTuple
                }
            }
            return .single(rgEmbeddedTuple)
        }
        // mycode 只拉所选档/段，已有达标本地候选时不重复拉
        if let rgCapped = rgCapped, !rgPhotoAutoDownloadIsAlreadyCached(mediaBox: account.postbox.mediaBox, photo: photoReference.media, capped: rgCapped) {
            let rgFetchSignal = fetchedMediaResource(mediaBox: account.postbox.mediaBox, userLocation: userLocation, userContentType: .image, reference: photoReference.resourceReference(rgCapped.representation.resource), range: rgCapped.range.map { ($0, .default) }, statsCategory: .image)
            return Signal { subscriber in
                let rgFetchDisposable = rgFetchSignal.start()
                let rgDataDisposable = rgDataSignal.start(next: subscriber.putNext, error: subscriber.putError, completed: subscriber.putCompletion)
                return ActionDisposable {
                    rgDataDisposable.dispose()
                    rgFetchDisposable.dispose()
                }
            }
        }
        return rgDataSignal
    }
    let fullRepresentationSize: CGSize = CGSize(width: 1280.0, height: 1280.0)
    if let smallestRepresentation = smallestImageRepresentation(photoReference.media.representations), let largestRepresentation = photoReference.media.representationForDisplayAtSize(PixelDimensions(width: Int32(fullRepresentationSize.width), height: Int32(fullRepresentationSize.height))) {
        let maybeFullSize = TelegramEngine(account: account).resources.cachedRepresentation(resource: EngineMediaResource(largestRepresentation.resource), representation: CachedScaledImageRepresentation(size: CGSize(width: 180.0, height: 180.0), mode: .aspectFit), complete: onlyFullSize, fetch: false)
        let fetchedFullSize = TelegramEngine(account: account).resources.cachedRepresentation(resource: EngineMediaResource(largestRepresentation.resource), representation: CachedScaledImageRepresentation(size: CGSize(width: 180.0, height: 180.0), mode: .aspectFit), complete: onlyFullSize, fetch: true)
        let signal = maybeFullSize
        |> take(1)
        |> mapToSignal { maybeData -> Signal<Tuple3<(Data, Bool)?, Data?, Bool>, NoError> in
            if maybeData.isComplete {
                let loadedData: Data? = try? Data(contentsOf: URL(fileURLWithPath: maybeData.path), options: [])
                return .single(Tuple(nil, loadedData, true))
            } else {
                let fetchedThumbnail = TelegramEngine(account: account).resources.fetch(reference: photoReference.resourceReference(smallestRepresentation.resource), userLocation: userLocation, userContentType: .image, statsCategory: .image)
                let thumbnail = Signal<(Data, Bool)?, NoError> { subscriber in
                    let fetchedDisposable = fetchedThumbnail.start()
                    let thumbnailDisposable = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(smallestRepresentation.resource)).start(next: { next in
                        if next.availableSize == 0 {
                            subscriber.putNext(nil)
                        } else if let data = try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []) {
                            subscriber.putNext((data, false))
                        } else {
                            subscriber.putNext(nil)
                        }
                    }, error: subscriber.putError, completed: subscriber.putCompletion)
                    return ActionDisposable {
                        fetchedDisposable.dispose()
                        thumbnailDisposable.dispose()
                    }
                }
                let fullSizeData: Signal<Tuple2<Data?, Bool>, NoError> = fetchedFullSize
                |> map { next -> Tuple2<Data?, Bool> in
                    return Tuple(next.availableSize == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []), next.isComplete)
                }
                return thumbnail
                |> mapToSignal { thumbnailData in
                    return fullSizeData
                    |> map { value in
                        return Tuple(thumbnailData, value._0, value._1)
                    }
                }
            }
        }
        |> filter({ $0._0 != nil || $0._1 != nil })
        return signal
    } else {
        return .never()
    }
}

public func chatMessagePhotoThumbnail(account: Account, userLocation: MediaResourceUserLocation, photoReference: ImageMediaReference, onlyFullSize: Bool = false, blurred: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    let signal = chatMessagePhotoThumbnailDatas(account: account, userLocation: userLocation, photoReference: photoReference, onlyFullSize: onlyFullSize, forceThumbnail: blurred)
    return signal
    |> map { value in
        let thumbnailData: Data? = value._0?.0
        let thumbnailIsBlurred: Bool = value._0?.1 ?? false
        let fullSizeData = value._1
        let fullSizeComplete = value._2
        return { arguments in
            guard let context = DrawingContext(size: arguments.drawingSize, scale: arguments.scale ?? 0.0, clear: true) else {
                return nil
            }
            
            let drawingRect = arguments.drawingRect
            var fittedSize = arguments.imageSize
            if abs(fittedSize.width - arguments.boundingSize.width).isLessThanOrEqualTo(CGFloat(1.0)) {
                fittedSize.width = arguments.boundingSize.width
            }
            if abs(fittedSize.height - arguments.boundingSize.height).isLessThanOrEqualTo(CGFloat(1.0)) {
                fittedSize.height = arguments.boundingSize.height
            }
            
            let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
            
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if let fullSizeData = fullSizeData, !blurred {
                if fullSizeComplete {
                    let options = NSMutableDictionary()
                    options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                    if let imageSource = CGImageSourceCreateWithData(fullSizeData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                } else {
                    let imageSource = CGImageSourceCreateIncremental(nil)
                    CGImageSourceUpdateData(imageSource, fullSizeData as CFData, fullSizeComplete)
                    
                    let options = NSMutableDictionary()
                    options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                    if let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                }
            }
            
            var thumbnailImage: CGImage?
            if let thumbnailData = thumbnailData, let imageSource = CGImageSourceCreateWithData(thumbnailData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                thumbnailImage = image
            }
            
            var blurredThumbnailImage: CGImage?
            if let thumbnailImage = thumbnailImage {
                if thumbnailIsBlurred || blurred {
                    let thumbnailSize = CGSize(width: thumbnailImage.width, height: thumbnailImage.height)
                    let thumbnailContextSize = thumbnailSize.aspectFitted(blurred ? CGSize(width: 50.0, height: 50.0) : CGSize(width: 150.0, height: 150.0))
                    if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) {
                        thumbnailContext.withFlippedContext { c in
                            c.interpolationQuality = .none
                            c.draw(thumbnailImage, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                        }
                        imageFastBlur(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                        
                        if blurred {
                            if !thumbnailIsBlurred {
                                telegramFastBlurMore(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                                telegramFastBlurMore(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                            }
                            imageFastBlur(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                            adjustSaturationInContext(context: thumbnailContext, saturation: 1.7)
                        }
                        
                        blurredThumbnailImage = thumbnailContext.generateImage()?.cgImage
                    }
                } else {
                    blurredThumbnailImage = thumbnailImage
                }
            }
            
            context.withFlippedContext { c in
                c.setBlendMode(.copy)
                if arguments.imageSize.width < arguments.boundingSize.width || arguments.imageSize.height < arguments.boundingSize.height {
                    c.setFillColor((arguments.emptyColor ?? UIColor.white).cgColor)
                    c.fill(arguments.drawingRect)
                }
                
                c.setBlendMode(.copy)
                if let blurredThumbnailImage {
                    c.interpolationQuality = .low
                    drawImage(context: c, image: blurredThumbnailImage, orientation: imageOrientation, in: fittedRect)
                    c.setBlendMode(.normal)
                }
                
                if let fullSizeImage = fullSizeImage {
                    c.interpolationQuality = .medium
                    drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                }
            }
            
            addCorners(context, arguments: arguments)
            
            return context
        }
    }
}

public func chatMessageVideoThumbnail(account: Account, userLocation: MediaResourceUserLocation, fileReference: FileMediaReference, blurred: Bool = false, synchronousLoads: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    let signal = chatMessageVideoDatas(postbox: account.postbox, userLocation: userLocation, fileReference: fileReference, previewSourceFileReference: nil, thumbnailSize: true, synchronousLoad: synchronousLoads, autoFetchFullSizeThumbnail: true, forceThumbnail: blurred)
    
    return signal
    |> map { value in
        let thumbnailData = value._0
        let fullSizeData = value._1
        let fullSizeComplete = value._2
        return { arguments in
            guard let context = DrawingContext(size: arguments.drawingSize, scale: arguments.scale ?? 0.0, clear: true) else {
                return nil
            }
            
            let drawingRect = arguments.drawingRect
            var fittedSize = arguments.imageSize
            if abs(fittedSize.width - arguments.boundingSize.width).isLessThanOrEqualTo(CGFloat(1.0)) {
                fittedSize.width = arguments.boundingSize.width
            }
            if abs(fittedSize.height - arguments.boundingSize.height).isLessThanOrEqualTo(CGFloat(1.0)) {
                fittedSize.height = arguments.boundingSize.height
            }
            
            if arguments.intrinsicInsets != UIEdgeInsets.zero {
                fittedSize.width -= arguments.intrinsicInsets.left + arguments.intrinsicInsets.right
                fittedSize.height -= arguments.intrinsicInsets.top + arguments.intrinsicInsets.bottom
            }
            
            let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
            
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if let fullSizeData = fullSizeData?._0, !blurred {
                if fullSizeComplete {
                    let options = NSMutableDictionary()
                    options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                    if let imageSource = CGImageSourceCreateWithData(fullSizeData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                } else {
                    let imageSource = CGImageSourceCreateIncremental(nil)
                    CGImageSourceUpdateData(imageSource, fullSizeData as CFData, fullSizeComplete)
                    
                    let options = NSMutableDictionary()
                    options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                    if let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                }
            }
            
            var thumbnailImage: CGImage?
            if let thumbnailData = thumbnailData, let imageSource = CGImageSourceCreateWithData(thumbnailData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                thumbnailImage = image
            }
            
            var blurredThumbnailImage: UIImage?
            if let thumbnailImage = thumbnailImage {
                if max(thumbnailImage.width, thumbnailImage.height) > 200 && !blurred {
                    blurredThumbnailImage = UIImage(cgImage: thumbnailImage)
                } else {
                    let thumbnailSize = CGSize(width: thumbnailImage.width, height: thumbnailImage.height)
                    let thumbnailContextSize = thumbnailSize.aspectFitted(blurred ? CGSize(width: 50.0, height: 50.0) : CGSize(width: 150.0, height: 150.0))
                    if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) {
                        thumbnailContext.withFlippedContext { c in
                            c.interpolationQuality = .none
                            c.draw(thumbnailImage, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                        }
                        imageFastBlur(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                        
                        if blurred {
                            imageFastBlur(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                            adjustSaturationInContext(context: thumbnailContext, saturation: 1.7)
                        }
                        
                        blurredThumbnailImage = thumbnailContext.generateImage()
                    }
                }
            }
            
            context.withFlippedContext { c in
                c.setBlendMode(.copy)
                if arguments.imageSize.width < arguments.boundingSize.width || arguments.imageSize.height < arguments.boundingSize.height {
                    c.setFillColor((arguments.emptyColor ?? UIColor.white).cgColor)
                    c.fill(arguments.drawingRect)
                }
                
                c.setBlendMode(.copy)
                if let blurredThumbnailImage = blurredThumbnailImage, let cgImage = blurredThumbnailImage.cgImage {
                    c.interpolationQuality = .low
                    drawImage(context: c, image: cgImage, orientation: imageOrientation, in: fittedRect)
                    c.setBlendMode(.normal)
                }
                
                if let fullSizeImage = fullSizeImage {
                    c.interpolationQuality = .medium
                    drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                }
            }
            
            addCorners(context, arguments: arguments)
            
            return context
        }
    }
}

public func chatSecretPhoto(account: Account, userLocation: MediaResourceUserLocation, photoReference: ImageMediaReference, ignoreFullSize: Bool = false, synchronousLoad: Bool = false, automaticFetch: Bool = true, rgBypassPhotoLimit: Bool = false, rgCacheClearHandledExternally: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    // mycode 保密图显示同样受限制总门管：限制开只拉所选档、所选档为空零拉取，
    // 不再兜底拉最小档；剧透遮罩传 automaticFetch 关，只读本地和内嵌预览；
    // Story 和视频封面的模糊图显式 bypass，保持原行为
    let signal = chatMessagePhotoDatas(postbox: account.postbox, userLocation: userLocation, photoReference: photoReference, synchronousLoad: synchronousLoad, forceThumbnail: ignoreFullSize, automaticFetch: automaticFetch, rgBypassPhotoLimit: rgBypassPhotoLimit, rgCacheClearHandledExternally: rgCacheClearHandledExternally)
    return signal
    |> map { value in
        let thumbnailData = value._0
        let fullSizeData = value._1
        let fullSizeComplete = value._3
        return { arguments in
            guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
                return nil
            }
            
            let drawingRect = arguments.drawingRect
            var fittedSize = arguments.imageSize
            if abs(fittedSize.width - arguments.boundingSize.width).isLessThanOrEqualTo(CGFloat(1.0)) {
                fittedSize.width = arguments.boundingSize.width
            }
            if abs(fittedSize.height - arguments.boundingSize.height).isLessThanOrEqualTo(CGFloat(1.0)) {
                fittedSize.height = arguments.boundingSize.height
            }
            
            let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
            
            var blurredImage: UIImage?
            
            if let fullSizeData = fullSizeData {
                if fullSizeComplete {
                    let options = NSMutableDictionary()
                    options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                    if let imageSource = CGImageSourceCreateWithData(fullSizeData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        let thumbnailSize = CGSize(width: image.width, height: image.height)
                        let thumbnailContextSize = thumbnailSize.aspectFilled(CGSize(width: 20.0, height: 20.0))
                        if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) {
                            thumbnailContext.withFlippedContext { c in
                                c.interpolationQuality = .none
                                c.draw(image, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                            }
                            imageFastBlur(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                            
                            let thumbnailContext2Size = thumbnailSize.aspectFitted(CGSize(width: 100.0, height: 100.0))
                            if let thumbnailContext2 = DrawingContext(size: thumbnailContext2Size, scale: 1.0) {
                                thumbnailContext2.withFlippedContext { c in
                                    c.interpolationQuality = .none
                                    if let image = thumbnailContext.generateImage()?.cgImage {
                                        c.draw(image, in: CGRect(origin: CGPoint(), size: thumbnailContext2Size))
                                    }
                                }
                                imageFastBlur(Int32(thumbnailContext2Size.width), Int32(thumbnailContext2Size.height), Int32(thumbnailContext2.bytesPerRow), thumbnailContext2.bytes)
                                
                                blurredImage = thumbnailContext2.generateImage()
                            }
                        }
                    }
                }
            }
            
            if blurredImage == nil {
                if let thumbnailData = thumbnailData, let imageSource = CGImageSourceCreateWithData(thumbnailData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                    let thumbnailSize = CGSize(width: image.width, height: image.height)
                    let thumbnailContextSize = thumbnailSize.aspectFilled(CGSize(width: 20.0, height: 20.0))
                    if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) {
                        thumbnailContext.withFlippedContext { c in
                            c.interpolationQuality = .none
                            c.draw(image, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                        }
                        imageFastBlur(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                        
                        let thumbnailContext2Size = thumbnailSize.aspectFitted(CGSize(width: 100.0, height: 100.0))
                        if let thumbnailContext2 = DrawingContext(size: thumbnailContext2Size, scale: 1.0) {
                            thumbnailContext2.withFlippedContext { c in
                                c.interpolationQuality = .none
                                if let image = thumbnailContext.generateImage()?.cgImage {
                                    c.draw(image, in: CGRect(origin: CGPoint(), size: thumbnailContext2Size))
                                }
                            }
                            imageFastBlur(Int32(thumbnailContext2Size.width), Int32(thumbnailContext2Size.height), Int32(thumbnailContext2.bytesPerRow), thumbnailContext2.bytes)
                            
                            blurredImage = thumbnailContext2.generateImage()
                        }
                    }
                }
            }
            
            context.withFlippedContext { c in
                c.setBlendMode(.copy)
                if arguments.imageSize.width < arguments.boundingSize.width || arguments.imageSize.height < arguments.boundingSize.height {
                    c.setFillColor((arguments.emptyColor ?? UIColor.white).cgColor)
                    c.fill(arguments.drawingRect)
                }
                
                c.setBlendMode(.copy)
                if let blurredImage = blurredImage, let cgImage = blurredImage.cgImage {
                    c.interpolationQuality = .low
                    drawImage(context: c, image: cgImage, orientation: .up, in: fittedRect)
                }
                
                if !arguments.insets.left.isEqual(to: 0.0) {
                    c.clear(CGRect(origin: CGPoint(), size: CGSize(width: arguments.insets.left, height: context.size.height)))
                }
                if !arguments.insets.right.isEqual(to: 0.0) {
                    c.clear(CGRect(origin: CGPoint(x: context.size.width - arguments.insets.right, y: 0.0), size: CGSize(width: arguments.insets.right, height: context.size.height)))
                }
            }
            
            adjustSaturationInContext(context: context, saturation: 1.7)
            
            addCorners(context, arguments: arguments)
            
            return context
        }
    }
}

public func adjustSaturationInContext(context: DrawingContext, saturation: CGFloat) {
    var buffer = vImage_Buffer()
    buffer.data = context.bytes
    buffer.width = UInt(context.size.width * context.scale)
    buffer.height = UInt(context.size.height * context.scale)
    buffer.rowBytes = context.bytesPerRow

    let divisor: Int32 = 0x1000

    let rwgt: CGFloat = 0.3086
    let gwgt: CGFloat = 0.6094
    let bwgt: CGFloat = 0.0820

    let adjustSaturation = saturation

    let a = (1.0 - adjustSaturation) * rwgt + adjustSaturation
    let b = (1.0 - adjustSaturation) * rwgt
    let c = (1.0 - adjustSaturation) * rwgt
    let d = (1.0 - adjustSaturation) * gwgt
    let e = (1.0 - adjustSaturation) * gwgt + adjustSaturation
    let f = (1.0 - adjustSaturation) * gwgt
    let g = (1.0 - adjustSaturation) * bwgt
    let h = (1.0 - adjustSaturation) * bwgt
    let i = (1.0 - adjustSaturation) * bwgt + adjustSaturation

    let satMatrix: [CGFloat] = [
        a, b, c, 0,
        d, e, f, 0,
        g, h, i, 0,
        0, 0, 0, 1
    ]

    var matrix: [Int16] = satMatrix.map { value in
        return Int16(value * CGFloat(divisor))
    }

    vImageMatrixMultiply_ARGB8888(&buffer, &buffer, &matrix, divisor, nil, nil, vImage_Flags(kvImageDoNotTile))
}

private func avatarGalleryThumbnailDatas(postbox: Postbox, representations: [ImageRepresentationWithReference], fullRepresentationSize: CGSize = CGSize(width: 1280.0, height: 1280.0), autoFetchFullSize: Bool = false, synchronousLoad: Bool) -> Signal<Tuple3<Data?, Data?, Bool>, NoError> {
    if let smallestRepresentation = smallestImageRepresentation(representations.map({ $0.representation })), let largestRepresentation = imageRepresentationLargerThan(representations.map({ $0.representation }), size: PixelDimensions(width: Int32(fullRepresentationSize.width), height: Int32(fullRepresentationSize.height))), let smallestIndex = representations.firstIndex(where: { $0.representation == smallestRepresentation }), let largestIndex = representations.firstIndex(where: { $0.representation == largestRepresentation }) {
        let maybeFullSize = postbox.mediaBox.resourceData(largestRepresentation.resource, attemptSynchronously: synchronousLoad)
        
        let signal = maybeFullSize
        |> take(1)
        |> mapToSignal { maybeData -> Signal<Tuple3<Data?, Data?, Bool>, NoError> in
            if maybeData.complete {
                let loadedData: Data? = try? Data(contentsOf: URL(fileURLWithPath: maybeData.path), options: [])
                return .single(Tuple(nil, loadedData, true))
            } else {
                let fetchedThumbnail = fetchedMediaResource(mediaBox: postbox.mediaBox, userLocation: .other, userContentType: .image, reference: representations[smallestIndex].reference, statsCategory: .image)
                let fetchedFullSize = fetchedMediaResource(mediaBox: postbox.mediaBox, userLocation: .other, userContentType: .image, reference: representations[largestIndex].reference, statsCategory: .image)
                
                let thumbnail = Signal<Data?, NoError> { subscriber in
                    let fetchedDisposable = fetchedThumbnail.start()
                    let thumbnailDisposable = postbox.mediaBox.resourceData(smallestRepresentation.resource).start(next: { next in
                        subscriber.putNext(next.size == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []))
                    }, error: subscriber.putError, completed: subscriber.putCompletion)
                    
                    return ActionDisposable {
                        fetchedDisposable.dispose()
                        thumbnailDisposable.dispose()
                    }
                }
                
                let fullSizeData: Signal<Tuple2<Data?, Bool>, NoError>
                
                if autoFetchFullSize {
                    fullSizeData = Signal<Tuple2<Data?, Bool>, NoError> { subscriber in
                        let fetchedFullSizeDisposable = fetchedFullSize.start()
                        let fullSizeDisposable = postbox.mediaBox.resourceData(largestRepresentation.resource).start(next: { next in
                            subscriber.putNext(Tuple(next.size == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []), next.complete))
                        }, error: subscriber.putError, completed: subscriber.putCompletion)
                        
                        return ActionDisposable {
                            fetchedFullSizeDisposable.dispose()
                            fullSizeDisposable.dispose()
                        }
                    }
                } else {
                    fullSizeData = postbox.mediaBox.resourceData(largestRepresentation.resource)
                    |> map { next -> Tuple2<Data?, Bool> in
                        return Tuple(next.size == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []), next.complete)
                    }
                }
                
                
                return thumbnail
                |> mapToSignal { thumbnailData in
                    return fullSizeData
                    |> map { value in
                        return Tuple(thumbnailData, value._0, value._1)
                    }
                }
            }
            } |> distinctUntilChanged(isEqual: { lhs, rhs in
                if (lhs._0 == nil && lhs._1 == nil) && (rhs._0 == nil && rhs._1 == nil) {
                    return true
                } else {
                    return false
                }
            })
        
        return signal
    } else {
        return .never()
    }
}

public func avatarGalleryThumbnailPhoto(account: Account, representations: [ImageRepresentationWithReference], synchronousLoad: Bool) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    let signal = avatarGalleryThumbnailDatas(postbox: account.postbox, representations: representations, fullRepresentationSize: CGSize(width: 127.0, height: 127.0), autoFetchFullSize: true, synchronousLoad: synchronousLoad)
    return signal
    |> map { value in
        let thumbnailData = value._0
        let fullSizeData = value._1
        let fullSizeComplete = value._2
        
        return { arguments in
            guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
                return nil
            }
            
            let drawingRect = arguments.drawingRect
            let fittedSize = arguments.imageSize.aspectFilled(arguments.boundingSize).fitted(arguments.imageSize)
            let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
            
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if let fullSizeData = fullSizeData {
                if fullSizeComplete {
                    let options = NSMutableDictionary()
                    options.setValue(max(fittedSize.width * context.scale, fittedSize.height * context.scale) as NSNumber, forKey: kCGImageSourceThumbnailMaxPixelSize as String)
                    options.setValue(true as NSNumber, forKey: kCGImageSourceCreateThumbnailFromImageAlways as String)
                    if let imageSource = CGImageSourceCreateWithData(fullSizeData as CFData, nil), let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                } else {
                    let imageSource = CGImageSourceCreateIncremental(nil)
                    CGImageSourceUpdateData(imageSource, fullSizeData as CFData, fullSizeComplete)
                    
                    let options = NSMutableDictionary()
                    options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                    if let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                }
            }
            
            var thumbnailImage: CGImage?
            if let thumbnailData = thumbnailData, let imageSource = CGImageSourceCreateWithData(thumbnailData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                thumbnailImage = image
            }
            
            var blurredThumbnailImage: UIImage?
            if let thumbnailImage = thumbnailImage {
                let thumbnailSize = CGSize(width: thumbnailImage.width, height: thumbnailImage.height)
                let thumbnailContextSize = thumbnailSize.aspectFitted(CGSize(width: 150.0, height: 150.0))
                if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) {
                    thumbnailContext.withFlippedContext { c in
                        c.interpolationQuality = .none
                        c.draw(thumbnailImage, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                    }
                    imageFastBlur(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                    
                    blurredThumbnailImage = thumbnailContext.generateImage()
                }
            }
            
            context.withFlippedContext { c in
                c.setBlendMode(.copy)
                if arguments.boundingSize != arguments.imageSize {
                    c.fill(arguments.drawingRect)
                }
                
                c.setBlendMode(.copy)
                if let blurredThumbnailImage = blurredThumbnailImage, let cgImage = blurredThumbnailImage.cgImage {
                    c.interpolationQuality = .low
                    drawImage(context: c, image: cgImage, orientation: imageOrientation, in: fittedRect)
                    c.setBlendMode(.normal)
                }
                
                if let fullSizeImage = fullSizeImage {
                    c.interpolationQuality = .medium
                    drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                }
            }
            
            addCorners(context, arguments: arguments)
            
            return context
        }
    }
}

// mycode 聊天列表 36pt 小预览退回旧口径：只读本地最小段或最小档和内嵌预览，
// 不扫盘判达标、不订阅全部档位、不拉所选档、不随图片设置重建。
// 渐进式只订最小分界段一条取图信号，所选段被聊天自动入口下完时它自然刷新；
// 普通图只订最小档一条完整状态。剧透态只用内嵌预览
private func rgChatListSmallPhotoDatas(mediaBox: MediaBox, photoReference: ImageMediaReference, blurred: Bool, synchronousLoad: Bool) -> Signal<Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool>, NoError> {
    let rgEmbeddedData = photoReference.media.immediateThumbnailData.flatMap(decodeTinyThumbnail)
    if blurred {
        return .single(Tuple(rgEmbeddedData, nil, .blurred, false))
    }
    if let rgProgressiveRepresentation = rgProgressiveRepresentation(photoReference.media.representations) {
        let rgBoundaries = rgProgressiveBoundaries(rgProgressiveRepresentation)
        if let rgFirstBoundary = rgBoundaries.first, let rgTotalSize = rgBoundaries.last, rgFirstBoundary > 0 {
            return mediaBox.resourceData(rgProgressiveRepresentation.resource, size: rgTotalSize, in: 0 ..< rgFirstBoundary, mode: .incremental, notifyAboutIncomplete: true, attemptSynchronously: synchronousLoad)
            |> map { (data, _) -> Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool> in
                if !data.isEmpty {
                    return Tuple(nil, data, .medium, false)
                }
                return Tuple(rgEmbeddedData, nil, .blurred, false)
            }
            |> distinctUntilChanged(isEqual: { lhs, rhs in lhs._1?.count == rhs._1?.count })
        }
    }
    if let rgSmallestRepresentation = smallestImageRepresentation(photoReference.media.representations) {
        return mediaBox.resourceData(rgSmallestRepresentation.resource, option: .complete(waitUntilFetchStatus: false), attemptSynchronously: synchronousLoad)
        |> distinctUntilChanged(isEqual: { lhs, rhs in lhs.complete == rhs.complete && lhs.size == rhs.size })
        |> map { data -> Tuple4<Data?, Data?, ChatMessagePhotoQuality, Bool> in
            if data.complete && data.size > 0, let rgData = try? Data(contentsOf: URL(fileURLWithPath: data.path), options: []), !rgData.isEmpty {
                return Tuple(nil, rgData, .medium, true)
            }
            return Tuple(rgEmbeddedData, nil, .blurred, false)
        }
    }
    return .single(Tuple(rgEmbeddedData, nil, .blurred, false))
}

// mycode 网格/搜索/存储缩略图切图片设置立即作废旧拉取、按新设置重建；聊天列表小预览除外；
// 例外调用（画廊/广告）不重建，只改徽标全显不重建
public func mediaGridMessagePhoto(account: Account, userLocation: MediaResourceUserLocation, photoReference: ImageMediaReference, fullRepresentationSize: CGSize = CGSize(width: 127.0, height: 127.0), blurred: Bool = false, synchronousLoad: Bool = false, automaticFetch: Bool = true, rgBypassPhotoLimit: Bool = false, rgChatListSmallPreview: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    // mycode 聊天列表小预览与图片设置无关，不订设置重建信号；其余调用默认保持旧签名和旧行为
    if rgBypassPhotoLimit || rgChatListSmallPreview {
        return mediaGridMessagePhotoInternal(account: account, userLocation: userLocation, photoReference: photoReference, fullRepresentationSize: fullRepresentationSize, blurred: blurred, synchronousLoad: synchronousLoad, automaticFetch: automaticFetch, rgBypassPhotoLimit: rgBypassPhotoLimit, rgChatListSmallPreview: rgChatListSmallPreview)
    }
    return rgPhotoSettingsRebuildSignal()
    |> mapToSignal { _ -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> in
        return mediaGridMessagePhotoInternal(account: account, userLocation: userLocation, photoReference: photoReference, fullRepresentationSize: fullRepresentationSize, blurred: blurred, synchronousLoad: synchronousLoad, automaticFetch: automaticFetch, rgBypassPhotoLimit: rgBypassPhotoLimit, rgChatListSmallPreview: rgChatListSmallPreview)
    }
}

private func mediaGridMessagePhotoInternal(account: Account, userLocation: MediaResourceUserLocation, photoReference: ImageMediaReference, fullRepresentationSize: CGSize = CGSize(width: 127.0, height: 127.0), blurred: Bool = false, synchronousLoad: Bool = false, automaticFetch: Bool = true, rgBypassPhotoLimit: Bool = false, rgChatListSmallPreview: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    let useMiniThumbnailIfAvailable: Bool = fullRepresentationSize.width < 40.0
    var updatedFullRepresentationSize = fullRepresentationSize
    if useMiniThumbnailIfAvailable, let largest = largestImageRepresentation(photoReference.media.representations) {
        if rgProgressiveRepresentation(photoReference.media.representations) == nil { // mycode 单分界点也按渐进式，不放大取图尺寸
            updatedFullRepresentationSize = largest.dimensions.cgSize
        }
    }
    // mycode 资料页网格、搜索、存储等其余 mediaGrid 调用不传小预览标记，行为不变；
    // 网格/搜索/存储缩略图纳入图片限制：限制开时只拉路线所选档/段，
    // 所选档为空零下载；显示层传 0,0 只读本地，拉取只由这里一份所选档任务负责。
    // automaticFetch 关（存储页）零下载；剧透模糊态零下载，只读本地和内嵌预览，
    // 不在遮罩底下把清晰图拉下来。关闭限制保持原行为，例外调用显式 bypass
    let rgLimitEnabled = RGSimpleSettings.shared.photoAutoDownloadLimitEnabled && !rgBypassPhotoLimit && !rgChatListSmallPreview // mycode 小预览不扫盘不拉所选档
    var rgFetchSignal: Signal<FetchResourceSourceType, FetchResourceError>?
    if rgLimitEnabled && automaticFetch && !blurred, let capped = rgCurrentCappedRepresentation(photoReference.media, rgThumbnailMaxDimension: nil, rgThumbnailProgressiveMaxKB: nil, rgThumbnailAllowOverLimitLowest: nil), !rgPhotoAutoDownloadIsAlreadyCached(mediaBox: account.postbox.mediaBox, photo: photoReference.media, capped: capped) {
        rgFetchSignal = fetchedMediaResource(mediaBox: account.postbox.mediaBox, userLocation: userLocation, userContentType: .image, reference: photoReference.resourceReference(capped.representation.resource), range: capped.range.map { ($0, .default) }, statsCategory: .image)
    }
    let signal = rgChatListSmallPreview ? rgChatListSmallPhotoDatas(mediaBox: account.postbox.mediaBox, photoReference: photoReference, blurred: blurred, synchronousLoad: synchronousLoad) : chatMessagePhotoDatas(postbox: account.postbox, userLocation: userLocation, photoReference: photoReference, fullRepresentationSize: updatedFullRepresentationSize, autoFetchFullSize: !rgLimitEnabled, tryAdditionalRepresentations: true, synchronousLoad: synchronousLoad, useMiniThumbnailIfAvailable: useMiniThumbnailIfAvailable, forceThumbnail: blurred, automaticFetch: automaticFetch && !blurred, rgThumbnailMaxDimension: rgLimitEnabled ? 0 : nil, rgThumbnailProgressiveMaxKB: rgLimitEnabled ? 0 : nil, rgBypassPhotoLimit: rgBypassPhotoLimit)
    
    let mappedSignal = signal
    |> map { value -> (TransformImageArguments) -> DrawingContext? in
        let thumbnailData = value._0
        let fullSizeData = value._1
        let fullSizeComplete = value._3
        return { (arguments: TransformImageArguments) -> DrawingContext? in
            guard let context = DrawingContext(size: arguments.drawingSize, opaque: arguments.corners.isEmpty && arguments.intrinsicInsets == .zero, clear: true) else {
                return nil
            }
            
            let drawingRect = arguments.drawingRect
            let fittedSize = arguments.imageSize.aspectFilled(arguments.boundingSize).fitted(arguments.imageSize)
            let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
            
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if let fullSizeData = fullSizeData {
                if fullSizeComplete {
                    let options = NSMutableDictionary()
                    options.setValue(400 as NSNumber, forKey: kCGImageSourceThumbnailMaxPixelSize as String)
                    options.setValue(true as NSNumber, forKey: kCGImageSourceCreateThumbnailFromImageAlways as String)
                    if let imageSource = CGImageSourceCreateWithData(fullSizeData as CFData, nil), let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                } else {
                    let imageSource = CGImageSourceCreateIncremental(nil)
                    CGImageSourceUpdateData(imageSource, fullSizeData as CFData, fullSizeComplete)
                    
                    let options = NSMutableDictionary()
                    options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                    if let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                }
            }
            
            var thumbnailImage: CGImage?
            if let thumbnailData = thumbnailData, let imageSource = CGImageSourceCreateWithData(thumbnailData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                thumbnailImage = image
            }
            
            var blurredThumbnailImage: UIImage?
            if let thumbnailImage = thumbnailImage {
                if useMiniThumbnailIfAvailable && !blurred {
                    blurredThumbnailImage = UIImage(cgImage: thumbnailImage)
                } else {
                    let thumbnailSize = CGSize(width: thumbnailImage.width, height: thumbnailImage.height)
                    let thumbnailContextSize = thumbnailSize.aspectFilled(CGSize(width: 90.0, height: 90.0))
                    if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) {
                        thumbnailContext.withFlippedContext { c in
                            c.interpolationQuality = .none
                            c.draw(thumbnailImage, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                        }
                        if !useMiniThumbnailIfAvailable || blurred {
                            telegramFastBlurMore(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                        }
                        
                        if blurred {
                            telegramFastBlurMore(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                            adjustSaturationInContext(context: thumbnailContext, saturation: 1.7)
                        }
                        
                        blurredThumbnailImage = thumbnailContext.generateImage()
                    }
                }
            }
            
            context.withFlippedContext { c in
                c.setBlendMode(.copy)
                if arguments.boundingSize != arguments.imageSize {
                    c.setFillColor((arguments.emptyColor ?? UIColor.white).cgColor)
                    c.fill(arguments.drawingRect)
                }
                
                c.setBlendMode(.copy)
                if let blurredThumbnailImage = blurredThumbnailImage, let cgImage = blurredThumbnailImage.cgImage {
                    c.interpolationQuality = .low
                    drawImage(context: c, image: cgImage, orientation: imageOrientation, in: fittedRect)
                    c.setBlendMode(.normal)
                }
                
                if let fullSizeImage = fullSizeImage, !blurred {
                    c.interpolationQuality = .medium
                    drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                }
            }
            
            addCorners(context, arguments: arguments)
            
            return context
        }
    }
    // mycode 所选档下载任务随缩略图信号订阅才启动、退订时一并取消：
    // 信号建了没订阅（离屏预建、复用丢弃）不能先把图拉下来
    return Signal { subscriber in
        let rgFetchDisposable = rgFetchSignal?.start()
        let disposable = mappedSignal.start(next: subscriber.putNext, error: subscriber.putError, completed: subscriber.putCompletion)
        return ActionDisposable {
            disposable.dispose()
            rgFetchDisposable?.dispose()
        }
    }
}

public func mediaGridMessageVideo(postbox: Postbox, userLocation: MediaResourceUserLocation, userContentType customUserContentType: MediaResourceUserContentType? = nil, videoReference: FileMediaReference, hlsFiles: [(playlist: TelegramMediaFile, video: TelegramMediaFile)] = [], onlyFullSize: Bool = false, useLargeThumbnail: Bool = false, synchronousLoad: Bool = false, autoFetchFullSizeThumbnail: Bool = false, overlayColor: UIColor? = nil, nilForEmptyResult: Bool = false, useMiniThumbnailIfAvailable: Bool = false, blurred: Bool = false, preferredHLSQualityFileId: Int64? = nil, rgDisableHLSPreload: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> { //mycode
    return internalMediaGridMessageVideo(postbox: postbox, userLocation: userLocation, customUserContentType: customUserContentType, videoReference: videoReference, hlsFiles: hlsFiles, onlyFullSize: onlyFullSize, useLargeThumbnail: useLargeThumbnail, synchronousLoad: synchronousLoad, autoFetchFullSizeThumbnail: autoFetchFullSizeThumbnail, overlayColor: overlayColor, nilForEmptyResult: nilForEmptyResult, useMiniThumbnailIfAvailable: useMiniThumbnailIfAvailable, blurred: blurred, preferredHLSQualityFileId: preferredHLSQualityFileId, rgDisableHLSPreload: rgDisableHLSPreload)
    |> map {
        return $0.1
    }
}

public func internalMediaGridMessageVideo(postbox: Postbox, userLocation: MediaResourceUserLocation, customUserContentType: MediaResourceUserContentType? = nil, videoReference: FileMediaReference, hlsFiles: [(playlist: TelegramMediaFile, video: TelegramMediaFile)] = [],previewSourceFileReference: FileMediaReference? = nil, imageReference: ImageMediaReference? = nil, alternativeFileAndRange: Signal<(TelegramMediaFile, Range<Int64>), NoError>? = nil, onlyFullSize: Bool = false, useLargeThumbnail: Bool = false, synchronousLoad: Bool = false, autoFetchFullSizeThumbnail: Bool = false, overlayColor: UIColor? = nil, nilForEmptyResult: Bool = false, useMiniThumbnailIfAvailable: Bool = false, blurred: Bool = false, preferredHLSQualityFileId: Int64? = nil, rgDisableHLSPreload: Bool = false) -> Signal<(() -> CGSize?, (TransformImageArguments) -> DrawingContext?), NoError> { //mycode
    let signal: Signal<Tuple3<Data?, Tuple2<Data, String>?, Bool>, NoError>
    if let imageReference = imageReference {
        // mycode 这里是视频封面图，不参与图片限制，保持上游拉取
        signal = chatMessagePhotoDatas(postbox: postbox, userLocation: userLocation, customUserContentType: customUserContentType, photoReference: imageReference, tryAdditionalRepresentations: true, synchronousLoad: synchronousLoad, forceThumbnail: blurred, rgBypassPhotoLimit: true)
        |> map { value -> Tuple3<Data?, Tuple2<Data, String>?, Bool> in
            let thumbnailData = value._0
            let fullSizeData = value._1
            let fullSizeComplete = value._3
            return Tuple(thumbnailData, fullSizeData.flatMap({ Tuple($0, "") }), fullSizeComplete)
        }
    } else {
        signal = chatMessageVideoDatas(postbox: postbox, userLocation: userLocation, customUserContentType: customUserContentType, fileReference: videoReference, hlsFiles: hlsFiles, previewSourceFileReference: previewSourceFileReference, alternativeFileAndRange: alternativeFileAndRange, onlyFullSize: onlyFullSize, useLargeThumbnail: useLargeThumbnail, synchronousLoad: synchronousLoad, autoFetchFullSizeThumbnail: autoFetchFullSizeThumbnail, forceThumbnail: blurred, preferredHLSQualityFileId: preferredHLSQualityFileId, rgDisableHLSPreload: rgDisableHLSPreload)
    }
    
    return signal
    |> map { value in
        let thumbnailData = value._0
        let fullSizeData = value._1
        let fullSizeComplete = value._2
        return ({
            var fullSizeImage: CGImage?
            if let fullSizeData = fullSizeData {
                if fullSizeComplete {
                    let options = NSMutableDictionary()
                    if let imageSource = CGImageSourceCreateWithData(fullSizeData._0 as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        fullSizeImage = image
                    }
                }
            }
            if let fullSizeImage = fullSizeImage {
                return CGSize(width: CGFloat(fullSizeImage.width), height: CGFloat(fullSizeImage.height))
            }
            return nil
        }, { arguments in
            if nilForEmptyResult {
                if thumbnailData == nil && fullSizeData == nil {
                    return nil
                }
            }
            
            guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
                return nil
            }
            
            let drawingRect = arguments.drawingRect
            var drawingSize: CGSize
            if case .aspectFill = arguments.resizeMode {
                drawingSize = arguments.imageSize.aspectFilled(arguments.boundingSize)
            } else {
                drawingSize = arguments.imageSize.aspectFilled(arguments.boundingSize).fitted(arguments.imageSize)
            }
            if drawingSize.width < drawingRect.size.width && drawingSize.width >= drawingRect.size.width - 2.0 {
                drawingSize.width = drawingRect.size.width
            }
            if drawingSize.height < drawingRect.size.height && drawingSize.height >= drawingRect.size.height - 2.0 {
                drawingSize.height = drawingRect.size.height
            }
            let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - drawingSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - drawingSize.height) / 2.0), size: drawingSize)
            
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if let fullSizeData = fullSizeData {
                if fullSizeComplete {
                    let options = NSMutableDictionary()
                    if let imageSource = CGImageSourceCreateWithData(fullSizeData._0 as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                } else {
                    let imageSource = CGImageSourceCreateIncremental(nil)
                    CGImageSourceUpdateData(imageSource, fullSizeData._0 as CFData, fullSizeComplete)
                    
                    let options = NSMutableDictionary()
                    options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                    if let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                }
            }
            
            var thumbnailImage: CGImage?
            if let thumbnailData = thumbnailData, let imageSource = CGImageSourceCreateWithData(thumbnailData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                thumbnailImage = image
            }
            
            var blurredThumbnailImage: UIImage?
            if let thumbnailImage = thumbnailImage {
                if max(thumbnailImage.width, thumbnailImage.height) > Int(min(200.0, min(drawingSize.width, drawingSize.height))) || useMiniThumbnailIfAvailable, !blurred {
                    blurredThumbnailImage = UIImage(cgImage: thumbnailImage)
                } else {
                    let thumbnailSize = CGSize(width: thumbnailImage.width, height: thumbnailImage.height)
                    let initialThumbnailContextFittingSize = drawingSize.fitted(CGSize(width: 90.0, height: 90.0))
                    
                    let thumbnailContextSize = thumbnailSize.aspectFitted(initialThumbnailContextFittingSize)
                    if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) {
                        thumbnailContext.withFlippedContext { c in
                            c.draw(thumbnailImage, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                        }
                        telegramFastBlurMore(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                        
                        if blurred {
                            telegramFastBlurMore(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                        }
                        
                        var thumbnailContextFittingSize = CGSize(width: floor(arguments.drawingSize.width * 0.5), height: floor(arguments.drawingSize.width * 0.5))
                        if thumbnailContextFittingSize.width < 150.0 || thumbnailContextFittingSize.height < 150.0 {
                            thumbnailContextFittingSize = thumbnailContextFittingSize.aspectFilled(CGSize(width: 150.0, height: 150.0))
                        }
                        
                        if thumbnailContextFittingSize.width > thumbnailContextSize.width {
                            let additionalContextSize = thumbnailContextFittingSize
                            if let additionalBlurContext = DrawingContext(size: additionalContextSize, scale: 1.0) {
                                additionalBlurContext.withFlippedContext { c in
                                    c.interpolationQuality = .default
                                    if let image = thumbnailContext.generateImage()?.cgImage {
                                        c.draw(image, in: CGRect(origin: CGPoint(), size: additionalContextSize))
                                    }
                                }
                                imageFastBlur(Int32(additionalContextSize.width), Int32(additionalContextSize.height), Int32(additionalBlurContext.bytesPerRow), additionalBlurContext.bytes)
                                blurredThumbnailImage = additionalBlurContext.generateImage()
                            }
                        } else {
                            blurredThumbnailImage = thumbnailContext.generateImage()
                        }
                    }
                }
            }
            
            context.withFlippedContext { c in
                c.setBlendMode(.copy)
                if arguments.boundingSize != arguments.imageSize {
                    switch arguments.resizeMode {
                        case .blurBackground:
                            let blurSourceImage = thumbnailImage ?? fullSizeImage
                            
                            if let fullSizeImage = blurSourceImage {
                                var sideBlurredImage: UIImage?
                                let thumbnailSize = CGSize(width: fullSizeImage.width, height: fullSizeImage.height)
                                let initialThumbnailContextFittingSize = drawingSize.fitted(CGSize(width: 100.0, height: 100.0))
                                
                                let thumbnailContextSize = thumbnailSize.aspectFitted(initialThumbnailContextFittingSize)
                                if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) {
                                    thumbnailContext.withFlippedContext { c in
                                        c.interpolationQuality = .none
                                        c.draw(fullSizeImage, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                                    }
                                    imageFastBlur(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                                    
                                    var thumbnailContextFittingSize = CGSize(width: floor(arguments.drawingSize.width * 0.5), height: floor(arguments.drawingSize.width * 0.5))
                                    if thumbnailContextFittingSize.width < 150.0 || thumbnailContextFittingSize.height < 150.0 {
                                        thumbnailContextFittingSize = thumbnailContextFittingSize.aspectFilled(CGSize(width: 150.0, height: 150.0))
                                    }
                                    
                                    if thumbnailContextFittingSize.width > thumbnailContextSize.width {
                                        let additionalContextSize = thumbnailContextFittingSize
                                        if let additionalBlurContext = DrawingContext(size: additionalContextSize, scale: 1.0) {
                                            additionalBlurContext.withFlippedContext { c in
                                                c.interpolationQuality = .default
                                                if let image = thumbnailContext.generateImage()?.cgImage {
                                                    c.draw(image, in: CGRect(origin: CGPoint(), size: additionalContextSize))
                                                }
                                            }
                                            imageFastBlur(Int32(additionalContextSize.width), Int32(additionalContextSize.height), Int32(additionalBlurContext.bytesPerRow), additionalBlurContext.bytes)
                                            sideBlurredImage = additionalBlurContext.generateImage()
                                        }
                                    } else {
                                        sideBlurredImage = thumbnailContext.generateImage()
                                    }
                                    
                                    if let blurredImage = sideBlurredImage {
                                        let filledSize = thumbnailSize.aspectFilled(arguments.drawingRect.size)
                                        c.interpolationQuality = .medium
                                        c.draw(blurredImage.cgImage!, in: CGRect(origin: CGPoint(x: arguments.drawingRect.minX + (arguments.drawingRect.width - filledSize.width) / 2.0, y: arguments.drawingRect.minY + (arguments.drawingRect.height - filledSize.height) / 2.0), size: filledSize))
                                        c.setBlendMode(.normal)
                                        c.setFillColor((arguments.emptyColor ?? UIColor.white).withAlphaComponent(0.05).cgColor)
                                        c.fill(arguments.drawingRect)
                                        c.setBlendMode(.copy)
                                    }
                                }
                            } else {
                                c.fill(arguments.drawingRect)
                            }
                        case let .fill(color):
                            c.setFillColor((arguments.emptyColor ?? color).cgColor)
                            c.fill(arguments.drawingRect)
                        case .aspectFill:
                            break
                    }
                }
                
                c.setBlendMode(.copy)
                
                if blurredThumbnailImage == nil, fullSizeImage == nil, let emptyColor = arguments.emptyColor {
                    c.setFillColor(emptyColor.cgColor)
                    c.fill(arguments.drawingRect)
                }
                
                if let blurredThumbnailImage = blurredThumbnailImage, let cgImage = blurredThumbnailImage.cgImage {
                    c.interpolationQuality = .default
                    drawImage(context: c, image: cgImage, orientation: imageOrientation, in: fittedRect)
                    c.setBlendMode(.normal)
                }
                
                if let fullSizeImage = fullSizeImage, !blurred {
                    c.interpolationQuality = .medium
                    drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                }
            }
            
            if let overlayColor = overlayColor {
                context.withFlippedContext { c in
                    c.setBlendMode(.normal)
                    c.setFillColor(overlayColor.cgColor)
                    c.fill(arguments.drawingRect)
                }
            }
            
            addCorners(context, arguments: arguments)
            
            return context
        })
    }
}

public func chatMessagePhotoStatus(context: AccountContext, messageId: MessageId, photoReference: ImageMediaReference, displayAtSize: Int? = nil, rgAutoDownloadMaxDimension: Int? = nil, rgProgressiveMaxKB: Int? = nil, rgAllowOverLimitLowest: Bool? = nil, rgCacheClearHandledExternally: Bool = false) -> Signal<MediaResourceStatus, NoError> {
    // mycode 清缓存后状态刷新：缓存被清时整条状态信号重建，重新读本地完成情况，
    // 不再停在已下载。重建只订阅状态，不触发下载。
    // 节点已有一条清缓存订阅并会重建状态时传外置标记，这里不再重复订阅广播
    if rgCacheClearHandledExternally {
        return chatMessagePhotoStatusInternal(context: context, messageId: messageId, photoReference: photoReference, displayAtSize: displayAtSize, rgAutoDownloadMaxDimension: rgAutoDownloadMaxDimension, rgProgressiveMaxKB: rgProgressiveMaxKB, rgAllowOverLimitLowest: rgAllowOverLimitLowest) |> distinctUntilChanged
    }
    return context.account.postbox.mediaBox.didRemoveResources
    |> mapToSignal { _ -> Signal<MediaResourceStatus, NoError> in
        return chatMessagePhotoStatusInternal(context: context, messageId: messageId, photoReference: photoReference, displayAtSize: displayAtSize, rgAutoDownloadMaxDimension: rgAutoDownloadMaxDimension, rgProgressiveMaxKB: rgProgressiveMaxKB, rgAllowOverLimitLowest: rgAllowOverLimitLowest)
    }
    |> distinctUntilChanged
}

private func chatMessagePhotoStatusInternal(context: AccountContext, messageId: MessageId, photoReference: ImageMediaReference, displayAtSize: Int?, rgAutoDownloadMaxDimension: Int?, rgProgressiveMaxKB: Int?, rgAllowOverLimitLowest: Bool?) -> Signal<MediaResourceStatus, NoError> {
    // mycode 状态按自动下载所选档判定：非渐进式看尺寸档位、渐进式看 KB 上限分界段；
    // 所选档完整或不小于所选档的中间档/大档完整都算已下载。限制内无可用资源且不许超档时
    // capped 为空，状态只按最大档判定（已缓存算已下载，否则未下载），不能返回 never 卡住节点状态。
    guard let largestRepresentation = largestRepresentationForPhoto(photoReference.media) else {
        return .never()
    }
    let capped = rgCurrentCappedRepresentation(photoReference.media, rgThumbnailMaxDimension: rgAutoDownloadMaxDimension, rgThumbnailProgressiveMaxKB: rgProgressiveMaxKB, rgThumbnailAllowOverLimitLowest: rgAllowOverLimitLowest) // mycode 没传限制参数现读设置，发送中节点也不按写死默认值判状态
    let cappedRepresentation = capped?.representation ?? largestRepresentation
    // mycode 中间档也订阅：同一 resource 只订一次，保留长边最大的一档；
    // 中间档下完或下载中时状态立即刷新，不等所选档或最大档有动静。
    // 最大档与所选档无论是否可用都订上，保证状态信号一定有输入。
    var representationsByResourceId: [MediaResourceId: TelegramMediaImageRepresentation] = [:]
    for representation in photoReference.media.representations where rgIsUsableRepresentation(representation) {
        // mycode 状态和徽标同一认账口径：两条路线的可用档都订阅，
        // 手动或切路线前下完整的另一路线图在本地就是已下载，不能一边认一边不认；
        // 自动下载仍只拉当前路线所选档，认账不等于改选档
        let resourceId = representation.resource.id
        if let existing = representationsByResourceId[resourceId] {
            let existingLongEdge = max(existing.dimensions.width, existing.dimensions.height)
            let longEdge = max(representation.dimensions.width, representation.dimensions.height)
            if longEdge <= existingLongEdge {
                continue
            }
        }
        representationsByResourceId[resourceId] = representation
    }
    for representation in [cappedRepresentation, largestRepresentation] where representationsByResourceId[representation.resource.id] == nil {
        representationsByResourceId[representation.resource.id] = representation
    }
    let representations = representationsByResourceId.values.sorted(by: { lhs, rhs in
        return max(lhs.dimensions.width, lhs.dimensions.height) < max(rhs.dimensions.width, rhs.dimensions.height)
    })
    let fetchStatusSignals = representations.map { representation in
        return context.fetchManager.fetchStatus(category: .image, location: .chat(messageId.peerId), locationKey: .messageId(messageId), resource: representation.resource)
    }
    let rangeStatusSignals = representations.map { representation in
        return context.engine.resources.resourceRangesStatus(resource: EngineMediaResource(representation.resource))
    }
    return combineLatest(combineLatest(fetchStatusSignals), combineLatest(rangeStatusSignals))
    |> map { fetchStatuses, rangeStatuses -> MediaResourceStatus in
        // mycode 状态与下载认账、徽标、显示共用同一达标判定：本地候选不小于所选质量
        // 才算 Local，跨路线也认；小于所选质量只兜底显示，状态仍是未下载/下载中。
        // 无当前路线档时 capped 为空，任一本地可用候选都算已下载
        // mycode 长边从大到小判达标，大图已在本地时先命中早退，不逐档 stat
        for index in representations.indices.reversed() {
            let representation = representations[index]
            let fetchStatus = fetchStatuses[index]
            let rangeStatus = rangeStatuses[index]
            let longEdge = max(representation.dimensions.width, representation.dimensions.height)
            guard rgIsUsableRepresentation(representation) else {
                continue
            }
            let rgIsProgressiveRepresentation = representation.progressiveSizes.contains(where: { $0 > 0 })
            let rgCandidateByteSize: Int64?
            if rgIsProgressiveRepresentation {
                let rgPrefix = rgPrefixBytes(rangeStatus)
                let rgFirstUsable = rgUsableProgressiveBoundaries(representation).first
                if rgPhotoLimitEnabled, let rgFirstUsable = rgFirstUsable, rgPrefix >= rgFirstUsable { // mycode 区间已证明可用段在本地，不再 stat 完整文件；关限制保持上游口径，渐进式段不算完整下载
                    rgCandidateByteSize = rgPrefix
                } else if context.account.postbox.mediaBox.completedResourcePath(representation.resource) != nil {
                    rgCandidateByteSize = rgPrefix > 0 ? rgPrefix : (representation.resource.size ?? rgProgressiveBoundaries(representation).last)
                } else {
                    rgCandidateByteSize = nil
                }
            } else {
                // mycode 先看已有状态和区间能证明完整就不 stat 完整文件，都证明不了才查盘
                var rgIsComplete = false
                if case .Local = fetchStatus {
                    rgIsComplete = true
                }
                if !rgIsComplete, let size = representation.resource.size, size > 0, rangeStatus.isSuperset(of: RangeSet<Int64>(0 ..< size)) {
                    rgIsComplete = true
                }
                if !rgIsComplete && context.account.postbox.mediaBox.completedResourcePath(representation.resource) != nil {
                    rgIsComplete = true
                }
                rgCandidateByteSize = rgIsComplete ? (representation.resource.size ?? rgPrefixBytes(rangeStatus)) : nil
            }
            if let rgCandidateByteSize = rgCandidateByteSize, rgPhotoCandidateMeetsSelected(dimension: longEdge, byteSize: rgCandidateByteSize, isProgressive: rgIsProgressiveRepresentation, capped: capped) {
                return .Local
            }
        }
        // mycode 未完整时显示正在下载的进度：自动小档、中间档、手动大档都算
        var fetchingProgress: Float?
        var pausedProgress: Float?
        for (representation, fetchStatus) in zip(representations, fetchStatuses) {
            // mycode 渐进式进度环按所选段算：已拉字节占所选段的比例，
            // 不按全文件算（所选段下完进度就到头，随即转已下载）
            let segmentProgress: Float?
            if let capped = capped, let cappedRange = capped.range, cappedRange.upperBound > 0, representation.resource.id == capped.representation.resource.id, let cappedIndex = representations.firstIndex(where: { $0.resource.id == capped.representation.resource.id }) {
                segmentProgress = min(1.0, max(0.0, Float(rgPrefixBytes(rangeStatuses[cappedIndex])) / Float(cappedRange.upperBound)))
            } else {
                segmentProgress = nil
            }
            switch fetchStatus {
            case let .Fetching(_, progress):
                fetchingProgress = max(fetchingProgress ?? 0.0, max(segmentProgress ?? progress, 0.0))
            case let .Paused(progress):
                pausedProgress = max(pausedProgress ?? 0.0, segmentProgress ?? progress)
            case .Local, .Remote:
                break
            }
        }
        if let fetchingProgress = fetchingProgress {
            return .Fetching(isActive: true, progress: fetchingProgress)
        }
        if let pausedProgress = pausedProgress {
            return .Paused(progress: pausedProgress)
        }
        return .Remote(progress: 0.0)
    }
    |> distinctUntilChanged
    // mycode 已下载（Local）即完成信号，和原有 fetchStatus 到 Local 完成同一方式：
    // 渐进式段达标后文件仍是 partial，不能等完整文件才完成，否则状态订阅
    // 长期占 fileContext，存储清理跳过删文件却先删索引，变成统计为零的孤儿。
    // 完成后索引保留，清理列表计入用量、媒体可见、清理可删；
    // 清缓存后外层 didRemoveResources 重建信号重新判定
    |> take(until: { status -> SignalTakeAction in
        if case .Local = status {
            return SignalTakeAction(passthrough: true, complete: true)
        }
        return SignalTakeAction(passthrough: true, complete: false)
    })
}

// mycode 图片档位徽标信息：已下载档长边、已下载字节数、是否渐进式。
// dimension 为 nil 表示还没下到可用档：渐进式显 **，普通图片不显徽标。
public struct RGPhotoDownloadedBadgeInfo: Equatable {
    public let dimension: Int?
    public let byteSize: Int64?
    public let isProgressive: Bool

    public init(dimension: Int?, byteSize: Int64?, isProgressive: Bool) {
        self.dimension = dimension
        self.byteSize = byteSize
        self.isProgressive = isProgressive
    }
}

// mycode 已下载最高档信息信号，供徽标显示 多少P•多少KB，渐进式星号置前 **多少P•多少KB。
// 非渐进式：整文件完整的最高档，P 是该档实际长边、KB 是该档资源实际文件大小；
// 渐进式：已完整覆盖的最高分界段，P 是该档实际长边、KB 是已拉字节段实际大小。
// 两样都取数据源实际值，不用设置档位或估算等效值冒充。
// 只看本地缓存，不触发任何下载。
public func rgPhotoDownloadedBadgeInfoSignal(context: AccountContext, photo: TelegramMediaImage, rgCacheClearHandledExternally: Bool = false) -> Signal<RGPhotoDownloadedBadgeInfo, NoError> {
    // mycode 清缓存后徽标刷新：缓存被清时整条徽标信号重建，重新读本地范围与文件大小，
    // 不再停在已下载的档位和 KB。重建只读本地，不触发下载。
    // 节点已有一条清缓存订阅并会重建徽标时传外置标记，这里不再重复订阅广播
    if rgCacheClearHandledExternally {
        return rgPhotoDownloadedBadgeInfoSignalInternal(context: context, photo: photo) |> distinctUntilChanged
    }
    return context.account.postbox.mediaBox.didRemoveResources
    |> mapToSignal { _ -> Signal<RGPhotoDownloadedBadgeInfo, NoError> in
        return rgPhotoDownloadedBadgeInfoSignalInternal(context: context, photo: photo)
    }
    |> distinctUntilChanged
}

private func rgPhotoDownloadedBadgeInfoSignalInternal(context: AccountContext, photo: TelegramMediaImage) -> Signal<RGPhotoDownloadedBadgeInfo, NoError> {
    // mycode 徽标和下载认账、状态、显示同一达标口径，实际长边和 KB 按来源报，
    // 星号按实际来源标，不再按当前路线一刀切
    let rgProgressiveInfoSignal: Signal<RGPhotoDownloadedBadgeInfo, NoError>
    if let progressiveRepresentation = rgProgressiveRepresentation(photo.representations) {
        let longEdge = Int(max(progressiveRepresentation.dimensions.width, progressiveRepresentation.dimensions.height))
        rgProgressiveInfoSignal = context.engine.resources.resourceRangesStatus(resource: EngineMediaResource(progressiveRepresentation.resource))
        |> map { ranges -> RGPhotoDownloadedBadgeInfo in
            let prefixBytes = rgPrefixBytes(ranges)
            let boundaries = rgProgressiveBoundaries(progressiveRepresentation)
            // mycode 区间非空时已能判段和完整，不逐次 stat 完整文件加二次读大小；
            // 只有区间为空（meta 已清但完整文件可能在）才查一次完整文件实际大小
            let completedPath = ranges.isEmpty ? context.account.postbox.mediaBox.completedResourcePath(progressiveRepresentation.resource) : nil
            // mycode KB 用实际本地值：完整文件读本地文件大小，
            // 不用服务器声明大小或最大分界点冒充；读不到才退回声明值
            let localByteSize = completedPath.flatMap { rgLocalFileByteSize($0) }
            let declaredFullByteSize = progressiveRepresentation.resource.size ?? boundaries.last
            let isComplete = completedPath != nil
                || (declaredFullByteSize.map { $0 > 0 && prefixBytes >= $0 } ?? false)
            if isComplete {
                let byteSize = localByteSize ?? (prefixBytes > 0 ? prefixBytes : declaredFullByteSize)
                return RGPhotoDownloadedBadgeInfo(dimension: longEdge > 200 ? longEdge : nil, byteSize: longEdge > 200 ? byteSize : nil, isProgressive: true)
            }
            // mycode 已完整覆盖任一可用分界段才算下到可用段，最小段也算；
            // 没覆盖可用段算未下载，徽标只显 **
            guard rgUsableProgressiveBoundaries(progressiveRepresentation).contains(where: { prefixBytes >= $0 }) else {
                return RGPhotoDownloadedBadgeInfo(dimension: nil, byteSize: nil, isProgressive: true)
            }
            // mycode P 用该档实际长边，KB 用从头连续已拉字节的实际本地大小
            return RGPhotoDownloadedBadgeInfo(dimension: longEdge > 200 ? longEdge : nil, byteSize: longEdge > 200 ? prefixBytes : nil, isProgressive: true)
        }
        |> distinctUntilChanged
    } else {
        rgProgressiveInfoSignal = .single(RGPhotoDownloadedBadgeInfo(dimension: nil, byteSize: nil, isProgressive: true))
    }
    // mycode 普通档同一 resource 只订阅一次，保留其中长边最大的一档；
    // 中间档也在订阅里，下完徽标立即刷新
    var representationsByResourceId: [MediaResourceId: TelegramMediaImageRepresentation] = [:]
    for representation in photo.representations {
        let longEdge = max(representation.dimensions.width, representation.dimensions.height)
        // mycode 模糊小图不算已下载可用档，徽标不拿它报数；
        // 渐进式档走上面的渐进式信号，这里只收普通档，两边最后合并认账
        guard rgIsUsableRepresentation(representation), !representation.progressiveSizes.contains(where: { $0 > 0 }) else {
            continue
        }
        let resourceId = representation.resource.id
        if let existing = representationsByResourceId[resourceId] {
            let existingLongEdge = max(existing.dimensions.width, existing.dimensions.height)
            if longEdge <= existingLongEdge {
                continue
            }
        }
        representationsByResourceId[resourceId] = representation
    }
    let representations = representationsByResourceId.values.sorted(by: { lhs, rhs in
        return max(lhs.dimensions.width, lhs.dimensions.height) < max(rhs.dimensions.width, rhs.dimensions.height)
    })
    let rgNormalInfoSignal: Signal<RGPhotoDownloadedBadgeInfo, NoError>
    if representations.isEmpty {
        rgNormalInfoSignal = .single(RGPhotoDownloadedBadgeInfo(dimension: nil, byteSize: nil, isProgressive: false))
    } else {
        let signals = representations.map { representation in
            return context.engine.resources.resourceRangesStatus(resource: EngineMediaResource(representation.resource))
        }
        rgNormalInfoSignal = combineLatest(signals)
    |> map { rangesList -> RGPhotoDownloadedBadgeInfo in
        // mycode 长边从大到小找第一个完整档即最高档，命中早退不逐档 stat；
        // 区间已覆盖全文件时不查盘，证明不了才查完整文件和实际大小
        for rgIndex in representations.indices.reversed() {
            let representation = representations[rgIndex]
            let ranges = rangesList[rgIndex]
            let longEdge = Int(max(representation.dimensions.width, representation.dimensions.height))
            if let size = representation.resource.size, size > 0, ranges.isSuperset(of: RangeSet<Int64>(0 ..< size)) {
                // mycode 还没落成完整文件时 KB 用本地已覆盖字节的实际值
                var coveredBytes: Int64 = 0
                for range in ranges.ranges {
                    coveredBytes += max(0, range.upperBound - max(0, range.lowerBound))
                }
                return RGPhotoDownloadedBadgeInfo(dimension: longEdge, byteSize: coveredBytes > 0 ? coveredBytes : size, isProgressive: false)
            }
            if let completedPath = context.account.postbox.mediaBox.completedResourcePath(representation.resource) {
                // mycode KB 用本地完整文件的实际大小，不用服务器声明大小冒充；
                // 读不到实际大小才退回声明值
                return RGPhotoDownloadedBadgeInfo(dimension: longEdge, byteSize: rgLocalFileByteSize(completedPath) ?? representation.resource.size, isProgressive: false)
            }
        }
        return RGPhotoDownloadedBadgeInfo(dimension: nil, byteSize: nil, isProgressive: false)
    }
        |> distinctUntilChanged
    }
    let rgRouteIsProgressive = rgPhotoLimitEnabled && rgPhotoRoute == .progressive
    let rgMarkerIsProgressive = rgRouteIsProgressive && rgProgressiveRepresentation(photo.representations) != nil
    let rgCapped = rgPhotoLimitEnabled ? rgCurrentCappedRepresentation(photo, rgThumbnailMaxDimension: nil, rgThumbnailProgressiveMaxKB: nil, rgThumbnailAllowOverLimitLowest: nil) : nil
    return combineLatest(rgProgressiveInfoSignal, rgNormalInfoSignal)
    |> map { progressiveInfo, normalInfo -> RGPhotoDownloadedBadgeInfo in
        // mycode 徽标报实际已下载的最大图：达标候选优先，达标里长边大优先、
        // 长边相同字节大优先，当前路线只在完全相同时作 tie-break。
        // 不能路线优先，否则普通路线点开画廊下完渐进式大图后，
        // 徽标还停在普通所选档，不报大图实际值。
        // 星号按实际来源：渐进式来源标 **，普通来源不标
        let rgCandidates = [progressiveInfo, normalInfo].filter { $0.dimension != nil }
        let rgMeeting = rgCandidates.filter {
            rgPhotoCandidateMeetsSelected(dimension: Int32($0.dimension ?? 0), byteSize: $0.byteSize, isProgressive: $0.isProgressive, capped: rgCapped)
        }
        let rgIsFallback = rgMeeting.isEmpty
        let rgPool = rgIsFallback ? rgCandidates : rgMeeting
        let rgBest = rgPool.max(by: { lhs, rhs in
            if (lhs.dimension ?? 0) != (rhs.dimension ?? 0) {
                return (lhs.dimension ?? 0) < (rhs.dimension ?? 0)
            }
            if (lhs.byteSize ?? 0) != (rhs.byteSize ?? 0) {
                return (lhs.byteSize ?? 0) < (rhs.byteSize ?? 0)
            }
            if rgPhotoLimitEnabled {
                let lhsRoute = lhs.isProgressive == rgRouteIsProgressive
                let rhsRoute = rhs.isProgressive == rgRouteIsProgressive
                if lhsRoute != rhsRoute {
                    return rhsRoute
                }
            }
            return false
        })
        if let rgBest = rgBest {
            return rgBest
        }
        return RGPhotoDownloadedBadgeInfo(dimension: nil, byteSize: nil, isProgressive: rgMarkerIsProgressive)
    }
    |> distinctUntilChanged
    // mycode 限制开且徽标候选达标即完成信号，释放区间状态订阅，不长期占
    // fileContext；未达标兜底不完成，等所选档下完再报实际值。
    // 完成后存储索引保留，清理列表计入用量、媒体可见、清理可删；
    // 清缓存后外层 didRemoveResources 重建信号重新判定。关限制保持原行为
    |> take(until: { info -> SignalTakeAction in
        let rgComplete = rgPhotoLimitEnabled && info.dimension != nil && rgPhotoCandidateMeetsSelected(dimension: Int32(info.dimension ?? 0), byteSize: info.byteSize, isProgressive: info.isProgressive, capped: rgCapped)
        return SignalTakeAction(passthrough: true, complete: rgComplete)
    })
}

public func standaloneChatMessagePhotoInteractiveFetched(account: Account, userLocation: MediaResourceUserLocation, photoReference: ImageMediaReference) -> Signal<FetchResourceSourceType, FetchResourceError> {
    // mycode 唯一调用方是通知展开的自动拉取，不是手动下载：限制开只拉所选档/段，
    // 所选档为空零下载；关限制保持上游拉最大档
    if rgPhotoLimitEnabled {
        guard let capped = rgCurrentCappedRepresentation(photoReference.media, rgThumbnailMaxDimension: nil, rgThumbnailProgressiveMaxKB: nil, rgThumbnailAllowOverLimitLowest: nil) else {
            return .single(.local)
        }
        if rgPhotoAutoDownloadIsAlreadyCached(mediaBox: account.postbox.mediaBox, photo: photoReference.media, capped: capped) {
            return .single(.local)
        }
        return TelegramEngine(account: account).resources.fetch(reference: photoReference.resourceReference(capped.representation.resource), userLocation: userLocation, userContentType: .image, range: capped.range.map { ($0, .default) }, statsCategory: .image, reportResultStatus: true)
        |> mapToSignal { type -> Signal<FetchResourceSourceType, FetchResourceError> in
            return .single(type)
        }
    }
    if let largestRepresentation = largestRepresentationForPhoto(photoReference.media) {
        return TelegramEngine(account: account).resources.fetch(reference: photoReference.resourceReference(largestRepresentation.resource), userLocation: userLocation, userContentType: .image, statsCategory: .image, reportResultStatus: true)
        |> mapToSignal { type -> Signal<FetchResourceSourceType, FetchResourceError> in
            return .single(type)
        }
    } else {
        return .never()
    }
}

public func chatMessagePhotoInteractiveFetched(context: AccountContext, userLocation: MediaResourceUserLocation, photoReference: ImageMediaReference, displayAtSize: Int?, storeToDownloadsPeerId: EnginePeer.Id?) -> Signal<Never, NoError> {
    if let largestRepresentation = largestRepresentationForPhoto(photoReference.media) {
        var fetchRange: (Range<Int64>, MediaBoxFetchPriority)?
        if let displayAtSize = displayAtSize, let range = representationFetchRangeForDisplayAtSize(representation: largestRepresentation, dimension: displayAtSize) {
            fetchRange = (range, .default)
        }

        return context.engine.resources.fetch(reference: photoReference.resourceReference(largestRepresentation.resource), userLocation: userLocation, userContentType: .image, range: fetchRange, statsCategory: .image, reportResultStatus: true)
        |> mapToSignal { type -> Signal<FetchResourceSourceType, FetchResourceError> in
            if case .remote = type, let peerId = storeToDownloadsPeerId {
                return storeDownloadedMedia(storeManager: context.downloadedMediaStoreManager, media: photoReference.abstract, peerId: peerId)
                |> castError(FetchResourceError.self)
                |> mapToSignal { _ -> Signal<FetchResourceSourceType, FetchResourceError> in
                }
                |> then(.single(type))
            }
            return .single(type)
        }
        |> ignoreValues
        |> `catch` { _ -> Signal<Never, NoError> in
            return .complete()
        }
    } else {
        return .never()
    }
}

public func chatMessagePhotoCancelInteractiveFetch(account: Account, photoReference: ImageMediaReference) {
    // mycode 取消全部档位：自动下载的是所选小档/段，只取消最大档会漏掉正在下的自动任务
    var rgSeenResourceIds = Set<String>()
    for representation in photoReference.media.representations {
        if rgSeenResourceIds.insert(representation.resource.id.stringRepresentation).inserted {
            TelegramEngine(account: account).resources.cancelInteractiveResourceFetch(id: EngineMediaResource.Id(representation.resource.id))
        }
    }
}

public func chatMessageWebFileInteractiveFetched(account: Account, userLocation: MediaResourceUserLocation, image: TelegramMediaWebFile) -> Signal<FetchResourceSourceType, FetchResourceError> {
    return TelegramEngine(account: account).resources.fetch(reference: .standalone(resource: image.resource), userLocation: userLocation, userContentType: .image, statsCategory: .image)
}

public func chatMessageWebFileCancelInteractiveFetch(account: Account, image: TelegramMediaWebFile) {
    return TelegramEngine(account: account).resources.cancelInteractiveResourceFetch(id: EngineMediaResource.Id(image.resource.id))
}

public func chatWebpageSnippetFileData(account: Account, userLocation: MediaResourceUserLocation, mediaReference: AnyMediaReference, resource: MediaResource, automaticFetch: Bool = true) -> Signal<Data?, NoError> {
    let resourceData = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(resource))
    |> map { next in
        return next.availableSize == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: .mappedIfSafe)
    }
    
    return Signal { subscriber in
        let disposable = DisposableSet()
        disposable.add(resourceData.start(next: { data in
            subscriber.putNext(data)
        }, error: { _ in
        }, completed: {
            subscriber.putCompletion()
        }))
        if automaticFetch {
            var userContentType: MediaResourceUserContentType = .other
            if let file = mediaReference.media as? TelegramMediaFile {
                userContentType = MediaResourceUserContentType(file: file)
            } else if let _ = mediaReference.media as? TelegramMediaImage {
                userContentType = .image
            }
            
            disposable.add(TelegramEngine(account: account).resources.fetch(reference: mediaReference.resourceReference(resource), userLocation: userLocation, userContentType: userContentType).start())
        }
        return disposable
    }
}

public func chatWebpageSnippetPhotoData(account: Account, userLocation: MediaResourceUserLocation, photoReference: ImageMediaReference) -> Signal<Data?, NoError> {
    if let closestRepresentation = photoReference.media.representationForDisplayAtSize(PixelDimensions(width: 120, height: 120)) {
        let resourceData = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(closestRepresentation.resource))
        |> map { next in
            return next.availableSize == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: .mappedIfSafe)
        }
        
        return Signal { subscriber in
            let disposable = DisposableSet()
            disposable.add(resourceData.start(next: { data in
                subscriber.putNext(data)
            }, error: { _ in
            }, completed: {
                subscriber.putCompletion()
            }))
            disposable.add(TelegramEngine(account: account).resources.fetch(reference: photoReference.resourceReference(closestRepresentation.resource), userLocation: userLocation, userContentType: .image).start())
            return disposable
        }
    } else {
        return .never()
    }
}

//mycode snippet 图只画进小图标框（如链接行 40pt），但源图可能只有一张大表示（如 OG 图 1200x630），整张全尺寸解码纯属浪费后台 CPU 与内存。按 boundingSize 动态封顶解码：先只读像素尺寸算 aspectFill 后的实际需要（宽图长边随宽高比放大），cap 随 bounding 走、共用调用方 bounding 大时自动放大，不丢画质；不设 WithTransform，方向仍走原有 imageOrientationFromSource + drawImage，避免双重旋转；thumbnail 解码失败回退全尺寸解码保底
private func decodeSnippetImage(data: Data, boundingSize: CGSize, scale: CGFloat) -> (image: CGImage, orientation: UIImage.Orientation)? {
    guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil) else {
        return nil
    }
    let orientation = imageOrientationFromSource(imageSource)
    if let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as NSDictionary?,
       let pixelWidth = properties.object(forKey: kCGImagePropertyPixelWidth as NSString) as? NSNumber,
       let pixelHeight = properties.object(forKey: kCGImagePropertyPixelHeight as NSString) as? NSNumber,
       pixelWidth.doubleValue > 0, pixelHeight.doubleValue > 0 {
        let pixelSize = CGSize(width: pixelWidth.doubleValue, height: pixelHeight.doubleValue)
        let fittedSize = pixelSize.aspectFilled(boundingSize)
        let effectiveScale = scale > 0 ? scale : UIScreen.main.scale
        let maxPixelSize = min(max(fittedSize.width, fittedSize.height) * effectiveScale, max(pixelSize.width, pixelSize.height))
        let options = NSMutableDictionary()
        options.setValue(maxPixelSize as NSNumber, forKey: kCGImageSourceThumbnailMaxPixelSize as String)
        options.setValue(true as NSNumber, forKey: kCGImageSourceCreateThumbnailFromImageAlways as String)
        if let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options as CFDictionary) {
            return (image, orientation)
        }
    }
    if let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
        return (image, orientation)
    }
    return nil
}

public func chatWebpageSnippetFile(account: Account, userLocation: MediaResourceUserLocation, mediaReference: AnyMediaReference, representation: TelegramMediaImageRepresentation, automaticFetch: Bool = true, placeholderColor: UIColor? = nil) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    let signal = chatWebpageSnippetFileData(account: account, userLocation: userLocation, mediaReference: mediaReference, resource: representation.resource, automaticFetch: automaticFetch)
    
    return signal |> map { fullSizeData in
        return { arguments in
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if let fullSizeData = fullSizeData, let decoded = decodeSnippetImage(data: fullSizeData, boundingSize: arguments.boundingSize, scale: arguments.scale ?? 0.0) {
                imageOrientation = decoded.orientation
                fullSizeImage = decoded.image
            }
            
            var blurredImage: UIImage?
            if fullSizeImage == nil {
                var immediateThumbnailData: Data?
                if let file = mediaReference.media as? TelegramMediaFile {
                    immediateThumbnailData = file.immediateThumbnailData
                } else if let image = mediaReference.media as? TelegramMediaImage {
                    immediateThumbnailData = image.immediateThumbnailData
                }
                
                if let decodedThumbnailData = immediateThumbnailData.flatMap(decodeTinyThumbnail), let imageSource = CGImageSourceCreateWithData(decodedThumbnailData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                    let thumbnailSize = CGSize(width: image.width, height: image.height)
                    let thumbnailContextSize = thumbnailSize.aspectFilled(CGSize(width: 20.0, height: 20.0))
                    if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) {
                        thumbnailContext.withFlippedContext { c in
                            c.interpolationQuality = .none
                            c.draw(image, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                        }
                        imageFastBlur(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                        
                        let thumbnailContext2Size = thumbnailSize.aspectFitted(CGSize(width: 100.0, height: 100.0))
                        if let thumbnailContext2 = DrawingContext(size: thumbnailContext2Size, scale: 1.0) {
                            thumbnailContext2.withFlippedContext { c in
                                c.interpolationQuality = .none
                                if let image = thumbnailContext.generateImage()?.cgImage {
                                    c.draw(image, in: CGRect(origin: CGPoint(), size: thumbnailContext2Size))
                                }
                            }
                            imageFastBlur(Int32(thumbnailContext2Size.width), Int32(thumbnailContext2Size.height), Int32(thumbnailContext2.bytesPerRow), thumbnailContext2.bytes)
                            
                            blurredImage = thumbnailContext2.generateImage()
                        }
                    }
                }
            }
            
            if let fullSizeImage = fullSizeImage ?? (blurredImage?.cgImage) {
                guard let context = DrawingContext(size: arguments.drawingSize, opaque: arguments.corners.isEmpty && arguments.intrinsicInsets == .zero, clear: true) else {
                    return nil
                }
                
                let fittedSize = CGSize(width: fullSizeImage.width, height: fullSizeImage.height).aspectFilled(arguments.boundingSize)
                let drawingRect = arguments.drawingRect
                
                let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
                
                context.withFlippedContext { c in
                    c.setBlendMode(.copy)
                    if let emptyColor = arguments.emptyColor {
                        c.setFillColor(emptyColor.cgColor)
                        c.fill(arguments.drawingRect)
                    }
                    
                    if arguments.boundingSize.width > arguments.imageSize.width || arguments.boundingSize.height > arguments.imageSize.height {
                        c.fill(arguments.drawingRect)
                    }
                    
                    c.interpolationQuality = .medium
                    drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                }
                
                addCorners(context, arguments: arguments)
                
                return context
            } else {
                if let emptyColor = arguments.emptyColor {
                    guard let context = DrawingContext(size: arguments.drawingSize, opaque: arguments.corners.isEmpty && arguments.intrinsicInsets == .zero, clear: true) else {
                        return nil
                    }
                    
                    context.withFlippedContext { c in
                        c.setBlendMode(.copy)
                        c.setFillColor(emptyColor.cgColor)
                        c.fill(arguments.drawingRect)
                    }
                    
                    addCorners(context, arguments: arguments)
                    
                    return context
                } else {
                    return nil
                }
            }
        }
    }
}

public func chatWebpageSnippetPhoto(account: Account, userLocation: MediaResourceUserLocation, photoReference: ImageMediaReference, placeholderColor: UIColor? = nil) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    let signal = chatWebpageSnippetPhotoData(account: account, userLocation: userLocation, photoReference: photoReference)
    
    return signal |> map { fullSizeData in
        return { arguments in
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if let fullSizeData = fullSizeData, let decoded = decodeSnippetImage(data: fullSizeData, boundingSize: arguments.boundingSize, scale: arguments.scale ?? 0.0) {
                imageOrientation = decoded.orientation
                fullSizeImage = decoded.image
            }
            
            if let fullSizeImage = fullSizeImage {
                guard let context = DrawingContext(size: arguments.drawingSize, scale: arguments.scale ?? 0.0, clear: true) else {
                    return nil
                }
                
                let fittedSize = CGSize(width: fullSizeImage.width, height: fullSizeImage.height).aspectFilled(arguments.boundingSize)
                let drawingRect = arguments.drawingRect
                
                let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
                
                context.withFlippedContext { c in
                    c.setBlendMode(.copy)
                    if arguments.boundingSize.width > arguments.imageSize.width || arguments.boundingSize.height > arguments.imageSize.height {
                        c.fill(arguments.drawingRect)
                    }
                    
                    c.interpolationQuality = .medium
                    drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                }
                
                addCorners(context, arguments: arguments)
                
                return context
            } else if let placeholderColor {
                guard let context = DrawingContext(size: arguments.drawingSize, scale: arguments.scale ?? 0.0, clear: true) else {
                    return nil
                }
                
                context.withFlippedContext { c in
                    c.setBlendMode(.copy)
                    if arguments.corners.topLeft.radius != 0.0 {
                        c.addPath(UIBezierPath(roundedRect: arguments.drawingRect, cornerRadius: arguments.corners.topLeft.radius).cgPath)
                        c.clip()
                    }
                    c.setFillColor(placeholderColor.cgColor)
                    c.fill(arguments.drawingRect)
                }
                
                return context
            } else {
                return nil
            }
        }
    }
}

public func chatMessageVideo(postbox: Postbox, userLocation: MediaResourceUserLocation, videoReference: FileMediaReference, synchronousLoad: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    return mediaGridMessageVideo(postbox: postbox, userLocation: userLocation, videoReference: videoReference, synchronousLoad: synchronousLoad)
}

private func chatSecretMessageVideoData(account: Account, userLocation: MediaResourceUserLocation, fileReference: FileMediaReference, synchronousLoad: Bool) -> Signal<Data?, NoError> {
    let decodedThumbnailData = fileReference.media.immediateThumbnailData.flatMap(decodeTinyThumbnail)
    if let smallestRepresentation = smallestImageRepresentation(fileReference.media.previewRepresentations) {
        let thumbnailResource = smallestRepresentation.resource
        
        let fetchedThumbnail = TelegramEngine(account: account).resources.fetch(reference: fileReference.resourceReference(thumbnailResource), userLocation: userLocation, userContentType: MediaResourceUserContentType(file: fileReference.media))
        
        let thumbnail = Signal<Data?, NoError> { subscriber in
            let fetchedDisposable = fetchedThumbnail.start()
            let thumbnailDisposable = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(thumbnailResource), attemptSynchronously: synchronousLoad).start(next: { next in
                let data = next.availableSize == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: [])
                subscriber.putNext(data ?? decodedThumbnailData)
            }, error: subscriber.putError, completed: subscriber.putCompletion)
            
            return ActionDisposable {
                fetchedDisposable.dispose()
                thumbnailDisposable.dispose()
            }
        }
        return thumbnail
    } else {
        return .single(decodedThumbnailData)
    }
}

public func chatSecretMessageVideo(account: Account, userLocation: MediaResourceUserLocation, videoReference: FileMediaReference, synchronousLoad: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    let signal = chatSecretMessageVideoData(account: account, userLocation: userLocation, fileReference: videoReference, synchronousLoad: synchronousLoad)
    
    return signal
    |> map { thumbnailData in
        return { arguments in
            guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
                return nil
            }
            
            if arguments.drawingSize.width.isLessThanOrEqualTo(0.0) || arguments.drawingSize.height.isLessThanOrEqualTo(0.0) {
                return nil
            }
            
            let drawingRect = arguments.drawingRect
            let fittedSize = arguments.imageSize.aspectFilled(arguments.boundingSize).fitted(arguments.imageSize)
            let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
            
            var blurredImage: UIImage?
            
            if blurredImage == nil {
                if let thumbnailData = thumbnailData, let imageSource = CGImageSourceCreateWithData(thumbnailData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                    let thumbnailSize = CGSize(width: image.width, height: image.height)
                    let thumbnailContextSize = thumbnailSize.aspectFilled(CGSize(width: 40.0, height: 40.0))
                    if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) {
                        thumbnailContext.withFlippedContext { c in
                            c.interpolationQuality = .none
                            c.draw(image, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                        }
                        imageFastBlur(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                        
                        let thumbnailContext2Size = thumbnailSize.aspectFitted(CGSize(width: 100.0, height: 100.0))
                        if let thumbnailContext2 = DrawingContext(size: thumbnailContext2Size, scale: 1.0) {
                            thumbnailContext2.withFlippedContext { c in
                                c.interpolationQuality = .none
                                if let image = thumbnailContext.generateImage()?.cgImage {
                                    c.draw(image, in: CGRect(origin: CGPoint(), size: thumbnailContext2Size).insetBy(dx: -4.0, dy: -4.0))
                                }
                            }
                            imageFastBlur(Int32(thumbnailContext2Size.width), Int32(thumbnailContext2Size.height), Int32(thumbnailContext2.bytesPerRow), thumbnailContext2.bytes)
                            
                            blurredImage = thumbnailContext2.generateImage()
                        }
                    }
                }
            }
            
            context.withFlippedContext { c in
                c.setBlendMode(.copy)
                if arguments.imageSize.width < arguments.boundingSize.width || arguments.imageSize.height < arguments.boundingSize.height {
                    c.fill(arguments.drawingRect)
                }
                
                c.setBlendMode(.copy)
                if let blurredImage = blurredImage, let cgImage = blurredImage.cgImage {
                    c.interpolationQuality = .low
                    drawImage(context: c, image: cgImage, orientation: .up, in: fittedRect)
                }
                
                if !arguments.insets.left.isEqual(to: 0.0) {
                    c.clear(CGRect(origin: CGPoint(), size: CGSize(width: arguments.insets.left, height: context.size.height)))
                }
                if !arguments.insets.right.isEqual(to: 0.0) {
                    c.clear(CGRect(origin: CGPoint(x: context.size.width - arguments.insets.right, y: 0.0), size: CGSize(width: arguments.insets.right, height: context.size.height)))
                }
            }
            
            if arguments.corners.topLeft.radius > 40.0 {
            } else {
                addCorners(context, arguments: arguments)
            }
            
            return context
        }
    }
}

private func orientationFromExif(orientation: Int) -> UIImage.Orientation {
    switch orientation {
        case 1:
            return .up;
        case 3:
            return .down;
        case 8:
            return .left;
        case 6:
            return .right;
        case 2:
            return .upMirrored;
        case 4:
            return .downMirrored;
        case 5:
            return .leftMirrored;
        case 7:
            return .rightMirrored;
        default:
            return .up
    }
}

public func imageOrientationFromSource(_ source: CGImageSource) -> UIImage.Orientation {
    if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) {
        let dict = properties as NSDictionary
        if let value = dict.object(forKey: kCGImagePropertyOrientation) as? NSNumber {
            return orientationFromExif(orientation: value.intValue)
        }
    }
    
    return .up
}

private func rotationFor(_ orientation: UIImage.Orientation) -> CGFloat {
    switch orientation {
        case .left:
            return CGFloat.pi / 2.0
        case .right:
            return -CGFloat.pi / 2.0
        case .down:
            return -CGFloat.pi
        default:
            return 0.0
    }
}

public func drawImage(context: CGContext, image: CGImage, orientation: UIImage.Orientation, in rect: CGRect) {
    var restore = true
    var drawRect = rect
    switch orientation {
        case .left:
            fallthrough
        case .right:
            fallthrough
        case .down:
            let angle = rotationFor(orientation)
            context.saveGState()
            context.translateBy(x: rect.midX, y: rect.midY)
            context.rotate(by: angle)
            context.translateBy(x: -rect.midX, y: -rect.midY)
            var t = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            t = t.rotated(by: angle)
            t = t.translatedBy(x: -rect.midX, y: -rect.midY)
            
            drawRect = rect.applying(t)
        case .leftMirrored:
            context.saveGState()
            context.translateBy(x: rect.midX, y: rect.midY)
            context.rotate(by: -CGFloat.pi / 2.0)
            context.translateBy(x: -rect.midX, y: -rect.midY)
            var t = CGAffineTransform(translationX: rect.midX, y: rect.midY)
            t = t.rotated(by: -CGFloat.pi / 2.0)
            t = t.translatedBy(x: -rect.midX, y: -rect.midY)
            
            drawRect = rect.applying(t)
        default:
            restore = false
    }
    context.draw(image, in: drawRect)
    if restore {
        context.restoreGState()
    }
}

public func chatMessageImageFile(account: Account, userLocation: MediaResourceUserLocation, fileReference: FileMediaReference, thumbnail: Bool, fetched: Bool = false, autoFetchFullSizeThumbnail: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    let signal: Signal<Tuple3<Data?, String?, Bool>, NoError>
    if thumbnail {
        signal = chatMessageImageFileThumbnailDatas(account: account, userLocation: userLocation, fileReference: fileReference, autoFetchFullSizeThumbnail: true)
    } else {
        signal = chatMessageFileDatas(account: account, userLocation: userLocation, fileReference: fileReference, progressive: false, fetched: fetched)
    }
    
    return signal
    |> map { value in
        let thumbnailData = value._0
        let fullSizePath = value._1
        let fullSizeComplete = value._2
        return { arguments in
            assertNotOnMainThread()
            guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
                return nil
            }
            
            let drawingRect = arguments.drawingRect
            var fittedSize: CGSize
            if thumbnail {
                fittedSize = arguments.imageSize.aspectFilled(arguments.boundingSize)
            } else {
                fittedSize = arguments.imageSize.aspectFilled(arguments.boundingSize).fitted(arguments.imageSize)
            }
            
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if let fullSizePath = fullSizePath {
                if fullSizeComplete {
                    let options = NSMutableDictionary()
                    options.setValue(max(fittedSize.width * context.scale, fittedSize.height * context.scale) as NSNumber, forKey: kCGImageSourceThumbnailMaxPixelSize as String)
                    options.setValue(true as NSNumber, forKey: kCGImageSourceCreateThumbnailFromImageAlways as String)
                    if let imageSource = CGImageSourceCreateWithURL(URL(fileURLWithPath: fullSizePath) as CFURL, nil), let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                        if thumbnail {
                            fittedSize = CGSize(width: CGFloat(image.width), height: CGFloat(image.height)).aspectFilled(arguments.boundingSize)
                        }
                    }
                }
                
                if fullSizeImage == nil, fileReference.media.mimeType == "image/jxl" {
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: fullSizePath), options: [.mappedIfSafe]), let image = decompressImageFromJPEGXL(data: data) {
                        fullSizeImage = image.cgImage
                    }
                }
            }
            
            var thumbnailImage: CGImage?
            var clearContext = false
            if let thumbnailData = thumbnailData {
                if let imageSource = CGImageSourceCreateWithData(thumbnailData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                    if fullSizeImage == nil {
                        imageOrientation = imageOrientationFromSource(imageSource)
                    }
                    thumbnailImage = image
                    if thumbnail {
                        fittedSize = CGSize(width: CGFloat(image.width), height: CGFloat(image.height)).aspectFilled(arguments.boundingSize)
                    }
                } else if let image = WebP.convert(fromWebP: thumbnailData) {
                    thumbnailImage = image.cgImage
                    clearContext = true
                    if thumbnail {
                        fittedSize = CGSize(width: CGFloat(image.size.width), height: CGFloat(image.size.height)).aspectFilled(arguments.boundingSize)
                    }
                }
            }
            
            let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
            
            var blurredThumbnailImage: UIImage?
            if let thumbnailImage = thumbnailImage {
                if max(thumbnailImage.width, thumbnailImage.height) > 200 {
                    blurredThumbnailImage = UIImage(cgImage: thumbnailImage)
                } else {
                    let thumbnailSize = CGSize(width: thumbnailImage.width, height: thumbnailImage.height)
                    
                    let initialThumbnailContextFittingSize = fittedSize.fitted(CGSize(width: 100.0, height: 100.0))
                    
                    let thumbnailContextSize = thumbnailSize.aspectFitted(initialThumbnailContextFittingSize)
                    if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0, clear: clearContext) {
                        thumbnailContext.withFlippedContext { c in
                            c.interpolationQuality = .none
                            c.draw(thumbnailImage, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                        }
                        imageFastBlur(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                        
                        var thumbnailContextFittingSize = CGSize(width: floor(arguments.drawingSize.width * 0.5), height: floor(arguments.drawingSize.width * 0.5))
                        if thumbnailContextFittingSize.width < 150.0 || thumbnailContextFittingSize.height < 150.0 {
                            thumbnailContextFittingSize = thumbnailContextFittingSize.aspectFilled(CGSize(width: 150.0, height: 150.0))
                        }
                        
                        if thumbnailContextFittingSize.width > thumbnailContextSize.width {
                            let additionalContextSize = thumbnailContextFittingSize
                            if let additionalBlurContext = DrawingContext(size: additionalContextSize, scale: 1.0, clear: clearContext) {
                                additionalBlurContext.withFlippedContext { c in
                                    c.interpolationQuality = .default
                                    if let image = thumbnailContext.generateImage()?.cgImage {
                                        c.draw(image, in: CGRect(origin: CGPoint(), size: additionalContextSize))
                                    }
                                }
                                imageFastBlur(Int32(additionalContextSize.width), Int32(additionalContextSize.height), Int32(additionalBlurContext.bytesPerRow), additionalBlurContext.bytes)
                                blurredThumbnailImage = additionalBlurContext.generateImage()
                            }
                        } else {
                            blurredThumbnailImage = thumbnailContext.generateImage()
                        }
                    }
                }
            }
            
            context.withFlippedContext { c in
                if let emptyColor = arguments.emptyColor {
                    c.setFillColor(emptyColor.cgColor)
                    c.fill(drawingRect)
                }
                
                c.setBlendMode(.copy)
                if arguments.boundingSize != fittedSize && !fetched {
                    c.fill(drawingRect)
                }
                
                c.setBlendMode(.copy)
                if let blurredThumbnailImage = blurredThumbnailImage, let cgImage = blurredThumbnailImage.cgImage {
                    c.interpolationQuality = .low
                    drawImage(context: c, image: cgImage, orientation: imageOrientation, in: fittedRect)
                }
                
                if let fullSizeImage = fullSizeImage {
                    c.setBlendMode(.normal)
                    c.interpolationQuality = .medium
                    drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                }
            }
            
            addCorners(context, arguments: arguments)
            
            return context
        }
    }
}

public func instantPageImageFile(account: Account, userLocation: MediaResourceUserLocation, fileReference: FileMediaReference, fetched: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    return chatMessageFileDatas(account: account, userLocation: userLocation, fileReference: fileReference, progressive: false, fetched: fetched)
    |> map { value in
        let fullSizePath = value._1
        let fullSizeComplete = value._2
        return { arguments in
            assertNotOnMainThread()
            guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
                return nil
            }
            
            let drawingRect = arguments.drawingRect
            let fittedSize = arguments.imageSize.aspectFilled(arguments.boundingSize).fitted(arguments.imageSize)
            
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if let fullSizePath = fullSizePath {
                if fullSizeComplete {
                    let options = NSMutableDictionary()
                    options.setValue(max(fittedSize.width * context.scale, fittedSize.height * context.scale) as NSNumber, forKey: kCGImageSourceThumbnailMaxPixelSize as String)
                    options.setValue(true as NSNumber, forKey: kCGImageSourceCreateThumbnailFromImageAlways as String)
                    if let imageSource = CGImageSourceCreateWithURL(URL(fileURLWithPath: fullSizePath) as CFURL, nil), let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, options) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                }
            }
            
            let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
            
            context.withFlippedContext { c in
                if var fullSizeImage = fullSizeImage {
                    if let color = arguments.emptyColor, imageRequiresInversion(fullSizeImage), let tintedImage = generateTintedImage(image: UIImage(cgImage: fullSizeImage), color: color)?.cgImage {
                        fullSizeImage = tintedImage
                    }
                    
                    c.setBlendMode(.normal)
                    c.interpolationQuality = .medium
                    drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                }
            }
            
            addCorners(context, arguments: arguments)
            
            return context
        }
    }
}

public func svgIconImageFile(account: Account, fileReference: FileMediaReference?, stickToTop: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    let data: Signal<EngineMediaResource.ResourceData, NoError>
    if let fileReference = fileReference {
        data = TelegramEngine(account: account).resources.cachedRepresentation(resource: EngineMediaResource(fileReference.media.resource), representation: CachedPreparedSvgRepresentation(), complete: false, fetch: true)
    } else {
        data = Signal { subscriber in
            if let url = getAppBundle().url(forResource: "durgerking", withExtension: "placeholder"), let data = try? Data(contentsOf: url, options: .mappedRead) {
                subscriber.putNext(EngineMediaResource.ResourceData(path: url.path, availableSize: Int64(data.count), isComplete: true))
                subscriber.putCompletion()
            }
            return EmptyDisposable
        }
    }
    
    return data
    |> map { value in
        let fullSizePath = value.path
        let fullSizeComplete = value.isComplete
        return { arguments in
            guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
                return nil
            }
            
            let drawingRect = arguments.drawingRect
            var fittedSize = arguments.imageSize.aspectFilled(arguments.boundingSize).fitted(arguments.imageSize)
            
            var fullSizeImage: UIImage?
            let imageOrientation: UIImage.Orientation = .up
            
            if fullSizeComplete, let data = try? Data(contentsOf: URL(fileURLWithPath: fullSizePath)) {
                let renderSize: CGSize
                if stickToTop {
                    renderSize = .zero
                } else {
                    renderSize = CGSize(width: 90.0, height: 90.0)
                }
                fullSizeImage = renderPreparedImage(data, renderSize, .clear, UIScreenScale, false)
                if let image = fullSizeImage {
                    fittedSize = image.size.aspectFitted(arguments.boundingSize)
                }
            }
            
            var fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
            if stickToTop {
                fittedRect.origin.y = drawingRect.size.height - fittedSize.height
            }
            
            context.withFlippedContext { c in
                if let fullSizeImage = fullSizeImage?.cgImage {
                    c.setBlendMode(.normal)
                    c.interpolationQuality = .medium
                    drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                }
            }
            
            addCorners(context, arguments: arguments)
            
            return context
        }
    }
}

private func avatarGalleryPhotoDatas(account: Account, fileReference: FileMediaReference? = nil, representations: [ImageRepresentationWithReference], immediateThumbnailData: Data?, autoFetchFullSize: Bool = false, attemptSynchronously: Bool = false, skipThumbnail: Bool = false) -> Signal<Tuple3<Data?, Data?, Bool>, NoError> {
    if let smallestRepresentation = smallestImageRepresentation(representations.map({ $0.representation })), let largestRepresentation = largestImageRepresentation(representations.map({ $0.representation })), let smallestIndex = representations.firstIndex(where: { $0.representation == smallestRepresentation }), let largestIndex = representations.firstIndex(where: { $0.representation == largestRepresentation }) {
       
        let maybeFullSize = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(largestRepresentation.resource), attemptSynchronously: attemptSynchronously)
    
        let signal = maybeFullSize
        |> take(1)
        |> mapToSignal { maybeData -> Signal<Tuple3<Data?, Data?, Bool>, NoError> in
            if maybeData.isComplete {
                let loadedData: Data? = try? Data(contentsOf: URL(fileURLWithPath: maybeData.path), options: [])
                return .single(Tuple(nil, loadedData, true))
            } else {
                let decodedThumbnailData = immediateThumbnailData.flatMap(decodeTinyThumbnail)
                let fetchedThumbnail: Signal<FetchResourceSourceType, FetchResourceError>
                if let _ = decodedThumbnailData {
                    fetchedThumbnail = .complete()
                } else {
                    fetchedThumbnail = TelegramEngine(account: account).resources.fetch(reference: representations[smallestIndex].reference, userLocation: .other, userContentType: .avatar)
                }
                let fetchedFullSize = TelegramEngine(account: account).resources.fetch(reference: representations[largestIndex].reference, userLocation: .other, userContentType: .avatar)
                
                let thumbnail = Signal<Data?, NoError> { subscriber in
                    if let decodedThumbnailData = decodedThumbnailData {
                        subscriber.putNext(decodedThumbnailData)
                        subscriber.putCompletion()
                        return EmptyDisposable
                    } else {
                        let fetchedDisposable = fetchedThumbnail.start()
                        let thumbnailDisposable = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(smallestRepresentation.resource), attemptSynchronously: attemptSynchronously).start(next: { next in
                            subscriber.putNext(next.availableSize == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []))
                        }, error: subscriber.putError, completed: subscriber.putCompletion)
                        
                        return ActionDisposable {
                            fetchedDisposable.dispose()
                            thumbnailDisposable.dispose()
                        }
                    }
                }
    
                let fullSizeData: Signal<Tuple2<Data?, Bool>, NoError>
                
                if autoFetchFullSize {
                    fullSizeData = Signal<Tuple2<Data?, Bool>, NoError> { subscriber in
                        let fetchedFullSizeDisposable = fetchedFullSize.start()
                        let fullSizeDisposable = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(largestRepresentation.resource), attemptSynchronously: attemptSynchronously).start(next: { next in
                            subscriber.putNext(Tuple(next.availableSize == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []), next.isComplete))
                        }, error: subscriber.putError, completed: subscriber.putCompletion)
                        
                        return ActionDisposable {
                            fetchedFullSizeDisposable.dispose()
                            fullSizeDisposable.dispose()
                        }
                    }
                } else {
                    fullSizeData = TelegramEngine(account: account).resources.data(resource: EngineMediaResource(largestRepresentation.resource))
                    |> map { next -> Tuple2<Data?, Bool> in
                        return Tuple(next.availableSize == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []), next.isComplete)
                    }
                }
                
                if skipThumbnail {
                    return fullSizeData |> mapToSignal { value -> Signal <Tuple3<Data?, Data?, Bool>, NoError> in
                        if value._1 {
                            return .single(Tuple(nil, value._0, value._1))
                        } else {
                            return .complete()
                        }
                    }
                } else {
                    return thumbnail |> mapToSignal { thumbnailData in
                        return fullSizeData |> map { value in
                            return Tuple(thumbnailData, value._0, value._1)
                        }
                    }
                }
            }
        }
        
        return signal
    } else {
        return .never()
    }
}

public func chatAvatarGalleryPhoto(account: Account, representations: [ImageRepresentationWithReference], immediateThumbnailData: Data?, autoFetchFullSize: Bool = false, attemptSynchronously: Bool = false, skipThumbnail: Bool = false, skipBlurIfLarge: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    let signal = avatarGalleryPhotoDatas(account: account, representations: representations, immediateThumbnailData: immediateThumbnailData, autoFetchFullSize: autoFetchFullSize, attemptSynchronously: attemptSynchronously, skipThumbnail: skipThumbnail)
    
    return signal
    |> map { value in
        let thumbnailData = value._0
        let fullSizeData = value._1
        let fullSizeComplete = value._2
        return { arguments in
            let drawingRect = arguments.drawingRect
            var fittedSize = arguments.imageSize
            if abs(fittedSize.width - arguments.boundingSize.width).isLessThanOrEqualTo(CGFloat(1.0)) {
                fittedSize.width = arguments.boundingSize.width
            }
            if abs(fittedSize.height - arguments.boundingSize.height).isLessThanOrEqualTo(CGFloat(1.0)) {
                fittedSize.height = arguments.boundingSize.height
            }
            
            let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
            
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if let fullSizeData = fullSizeData {
                if fullSizeComplete {
                    let options = NSMutableDictionary()
                    options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                    if let imageSource = CGImageSourceCreateWithData(fullSizeData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                } else {
                    let imageSource = CGImageSourceCreateIncremental(nil)
                    CGImageSourceUpdateData(imageSource, fullSizeData as CFData, fullSizeComplete)
                    
                    let options = NSMutableDictionary()
                    options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                    if let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                        imageOrientation = imageOrientationFromSource(imageSource)
                        fullSizeImage = image
                    }
                }
            }
            
            var thumbnailImage: CGImage?
            if let thumbnailData = thumbnailData, let imageSource = CGImageSourceCreateWithData(thumbnailData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                thumbnailImage = image
            }
            
            var blurredThumbnailImage: UIImage?
            if let thumbnailImage = thumbnailImage, !skipThumbnail {
                let maxThumbnailSide = max(thumbnailImage.width, thumbnailImage.height)
                if maxThumbnailSide > 200 || (maxThumbnailSide > 120 && maxThumbnailSide < 200 && skipBlurIfLarge)  {
                    blurredThumbnailImage = UIImage(cgImage: thumbnailImage)
                } else {
                    let thumbnailSize = CGSize(width: thumbnailImage.width, height: thumbnailImage.height)
                    let initialThumbnailContextFittingSize = fittedSize.fitted(CGSize(width: 90.0, height: 90.0))
                    
                    let thumbnailContextSize = thumbnailSize.aspectFitted(initialThumbnailContextFittingSize)
                    if let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) {
                        thumbnailContext.withFlippedContext { c in
                            c.draw(thumbnailImage, in: CGRect(origin: CGPoint(), size: thumbnailContextSize))
                        }
                        telegramFastBlurMore(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)
                        
                        var thumbnailContextFittingSize = CGSize(width: floor(arguments.drawingSize.width * 0.5), height: floor(arguments.drawingSize.width * 0.5))
                        if thumbnailContextFittingSize.width < 150.0 || thumbnailContextFittingSize.height < 150.0 {
                            thumbnailContextFittingSize = thumbnailContextFittingSize.aspectFilled(CGSize(width: 150.0, height: 150.0))
                        }
                        
                        if thumbnailContextFittingSize.width > thumbnailContextSize.width {
                            let additionalContextSize = thumbnailContextFittingSize
                            if let additionalBlurContext = DrawingContext(size: additionalContextSize, scale: 1.0) {
                                additionalBlurContext.withFlippedContext { c in
                                    c.interpolationQuality = .default
                                    if let image = thumbnailContext.generateImage()?.cgImage {
                                        c.draw(image, in: CGRect(origin: CGPoint(), size: additionalContextSize))
                                    }
                                }
                                imageFastBlur(Int32(additionalContextSize.width), Int32(additionalContextSize.height), Int32(additionalBlurContext.bytesPerRow), additionalBlurContext.bytes)
                                blurredThumbnailImage = additionalBlurContext.generateImage()
                            }
                        } else {
                            blurredThumbnailImage = thumbnailContext.generateImage()
                        }
                    }
                }
            }
            
            guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
                return nil
            }
            
            context.withFlippedContext { c in
                c.setBlendMode(.copy)
                if arguments.imageSize.width < arguments.boundingSize.width || arguments.imageSize.height < arguments.boundingSize.height {
                    c.fill(arguments.drawingRect)
                }
                
                c.setBlendMode(.copy)
                if let blurredThumbnailImage = blurredThumbnailImage, let cgImage = blurredThumbnailImage.cgImage {
                    c.interpolationQuality = .default
                    drawImage(context: c, image: cgImage, orientation: imageOrientation, in: fittedRect)
                    c.setBlendMode(.normal)
                }
                
                if let fullSizeImage = fullSizeImage {
                    c.interpolationQuality = .medium
                    drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                }
            }
            
            addCorners(context, arguments: arguments)
            
            return context
        }
    }
}

public func chatWebFileImage(account: Account, file: TelegramMediaWebFile) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    return TelegramEngine(account: account).resources.data(resource: EngineMediaResource(file.resource))
    |> map { fullSizeData in
        return { arguments in
            guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
                return nil
            }
            
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if fullSizeData.isComplete {
                let options = NSMutableDictionary()
                options[kCGImageSourceShouldCache as NSString] = false as NSNumber
                if let imageSource = CGImageSourceCreateWithURL(URL(fileURLWithPath: fullSizeData.path) as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                    imageOrientation = imageOrientationFromSource(imageSource)
                    fullSizeImage = image
                }
                
                if let fullSizeImage = fullSizeImage {
                    let drawingRect = arguments.drawingRect
                    var fittedSize = CGSize(width: CGFloat(fullSizeImage.width), height: CGFloat(fullSizeImage.height)).aspectFilled(drawingRect.size)
                    if abs(fittedSize.width - arguments.boundingSize.width).isLessThanOrEqualTo(CGFloat(1.0)) {
                        fittedSize.width = arguments.boundingSize.width
                    }
                    if abs(fittedSize.height - arguments.boundingSize.height).isLessThanOrEqualTo(CGFloat(1.0)) {
                        fittedSize.height = arguments.boundingSize.height
                    }
                    
                    let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
                    
                    context.withFlippedContext { c in
                        c.setBlendMode(.copy)
                        if arguments.imageSize.width < arguments.boundingSize.width || arguments.imageSize.height < arguments.boundingSize.height {
                            c.fill(arguments.drawingRect)
                        }
                        
                        c.setBlendMode(.copy)
                        
                        c.interpolationQuality = .medium
                        drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                        
                        c.setBlendMode(.normal)
                    }
                }
            } else {
                context.withFlippedContext { c in
                    c.setBlendMode(.copy)
                    c.setFillColor((arguments.emptyColor ?? UIColor.white).cgColor)
                    c.fill(arguments.drawingRect)
                    
                    c.setBlendMode(.normal)
                }
            }
            
            addCorners(context, arguments: arguments)
            
            return context
        }
    }
}

private let precomposedSmallAlbumArt = Atomic<UIImage?>(value: nil)

public func albumArtThumbnailData(engine: TelegramEngine, thumbnail: ExternalMusicAlbumArtResource, attemptSynchronously: Bool = false) -> Signal<Data?, NoError> {
    return engine.resources.custom(
        id: thumbnail.id.stringRepresentation,
        fetch: EngineMediaResource.Fetch {
            return fetchExternalMusicAlbumArtResource(engine: engine, file: thumbnail.file, resource: thumbnail)
        },
        attemptSynchronously: attemptSynchronously
    )
    |> mapToSignal { data in
        if data.isComplete {
            let loadedData: Data? = try? Data(contentsOf: URL(fileURLWithPath: data.path), options: [])
            return .single(loadedData)
        } else {
            return .single(nil)
        }
    }
    |> distinctUntilChanged(isEqual: { lhs, rhs in
        if lhs == nil && rhs == nil {
            return true
        } else {
            return false
        }
    })
}

private func albumArtFullSizeDatas(engine: TelegramEngine, file: FileMediaReference?, thumbnail: ExternalMusicAlbumArtResource, fullSize: ExternalMusicAlbumArtResource, autoFetchFullSize: Bool = true) -> Signal<Tuple3<Data?, Data?, Bool>, NoError> {
    return engine.resources.custom(
        id: fullSize.id.stringRepresentation,
        fetch: nil,
        attemptSynchronously: false
    )
    |> take(1)
    |> mapToSignal { data in
        if data.isComplete {
            let loadedData: Data? = try? Data(contentsOf: URL(fileURLWithPath: data.path), options: [])
            return .single(Tuple(nil, loadedData, true))
        } else {
            return combineLatest(
                engine.resources.custom(
                    id: thumbnail.id.stringRepresentation,
                    fetch: EngineMediaResource.Fetch {
                        return fetchExternalMusicAlbumArtResource(engine: engine, file: file, resource: thumbnail)
                    },
                    attemptSynchronously: false
                ),
                engine.resources.custom(
                    id: fullSize.id.stringRepresentation,
                    fetch: autoFetchFullSize ? EngineMediaResource.Fetch {
                        return fetchExternalMusicAlbumArtResource(engine: engine, file: file, resource: fullSize)
                    } : nil,
                    attemptSynchronously: false
                )
            )
            |> mapToSignal { thumbnail, fullSize in
                if fullSize.isComplete {
                    let loadedData: Data? = try? Data(contentsOf: URL(fileURLWithPath: fullSize.path), options: [])
                    return .single(Tuple(nil, loadedData, true))
                } else if thumbnail.isComplete {
                    let loadedData: Data? = try? Data(contentsOf: URL(fileURLWithPath: thumbnail.path), options: [])
                    return .single(Tuple(loadedData, nil, false))
                } else {
                    return .single(Tuple(nil, nil, false))
                }
            }
        }
    }
    |> distinctUntilChanged(isEqual: { lhs, rhs in
        if (lhs._0 == nil && lhs._1 == nil) && (rhs._0 == nil && rhs._1 == nil) {
            return true
        } else {
            return false
        }
    })
}

private func drawAlbumArtPlaceholder(into c: CGContext, arguments: TransformImageArguments, thumbnail: Bool) {
    c.setBlendMode(.copy)
    c.setFillColor(UIColor(rgb: 0xeeeeee).cgColor)
    c.fill(arguments.drawingRect)
    
    c.setBlendMode(.normal)
    
    if thumbnail {
        var image: UIImage?
        let precomposed = precomposedSmallAlbumArt.with { $0 }
        if let precomposed = precomposed {
            image = precomposed
        } else {
            if let sourceImage = UIImage(bundleImageName: "GlobalMusicPlayer/AlbumArtPlaceholder"), let cgImage = sourceImage.cgImage {
                
                let fittedSize = sourceImage.size.aspectFitted(CGSize(width: 28.0, height: 28.0))
                
                image = generateImage(fittedSize, contextGenerator: { size, context in
                    context.clear(CGRect(origin: CGPoint(), size: size))
                    context.draw(cgImage, in: CGRect(origin: CGPoint(), size: size))
                })
                
                if let image = image {
                    let _ = precomposedSmallAlbumArt.swap(image)
                }
            }
        }
        if let image = image, let cgImage = image.cgImage {
            c.draw(cgImage, in: CGRect(origin: CGPoint(x: floor(arguments.drawingRect.size.width - image.size.width) / 2.0, y: floor(arguments.drawingRect.size.height - image.size.height) / 2.0), size: image.size))
        }
    } else {
        if let sourceImage = UIImage(bundleImageName: "GlobalMusicPlayer/AlbumArtPlaceholder"), let cgImage = sourceImage.cgImage {
            let fittedSize = sourceImage.size.aspectFitted(CGSize(width: floor(arguments.drawingRect.size.width * 0.66), height: floor(arguments.drawingRect.size.width * 0.66)))
            
            c.draw(cgImage, in: CGRect(origin: CGPoint(x: floor(arguments.drawingRect.size.width - fittedSize.width) / 2.0, y: floor(arguments.drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize))
        }
    }
}

public func playerAlbumArt(engine: TelegramEngine, fileReference: FileMediaReference?, albumArt: SharedMediaPlaybackAlbumArt?, thumbnail: Bool, overlayColor: UIColor? = nil, emptyColor: UIColor? = nil, drawPlaceholderWhenEmpty: Bool = true, attemptSynchronously: Bool = false) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    let postbox = engine.account.postbox
    var fileArtworkData: Signal<Data?, NoError> = .single(nil)
    if let fileReference = fileReference {
        let size = thumbnail ? CGSize(width: 48.0, height: 48.0) : CGSize(width: 320.0, height: 320.0)
        fileArtworkData = fileArtworkData
        |> then(
            postbox.mediaBox.cachedResourceRepresentation(fileReference.media.resource, representation: CachedAlbumArtworkRepresentation(size: size), complete: false, fetch: true)
            |> map { data -> Data? in
                if data.complete, let fileData = try? Data(contentsOf: URL(fileURLWithPath: data.path), options: .mappedRead) {
                    return fileData
                } else {
                    return nil
                }
            }
        )
    }

    func previewArtworkData(fileReference: FileMediaReference) -> Signal<Data?, NoError> {
        guard let smallestRepresentation = smallestImageRepresentation(fileReference.media.previewRepresentations) else {
            return .single(nil)
        }

        let thumbnailResource = smallestRepresentation.resource
        let fetchedThumbnail = fetchedMediaResource(mediaBox: postbox.mediaBox, userLocation: .other, userContentType: .image, reference: fileReference.resourceReference(thumbnailResource))

        return Signal<Data?, NoError> { subscriber in
            let fetchedDisposable = fetchedThumbnail.start()
            let thumbnailDisposable = postbox.mediaBox.resourceData(thumbnailResource, attemptSynchronously: attemptSynchronously).start(next: { next in
                subscriber.putNext(next.size == 0 ? nil : try? Data(contentsOf: URL(fileURLWithPath: next.path), options: []))
            }, error: subscriber.putError, completed: subscriber.putCompletion)

            return ActionDisposable {
                fetchedDisposable.dispose()
                thumbnailDisposable.dispose()
            }
        }
    }

    var immediateArtworkData: Signal<Tuple3<Data?, Data?, Bool>, NoError> = .single(Tuple(nil, nil, false))

    if let fileReference = fileReference, thumbnail, smallestImageRepresentation(fileReference.media.previewRepresentations) != nil {
        let thumbnail = previewArtworkData(fileReference: fileReference)
        immediateArtworkData = thumbnail
        |> map { thumbnailData in
            return Tuple(thumbnailData, nil, false)
        }
    } else if let albumArt = albumArt, !albumArt.thumbnailResource.title.isEmpty && !albumArt.thumbnailResource.performer.isEmpty {
        if thumbnail {
            immediateArtworkData = albumArtThumbnailData(engine: engine, thumbnail: albumArt.thumbnailResource, attemptSynchronously: attemptSynchronously)
            |> map { thumbnailData in
                return Tuple(thumbnailData, nil, false)
            }
        } else {
            let previewData: Signal<Data?, NoError>
            if let fileReference = fileReference {
                previewData = previewArtworkData(fileReference: fileReference)
            } else {
                previewData = .single(nil)
            }

            immediateArtworkData = combineLatest(
                albumArtFullSizeDatas(engine: engine, file: fileReference, thumbnail: albumArt.thumbnailResource, fullSize: albumArt.fullSizeResource),
                previewData
            )
            |> map { remoteArtworkData, previewData in
                let remoteFullSizeData = remoteArtworkData._1
                let shouldUsePreviewFallback: Bool
                if remoteArtworkData._2 {
                    if let remoteFullSizeData = remoteFullSizeData {
                        shouldUsePreviewFallback = remoteFullSizeData.isEmpty
                    } else {
                        shouldUsePreviewFallback = true
                    }
                } else {
                    shouldUsePreviewFallback = false
                }

                if shouldUsePreviewFallback {
                    return Tuple(previewData, nil, false)
                } else {
                    return remoteArtworkData
                }
            }
        }
    } else {
        immediateArtworkData = .single(Tuple(nil, nil, false))
    }
    
    return combineLatest(fileArtworkData, immediateArtworkData)
    |> map { fileArtworkData, remoteArtworkData in
        let remoteThumbnailData = remoteArtworkData._0
        let remoteFullSizeData = remoteArtworkData._1
        let remoteFullSizeComplete = remoteArtworkData._2
        return { arguments in
            guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
                return nil
            }
            
            // Artwork comes from the sender's file or a remote source: decoded with its dimensions checked, and only
            // as large as the drawing needs.
            let fillingPixelSize = CGSize(width: arguments.drawingRect.size.width * context.scale, height: arguments.drawingRect.size.height * context.scale)
            var sourceImage: CGImage?
            if let fileArtworkData = fileArtworkData, let image = decodeUntrustedImage(fileArtworkData, fillingPixelSize: fillingPixelSize) {
                sourceImage = image
            } else if remoteFullSizeComplete, let fullSizeData = remoteFullSizeData, let image = decodeUntrustedImage(fullSizeData, fillingPixelSize: fillingPixelSize) {
                sourceImage = image
            } else if let thumbnailData = remoteThumbnailData, let image = decodeUntrustedImage(thumbnailData, fillingPixelSize: fillingPixelSize) {
                sourceImage = image
            }
            
            if let cgImage = sourceImage {
                let imageSize = CGSize(width: CGFloat(cgImage.width), height: CGFloat(cgImage.height)).aspectFilled(arguments.drawingRect.size)
                context.withFlippedContext { c in
                    c.draw(cgImage, in: CGRect(origin: CGPoint(x: floor((arguments.drawingRect.size.width - imageSize.width) / 2.0), y: floor((arguments.drawingRect.size.height - imageSize.height) / 2.0)), size: imageSize))
                    if let overlayColor = overlayColor {
                        c.setFillColor(overlayColor.cgColor)
                        c.fill(arguments.drawingRect)
                    }
                }
            } else {
                if let emptyColor = emptyColor {
                    context.withFlippedContext { c in
                        let rect = arguments.drawingRect
                        c.setFillColor(emptyColor.cgColor)
                        c.fill(rect)
                    }
                } else if drawPlaceholderWhenEmpty {
                    context.withFlippedContext { c in
                        drawAlbumArtPlaceholder(into: c, arguments: arguments, thumbnail: thumbnail)
                    }
                } else {
                    return nil
                }
            }
            
            addCorners(context, arguments: arguments)
            
            return context
        }
    }
}

public func securePhoto(account: Account, resource: TelegramMediaResource, accessContext: SecureIdAccessContext) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    return securePhotoInternal(account: account, resource: resource, accessContext: accessContext) |> map { $0.1 }
}

public func securePhotoInternal(account: Account, resource: TelegramMediaResource, accessContext: SecureIdAccessContext) -> Signal<(() -> CGSize?, (TransformImageArguments) -> DrawingContext?), NoError> {
    let signal = Signal<MediaResourceData, NoError> { subscriber in
        let fetched = TelegramEngine(account: account).resources.fetchedResource(resource: EngineMediaResource(resource)).start()
        let data = account.postbox.mediaBox.resourceData(resource, option: .complete(waitUntilFetchStatus: false)).start(next: { next in
            subscriber.putNext(next)
        }, completed: {
            subscriber.putCompletion()
        })
        return ActionDisposable {
            fetched.dispose()
            data.dispose()
        }
    }
    |> map { next -> Data? in
        if next.size == 0 {
            return nil
        } else {
            return decryptedResourceData(data: next, resource: resource, params: accessContext)
        }
    }
    
    return signal |> map { fullSizeData in
        return ({
            if let fullSizeData = fullSizeData, let imageSource = CGImageSourceCreateWithData(fullSizeData as CFData, nil) {
                let options = NSMutableDictionary()
                options.setObject(true as NSNumber, forKey: kCGImagePropertyPixelWidth as NSString)
                options.setObject(true as NSNumber, forKey: kCGImagePropertyPixelHeight as NSString)
                if let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, options as CFDictionary) {
                    let dict = properties as NSDictionary
                    if let width = dict.object(forKey: kCGImagePropertyPixelWidth as NSString), let height = dict.object(forKey: kCGImagePropertyPixelHeight as NSString) {
                        if let width = width as? NSNumber, let height = height as? NSNumber {
                            return CGSize(width: CGFloat(width.floatValue), height: CGFloat(height.floatValue))
                        }
                    }
                }
            }
            return CGSize(width: 128.0, height: 128.0)
        }, { arguments in
            var fullSizeImage: CGImage?
            var imageOrientation: UIImage.Orientation = .up
            if let fullSizeData = fullSizeData {
                let options = NSMutableDictionary()
                if let imageSource = CGImageSourceCreateWithData(fullSizeData as CFData, nil), let image = CGImageSourceCreateImageAtIndex(imageSource, 0, options as CFDictionary) {
                    imageOrientation = imageOrientationFromSource(imageSource)
                    fullSizeImage = image
                }
            }
            
            if let fullSizeImage = fullSizeImage {
                guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
                    return nil
                }
                
                let fittedSize = CGSize(width: fullSizeImage.width, height: fullSizeImage.height).aspectFilled(arguments.boundingSize)
                let drawingRect = arguments.drawingRect
                
                let fittedRect = CGRect(origin: CGPoint(x: drawingRect.origin.x + (drawingRect.size.width - fittedSize.width) / 2.0, y: drawingRect.origin.y + (drawingRect.size.height - fittedSize.height) / 2.0), size: fittedSize)
                
                context.withFlippedContext { c in
                    c.setBlendMode(.copy)
                    if arguments.boundingSize.width > arguments.imageSize.width || arguments.boundingSize.height > arguments.imageSize.height {
                        c.fill(arguments.drawingRect)
                    }
                    
                    c.interpolationQuality = .medium
                    drawImage(context: c, image: fullSizeImage, orientation: imageOrientation, in: fittedRect)
                }
                
                addCorners(context, arguments: arguments)
                
                return context
            } else {
                return nil
            }
        })
    }
}

public func callDefaultBackground() -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    return .single({ arguments in
        guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
            return nil
        }
        context.withFlippedContext { c in
            let colors = [UIColor(rgb: 0x466f92).cgColor, UIColor(rgb: 0x244f74).cgColor]
            var locations: [CGFloat] = [1.0, 0.0]
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: &locations)!
            c.drawLinearGradient(gradient, start: CGPoint(), end: CGPoint(x: 0.0, y: arguments.drawingSize.height), options: CGGradientDrawingOptions())
        }
        return context
    })
}

public func solidColorImage(_ color: UIColor) -> Signal<(TransformImageArguments) -> DrawingContext?, NoError> {
    return .single({ arguments in
        guard let context = DrawingContext(size: arguments.drawingSize, clear: true) else {
            return nil
        }
        
        context.withFlippedContext { c in
            c.setFillColor(color.withAlphaComponent(1.0).cgColor)
            c.fill(arguments.drawingRect)
        }
        
        addCorners(context, arguments: arguments)
        
        return context
    })
}
