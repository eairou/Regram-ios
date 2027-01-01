import Foundation
import SwiftSignalKit
import Postbox
import TelegramCore
import TelegramUIPreferences
import AccountContext
import PhotoResources
import UniversalMediaPlayer
import ChatMessageInteractiveMediaNode
// MARK: Regram
import RGSimpleSettings
import TelegramUniversalVideoContent

private final class PrefetchMediaContext {
    let fetchDisposable = MetaDisposable()
    // MARK: Regram — validate a reused task and cancel its pending removal timer.
    let resourceId: String
    // mycode 身份含字节段上限：渐进式同一资源换 KB 上限是不同任务，
    // 不能复用旧段继续下载绕过新限制
    let rangeUpperBound: Int64
    let mode: Int
    let rgIsPhoto: Bool // mycode 切图片设置只作废图片预取，视频/文件任务不动
    var removalTimer: SwiftSignalKit.Timer?

    init(resourceId: String, rangeUpperBound: Int64 = -1, mode: Int, rgIsPhoto: Bool = false) {
        self.resourceId = resourceId
        self.rangeUpperBound = rangeUpperBound
        self.mode = mode
        self.rgIsPhoto = rgIsPhoto
    }
}

// MARK: Regram — ignore equivalent list emissions, but keep reference/version changes.
private struct RGChatPrefetchInput: Equatable {
    let messageId: MessageId
    let stableVersion: UInt32
    let mediaId: MediaId?
    let resourceId: String?
    // mycode 输入身份含字节段上限和限制指纹：切设置或所选段变化时不被等值短路挡住重判
    let rangeUpperBound: Int64
    let photoFingerprint: String
}

private func rgPrefetchCapped(_ media: Media) -> (representation: TelegramMediaImageRepresentation, range: Range<Int64>?)? {
    // mycode 预取选档与自动下载一致，优先级和实际下载对得上；
    // 渐进式按 KB 上限、限制内无可用资源不预取
    if let image = media as? TelegramMediaImage {
        let maxDimension = RGPhotoAutoDownloadSize.normalized(RGSimpleSettings.shared.photoAutoDownloadSize).maxDimension
        return rgAutoDownloadRepresentationForPhoto(image, maxDimension: maxDimension, progressiveMaxKB: Int(RGSimpleSettings.shared.photoProgressiveAutoDownloadMaxKB), allowOverLimitLowest: RGSimpleSettings.shared.photoAutoDownloadAllowOverLimitLowest)
    }
    return nil
}

private func rgPrefetchResource(_ media: Media) -> MediaResource? {
    if let capped = rgPrefetchCapped(media) {
        return capped.representation.resource
    }
    if let file = media as? TelegramMediaFile { return file.resource }
    return nil
}

struct InChatPrefetchOptions: Equatable {
    let networkType: MediaAutoDownloadNetworkType
    let peerType: MediaAutoDownloadPeerType
}

final class InChatPrefetchManager {
    private let context: AccountContext
    private var settings: MediaAutoDownloadSettings
    private var options: InChatPrefetchOptions?
    
    private var messages: [(Message, Media)] = []
    private var directionIsToLater: Bool = true
    
    private var contexts: [MediaId: PrefetchMediaContext] = [:]
    // MARK: Regram
    private let rgPriorityOwner = Int64.random(in: Int64.min ... Int64.max)
    private var rgVisibleResourceIds: [String] = []
    private var rgInput: [RGChatPrefetchInput]?
    private var rgExperimentEnabled = RGSimpleSettings.shared.mediaLoadingExperiment
    private var rgIsActive = false
    private var rgRetention = RGMediaPreloadRetention<MediaId>()
    private var rgSettingsObserver: NSObjectProtocol?
    private var rgPhotoSizeObserver: NSObjectProtocol? // mycode 图片档位变化清旧预取
    private var rgPhotoFingerprint = RGSimpleSettings.shared.rgPhotoAutoDownloadFingerprint // mycode 下载指纹，只改徽标范围时不变、不重建
    
