import Foundation
import TelegramCore
import AccountContext
import SwiftSignalKit

// MARK: Regram — 复读 / 无引用复读, shared by the message menu and double tap.

/// EngineRawMedia that can be re-sent as a brand-new message. Cloud photos and files are sent by their
/// existing id/access_hash, so nothing is re-uploaded, while maps and contacts are plain values.
/// `nil` means the message holds something that only exists as a forward (poll, game, invoice,
/// story, service action) — then only a forward can repeat it. A webpage is skipped rather than
/// rejected: it is the preview of a link in the text and the server regenerates it.
private func rgRepeatableMedia(of message: EngineRawMessage) -> [EngineRawMedia]? {
    if message.containsSecretMedia || message.attributes.contains(where: { $0 is AutoremoveTimeoutMessageAttribute || $0 is AutoclearTimeoutMessageAttribute }) {
        return nil
    }
    var result: [EngineRawMedia] = []
    for media in message.media {
        if media is TelegramMediaWebpage {
            continue
        }
        if let map = media as? TelegramMediaMap {
            // mycode 实时位置复读成静态位置，不能变成自己在共享实时位置。
            result.append(TelegramMediaMap(latitude: map.latitude, longitude: map.longitude, heading: map.heading, accuracyRadius: map.accuracyRadius, venue: map.venue, address: map.address, liveBroadcastingTimeout: nil, liveProximityNotificationRadius: nil))
        } else if media is TelegramMediaImage || media is TelegramMediaFile || media is TelegramMediaContact {
            result.append(media)
        } else {
            return nil
        }
    }
    return result
}

/// What 无引用复读 would send for `messages` (an album when several are given), or nil when one of
/// them can only be forwarded.
func rgRepeatCopyItems(_ messages: [EngineRawMessage]) -> [(message: EngineRawMessage, media: EngineRawMedia?)]? {
    if messages.isEmpty {
        return nil
    }
    var items: [(message: EngineRawMessage, media: EngineRawMedia?)] = []
    for message in messages {
        guard message.id.namespace == Namespaces.Message.Cloud, let media = rgRepeatableMedia(of: message) else {
            return nil
        }
        if media.isEmpty && message.text.isEmpty && !message.attributes.contains(where: { $0 is RichTextMessageAttribute }) {
            return nil
        }
        items.append((message, media.first))
    }
    return items
}

/// Re-sends the messages' own content into `peerId` under your name. Unlike a forward this produces
/// an ordinary message with no link back to the original, which is the point of 无引用复读.
// mycode sourceLink 非空时把原消息链接拼到第一条文本开头（可点击），和内容合为一条；
// 复读到我的收藏用它保留出处，原频道被封后内容仍在、链接只是记录。
func rgSendRepeatCopy(context: AccountContext, peerId: EnginePeer.Id, threadId: Int64?, items: [(message: EngineRawMessage, media: EngineRawMedia?)], sourceLink: String? = nil, enqueued: @escaping () -> Void, failed: @escaping () -> Void) {
    guard !items.isEmpty else { return }
    let signals: [Signal<RichTextMessageAttribute?, NoError>] = items.map { item in
        guard let rich = item.message.attributes.first(where: { $0 is RichTextMessageAttribute }) as? RichTextMessageAttribute else { return .single(nil) }
        if (rich.fullInstantPage ?? rich.instantPage).isComplete { return .single(rich) }
        return context.engine.messages.requestFullRichText(id: item.message.id)
    }
    // Do not turn a server preview into a truncated copy, or send only part of a selected album.
    let _ = (combineLatest(signals) |> take(1) |> timeout(20, queue: .mainQueue(), alternate: .single([])) |> deliverOnMainQueue).startStandalone(next: { pages in
        guard pages.count == items.count else { failed(); return }
        var resolved: [EngineMessage.Id: RichTextMessageAttribute] = [:]
        for (index, item) in items.enumerated() where item.message.attributes.contains(where: { $0 is RichTextMessageAttribute }) {
            guard let rich = pages[index], (rich.fullInstantPage ?? rich.instantPage).isComplete else { failed(); return }
            resolved[item.message.id] = rich
        }
        rgEnqueueRepeatCopy(context: context, peerId: peerId, threadId: threadId, items: items, richPages: resolved, sourceLink: sourceLink, completion: enqueued, failed: failed)
    })
}

