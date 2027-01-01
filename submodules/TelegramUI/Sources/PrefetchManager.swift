import Foundation
import SwiftSignalKit
import TelegramCore
import TelegramUIPreferences
import AccountContext
import PhotoResources
import StickerResources
import Emoji
import UniversalMediaPlayer
import ChatMessageInteractiveMediaNode
import ChatMessageAnimatedStickerItemNode
import TelegramUniversalVideoContent
import RGSimpleSettings // mycode 自动下载图片尺寸档位

private final class PrefetchMediaContext {
    let fetchDisposable = MetaDisposable()
    let resourceId: String? // mycode 档位变化后资源不同，旧任务作废重建
    let rgIsPhoto: Bool // mycode 切图片设置只作废图片预取，视频/贴纸任务不动

    init(resourceId: String? = nil, rgIsPhoto: Bool = false) {
        self.resourceId = resourceId
        self.rgIsPhoto = rgIsPhoto
    }
}

public enum PrefetchMediaItem {
    case chatHistory(ChatHistoryPreloadMediaItem)
    case animatedEmojiSticker(TelegramMediaFile)
}

private final class PrefetchManagerInnerImpl {
    private let queue: Queue
    private let account: Account
    private let engine: TelegramEngine
    private let fetchManager: FetchManager
    
    private var listDisposable: Disposable?
    // mycode 图片档位/KB 设置变化时作废旧后台预取，按新限制重建
    private var rgPhotoSettingsObserver: NSObjectProtocol?
    private var rgPhotoFingerprint = RGSimpleSettings.shared.rgPhotoAutoDownloadFingerprint // mycode 下载指纹，只改徽标范围时不变、不重建
    private var rgLastPreload: ([PrefetchMediaItem], MediaAutoDownloadSettings, MediaAutoDownloadNetworkType)?
    
    private var contexts: [EngineMedia.Id: PrefetchMediaContext] = [:]

    private let preloadGreetingStickerDisposable = MetaDisposable()
    fileprivate let preloadedGreetingStickerPromise = Promise<TelegramMediaFile?>(nil)

    init(queue: Queue, sharedContext: SharedAccountContext, account: Account, engine: TelegramEngine, fetchManager: FetchManager) {
        self.queue = queue
        self.account = account
        self.engine = engine
        self.fetchManager = fetchManager
        
        let networkType = account.networkType
        |> map { networkType -> MediaAutoDownloadNetworkType in
            switch networkType {
                case .none, .cellular:
                    return .cellular
                case .wifi:
                    return .wifi
            }
        }
        |> distinctUntilChanged
        
        let appConfiguration = engine.data.subscribe(TelegramEngine.EngineData.Item.Configuration.ApplicationSpecificPreference(key: PreferencesKeys.appConfiguration))
        |> take(1)
        |> map { view in
            return view?.get(AppConfiguration.self) ?? .defaultValue
        }
        
        let orderedPreloadMedia = combineLatest(account.viewTracker.orderedPreloadMedia, TelegramEngine(account: account).stickers.loadedStickerPack(reference: .animatedEmoji, forceActualized: false), appConfiguration)
        |> map { orderedPreloadMedia, stickerPack, appConfiguration -> [PrefetchMediaItem] in
            let emojiSounds = AnimatedEmojiSoundsConfiguration.with(appConfiguration: appConfiguration, account: account)
            let chatHistoryMediaItems = orderedPreloadMedia.map { PrefetchMediaItem.chatHistory($0) }
            var stickerItems: [PrefetchMediaItem] = []
            switch stickerPack {
                case let .result(_, items, _):
                    var animatedEmojiStickers: [String: StickerPackItem] = [:]
                    for item in items {
                        if let emoji = item.getStringRepresentationsOfIndexKeys().first {
                            animatedEmojiStickers[emoji.basicEmoji.0] = item
                        }
                    }
                    
                    let popularEmoji = ["\u{2764}", "👍", "👎", "😳", "😒", "🥳", "😡", "😮", "😂", "😘", "😍", "🙄", "😎"]
                    for emoji in popularEmoji {
                        if let sticker = animatedEmojiStickers[emoji] {
                            let stickerFile = sticker.file._parse()
                            if let _ = TelegramEngine(account: account).resources.completedResourcePath(id: EngineMediaResource.Id(stickerFile.resource.id)) {
                            } else {
                                stickerItems.append(.animatedEmojiSticker(stickerFile))
                            }
                        }
                    }
                default:
                    break
            }
            
            var prefetchItems: [PrefetchMediaItem] = []
            prefetchItems.append(contentsOf: chatHistoryMediaItems)
            prefetchItems.append(contentsOf: stickerItems)
            prefetchItems.append(contentsOf: emojiSounds.sounds.values.map { .animatedEmojiSticker($0) })
            
            return prefetchItems
        }
        
        self.listDisposable = (combineLatest(orderedPreloadMedia, sharedContext.automaticMediaDownloadSettings, networkType)
        |> deliverOn(self.queue)).startStrict(next: { [weak self] orderedPreloadMedia, automaticDownloadSettings, networkType in
            self?.rgLastPreload = (orderedPreloadMedia, automaticDownloadSettings, networkType) // mycode 留一份供设置变化重建
            self?.updateOrderedPreloadMedia(orderedPreloadMedia, automaticDownloadSettings: automaticDownloadSettings, networkType: networkType)
        })
        // mycode 尺寸档位/KB 上限/超档开关变化：旧限制的后台预取全部作废重建，
        // 避免继续按旧上限下载；队列是主队列，通知也在主队列投递。
        // 共用通知也因只改徽标范围而发，先比下载指纹，没变就不作废重建
        self.rgPhotoSettingsObserver = NotificationCenter.default.addObserver(forName: RGPhotoAutoDownloadSize.settingsChanged, object: nil, queue: .main) { [weak self] _ in
            guard let self = self else {
                return
            }
            let fingerprint = RGSimpleSettings.shared.rgPhotoAutoDownloadFingerprint
            guard fingerprint != self.rgPhotoFingerprint else {
                return
            }
            self.rgPhotoFingerprint = fingerprint
            guard let last = self.rgLastPreload else {
                return
            }
            // mycode 只作废图片预取，视频/文件/贴纸预取不连带取消
            for id in Array(self.contexts.keys) where self.contexts[id]?.rgIsPhoto == true {
                self.contexts[id]?.fetchDisposable.dispose()
                self.contexts.removeValue(forKey: id)
            }
            self.updateOrderedPreloadMedia(last.0, automaticDownloadSettings: last.1, networkType: last.2)
        }
    }
    