    init(context: AccountContext) {
        self.context = context
        self.settings = context.sharedContext.currentAutomaticMediaDownloadSettings
        // MARK: Regram — switching the experiment flushes timers and stale requests.
        self.rgSettingsObserver = NotificationCenter.default.addObserver(forName: RGMediaLoadingPolicy.settingsChanged, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.rgExperimentEnabled = RGSimpleSettings.shared.mediaLoadingExperiment
            self.rgInput = nil
            self.rgDisposeAll()
            self.update()
        }
        // mycode 图片尺寸档位变化：旧档位预取任务作废，按新档位重建；
        // 共用通知也因只改徽标范围而发，先比下载指纹，没变就不作废重建
        self.rgPhotoSizeObserver = NotificationCenter.default.addObserver(forName: RGPhotoAutoDownloadSize.settingsChanged, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let fingerprint = RGSimpleSettings.shared.rgPhotoAutoDownloadFingerprint
            guard fingerprint != self.rgPhotoFingerprint else { return }
            self.rgPhotoFingerprint = fingerprint
            self.rgInput = nil // mycode 输入身份里的资源是旧选档，清掉后优先级清单按新设置算
            self.rgDisposePhotoContexts()
            self.update()
        }
    }
    
    deinit {
        // MARK: Regram
        if let observer = self.rgSettingsObserver { NotificationCenter.default.removeObserver(observer) }
        if let observer = self.rgPhotoSizeObserver { NotificationCenter.default.removeObserver(observer) } // mycode
        self.context.fetchManager.rgSetChatMediaPriority(owner: self.rgPriorityOwner, visibleResourceIds: [], preloadResourceIds: [])
        for (_, context) in self.contexts {
            context.removalTimer?.invalidate()
            context.fetchDisposable.dispose()
        }
    }
    
    func updateAutoDownloadSettings(_ settings: MediaAutoDownloadSettings) {
        if self.settings != settings {
            self.settings = settings
            // MARK: Regram — new permissions/limits must also apply to retained tasks.
            if self.rgExperimentEnabled { self.rgDisposeAll() }
            self.update()
        }
    }
    
    func updateOptions(_ options: InChatPrefetchOptions) {
        if self.options != options {
            self.options = options
            // MARK: Regram — never retain a Wi-Fi request across a cellular policy change.
            if self.rgExperimentEnabled { self.rgDisposeAll() }
            self.update()
        }
    }
    
    func updateMessages(_ messages: [(Message, Media)], directionIsToLater: Bool) {
        // MARK: Regram
        if self.rgExperimentEnabled {
            let input = messages.map { message, media -> RGChatPrefetchInput in
                // mycode 选档只算一次，资源和字节段共用同一份结果
                let rgCapped = rgPrefetchCapped(media)
                let rgResourceId = rgCapped?.representation.resource.id.stringRepresentation ?? (media as? TelegramMediaFile)?.resource.id.stringRepresentation
                return RGChatPrefetchInput(messageId: message.id, stableVersion: message.stableVersion, mediaId: media.id, resourceId: rgResourceId, rangeUpperBound: rgCapped?.range?.upperBound ?? -1, photoFingerprint: RGSimpleSettings.shared.rgPhotoAutoDownloadFingerprint)
            }
            if self.rgInput == input && self.directionIsToLater == directionIsToLater { return }
            self.rgInput = input
        }
        self.messages = messages
        self.directionIsToLater = directionIsToLater
        self.update()
    }
    