private func rgEnqueueRepeatCopy(context: AccountContext, peerId: EnginePeer.Id, threadId: Int64?, items: [(message: EngineRawMessage, media: EngineRawMedia?)], richPages: [EngineMessage.Id: RichTextMessageAttribute], sourceLink: String?, completion: @escaping () -> Void, failed: @escaping () -> Void) {
    var enqueued: [EnqueueMessage] = []
    // mycode 只有整组都是媒体才当相册分组，混纯文本分组会整组发送失败。
    let groupingKey: Int64? = items.count > 1 && items.allSatisfy({ $0.media != nil }) ? Int64.random(in: Int64.min ... Int64.max) : nil
    for (index, item) in items.enumerated() {
        var attributes: [EngineMessage.Attribute] = []
        // mycode 链接只拼第一条开头，避免相册每张都带一份；原文为空（纯媒体）时链接就是说明文字。
        var text = item.message.text
        let prependedLink = index == 0 ? sourceLink : nil
        if let rich = richPages[item.message.id] {
            // Keep authored blocks and embedded media on the normal rich-message send path.
            attributes.append(RichTextMessageAttribute(instantPage: rich.fullInstantPage ?? rich.instantPage, fullInstantPage: nil))
        }
        var entities = (item.message.attributes.first(where: { $0 is TextEntitiesMessageAttribute }) as? TextEntitiesMessageAttribute)?.entities ?? []
        // mycode 富文本走 richMessage 发送，链接拼进 text 可能丢失或重复，富文本时不拼链接、保正文完整。
        let effectiveLink = richPages[item.message.id] == nil ? prependedLink : nil
        if let prependedLink = effectiveLink, !prependedLink.isEmpty {
            // mycode 链接放开头醒目、和原文区分；原文 entity 整体后移前缀长度，范围同步偏移。
            let separator = text.isEmpty ? "" : "\n\n"
            let prefix = prependedLink + separator
            let offset = prefix.utf16.count
            entities = entities.map { entity in
                MessageTextEntity(range: entity.range.lowerBound + offset ..< entity.range.upperBound + offset, type: entity.type)
            }
            text = prefix + text
            // mycode Url entity 让链接可点击。
            entities.insert(MessageTextEntity(range: 0 ..< prependedLink.utf16.count, type: .Url), at: 0)
            // mycode 不要链接预览卡片：内容已经复读过来了，预览只是重复，且原频道被封后会变空卡。
            attributes.append(OutgoingContentInfoMessageAttribute(flags: [.disableLinkPreviews]))
        }
        if !entities.isEmpty {
            attributes.append(TextEntitiesMessageAttribute(entities: entities))
        }
        if let spoiler = item.message.attributes.first(where: { $0 is MediaSpoilerMessageAttribute }) {
            attributes.append(spoiler)
        }
        if let invertMedia = item.message.attributes.first(where: { $0 is InvertMediaMessageAttribute }) {
            attributes.append(invertMedia)
        }
        // Custom emoji in the text are entities pointing at files carried alongside the message;
        // without them the copy would render as plain fallback characters.
        var inlineStickers: [EngineMedia.Id: EngineRawMedia] = [:]
        for (mediaId, media) in item.message.associatedMedia {
            if media is TelegramMediaFile {
                inlineStickers[mediaId] = media
            }
        }
        // A `.message` reference (rather than `.standalone`) records where the media came from,
        // which is what lets an expired file reference be revalidated instead of failing the send —
        // and it is what makes sending into *another* chat work at all.
        // mycode 超长处理：媒体说明上限 maxCaptionLength、纯文本 maxMessageLength，超了先丢链接、还超就截断原文并同步裁 entity，避免服务器拒绝整条。
        let limit = Int(item.media != nil ? context.userLimits.maxCaptionLength : context.userLimits.maxMessageLength)
        if text.utf16.count > limit {
            if let effectiveLink, !effectiveLink.isEmpty {
                let prefixLength = effectiveLink.utf16.count + (item.message.text.isEmpty ? 0 : 2)
                text = String(text.dropFirst(prefixLength))
                entities = entities.compactMap { entity in
                    let lower = entity.range.lowerBound - prefixLength
                    let upper = entity.range.upperBound - prefixLength
                    return lower >= 0 && upper > lower ? MessageTextEntity(range: lower ..< upper, type: entity.type) : nil
                }
                attributes.removeAll(where: { $0 is OutgoingContentInfoMessageAttribute })
            }
            if text.utf16.count > limit {
                while text.utf16.count > limit { text.removeLast() } // mycode 按字符截断避免切坏 UTF-16 代理对。
                entities = entities.compactMap { entity in
                    entity.range.lowerBound < limit ? MessageTextEntity(range: entity.range.lowerBound ..< min(entity.range.upperBound, limit), type: entity.type) : nil
                }
                // mycode entity 已裁剪，重建属性避免旧范围残留。
                attributes.removeAll(where: { $0 is TextEntitiesMessageAttribute })
                if !entities.isEmpty {
                    attributes.append(TextEntitiesMessageAttribute(entities: entities))
                }
            } else {
                attributes.removeAll(where: { $0 is TextEntitiesMessageAttribute })
                if !entities.isEmpty {
                    attributes.append(TextEntitiesMessageAttribute(entities: entities))
                }
            }
        }
        let mediaReference: AnyMediaReference? = item.media.flatMap { AnyMediaReference.message(message: MessageReference(item.message), media: $0) }
        enqueued.append(.message(text: text, attributes: attributes, inlineStickers: inlineStickers, mediaReference: mediaReference, threadId: threadId, replyToMessageId: nil, replyToStoryId: nil, localGroupingKey: groupingKey, correlationId: nil, bubbleUpEmojiOrStickersets: []))
    }
    rgEnqueueRepeatedMessages(context: context, peerId: peerId, messages: enqueued, completion: completion, failed: failed)
}