    deinit {
        assert(self.queue.isCurrent())
        self.listDisposable?.dispose()
        if let rgPhotoSettingsObserver = self.rgPhotoSettingsObserver { // mycode
            NotificationCenter.default.removeObserver(rgPhotoSettingsObserver)
        }
    }
    
    private func updateOrderedPreloadMedia(_ items: [PrefetchMediaItem], automaticDownloadSettings: MediaAutoDownloadSettings, networkType: MediaAutoDownloadNetworkType) {
        #if DEBUG
        if "".isEmpty {
            return
        }
        #endif
        var validIds = Set<EngineMedia.Id>()
        var order: Int32 = 0
        for mediaItem in items {
            switch mediaItem {
                case let .chatHistory(mediaItem):
                    guard let id = mediaItem.media.media.id else {
                        continue
                    }
                    if validIds.contains(id) {
                        continue
                    }
                    
                    var automaticDownload: InteractiveMediaNodeAutodownloadMode = .none
                    let peerType: MediaAutoDownloadPeerType
                    if mediaItem.media.authorIsContact {
                        peerType = .contact
                    } else if let channel = mediaItem.media.peer as? TelegramChannel {
                        if case .group = channel.info {
                            peerType = .group
                        } else {
                            peerType = .channel
                        }
                    } else if mediaItem.media.peer is TelegramGroup {
                        peerType = .group
                    } else {
                        peerType = .otherPrivate
                    }
                    var mediaResource: EngineMediaResource?
                    var mediaRange: Range<Int64>? // mycode 渐进式图片只拉所选档位字节段

                    if let telegramImage = mediaItem.media.media as? TelegramMediaImage {
                        // mycode 先判自动下载开关，关着直接跳过，不选档不扫盘；
                        // 开着才按设置档位选资源。非渐进式看尺寸档位、渐进式看 KB 上限，
                        // 无限制内资源不预取，已有不小于所选档的完整缓存时不预取；
                        // 同一任务已在跑时不重复扫盘判达标
                        if shouldDownloadMediaAutomatically(settings: automaticDownloadSettings, peerType: peerType, networkType: networkType, authorPeerId: nil, contactsPeerIds: [], media: .image(telegramImage)) {
                            automaticDownload = .full
                            let maxDimension = RGPhotoAutoDownloadSize.normalized(RGSimpleSettings.shared.photoAutoDownloadSize).maxDimension
                            if let capped = rgAutoDownloadRepresentationForPhoto(telegramImage, maxDimension: maxDimension, progressiveMaxKB: Int(RGSimpleSettings.shared.photoProgressiveAutoDownloadMaxKB), allowOverLimitLowest: RGSimpleSettings.shared.photoAutoDownloadAllowOverLimitLowest) {
                                let rgContextId = capped.representation.resource.id.stringRepresentation + ":" + String(capped.range?.upperBound ?? -1)
                                if self.contexts[id]?.resourceId == rgContextId || !rgPhotoAutoDownloadIsAlreadyCached(mediaBox: self.account.postbox.mediaBox, photo: telegramImage, capped: capped) {
                                    mediaResource = EngineMediaResource(capped.representation.resource)
                                    mediaRange = capped.range
                                }
                            }
                        }
                    } else if let telegramFile = mediaItem.media.media as? TelegramMediaFile {
                        mediaResource = EngineMediaResource(telegramFile.resource)
                        // An adaptive (HLS) video plays from its quality files, never from the original: prefetching the original
                        // (its first seconds, or all of it) only costs data. The bubble preloads the HLS preload quality when it is
                        // shown.
                        if NativeVideoContent.isHLSVideo(file: telegramFile) {
                        } else if shouldDownloadMediaAutomatically(settings: automaticDownloadSettings, peerType: peerType, networkType: networkType, authorPeerId: nil, contactsPeerIds: [], media: .file(telegramFile)) {
                            automaticDownload = .full
                        } else if shouldPredownloadMedia(settings: automaticDownloadSettings, peerType: peerType, networkType: networkType, media: .file(telegramFile)) {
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
                    // mycode 档位/KB 变化后资源或字节段不同：作废旧任务按新限制重建
                    let rgContextId = resource.id.stringRepresentation + ":" + String(mediaRange?.upperBound ?? -1)
                    if let current = self.contexts[id], current.resourceId != rgContextId {
                        current.fetchDisposable.dispose()
                        self.contexts.removeValue(forKey: id)
                    }
                    let context: PrefetchMediaContext
                    if let current = self.contexts[id] {
                        context = current
                    } else {
                        context = PrefetchMediaContext(resourceId: rgContextId, rgIsPhoto: mediaItem.media.media is TelegramMediaImage) // mycode 身份含字节段上限和是否图片
                        self.contexts[id] = context

                        let media = mediaItem.media.media
                        
                        let priority: FetchManagerPriority = .backgroundPrefetch(locationOrder: mediaItem.preloadIndex, localOrder: mediaItem.media.index)
                        
                        if case .full = automaticDownload {
                            if let image = media as? TelegramMediaImage {
                                context.fetchDisposable.set(messageMediaImageInteractiveFetched(fetchManager: self.fetchManager, messageId: mediaItem.media.index.id, messageReference: MessageReference(peer: mediaItem.media.peer, author: nil, id: mediaItem.media.index.id, timestamp: mediaItem.media.index.timestamp, incoming: true, secret: false, threadId: nil), image: image, resource: resource._asResource(), range: mediaRange, userInitiated: false, priority: priority, storeToDownloadsPeerId: nil).startStrict()) // mycode range 为所选档位字节段
                            } else if let _ = media as? TelegramMediaWebFile {
                                //strongSelf.fetchDisposable.set(chatMessageWebFileInteractiveFetched(account: context.account, image: image).startStrict())
                            } else if let file = media as? TelegramMediaFile {
                                let fetchSignal = messageMediaFileInteractiveFetched(fetchManager: self.fetchManager, messageId: mediaItem.media.index.id, messageReference: MessageReference(peer: mediaItem.media.peer, author: nil, id: mediaItem.media.index.id, timestamp: mediaItem.media.index.timestamp, incoming: true, secret: false, threadId: nil), file: file, userInitiated: false, priority: priority)
                                context.fetchDisposable.set(fetchSignal.startStrict())
                            }
                        } else if case .prefetch = automaticDownload, mediaItem.media.peer.id.namespace != Namespaces.Peer.SecretChat {
                            if let file = media as? TelegramMediaFile, let _ = file.size {
                                context.fetchDisposable.set(preloadVideoResource(postbox: self.account.postbox, userLocation: .peer(mediaItem.media.index.id.peerId), userContentType: MediaResourceUserContentType(file: file), resourceReference: FileMediaReference.message(message: MessageReference(peer: mediaItem.media.peer, author: nil, id: mediaItem.media.index.id, timestamp: mediaItem.media.index.timestamp, incoming: true, secret: false, threadId: nil), media: file).resourceReference(file.resource), duration: 4.0).startStrict())
                            }
                        }
                    }
                case let .animatedEmojiSticker(media):
                    guard let id = media.id else {
                        continue
                    }
                    if validIds.contains(id) {
                        continue
                    }

                    var automaticDownload: InteractiveMediaNodeAutodownloadMode = .none
                    let peerType = MediaAutoDownloadPeerType.contact
                    
                    if shouldDownloadMediaAutomatically(settings: automaticDownloadSettings, peerType: peerType, networkType: networkType, authorPeerId: nil, contactsPeerIds: [], media: .file(media)) {
                        automaticDownload = .full
                    }
                
                    if case .none = automaticDownload {
                        continue
                    }
   
                    validIds.insert(id)
                    let context: PrefetchMediaContext
                    if let current = self.contexts[id] {
                        context = current
                    } else {
                        context = PrefetchMediaContext()
                        self.contexts[id] = context
                        
                        let priority: FetchManagerPriority = .backgroundPrefetch(locationOrder: HistoryPreloadIndex(index: nil, threadId: nil, hasUnread: false, isMuted: false, isPriority: true), localOrder: EngineMessage.Index(id: EngineMessage.Id(peerId: EnginePeer.Id(0), namespace: 0, id: order), timestamp: 0))
                        
                        if case .full = automaticDownload {
                            let fetchSignal = freeMediaFileInteractiveFetched(fetchManager: self.fetchManager, fileReference: .standalone(media: media), priority: priority)
                            context.fetchDisposable.set(fetchSignal.startStrict())
                        }
                        
                        order += 1
                }
            }
        }
        var removeIds: [EngineMedia.Id] = []
        for key in self.contexts.keys {
            if !validIds.contains(key) {
                removeIds.append(key)
            }
        }
        for id in removeIds {
            if let context = self.contexts.removeValue(forKey: id) {
                context.fetchDisposable.dispose()
            }
        }
    }
    
    fileprivate func prepareNextGreetingSticker() {
        let account = self.account
        let engine = self.engine
        self.preloadedGreetingStickerPromise.set(.single(nil)
        |> then(engine.stickers.randomGreetingSticker()
        |> map { item in
            return item?.file
        }))
        
        self.preloadGreetingStickerDisposable.set((self.preloadedGreetingStickerPromise.get()
        |> mapToSignal { sticker -> Signal<Void, NoError> in
            if let sticker = sticker {
                return freeMediaFileInteractiveFetched(account: account, userLocation: .other, fileReference: .standalone(media: sticker))
                |> map { _ -> Void in
                    return Void()
                }
                |> `catch` { _ -> Signal<Void, NoError> in
                    return .complete()
                }
            } else {
                return .complete()
            }
        }).startStrict())
    }
}

final class PrefetchManagerImpl: PrefetchManager {
    private let queue: Queue
    
    private let impl: QueueLocalObject<PrefetchManagerInnerImpl>
    private let uuid = Atomic<UUID>(value: UUID())
    
    init(sharedContext: SharedAccountContext, account: Account, engine: TelegramEngine, fetchManager: FetchManager) {
        let queue = Queue.mainQueue()
        self.queue = queue
        self.impl = QueueLocalObject(queue: queue, generate: {
            return PrefetchManagerInnerImpl(queue: queue, sharedContext: sharedContext, account: account, engine: engine, fetchManager: fetchManager)
        })
    }
    
    var preloadedGreetingSticker: ChatGreetingData {
        let signal: Signal<TelegramMediaFile?, NoError> = Signal { subscriber in
            let disposable = MetaDisposable()
            self.impl.with { impl in
                disposable.set((impl.preloadedGreetingStickerPromise.get() |> take(1)).start(next: { file in
                    subscriber.putNext(file)
                    subscriber.putCompletion()
                }))
            }
            return disposable
        }
        return ChatGreetingData(uuid: uuid.with { $0 }, sticker: signal)
    }
    
    func prepareNextGreetingSticker() {
        let _ = uuid.swap(UUID())
        self.impl.with { impl in
            impl.prepareNextGreetingSticker()
        }
    }
}