    private func update() {
        // MARK: Regram — hidden chats do not keep the experiment's prefetch alive.
        if self.rgExperimentEnabled && !self.rgIsActive {
            self.rgDisposeAll()
            self.rgPublishPriorities()
            return
        }
        guard let options = self.options else {
            return
        }
        
        var validIds = Set<MediaId>()
        for (message, media) in self.messages {
            guard let id = media.id else {
                continue
            }
            if validIds.contains(id) {
                continue
            }
            
            var mediaResource: MediaResource?
            var mediaRange: Range<Int64>? // mycode 渐进式图片只拉所选档位字节段
            
            var automaticDownload: InteractiveMediaNodeAutodownloadMode = .none
            
            if let telegramImage = media as? TelegramMediaImage {
                // mycode 先判自动下载开关，关着直接跳过，不选档不扫盘；
                // 开着才按设置档位选资源，渐进式只拉对应字节段
                if shouldDownloadMediaAutomatically(settings: self.settings, peerType: options.peerType, networkType: options.networkType, authorPeerId: nil, contactsPeerIds: [], media: .image(telegramImage)) {
                    automaticDownload = .full
                    let maxDimension = RGPhotoAutoDownloadSize.normalized(RGSimpleSettings.shared.photoAutoDownloadSize).maxDimension
                    // mycode 非渐进式看尺寸档位、渐进式看 KB 上限，无限制内资源不预取；
                    // 已有不小于所选档的完整缓存时不预取。同一任务已在跑时不重复扫盘判达标，
                    // 与节点自动入口的重复扫描靠未达标短时共用再收一层
                    if let capped = rgAutoDownloadRepresentationForPhoto(telegramImage, maxDimension: maxDimension, progressiveMaxKB: Int(RGSimpleSettings.shared.photoProgressiveAutoDownloadMaxKB), allowOverLimitLowest: RGSimpleSettings.shared.photoAutoDownloadAllowOverLimitLowest) {
                        let rgExistingMatches = self.contexts[id].map { $0.resourceId == capped.representation.resource.id.stringRepresentation && $0.rangeUpperBound == (capped.range?.upperBound ?? -1) && $0.mode == 0 } ?? false
                        if rgExistingMatches || !rgPhotoAutoDownloadIsAlreadyCached(mediaBox: self.context.account.postbox.mediaBox, photo: telegramImage, capped: capped) {
                            mediaResource = capped.representation.resource
                            mediaRange = capped.range
                        }
                    }
                }
            } else if let telegramFile = media as? TelegramMediaFile {
                mediaResource = telegramFile.resource
                // An adaptive (HLS) video plays from its quality files, never from the original: prefetching the original
                // (its first seconds, or all of it) only costs data. The bubble preloads the HLS preload quality when it is
                // shown.
                if NativeVideoContent.isHLSVideo(file: telegramFile) {
                } else if shouldDownloadMediaAutomatically(settings: self.settings, peerType: options.peerType, networkType: options.networkType, authorPeerId: nil, contactsPeerIds: [], media: .file(telegramFile)) {
                    automaticDownload = .full
                } else if shouldPredownloadMedia(settings: self.settings, peerType: options.peerType, networkType: options.networkType, media: .file(telegramFile)) {
                    automaticDownload = .prefetch
                }
            }
            
            if case .none = automaticDownload {
                continue
            }
            guard let resource = mediaResource else {
                continue
            }
            
            validIds.insert(id)
            // MARK: Regram
            let mode: Int
            if case .full = automaticDownload { mode = 0 } else { mode = 1 }
            // mycode 资源、字节段或模式任一不同就立即作废旧任务重建，不分实验开关：
            // 切 KB 上限后同一渐进式资源旧段不能继续下载
            if let current = self.contexts[id], current.resourceId != resource.id.stringRepresentation || current.rangeUpperBound != (mediaRange?.upperBound ?? -1) || current.mode != mode {
                self.rgRemoveContext(id)
            }
            let context: PrefetchMediaContext
            if let current = self.contexts[id] {
                context = current
                // MARK: Regram — rescue the original request instead of restarting it.
                self.rgRetention.rescue(id)
                current.removalTimer?.invalidate()
                current.removalTimer = nil
            } else {
                context = PrefetchMediaContext(resourceId: resource.id.stringRepresentation, rangeUpperBound: mediaRange?.upperBound ?? -1, mode: mode, rgIsPhoto: media is TelegramMediaImage) // mycode 身份含字节段上限和是否图片
                self.contexts[id] = context
                
                let priority: FetchManagerPriority = .foregroundPrefetch(direction: self.directionIsToLater ? .toLater : .toEarlier, localOrder: message.index)
                
                if case .full = automaticDownload {
                    if let image = media as? TelegramMediaImage {
                        context.fetchDisposable.set(messageMediaImageInteractiveFetched(fetchManager: self.context.fetchManager, messageId: message.id, messageReference: MessageReference(message), image: image, resource: resource, range: mediaRange, userInitiated: false, priority: priority, storeToDownloadsPeerId: nil).startStrict()) // mycode range 为所选档位字节段
                    } else if let _ = media as? TelegramMediaWebFile {
                        //strongSelf.fetchDisposable.set(chatMessageWebFileInteractiveFetched(account: context.account, image: image).startStrict())
                    } else if let file = media as? TelegramMediaFile {
                        let fetchSignal = messageMediaFileInteractiveFetched(fetchManager: self.context.fetchManager, messageId: message.id, messageReference: MessageReference(message), file: file, userInitiated: false, priority: priority)
                        context.fetchDisposable.set(fetchSignal.startStrict())
                    }
                } else if case .prefetch = automaticDownload, message.id.peerId.namespace != Namespaces.Peer.SecretChat {
                    if let file = media as? TelegramMediaFile, let _ = file.size {
                        context.fetchDisposable.set(preloadVideoResource(postbox: self.context.account.postbox, userLocation: .peer(message.id.peerId), userContentType: MediaResourceUserContentType(file: file), resourceReference: FileMediaReference.message(message: MessageReference(message), media: file).resourceReference(file.resource), duration: 4.0).startStrict())
                    }
                }
            }
        }
        // mycode 还在预取清单里但已不合规的图片（限制内无可用、自动下载关、
        // 已有完整缓存）立即作废旧任务，不走延迟移除继续下载；
        // 只有滑出清单的任务才保留短暂延迟平滑反向滚动。文件任务不改原有延迟
        let rgListedMediaIds = Set(self.messages.compactMap { $0.1 is TelegramMediaImage ? $0.1.id : nil }) // mycode 只对图片立即作废，文件任务保持原延迟
        var removeIds: [MediaId] = []
        for key in self.contexts.keys {
            if !validIds.contains(key) {
                removeIds.append(key)
            }
        }
        for id in removeIds {
            if self.rgExperimentEnabled && !rgListedMediaIds.contains(id) {
                self.rgDeferRemoval(id)
            } else {
                self.rgRemoveContext(id)
            }
        }
        self.rgPublishPriorities()
    }

