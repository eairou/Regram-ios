import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import UIKit
import TinyThumbnail
import Display
import FastBlur
import MozjpegBinding
import Accelerate
import ManagedFile
import RGSimpleSettings // mycode 资料页媒体网格图片限制

private func adjustSaturationInContext(context: DrawingContext, saturation: CGFloat) {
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


private func generateBlurredThumbnail(image: UIImage, adjustSaturation: Bool = false) -> UIImage? {
    let thumbnailContextSize = CGSize(width: 32.0, height: 32.0)
    guard let thumbnailContext = DrawingContext(size: thumbnailContextSize, scale: 1.0) else {
        return nil
    }

    let filledSize = image.size.aspectFilled(thumbnailContextSize)
    let imageRect = CGRect(origin: CGPoint(x: (thumbnailContextSize.width - filledSize.width) / 2.0, y: (thumbnailContextSize.height - filledSize.height) / 2.0), size: filledSize)

    thumbnailContext.withFlippedContext { c in
        c.draw(image.cgImage!, in: imageRect)
    }
    telegramFastBlurMore(Int32(thumbnailContextSize.width), Int32(thumbnailContextSize.height), Int32(thumbnailContext.bytesPerRow), thumbnailContext.bytes)

    if adjustSaturation {
        adjustSaturationInContext(context: thumbnailContext, saturation: 1.7)
    }
    
    return thumbnailContext.generateImage()
}

// mycode 缩放缓存键：限制路径的渐进式段把段字节数编进键，同一 resource
// 不同段同宽不再共用一份缩放图。否则兜底小段的同宽缩放图会被误认成所选段
// 已到齐（直接 final 不再下载），切设置换段同宽也换不掉。
// rgSizeLimit 为 Int64.max（普通档/视频封面/Story/头像）保持原键不动
private func rgScaledRepresentationId(imageType: DirectMediaImageCache.ImageType, rgSizeLimit: Int64) -> String {
    var representationId: String
    switch imageType {
    case .blurredThumbnail:
        representationId = "blurred32"
    case let .square(width, aspectRatio):
        if aspectRatio == 1.0 {
            representationId = "shm\(width)"
        } else {
            representationId = "shm\(width)-\(aspectRatio)"
        }
        if rgSizeLimit < Int64.max {
            representationId += "-rg\(rgSizeLimit)"
        }
    }
    return representationId
}

private func storeImage(context: DrawingContext, mediaBox: MediaBox, resourceId: MediaResourceId, imageType: DirectMediaImageCache.ImageType, rgSizeLimit: Int64 = Int64.max) -> UIImage? {
    let representationId = rgScaledRepresentationId(imageType: imageType, rgSizeLimit: rgSizeLimit)
    let path = mediaBox.cachedRepresentationPathForId(resourceId.stringRepresentation, representationId: representationId, keepDuration: .general)
    
    if context.size.width <= 70.0 && context.size.height <= 70.0 {
        guard let file = ManagedFile(queue: nil, path: path, mode: .readwrite) else {
            return nil
        }
        var header: UInt32 = 0xcaf2
        let _ = file.write(&header, count: 4)
        var width: UInt16 = UInt16(context.size.width)
        let _ = file.write(&width, count: 2)
        var height: UInt16 = UInt16(context.size.height)
        let _ = file.write(&height, count: 2)

        var source = vImage_Buffer()
        source.width = UInt(context.size.width)
        source.height = UInt(context.size.height)
        source.rowBytes = context.bytesPerRow
        source.data = context.bytes

        var target = vImage_Buffer()
        target.width = UInt(context.size.width)
        target.height = UInt(context.size.height)
        target.rowBytes = Int(context.size.width) * 2
        let targetLength = Int(target.height) * target.rowBytes
        let targetData = malloc(targetLength)!
        defer {
            free(targetData)
        }
        target.data = targetData

        vImageConvert_BGRA8888toRGB565(&source, &target, vImage_Flags(kvImageDoNotTile))

        let _ = file.write(targetData, count: targetLength)
        if let pathData = path.data(using: .utf8), let size = file.getSize() {
            mediaBox.cacheStorageBox.update(id: pathData, size: size)
        }

        return context.generateImage()
    } else {
        guard let image = context.generateImage(), let resultData = image.jpegData(compressionQuality: 0.7) else {
            return nil
        }
        let _ = try? resultData.write(to: URL(fileURLWithPath: path))
        if let pathData = path.data(using: .utf8) {
            mediaBox.cacheStorageBox.update(id: pathData, size: Int64(resultData.count))
        }
        return image
    }
}

private func loadImage(data: Data) -> UIImage? {
    if data.count > 4 + 2 + 2 + 2 {
        var header: UInt32 = 0
        withUnsafeMutableBytes(of: &header, { header in
            data.copyBytes(to: header.baseAddress!.assumingMemoryBound(to: UInt8.self), from: 0 ..< 4)
        })
        if header == 0xcaf1 {
            var width: UInt16 = 0
            withUnsafeMutableBytes(of: &width, { width in
                data.copyBytes(to: width.baseAddress!.assumingMemoryBound(to: UInt8.self), from: 4 ..< (4 + 2))
            })
            var height: UInt16 = 0
            withUnsafeMutableBytes(of: &height, { height in
                data.copyBytes(to: height.baseAddress!.assumingMemoryBound(to: UInt8.self), from: (4 + 2) ..< (4 + 2 + 2))
            })
            var bytesPerRow: UInt16 = 0
            withUnsafeMutableBytes(of: &bytesPerRow, { bytesPerRow in
                data.copyBytes(to: bytesPerRow.baseAddress!.assumingMemoryBound(to: UInt8.self), from: (4 + 2 + 2) ..< (4 + 2 + 2 + 2))
            })

            let imageData = data.subdata(in: (4 + 2 + 2 + 2) ..< data.count)
            guard let dataProvider = CGDataProvider(data: imageData as CFData) else {
                return nil
            }

            if let image = CGImage(
                width: Int(width),
                height: Int(height),
                bitsPerComponent: DeviceGraphicsContextSettings.shared.bitsPerComponent,
                bitsPerPixel: DeviceGraphicsContextSettings.shared.bitsPerPixel,
                bytesPerRow: Int(bytesPerRow),
                space: DeviceGraphicsContextSettings.shared.colorSpace,
                bitmapInfo: DeviceGraphicsContextSettings.shared.opaqueBitmapInfo,
                provider: dataProvider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            ) {
                return UIImage(cgImage: image, scale: 1.0, orientation: .up)
            } else {
                return nil
            }
        } else if header == 0xcaf2 {
            var width: UInt16 = 0
            withUnsafeMutableBytes(of: &width, { width in
                data.copyBytes(to: width.baseAddress!.assumingMemoryBound(to: UInt8.self), from: 4 ..< (4 + 2))
            })
            var height: UInt16 = 0
            withUnsafeMutableBytes(of: &height, { height in
                data.copyBytes(to: height.baseAddress!.assumingMemoryBound(to: UInt8.self), from: (4 + 2) ..< (4 + 2 + 2))
            })

            return data.withUnsafeBytes { data -> UIImage? in
                let sourceBytes = data.baseAddress!

                var source = vImage_Buffer()
                source.width = UInt(width)
                source.height = UInt(height)
                source.rowBytes = Int(width * 2)
                source.data = UnsafeMutableRawPointer(mutating: sourceBytes.advanced(by: 4 + 2 + 2))

                guard let context = DrawingContext(size: CGSize(width: CGFloat(width), height: CGFloat(height)), scale: 1.0, opaque: true, clear: false) else {
                    return nil
                }

                var target = vImage_Buffer()
                target.width = UInt(width)
                target.height = UInt(height)
                target.rowBytes = context.bytesPerRow
                target.data = context.bytes

                vImageConvert_RGB565toBGRA8888(0xff, &source, &target, vImage_Flags(kvImageDoNotTile))

                return context.generateImage()
            }
        }
    }
    
    if let decompressedImage = decompressImage(data) {
        return decompressedImage
    }

    return UIImage(data: data)
}


// mycode 资料页媒体网格图片选档与跨路线认账：与 PhotoResources 同一口径
// （普通路线只用普通档按尺寸上限、渐进式路线只用渐进式档按 KB 上限、
// 可用指长边大于 200、渐进式被排除的最小段不算可用（默认不排除）、超限开关关时限制内无可用不下载；
// 本地候选不小于所选质量才认账不下载，小于只兜底显示不挡下载）。
// 这里不能依赖 PhotoResources（Postbox 已依赖本模块，会成环），所以按同一规则选档，
// 改选档或认账规则时两边一起改。只管消息图片，视频文件封面和 Story 不走这里
private func rgProfileGridCappedResource(message: Message, image: TelegramMediaImage, mediaBox: MediaBox) -> (resource: MediaResourceReference, size: Int64, fetchAllowed: Bool, fallbackResource: MediaResourceReference?, fallbackSize: Int64)? {
    guard RGSimpleSettings.shared.photoAutoDownloadLimitEnabled else {
        return nil
    }
    let rgRoute = RGPhotoAutoDownloadRoute.normalized(RGSimpleSettings.shared.photoAutoDownloadRoute)
    let rgAllowOver = RGSimpleSettings.shared.photoAutoDownloadAllowOverLimitLowest
    let rgReference = MediaReference.message(message: MessageReference(message), media: image).abstract
    func rgIsUsable(_ representation: TelegramMediaImageRepresentation) -> Bool {
        return max(representation.dimensions.width, representation.dimensions.height) > 200
    }
    func rgDimension(_ representation: TelegramMediaImageRepresentation) -> Int32 {
        return max(representation.dimensions.width, representation.dimensions.height)
    }
    // mycode 本地候选：普通档整文件完整，或渐进式已缓存任一可用分界段
    var rgCandidates: [(representation: TelegramMediaImageRepresentation, size: Int64, dimension: Int32, byteSize: Int64, isProgressive: Bool)] = []
    for representation in image.representations where rgIsUsable(representation) {
        if representation.progressiveSizes.contains(where: { $0 > 0 }) {
            let boundaries = Array(Set(representation.progressiveSizes.map { Int64($0) }.filter { $0 > 0 })).sorted()
            let usableBoundaries = Array(boundaries.dropFirst(min(RGPhotoProgressiveExcludeSmallest.normalized(RGSimpleSettings.shared.photoProgressiveExcludeSmallest).excludedCount, max(0, boundaries.count - 1))))
            let totalSize = boundaries.last ?? representation.resource.size ?? 0
            if mediaBox.completedResourcePath(representation.resource) != nil {
                rgCandidates.append((representation, totalSize > 0 ? totalSize : Int64.max, rgDimension(representation), totalSize, true))
            } else if let boundary = usableBoundaries.last(where: { mediaBox.internal_resourceDataIsCached(id: representation.resource.id, size: totalSize, in: 0 ..< $0) }) {
                rgCandidates.append((representation, boundary, rgDimension(representation), boundary, true))
            }
        } else if mediaBox.completedResourcePath(representation.resource) != nil {
            rgCandidates.append((representation, Int64.max, rgDimension(representation), representation.resource.size ?? 0, false))
        }
    }
    // mycode 当前路线所选档/段：无当前路线档或限制内无可用且不许超限时为空，绝不跨路线下载
    var rgSelected: (representation: TelegramMediaImageRepresentation, size: Int64)?
    if rgRoute == .progressive {
        if let progressiveRepresentation = image.representations.first(where: { $0.progressiveSizes.contains(where: { $0 > 0 }) }), rgIsUsable(progressiveRepresentation) {
            let boundaries = Array(Set(progressiveRepresentation.progressiveSizes.map { Int64($0) }.filter { $0 > 0 })).sorted()
            let usableBoundaries = Array(boundaries.dropFirst(min(RGPhotoProgressiveExcludeSmallest.normalized(RGSimpleSettings.shared.photoProgressiveExcludeSmallest).excludedCount, max(0, boundaries.count - 1))))
            let limitBytes = Int64(max(Int(RGSimpleSettings.shared.photoProgressiveAutoDownloadMaxKB), 0)) * 1024
            if let boundary = usableBoundaries.last(where: { $0 <= limitBytes }) ?? (rgAllowOver ? usableBoundaries.first : nil) {
                rgSelected = (progressiveRepresentation, boundary)
            }
        }
    } else {
        let maxDimension = RGPhotoAutoDownloadSize.normalized(RGSimpleSettings.shared.photoAutoDownloadSize).maxDimension
        let representations = image.representations.filter { rgIsUsable($0) && !$0.progressiveSizes.contains(where: { $0 > 0 }) }
        let withinLimit = representations.filter { rgDimension($0) <= Int32(maxDimension) }
        if let representation = withinLimit.max(by: { rgDimension($0) < rgDimension($1) }) ?? (rgAllowOver ? representations.min(by: { rgDimension($0) < rgDimension($1) }) : nil) {
            rgSelected = (representation, Int64.max)
        }
    }
    func rgMeetsSelected(_ candidate: (representation: TelegramMediaImageRepresentation, size: Int64, dimension: Int32, byteSize: Int64, isProgressive: Bool)) -> Bool {
        guard let rgSelected = rgSelected else {
            return true
        }
        // mycode 同路线渐进式看字节段是否达到所选段，其余看长边是否不小于所选档
        if rgRoute == .progressive, candidate.isProgressive {
            return candidate.byteSize >= rgSelected.size
        }
        return candidate.dimension >= rgDimension(rgSelected.representation)
    }
    let rgMeeting = rgCandidates.filter(rgMeetsSelected)
    let rgPool = rgMeeting.isEmpty ? rgCandidates : rgMeeting
    let rgBestCandidate = rgPool.max(by: { lhs, rhs in
        let lhsRoute = lhs.isProgressive == (rgRoute == .progressive)
        let rhsRoute = rhs.isProgressive == (rgRoute == .progressive)
        if lhsRoute != rhsRoute {
            return rhsRoute
        }
        if lhs.dimension != rhs.dimension {
            return lhs.dimension < rhs.dimension
        }
        return lhs.byteSize < rhs.byteSize
    })
    if let rgBestCandidate = rgBestCandidate, rgSelected == nil || rgMeetsSelected(rgBestCandidate) {
        // mycode 达标候选认账只读本地；无所选档时本地候选也只读显示，不跨路线下载
        return (rgReference.resourceReference(rgBestCandidate.representation.resource), rgBestCandidate.size, false, nil, Int64.max)
    }
    if let rgSelected = rgSelected {
        // mycode 小于所选质量的候选只兜底显示，所选档照常下载
        return (rgReference.resourceReference(rgSelected.representation.resource), rgSelected.size, true, rgBestCandidate.map { rgReference.resourceReference($0.representation.resource) }, rgBestCandidate?.size ?? Int64.max)
    }
    return nil
}

public final class DirectMediaImageCache {
    public final class GetMediaResult {
        public let image: UIImage?
        public let blurredImage: UIImage?
        public let loadSignal: Signal<UIImage?, NoError>?
        // mycode 真图片专用：(图, 是否本代 final)，final 通知与设置观察者保活拆开。
        // loadSignal 只发图、不完成（完成是终态，会连观察者一起销毁，切设置就换不了图）；
        // 本代到齐发 (图, true)，切设置重建后新一代再发一轮 degraded/final，
        // 同宽新图靠 final 被网格接受替换兜底图。消费方二选一订阅，不要两个都订
        public let rgImageFinalSignal: Signal<(UIImage?, Bool), NoError>?

        init(image: UIImage?, blurredImage: UIImage? = nil, loadSignal: Signal<UIImage?, NoError>?, rgImageFinalSignal: Signal<(UIImage?, Bool), NoError>? = nil) {
            self.image = image
            self.blurredImage = blurredImage
            self.loadSignal = loadSignal
            self.rgImageFinalSignal = rgImageFinalSignal
        }
    }

    fileprivate enum ImageType {
        case blurredThumbnail
        case square(width: Int, aspectRatio: CGFloat)
    }

    private let account: Account

    public init(account: Account) {
        self.account = account
    }

    private func getCachePath(resourceId: MediaResourceId, imageType: ImageType, rgSizeLimit: Int64 = Int64.max) -> String {
        // mycode 与 storeImage 同一键规则，限制路径按段字节区分同宽缩放图
        let representationId = rgScaledRepresentationId(imageType: imageType, rgSizeLimit: rgSizeLimit)
        return TelegramEngine(account: self.account).resources.cachedRepresentationPath(id: resourceId.stringRepresentation, representationId: representationId, keepDuration: .general)
    }

    private func getLoadSignal(width: Int, aspectRatio: CGFloat, userLocation: MediaResourceUserLocation, userContentType: MediaResourceUserContentType, resource: MediaResourceReference, resourceSizeLimit: Int64, rgFetchAllowed: Bool = true, rgFallbackResource: MediaResourceReference? = nil, rgFallbackSize: Int64 = Int64.max, rgScaledCacheSizeLimit: Int64 = Int64.max) -> Signal<UIImage?, NoError>? {
        // mycode 小于所选质量的本地候选先兜底显示，所选档下完再切换；
        // 兜底只读本地零下载，所选档到齐后不再被兜底覆盖。
        // 兜底与所选各按自己的段字节存缩放缓存，同宽不互相冒充
        if let rgFallbackResource = rgFallbackResource, rgFallbackResource.resource.id != resource.resource.id || rgFallbackSize != resourceSizeLimit {
            let rgMainSignal = self.getLoadSignal(width: width, aspectRatio: aspectRatio, userLocation: userLocation, userContentType: userContentType, resource: resource, resourceSizeLimit: resourceSizeLimit, rgFetchAllowed: rgFetchAllowed, rgScaledCacheSizeLimit: rgScaledCacheSizeLimit)
            let rgFallbackSignal = self.getLoadSignal(width: width, aspectRatio: aspectRatio, userLocation: userLocation, userContentType: userContentType, resource: rgFallbackResource, resourceSizeLimit: rgFallbackSize, rgFetchAllowed: false, rgScaledCacheSizeLimit: rgFallbackSize)
            return Signal { subscriber in
                let rgLock = NSLock()
                var rgMainArrived = false
                let rgFallbackDisposable = rgFallbackSignal?.start(next: { image in
                    rgLock.lock()
                    let rgShouldEmit = !rgMainArrived
                    rgLock.unlock()
                    if rgShouldEmit, let image = image {
                        subscriber.putNext(image)
                    }
                })
                let rgMainDisposable = rgMainSignal?.start(next: { image in
                    if let image = image {
                        rgLock.lock()
                        rgMainArrived = true
                        rgLock.unlock()
                        subscriber.putNext(image)
                    }
                }, completed: {
                    subscriber.putCompletion()
                })
                return ActionDisposable {
                    rgFallbackDisposable?.dispose()
                    rgMainDisposable?.dispose()
                }
            }
        }
        return Signal { subscriber in
            // mycode rgFetchAllowed 关时只读本地等图到齐，零下载（限制内无可用档）
            let fetch: Disposable? = rgFetchAllowed ? TelegramEngine(account: self.account).resources.fetch(
                reference: resource,
                userLocation: userLocation,
                userContentType: userContentType,
                ranges: [(0 ..< resourceSizeLimit, .default)],
                statsCategory: .image,
                reportResultStatus: false,
                preferBackgroundReferenceRevalidation: false,
                continueInBackground: false
            ).start() : nil

            let dataSignal: Signal<Data?, NoError>
            if resourceSizeLimit < Int64.max {
                dataSignal = TelegramEngine(account: self.account).resources.rangeData(resource: EngineMediaResource(resource.resource), size: resourceSizeLimit, range: 0 ..< resourceSizeLimit)
                |> map { data, _ -> Data? in
                    return data
                }
            } else {
                dataSignal = TelegramEngine(account: self.account).resources.data(resource: EngineMediaResource(resource.resource))
                |> filter { data in
                    return data.isComplete
                }
                |> take(1)
                |> map { data -> Data? in
                    return try? Data(contentsOf: URL(fileURLWithPath: data.path))
                }
            }

            let data = dataSignal.start(next: { data in
                if let data = data, let image = UIImage(data: data) {
                    let scaledSize = CGSize(width: CGFloat(width), height: floor(CGFloat(width) / aspectRatio))
                    guard let scaledContext = DrawingContext(size: scaledSize, scale: 1.0, opaque: true) else {
                        subscriber.putNext(nil)
                        subscriber.putCompletion()
                        return
                    }
                    scaledContext.withFlippedContext { context in
                        let filledSize = image.size.aspectFilled(scaledSize)
                        let imageRect = CGRect(origin: CGPoint(x: (scaledSize.width - filledSize.width) / 2.0, y: (scaledSize.height - filledSize.height) / 2.0), size: filledSize)
                        context.draw(image.cgImage!, in: imageRect)
                    }

                    if let scaledImage = storeImage(context: scaledContext, mediaBox: self.account.postbox.mediaBox, resourceId: resource.resource.id, imageType: .square(width: width, aspectRatio: aspectRatio), rgSizeLimit: rgScaledCacheSizeLimit) { // mycode 限制路径按段存缩放缓存
                        subscriber.putNext(scaledImage)
                        subscriber.putCompletion()
                    }
                }
            })

            return ActionDisposable {
                fetch?.dispose()
                data.dispose()
            }
        }
    }

    private func getProgressiveSize(mediaReference: AnyMediaReference, width: Int, representations: [TelegramMediaImageRepresentation]) -> (resource: MediaResourceReference, size: Int64)? {
        if let representation = representations.first(where: { !$0.progressiveSizes.isEmpty }) {
            let selectedSize: Int64
            let progressiveSizes = representation.progressiveSizes
            if progressiveSizes.count > 0 && width <= 64 {
                selectedSize = Int64(progressiveSizes[0])
            } else if progressiveSizes.count > 2 && width <= 160 {
                selectedSize = Int64(progressiveSizes[2])
            } else if progressiveSizes.count > 4 && width <= 400 {
                selectedSize = Int64(progressiveSizes[4])
            } else {
                selectedSize = Int64.max
            }
            return (mediaReference.resourceReference(representation.resource), selectedSize)
        } else {
            for representation in representations.sorted(by: { $0.dimensions.width < $1.dimensions.width }) {
                if Int(Float(representation.dimensions.width) * 1.2) >= width {
                    return (mediaReference.resourceReference(representation.resource), Int64.max)
                }
            }
            if let representation = representations.last {
                return (mediaReference.resourceReference(representation.resource), Int64.max)
            }
            return nil
        }
    }

    private func getResource(message: Message, image: TelegramMediaImage, width: Int) -> (resource: MediaResourceReference, size: Int64)? {
        return self.getProgressiveSize(mediaReference: MediaReference.message(message: MessageReference(message), media: image).abstract, width: width, representations: image.representations)
    }

    private func getResource(message: Message, file: TelegramMediaFile, width: Int) -> (resource: MediaResourceReference, size: Int64)? {
        return self.getProgressiveSize(mediaReference: MediaReference.message(message: MessageReference(message), media: file).abstract, width: width, representations: file.previewRepresentations)
    }
    
    private func getResource(peer: PeerReference, story: EngineStoryItem, image: TelegramMediaImage, width: Int) -> (resource: MediaResourceReference, size: Int64)? {
        return self.getProgressiveSize(mediaReference: MediaReference.story(peer: peer, id: story.id, media: image).abstract, width: width, representations: image.representations)
    }

    private func getResource(peer: PeerReference, story: EngineStoryItem, file: TelegramMediaFile, width: Int) -> (resource: MediaResourceReference, size: Int64)? {
        return self.getProgressiveSize(mediaReference: MediaReference.story(peer: peer, id: story.id, media: file).abstract, width: width, representations: file.previewRepresentations)
    }

    private func getImageSynchronous(message: Message, userLocation: MediaResourceUserLocation, media: Media, width: Int, aspectRatio: CGFloat, possibleWidths: [Int], includeBlurred: Bool, rgBypassPhotoLimit: Bool = false) -> GetMediaResult? { // mycode 视频封面豁免图片限制，保持上游拉取
        var immediateThumbnailData: Data?
        var resource: (resource: MediaResourceReference, size: Int64)?
        var rgFetchAllowed = true // mycode 限制内无可用档时只读本地，零下载
        var rgFallbackResource: MediaResourceReference? // mycode 小于所选质量的本地候选，只兜底显示
        var rgFallbackSize: Int64 = Int64.max
        var rgIsCapped = false // mycode 是否走了限制选档，缩放缓存键按段区分只限这条路
        if let image = media as? TelegramMediaImage {
            immediateThumbnailData = image.immediateThumbnailData
            // mycode 剧透模糊态只用内嵌预览，零下载也不读本地清晰图；
            // includeBlurred 由资料页网格按剧透/敏感状态传入，视频文件不走这条
            if includeBlurred && !rgBypassPhotoLimit {
                var rgBlurredImage: UIImage?
                if let data = immediateThumbnailData.flatMap(decodeTinyThumbnail), let loadedImage = loadImage(data: data) {
                    rgBlurredImage = generateBlurredThumbnail(image: loadedImage, adjustSaturation: true)
                }
                return GetMediaResult(image: rgBlurredImage, blurredImage: rgBlurredImage, loadSignal: nil)
            }
            // mycode 资料页媒体网格接入图片限制：限制开只拉所选档/段，
            // 不再按网格宽度拉渐进式段或普通档绕过上限；所选档为空零下载只读本地
            if !rgBypassPhotoLimit, let rgCapped = rgProfileGridCappedResource(message: message, image: image, mediaBox: self.account.postbox.mediaBox) {
                resource = (rgCapped.resource, rgCapped.size)
                rgFetchAllowed = rgCapped.fetchAllowed
                rgFallbackResource = rgCapped.fallbackResource
                rgFallbackSize = rgCapped.fallbackSize
                rgIsCapped = true
            } else if !rgBypassPhotoLimit && RGSimpleSettings.shared.photoAutoDownloadLimitEnabled {
                // mycode 限制开且没有任何可用档：只剩内嵌预览，零下载
                var rgBlurredImage: UIImage?
                if let data = immediateThumbnailData.flatMap(decodeTinyThumbnail), let loadedImage = loadImage(data: data) {
                    rgBlurredImage = generateBlurredThumbnail(image: loadedImage)
                }
                return GetMediaResult(image: rgBlurredImage, blurredImage: nil, loadSignal: nil)
            } else {
                resource = self.getResource(message: message, image: image, width: width)
            }
        } else if let file = media as? TelegramMediaFile {
            immediateThumbnailData = file.immediateThumbnailData
            resource = self.getResource(message: message, file: file, width: width)
        }

        guard let resource = resource else {
            return nil
        }
        
        
        var blurredImage: UIImage?
        if includeBlurred, let data = immediateThumbnailData.flatMap(decodeTinyThumbnail), let image = loadImage(data: data), let blurredImageValue = generateBlurredThumbnail(image: image, adjustSaturation: true) {
            blurredImage = blurredImageValue
        }
        
        // mycode 限制路径缩放缓存按所选段字节查：兜底小段的同宽缩放图
        // 不再冒充所选段已到齐，所选段照常下载/读本地并同宽替换兜底图；
        // 切设置换段同宽也查新段的键，能换。非限制路径保持原键
        let rgSelectedCacheSizeLimit = rgIsCapped ? resource.size : Int64.max
        var resultImage: UIImage?
        for otherWidth in possibleWidths.reversed() {
            if otherWidth == width {
                if let data = try? Data(contentsOf: URL(fileURLWithPath: self.getCachePath(resourceId: resource.resource.resource.id, imageType: .square(width: otherWidth, aspectRatio: aspectRatio), rgSizeLimit: rgSelectedCacheSizeLimit))), let image = loadImage(data: data) {
                    return GetMediaResult(image: image, blurredImage: blurredImage, loadSignal: nil)
                }
            } else {
                if let data = try? Data(contentsOf: URL(fileURLWithPath: self.getCachePath(resourceId: resource.resource.resource.id, imageType: .square(width: otherWidth, aspectRatio: aspectRatio), rgSizeLimit: rgSelectedCacheSizeLimit))), let image = loadImage(data: data) {
                    resultImage = image
                }
            }
        }

        if resultImage == nil, let rgFallbackResource = rgFallbackResource {
            // mycode 兜底候选按它自己的段字节查缩放缓存，先显示它，
            // 所选档下完再同宽替换
            for otherWidth in possibleWidths.reversed() {
                if let data = try? Data(contentsOf: URL(fileURLWithPath: self.getCachePath(resourceId: rgFallbackResource.resource.id, imageType: .square(width: otherWidth, aspectRatio: aspectRatio), rgSizeLimit: rgFallbackSize))), let image = loadImage(data: data) {
                    resultImage = image
                    break
                }
            }
        }
        if resultImage == nil {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: self.getCachePath(resourceId: resource.resource.resource.id, imageType: .blurredThumbnail))), let image = loadImage(data: data) {
                resultImage = image
            } else if let data = immediateThumbnailData.flatMap(decodeTinyThumbnail), let image = loadImage(data: data) {
                if let blurredImageValue = generateBlurredThumbnail(image: image) {
                    resultImage = blurredImageValue
                }
            }
        }
        
        return GetMediaResult(image: resultImage, blurredImage: blurredImage, loadSignal: self.getLoadSignal(width: width, aspectRatio: aspectRatio, userLocation: userLocation, userContentType: .image, resource: resource.resource, resourceSizeLimit: resource.size, rgFetchAllowed: rgFetchAllowed, rgFallbackResource: rgFallbackResource, rgFallbackSize: rgFallbackSize, rgScaledCacheSizeLimit: rgSelectedCacheSizeLimit)) // mycode 只拉所选档或只读本地，兜底候选只读显示
    }

    public func blurredImmediateThumbnail(media: Media) -> UIImage? {
        var immediateThumbnailData: Data?
        if let image = media as? TelegramMediaImage {
            immediateThumbnailData = image.immediateThumbnailData
        } else if let file = media as? TelegramMediaFile {
            immediateThumbnailData = file.immediateThumbnailData
        }
        guard let data = immediateThumbnailData.flatMap(decodeTinyThumbnail), let image = loadImage(data: data) else {
            return nil
        }
        return generateBlurredThumbnail(image: image)
    }

    public func getImage(message: Message, media: Media, width: Int, possibleWidths: [Int], includeBlurred: Bool = false, synchronous: Bool, rgBypassPhotoLimit: Bool = false) -> GetMediaResult? { // mycode 视频封面豁免图片限制
        let rgResult: GetMediaResult?
        if synchronous {
            rgResult = self.getImageSynchronous(message: message, userLocation: .peer(message.id.peerId), media: media, width: width, aspectRatio: 1.0, possibleWidths: possibleWidths, includeBlurred: includeBlurred, rgBypassPhotoLimit: rgBypassPhotoLimit)
        } else {
            var immediateThumbnailData: Data?
            if let image = media as? TelegramMediaImage {
                immediateThumbnailData = image.immediateThumbnailData
            } else if let file = media as? TelegramMediaFile {
                immediateThumbnailData = file.immediateThumbnailData
            }
            var blurredImage: UIImage?
            if includeBlurred, let data = immediateThumbnailData.flatMap(decodeTinyThumbnail), let image = loadImage(data: data), let blurredImageValue = generateBlurredThumbnail(image: image, adjustSaturation: true) {
                blurredImage = blurredImageValue
            }
            rgResult = GetMediaResult(image: nil, blurredImage: blurredImage, loadSignal: Signal { subscriber in
                // mycode 异步分支同样补传豁免，视频封面不能被图片限制误伤
                let result = self.getImageSynchronous(message: message, userLocation: .peer(message.id.peerId), media: media, width: width, aspectRatio: 1.0, possibleWidths: possibleWidths, includeBlurred: includeBlurred, rgBypassPhotoLimit: rgBypassPhotoLimit)
                guard let result = result else {
                    subscriber.putNext(nil)
                    subscriber.putCompletion()

                    return EmptyDisposable
                }

                if let image = result.image {
                    subscriber.putNext(image)
                }

                if let signal = result.loadSignal {
                    return signal.start(next: subscriber.putNext, error: subscriber.putError, completed: subscriber.putCompletion)
                } else {
                    subscriber.putCompletion()

                    return EmptyDisposable
                }
            }
            |> runOn(.concurrentDefaultQueue()))
        }
        // mycode 真图片切图片设置立即作废旧拉取、按新设置重建；
        // 视频文件和视频封面豁免不包装，行为保持原样。只改徽标全显不重建。
        // final 通知与观察者保活拆开：信号完成是终态且会销毁观察者，
        // 所以这里永不 putCompletion，本代到齐发 (图, true) 表示 final，
        // 观察者活到消费方 dispose 为止，切设置能再发新一代同宽图替换
        guard let rgResult = rgResult, media is TelegramMediaImage, !rgBypassPhotoLimit else {
            return rgResult
        }
        let rgInitialLoadSignal = rgResult.loadSignal
        let rgInitialImage = rgResult.image
        // mycode 外层闭包弱捕获 self，与内层观察者弱捕获一致，避免强弱捕获冲突报错
        let rgImageFinalSignal: Signal<(UIImage?, Bool), NoError> = Signal { [weak self] subscriber in
            let rgLock = NSLock()
            var rgCurrentDisposable: Disposable?
            var rgDisposed = false
            var rgGeneration = 0
            var rgFingerprint = RGSimpleSettings.shared.rgPhotoAutoDownloadFingerprint
            func rgStart(_ loadSignal: Signal<UIImage?, NoError>?, image: UIImage?) {
                rgLock.lock()
                if rgDisposed {
                    rgLock.unlock()
                    return
                }
                rgGeneration += 1
                let rgCurrentGeneration = rgGeneration
                let rgPreviousDisposable = rgCurrentDisposable
                rgCurrentDisposable = nil
                rgLock.unlock()
                rgPreviousDisposable?.dispose()
                var rgLastImage = image
                if loadSignal == nil {
                    // mycode 本代已是同宽缓存图/模糊图/无图，直接 final；
                    // 同宽替换靠这个 final，观察者仍保活等下次切设置
                    subscriber.putNext((image, true))
                    return
                }
                if let image = image {
                    subscriber.putNext((image, false))
                }
                let rgDisposable = loadSignal?.start(next: { nextImage in
                    guard let nextImage = nextImage else {
                        return
                    }
                    rgLock.lock()
                    let rgIsCurrent = !rgDisposed && rgGeneration == rgCurrentGeneration
                    if rgIsCurrent {
                        rgLastImage = nextImage
                    }
                    rgLock.unlock()
                    if rgIsCurrent {
                        subscriber.putNext((nextImage, false))
                    }
                }, completed: {
                    rgLock.lock()
                    let rgIsCurrent = !rgDisposed && rgGeneration == rgCurrentGeneration
                    let rgFinalImage = rgLastImage
                    rgLock.unlock()
                    if rgIsCurrent {
                        // mycode 内层完成只转成 final 通知，不完成外层信号
                        subscriber.putNext((rgFinalImage, true))
                    }
                })
                rgLock.lock()
                if rgDisposed || rgGeneration != rgCurrentGeneration {
                    rgLock.unlock()
                    rgDisposable?.dispose()
                } else {
                    rgCurrentDisposable = rgDisposable
                    rgLock.unlock()
                }
            }
            rgStart(rgInitialLoadSignal, image: rgInitialImage)
            let rgObserver = NotificationCenter.default.addObserver(forName: RGPhotoAutoDownloadSize.settingsChanged, object: nil, queue: .main) { [weak self] _ in
                guard let self = self else {
                    return
                }
                let rgNextFingerprint = RGSimpleSettings.shared.rgPhotoAutoDownloadFingerprint
                rgLock.lock()
                let rgChanged = rgNextFingerprint != rgFingerprint
                if rgChanged {
                    rgFingerprint = rgNextFingerprint
                }
                rgLock.unlock()
                guard rgChanged else {
                    return
                }
                // mycode 按新设置重新选档：旧一代先作废，新所选档再启动，
                // 新图同宽也以新一代 final 发出，能换掉旧图
                let rgNextResult = self.getImageSynchronous(message: message, userLocation: .peer(message.id.peerId), media: media, width: width, aspectRatio: 1.0, possibleWidths: possibleWidths, includeBlurred: includeBlurred, rgBypassPhotoLimit: false)
                rgStart(rgNextResult?.loadSignal, image: rgNextResult?.image)
            }
            return ActionDisposable {
                rgLock.lock()
                rgDisposed = true
                let rgDisposable = rgCurrentDisposable
                rgCurrentDisposable = nil
                rgLock.unlock()
                rgDisposable?.dispose()
                NotificationCenter.default.removeObserver(rgObserver)
            }
        }
        // mycode loadSignal 由 final 信号派生只发图：同步已返回的首图不重发，
        // final 重复同一张图不重发，切设置同宽新图照常发。不完成，
        // 观察者保活不依赖完成语义
        let rgWrappedLoadSignal: Signal<UIImage?, NoError> = Signal { subscriber in
            let rgLock = NSLock()
            var rgLastForwardedImage: UIImage?
            var rgSkipInitialImage = synchronous && rgInitialImage != nil
            return rgImageFinalSignal.start(next: { rgImage, rgIsFinal in
                guard let rgImage = rgImage else {
                    return
                }
                rgLock.lock()
                if rgSkipInitialImage {
                    rgSkipInitialImage = false
                    rgLastForwardedImage = rgImage
                    rgLock.unlock()
                    return
                }
                let rgIsRepeatFinal = rgIsFinal && rgLastForwardedImage === rgImage
                if !rgIsRepeatFinal {
                    rgLastForwardedImage = rgImage
                }
                rgLock.unlock()
                if !rgIsRepeatFinal {
                    subscriber.putNext(rgImage)
                }
            })
        }
        return GetMediaResult(image: rgResult.image, blurredImage: rgResult.blurredImage, loadSignal: rgWrappedLoadSignal, rgImageFinalSignal: rgImageFinalSignal)
    }
    
    private func getImageSynchronous(peer: PeerReference, story: EngineStoryItem, userLocation: MediaResourceUserLocation, media: Media, width: Int, aspectRatio: CGFloat, possibleWidths: [Int], includeBlurred: Bool) -> GetMediaResult? {
        var immediateThumbnailData: Data?
        var resource: (resource: MediaResourceReference, size: Int64)?
        if let image = media as? TelegramMediaImage {
            immediateThumbnailData = image.immediateThumbnailData
            resource = self.getResource(peer: peer, story: story, image: image, width: width)
        } else if let file = media as? TelegramMediaFile {
            immediateThumbnailData = file.immediateThumbnailData
            resource = self.getResource(peer: peer, story: story, file: file, width: width)
        }

        guard let resource = resource else {
            return nil
        }
        
        
        var blurredImage: UIImage?
        if includeBlurred, let data = immediateThumbnailData.flatMap(decodeTinyThumbnail), let image = loadImage(data: data), let blurredImageValue = generateBlurredThumbnail(image: image, adjustSaturation: true) {
            blurredImage = blurredImageValue
        }
        
        var resultImage: UIImage?
        for otherWidth in possibleWidths.reversed() {
            if otherWidth == width {
                if let data = try? Data(contentsOf: URL(fileURLWithPath: self.getCachePath(resourceId: resource.resource.resource.id, imageType: .square(width: otherWidth, aspectRatio: aspectRatio)))), let image = loadImage(data: data) {
                    return GetMediaResult(image: image, blurredImage: blurredImage, loadSignal: nil)
                }
            } else {
                if let data = try? Data(contentsOf: URL(fileURLWithPath: self.getCachePath(resourceId: resource.resource.resource.id, imageType: .square(width: otherWidth, aspectRatio: aspectRatio)))), let image = loadImage(data: data) {
                    resultImage = image
                }
            }
        }

        if resultImage == nil {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: self.getCachePath(resourceId: resource.resource.resource.id, imageType: .blurredThumbnail))), let image = loadImage(data: data) {
                resultImage = image
            } else if let data = immediateThumbnailData.flatMap(decodeTinyThumbnail), let image = loadImage(data: data) {
                if let blurredImageValue = generateBlurredThumbnail(image: image) {
                    resultImage = blurredImageValue
                }
            }
        }
        
        return GetMediaResult(image: resultImage, blurredImage: blurredImage, loadSignal: self.getLoadSignal(width: width, aspectRatio: aspectRatio, userLocation: userLocation, userContentType: .image, resource: resource.resource, resourceSizeLimit: resource.size))
    }
    
    private func getAvatarImageSynchronous(peer: PeerReference, resource: MediaResourceReference, immediateThumbnail: Data?, size: Int, includeBlurred: Bool) -> GetMediaResult? {
        let immediateThumbnailData: Data? = immediateThumbnail
        
        var blurredImage: UIImage?
        if includeBlurred, let data = immediateThumbnailData.flatMap(decodeTinyThumbnail), let image = loadImage(data: data), let blurredImageValue = generateBlurredThumbnail(image: image, adjustSaturation: true) {
            blurredImage = blurredImageValue
        }
        
        var resultImage: UIImage?
        if let data = try? Data(contentsOf: URL(fileURLWithPath: self.getCachePath(resourceId: resource.resource.id, imageType: .square(width: size, aspectRatio: 1.0)))), let image = loadImage(data: data) {
            return GetMediaResult(image: image, blurredImage: blurredImage, loadSignal: nil)
        }

        if resultImage == nil {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: self.getCachePath(resourceId: resource.resource.id, imageType: .blurredThumbnail))), let image = loadImage(data: data) {
                resultImage = image
            } else if let data = immediateThumbnailData.flatMap(decodeTinyThumbnail), let image = loadImage(data: data) {
                if let blurredImageValue = generateBlurredThumbnail(image: image) {
                    resultImage = blurredImageValue
                }
            }
        }
        
        return GetMediaResult(image: resultImage, blurredImage: blurredImage, loadSignal: self.getLoadSignal(width: size, aspectRatio: 1.0, userLocation: .other, userContentType: .avatar, resource: resource, resourceSizeLimit: 1 * 1024 * 1024))
    }


    public func getImage(peer: PeerReference, story: EngineStoryItem, media: Media, width: Int, aspectRatio: CGFloat, possibleWidths: [Int], includeBlurred: Bool = false, synchronous: Bool) -> GetMediaResult? {
        if synchronous {
            return self.getImageSynchronous(peer: peer, story: story, userLocation: .peer(peer.id), media: media, width: width, aspectRatio: aspectRatio, possibleWidths: possibleWidths, includeBlurred: includeBlurred)
        } else {
            var immediateThumbnailData: Data?
            if let image = media as? TelegramMediaImage {
                immediateThumbnailData = image.immediateThumbnailData
            } else if let file = media as? TelegramMediaFile {
                immediateThumbnailData = file.immediateThumbnailData
            }
            var blurredImage: UIImage?
            if includeBlurred, let data = immediateThumbnailData.flatMap(decodeTinyThumbnail), let image = loadImage(data: data), let blurredImageValue = generateBlurredThumbnail(image: image, adjustSaturation: true) {
                blurredImage = blurredImageValue
            }
            return GetMediaResult(image: nil, blurredImage: blurredImage, loadSignal: Signal { subscriber in
                let result = self.getImageSynchronous(peer: peer, story: story, userLocation: .peer(peer.id), media: media, width: width, aspectRatio: aspectRatio, possibleWidths: possibleWidths, includeBlurred: includeBlurred)
                guard let result = result else {
                    subscriber.putNext(nil)
                    subscriber.putCompletion()

                    return EmptyDisposable
                }

                if let image = result.image {
                    subscriber.putNext(image)
                }

                if let signal = result.loadSignal {
                    return signal.start(next: subscriber.putNext, error: subscriber.putError, completed: subscriber.putCompletion)
                } else {
                    subscriber.putCompletion()

                    return EmptyDisposable
                }
            }
            |> runOn(.concurrentDefaultQueue()))
        }
    }
    
    public func getAvatarImage(peer: PeerReference, resource: MediaResourceReference, immediateThumbnail: Data?, size: Int, includeBlurred: Bool = false, synchronous: Bool) -> GetMediaResult? {
        if synchronous {
            return self.getAvatarImageSynchronous(peer: peer, resource: resource, immediateThumbnail: immediateThumbnail, size: size, includeBlurred: includeBlurred)
        } else {
            var blurredImage: UIImage?
            if includeBlurred, let data = immediateThumbnail.flatMap(decodeTinyThumbnail), let image = loadImage(data: data), let blurredImageValue = generateBlurredThumbnail(image: image, adjustSaturation: true) {
                blurredImage = blurredImageValue
            }
            return GetMediaResult(image: nil, blurredImage: blurredImage, loadSignal: Signal { subscriber in
                let result = self.getAvatarImageSynchronous(peer: peer, resource: resource, immediateThumbnail: immediateThumbnail, size: size, includeBlurred: includeBlurred)
                guard let result = result else {
                    subscriber.putNext(nil)
                    subscriber.putCompletion()

                    return EmptyDisposable
                }

                if let image = result.image {
                    subscriber.putNext(image)
                }

                if let signal = result.loadSignal {
                    return signal.start(next: subscriber.putNext, error: subscriber.putError, completed: subscriber.putCompletion)
                } else {
                    subscriber.putCompletion()

                    return EmptyDisposable
                }
            }
            |> runOn(.concurrentDefaultQueue()))
        }
    }
}