/// 复读: a plain forward straight back into `peerId`, attribution intact.
func rgSendRepeatForward(context: AccountContext, peerId: EnginePeer.Id, threadId: Int64?, messageIds: [EngineMessage.Id], enqueued completion: @escaping () -> Void) {
    let enqueued: [EnqueueMessage] = messageIds.map { id in
        return .forward(source: id, threadId: threadId, grouping: .auto, attributes: [], correlationId: nil)
    }
    rgEnqueueRepeatedMessages(context: context, peerId: peerId, messages: enqueued, completion: completion)
}

private func rgEnqueueRepeatedMessages(context: AccountContext, peerId: EnginePeer.Id, messages: [EnqueueMessage], completion: @escaping () -> Void, failed: @escaping () -> Void = {}) {
    guard !messages.isEmpty else {
        failed()
        return
    }
    // mycode 入队全失败必须回调 failed，不能点了没反应。
    let _ = (enqueueMessages(account: context.account, peerId: peerId, messages: messages)
    |> deliverOnMainQueue).startStandalone(next: { ids in
        if ids.contains(where: { $0 != nil }) {
            completion()
        } else {
            failed()
        }
    })
}

extension ChatControllerImpl {
    func rgScrollAfterRepeat(peerId: EnginePeer.Id, threadId: Int64?) {
        guard self.isNodeLoaded, self.chatLocation.peerId == peerId, self.chatLocation.threadId == threadId else {
            return
        }
        if case .known = self.chatDisplayNode.historyNode.visibleContentOffset() {
            self.chatDisplayNode.historyNode.scrollToEndOfHistory()
        } else {
            self.scrollToEndOfHistory()
        }
    }
}