    // MARK: Regram
    func rgSetActive(_ value: Bool) {
        guard self.rgIsActive != value else { return }
        self.rgIsActive = value
        if self.rgExperimentEnabled {
            self.rgInput = nil
            self.update()
        }
    }

    func rgUpdateVisibleResources(_ resourceIds: [String]) {
        guard self.rgVisibleResourceIds != resourceIds else { return }
        self.rgVisibleResourceIds = resourceIds
        self.rgPublishPriorities()
    }

    private func rgPublishPriorities() {
        let enabled = self.rgExperimentEnabled && self.rgIsActive
        // mycode 优先级清单复用输入身份里已算好的资源，不逐条重新选档
        let preload = enabled ? (self.rgInput?.compactMap { $0.resourceId } ?? self.messages.compactMap { rgPrefetchResource($0.1)?.id.stringRepresentation }) : []
        self.context.fetchManager.rgSetChatMediaPriority(owner: self.rgPriorityOwner, visibleResourceIds: enabled ? self.rgVisibleResourceIds : [], preloadResourceIds: preload)
    }

    private func rgRemoveContext(_ id: MediaId) {
        self.rgRetention.rescue(id)
        if let current = self.contexts.removeValue(forKey: id) {
            current.removalTimer?.invalidate()
            current.fetchDisposable.dispose()
        }
    }

    // mycode 切图片设置只作废图片预取并按新设置重建，视频/文件预取不连带取消
    private func rgDisposePhotoContexts() {
        for id in Array(self.contexts.keys) where self.contexts[id]?.rgIsPhoto == true {
            self.rgRemoveContext(id)
        }
    }

    private func rgDisposeAll() {
        for id in Array(self.contexts.keys) { self.rgRemoveContext(id) }
        self.rgRetention.reset()
        self.rgInput = nil
    }

    private func rgDeferRemoval(_ id: MediaId) {
        guard let current = self.contexts[id], self.rgRetention.pending[id] == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let removal = self.rgRetention.deferRemoval(id, now: now)
        for evicted in removal.evicted { self.rgRemoveContext(evicted) }
        let timer = SwiftSignalKit.Timer(timeout: RGMediaLoadingPolicy.removalGraceInterval, repeat: false, completion: { [weak self, weak current] in
            guard let self, let current, self.contexts[id] === current else { return }
            if self.rgRetention.expire(id, ticket: removal.ticket, now: ProcessInfo.processInfo.systemUptime) {
                self.rgRemoveContext(id)
            }
        }, queue: .mainQueue())
        current.removalTimer = timer
        timer.start()
    }
}
