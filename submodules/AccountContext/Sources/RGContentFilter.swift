import Foundation
import SwiftSignalKit
import TelegramCore
import RGSimpleSettings

// MARK: Regram
// The single definition of "this message is hidden", shared by the chat history (which drops the
// message from the conversation) and the chat list (which must then preview the previous visible
// message instead). Keeping one predicate is what stops the two surfaces from disagreeing about
// what is hidden.

/// Verdicts already computed, so that re-examining the same window costs a dictionary lookup
/// instead of a fresh scan of every message.
///
/// The chat history is rebuilt on the **main thread** (`ChatHistoryListNode`'s `messageViewQueue` is
/// `Queue.mainQueue()`) on every scroll-driven window change, and each rebuild re-examines every
/// entry it kept. Evaluating a rule means either a case-insensitive `range(of:)` — Unicode folding,
/// not a byte compare — or a regex match, so repeating that per rebuild for a window of hundreds of
/// messages is what made scrolling a filtered chat drop frames.
///
/// A verdict depends on the rules and the message's filter inputs. A replacement body or an
/// updated sender can arrive without a new version of the original message. Reactions and view
/// counts can change its version without changing any of those inputs.
// mycode 判定缓存只留文本指纹不留全文：8192 条全文会把本该随窗口释放的文本永久钉住，
// 长帖频道满载可达十几 MB 且内存警告不清；指纹定长，锁内比对也不再扫全文。
private struct RGContentFilterInput: Equatable {
    let textLength: Int
    let textHash: UInt64
    let authorId: EnginePeer.Id?
    let isIncoming: Bool

    init(text: String, authorId: EnginePeer.Id?, isIncoming: Bool) {
        self.textLength = text.utf8.count
        // mycode FNV-1a 64 位，构造候选时在锁外扫一遍，与原全文比对同为 O(文本长)。
        var hash: UInt64 = 14695981039346656037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        self.textHash = hash
        self.authorId = authorId
        self.isIncoming = isIncoming
    }
}

private final class RGContentFilterVerdictCache {
    static let shared = RGContentFilterVerdictCache()

    private struct Entry {
        let input: RGContentFilterInput
        let shouldHide: Bool
        // mycode 关键词单独判定与整判定同条目缓存：相册整组隐藏只需关键词命中，
        // 隐藏发送者短路时未扫关键词则留空，补算一次后回填，后续重建不再重扫文本。
        // 失效口径与整判定一致：generation 管规则/开关变更，键含 messageId（内含 peer），
        // input 指纹含文本与 isIncoming（另含 author，只会更严，不会误命中）。
        var keywordHide: Bool?
    }

    // MARK: Regram — the same group message can have different visibility in two signed-in accounts.
    private struct Key: Hashable {
        let accountPeerId: EnginePeer.Id
        let messageId: EngineMessage.Id
    }

    /// Bounded so that a long session cannot grow it without limit. Evicted oldest-first, one entry
    /// at a time: dropping the whole table at the limit (as this used to) made the next rebuild
    /// re-match the entire window in one go, mid-scroll.
    private let limit = 8192

    private let lock = NSLock()
    private var generation: Int = -1
    private var entries: [Key: Entry] = [:]
    private var insertionOrder: [Key] = []
    private var nextEviction = 0

    func verdict(for id: EngineMessage.Id, accountPeerId: EnginePeer.Id, generation: Int, input: RGContentFilterInput) -> Bool? {
        self.lock.lock()
        defer { self.lock.unlock() }
        let key = Key(accountPeerId: accountPeerId, messageId: id)
        guard self.generation == generation, let entry = self.entries[key], entry.input == input else {
            return nil
        }
        return entry.shouldHide
    }

    // mycode 关键词判定查缓存：整判定为不隐藏时关键词必不命中，直接推定并回填，免扫文本。
    func keywordVerdict(for id: EngineMessage.Id, accountPeerId: EnginePeer.Id, generation: Int, input: RGContentFilterInput) -> Bool? {
        self.lock.lock()
        defer { self.lock.unlock() }
        let key = Key(accountPeerId: accountPeerId, messageId: id)
        guard self.generation == generation, let entry = self.entries[key], entry.input == input else {
            return nil
        }
        if let keywordHide = entry.keywordHide {
            return keywordHide
        }
        if !entry.shouldHide {
            self.entries[key]?.keywordHide = false
            return false
        }
        return nil
    }

    func store(_ shouldHide: Bool, keywordHide: Bool?, for id: EngineMessage.Id, accountPeerId: EnginePeer.Id, generation: Int, input: RGContentFilterInput) {
        self.lock.lock()
        defer { self.lock.unlock() }
        if generation < self.generation {
            // Computed under rules that have since changed (a background pass finishing late).
            // Storing it would reset the table to the old generation and throw the new one away.
            return
        }
        if self.generation != generation {
            self.generation = generation
            // mycode 规则变更整表失效时连桶容量一起放掉，不永久占着。
            self.entries.removeAll(keepingCapacity: false)
            self.insertionOrder.removeAll(keepingCapacity: false)
            self.nextEviction = 0
        }
        let key = Key(accountPeerId: accountPeerId, messageId: id)
        if let existing = self.entries[key] {
            // mycode 同输入回填时保留已算出的关键词判定，不被留空的整判定覆盖。
            let preservedKeywordHide = existing.input == input ? existing.keywordHide : nil
            self.entries[key] = Entry(input: input, shouldHide: shouldHide, keywordHide: keywordHide ?? preservedKeywordHide)
            return
        }
        if self.insertionOrder.count == self.limit {
            self.entries.removeValue(forKey: self.insertionOrder[self.nextEviction])
            self.insertionOrder[self.nextEviction] = key
            self.nextEviction = (self.nextEviction + 1) % self.limit
        } else {
            self.insertionOrder.append(key)
        }
        self.entries[key] = Entry(input: input, shouldHide: shouldHide, keywordHide: keywordHide)
    }

    /// The candidates without a verdict for their current version, found under one lock.
    func missing(_ candidates: [RGContentFilterCandidate], accountPeerId: EnginePeer.Id, generation: Int) -> [RGContentFilterCandidate] {
        self.lock.lock()
        defer { self.lock.unlock() }
        guard self.generation == generation else {
            return candidates
        }
        return candidates.filter { candidate in
            guard let entry = self.entries[Key(accountPeerId: accountPeerId, messageId: candidate.id)] else {
                return true
            }
            return entry.input != candidate.input
        }
    }
}

/// What the filter needs to know about one message, detached from Postbox so a whole history window
/// can be handed to a background queue.
public struct RGContentFilterCandidate {
    public let id: EngineMessage.Id
    // mycode 全文只活在候选里供规则判定，入缓存的 input 只有指纹。
    public let text: String
    public var authorId: EnginePeer.Id? { self.input.authorId }
    public var isIncoming: Bool { self.input.isIncoming }
    fileprivate let input: RGContentFilterInput
    private let isSponsored: Bool
    // mycode 相册分组键由调用方显式传入，候选构造一次即可供整组判定与逐条判定共用，
    // 不再为同一成员重复构造候选、重复哈希文本。
    fileprivate let groupingKey: Int64?

    public init(id: EngineMessage.Id, text: String, authorId: EnginePeer.Id?, isIncoming: Bool, isSponsored: Bool = false, groupingKey: Int64? = nil) {
        self.id = id
        self.text = text
        self.isSponsored = isSponsored
        self.groupingKey = groupingKey
        self.input = RGContentFilterInput(text: text, authorId: authorId, isIncoming: isIncoming)
    }

    public init(message: EngineRawMessage, accountPeerId: EnginePeer.Id, groupingKey: Int64? = nil) {
        let isSponsored = message.adAttribute != nil
        let message = message.withAppliedEphemeralReplacementMessage()
        self.init(id: message.id, text: message.rgTextContent, authorId: message.author?.id, isIncoming: isSponsored || message.effectivelyIncoming(accountPeerId), isSponsored: isSponsored, groupingKey: groupingKey)
    }

    fileprivate var canCache: Bool { !self.isSponsored }
}

public struct RGContentFilterState {
    public let rules: [RGMessageFilterRule]
    public let hiddenSenderIds: Set<Int64>
    public let groupHiddenSenders: RGGroupMemberSelection // MARK: Regram
    /// Chats the keyword rules are switched off in, from the per-chat toggle on a peer's profile.
    /// Hidden senders are deliberately *not* subject to it: hiding someone is about the person, so
    /// it has to hold everywhere they post.
    public let filterDisabledPeerIds: Set<Int64>
    public let accountPeerId: EnginePeer.Id
    public let temporarilyVisiblePeerIds: Set<Int64>

    /// Generation the verdict cache is keyed on, captured with the rules so that a rule change
    /// landing mid-pass cannot mix verdicts from two rule sets into one table.
    public let generation: Int

    /// Reads the current settings. Decoding the rules and the hidden-sender list is not free, so
    /// build this once per pass rather than per message.
    ///
    /// Reads through the memoised `Set`/`[Rule]` accessors rather than testing the raw `…Raw`
    /// arrays first: those are `@UserDefault` wrappers, so each test was a `UserDefaults` read on
    /// every rebuild, where the decoded values are already cached behind one lock.
    public init(accountPeerId: EnginePeer.Id) {
        let snapshot = RGSimpleSettings.shared.contentFilterSnapshot(accountId: accountPeerId.toInt64())
        self.generation = snapshot.generation
        self.rules = snapshot.rules
        self.hiddenSenderIds = snapshot.blockedPeerIds
        self.groupHiddenSenders = snapshot.groupHiddenSenders // MARK: Regram
        self.filterDisabledPeerIds = snapshot.filterDisabledPeerIds
        self.accountPeerId = accountPeerId
        self.temporarilyVisiblePeerIds = snapshot.temporarilyVisiblePeerIds
    }

    public var isEmpty: Bool {
        return self.rules.isEmpty && self.hiddenSenderIds.isEmpty && self.groupHiddenSenders.isEmpty
    }

    // mycode 关键词规则为空时调用方据此提前返回，不构造候选、不分配消息数组。
    public var hasKeywordRules: Bool {
        return !self.rules.isEmpty
    }

    private func isTemporarilyVisible(peerId: EnginePeer.Id) -> Bool {
        return !self.temporarilyVisiblePeerIds.isEmpty && self.temporarilyVisiblePeerIds.contains(peerId.toInt64())
    }

    private func isHiddenSender(authorId: EnginePeer.Id?, peerId: EnginePeer.Id) -> Bool {
        guard let authorId, authorId != self.accountPeerId else {
            return false
        }
        // MARK: Regram — a group selection only hides this sender in this account/conversation.
        return self.hiddenSenderIds.contains(authorId.toInt64()) || self.groupHiddenSenders.contains(accountId: self.accountPeerId.toInt64(), groupId: peerId.toInt64(), senderId: authorId.toInt64())
    }

    // mycode 纯关键词匹配，不含临时可见判断；空文本必不命中，免走规则扫描。
    private func keywordMatch(text: String, peerId: EnginePeer.Id, isIncoming: Bool) -> Bool {
        return !text.isEmpty && self.hasKeywordRules && isIncoming && (self.filterDisabledPeerIds.isEmpty || !self.filterDisabledPeerIds.contains(peerId.toInt64())) && RGMessageFilter.shouldHide(text: text, peerId: peerId.toInt64(), rules: self.rules)
    }

    /// - Parameters:
    ///   - authorId: the sender. Hidden senders are matched on this so a user hidden from their
    ///     profile disappears from every group and comment thread, not just a one-to-one chat.
    ///   - peerId: the conversation, used to apply rules scoped to specific chats.
    ///   - isIncoming: keyword rules only apply to messages you received.
    public func shouldHide(text: String, authorId: EnginePeer.Id?, peerId: EnginePeer.Id, isIncoming: Bool) -> Bool {
        // MARK: Regram — explicit temporary recovery is local display only; notifications stay filtered.
        if self.isTemporarilyVisible(peerId: peerId) { return false }
        if self.isHiddenSender(authorId: authorId, peerId: peerId) {
            return true
        }
        return self.keywordMatch(text: text, peerId: peerId, isIncoming: isIncoming)
    }

    /// Memoised form, for the callers that run over a whole window on every rebuild.
    ///
    /// Prefer this over the plain `shouldHide` wherever a message id is at hand: it is the same
    /// predicate, but a window that was already examined costs one dictionary lookup per entry
    /// rather than a Unicode-folding search per entry per rule.
    public func shouldHide(_ candidate: RGContentFilterCandidate) -> Bool {
        // Sponsored cards reuse synthetic IDs. Match each one independently.
        guard candidate.canCache else {
            return self.shouldHide(text: candidate.text, authorId: candidate.authorId, peerId: candidate.id.peerId, isIncoming: candidate.isIncoming)
        }
        let cache = RGContentFilterVerdictCache.shared
        if let cached = cache.verdict(for: candidate.id, accountPeerId: self.accountPeerId, generation: self.generation, input: candidate.input) {
            return cached
        }
        // mycode 分解整判定顺手回填关键词判定：仅隐藏发送者短路时未扫关键词，留空待相册补算。
        let peerId = candidate.id.peerId
        let result: Bool
        let keywordHide: Bool?
        if self.isTemporarilyVisible(peerId: peerId) {
            result = false
            keywordHide = false
        } else if self.isHiddenSender(authorId: candidate.authorId, peerId: peerId) {
            result = true
            keywordHide = nil
        } else {
            let keyword = self.keywordMatch(text: candidate.text, peerId: peerId, isIncoming: candidate.isIncoming)
            result = keyword
            keywordHide = keyword
        }
        cache.store(result, keywordHide: keywordHide, for: candidate.id, accountPeerId: self.accountPeerId, generation: self.generation, input: candidate.input)
        return result
    }

    // mycode 相册整组只认关键词命中：隐藏发送者单独不触发，与关键词同时命中才触发。
    // 判定进同一缓存，规则/开关变更靠 generation 整表失效。
    private func keywordVerdict(_ candidate: RGContentFilterCandidate) -> Bool {
        let peerId = candidate.id.peerId
        // mycode 不扫文本的短路先行，也不占缓存：无规则、临时可见、该聊天关规则、非 incoming、空文本。
        if !self.hasKeywordRules || candidate.text.isEmpty || !candidate.isIncoming || self.isTemporarilyVisible(peerId: peerId) || (!self.filterDisabledPeerIds.isEmpty && self.filterDisabledPeerIds.contains(peerId.toInt64())) {
            return false
        }
        // mycode 广告合成 id 会复用，不进缓存，逐条现算。
        guard candidate.canCache else {
            return self.keywordMatch(text: candidate.text, peerId: peerId, isIncoming: candidate.isIncoming)
        }
        let cache = RGContentFilterVerdictCache.shared
        if let cached = cache.keywordVerdict(for: candidate.id, accountPeerId: self.accountPeerId, generation: self.generation, input: candidate.input) {
            return cached
        }
        let keyword = self.keywordMatch(text: candidate.text, peerId: peerId, isIncoming: candidate.isIncoming)
        // mycode 整判定等于关键词命中或隐藏发送者，顺手回填供逐条判定复用。
        let result = keyword || self.isHiddenSender(authorId: candidate.authorId, peerId: peerId)
        cache.store(result, keywordHide: keyword, for: candidate.id, accountPeerId: self.accountPeerId, generation: self.generation, input: candidate.input)
        return keyword
    }

    public func shouldHide(message: EngineMessage) -> Bool {
        return self.shouldHide(message: message._asMessage())
    }

    public func shouldHide(message: EngineRawMessage) -> Bool {
        return self.shouldHide(RGContentFilterCandidate(message: message, accountPeerId: self.accountPeerId))
    }

    // mycode 相册文字只挂在一条成员上，任一成员命中关键词就整组隐藏，
    // 分组口径与 ReSieve 的 hiddenMessageIds 一致：同聊天、同命名空间、同 groupingKey。
    private struct AlbumKey: Hashable {
        let peerId: EnginePeer.Id
        let namespace: Int32
        let key: Int64
    }

    // mycode 只记命中相册不存成员数组；已命中的相册跳过其余成员，不再构造候选。
    private func hitAlbumKeys<S: Sequence>(candidates: S) -> Set<AlbumKey> where S.Element == RGContentFilterCandidate {
        var hitAlbums = Set<AlbumKey>()
        for candidate in candidates {
            guard let groupingKey = candidate.groupingKey else {
                continue
            }
            let album = AlbumKey(peerId: candidate.id.peerId, namespace: candidate.id.namespace, key: groupingKey)
            if hitAlbums.contains(album) {
                continue
            }
            if self.keywordVerdict(candidate) {
                hitAlbums.insert(album)
            }
        }
        return hitAlbums
    }

    // mycode 调用方已构造的相册候选直接共用，整组判定后逐条判定不再重构候选、重哈希文本。
    // 规则为空或无相册成员时提前返回，不分配结果集。
    public func hiddenMessageIds(albumCandidates: [EngineMessage.Id: RGContentFilterCandidate]) -> Set<EngineMessage.Id> {
        guard self.hasKeywordRules, !albumCandidates.isEmpty else {
            return []
        }
        let hitAlbums = self.hitAlbumKeys(candidates: albumCandidates.values)
        guard !hitAlbums.isEmpty else {
            return []
        }
        var hidden = Set<EngineMessage.Id>()
        for candidate in albumCandidates.values {
            guard let groupingKey = candidate.groupingKey else {
                continue
            }
            if hitAlbums.contains(AlbumKey(peerId: candidate.id.peerId, namespace: candidate.id.namespace, key: groupingKey)) {
                hidden.insert(candidate.id)
            }
        }
        return hidden
    }

    public func hiddenMessageIds(in messages: [EngineRawMessage]) -> Set<EngineMessage.Id> {
        guard self.hasKeywordRules, !messages.isEmpty else {
            return []
        }
        // mycode 两遍扫描不存成员数组：第一遍只记命中相册，第二遍收 id，无命中不分配结果集。
        // id 与 groupingKey 不受 ephemeral replacement 影响，分组不做 replacement，
        // 候选构造时才做一次，避免同一成员双倍构造。
        var hitAlbums = Set<AlbumKey>()
        for message in messages {
            guard let groupingKey = message.groupingKey else {
                continue
            }
            let album = AlbumKey(peerId: message.id.peerId, namespace: message.id.namespace, key: groupingKey)
            if hitAlbums.contains(album) {
                continue
            }
            // mycode 临时可见或该聊天关规则时关键词必不命中，跳过免构造候选和文本哈希。
            let peerId = message.id.peerId
            if self.isTemporarilyVisible(peerId: peerId) || (!self.filterDisabledPeerIds.isEmpty && self.filterDisabledPeerIds.contains(peerId.toInt64())) {
                continue
            }
            let candidate = RGContentFilterCandidate(message: message, accountPeerId: self.accountPeerId, groupingKey: groupingKey)
            if self.keywordVerdict(candidate) {
                hitAlbums.insert(album)
            }
        }
        guard !hitAlbums.isEmpty else {
            return []
        }
        var hidden = Set<EngineMessage.Id>()
        for message in messages {
            guard let groupingKey = message.groupingKey else {
                continue
            }
            if hitAlbums.contains(AlbumKey(peerId: message.id.peerId, namespace: message.id.namespace, key: groupingKey)) {
                hidden.insert(message.id)
            }
        }
        return hidden
    }
}

/// Emits on every message-filter / hidden-sender change, and **never emits an initial value**. Both
/// the chat history and the chat list are driven by signal chains that only react to Postbox
/// updates, so this is what makes a newly added rule take effect right away rather than at the next
/// unrelated update.
///
/// The absence of an initial value is deliberate: consumers attach it with `then` so that the data
/// they were already going to deliver passes through untouched and this signal can only ever *add*
/// re-deliveries. Combining it with `combineLatest` instead would make the first delivery of a chat
/// history depend on this signal having produced a value, which is not a dependency the chat screen
/// should ever have.
public func rgContentFiltersDidChange() -> Signal<Void, NoError> {
    return Signal { subscriber in
        let observer = NotificationCenter.default.addObserver(forName: RGSimpleSettings.contentFiltersDidChangeNotification, object: nil, queue: nil, using: { _ in
            subscriber.putNext(Void())
        })
        return ActionDisposable {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

// MARK: Regram — emits only on actual rule/settings/correction changes, ignoring per-message ad
// inference notifications so chat-list pipelines are not torn down while browsing chats.
public func rgContentFilterSettingsDidChange() -> Signal<Void, NoError> {
    return Signal { subscriber in
        let observer = NotificationCenter.default.addObserver(forName: RGSimpleSettings.contentFiltersDidChangeNotification, object: nil, queue: nil, using: { notification in
            if notification.userInfo?[RGAdFilterSession.adInferenceOnlyUserInfoKey] as? Bool == true {
                return
            }
            subscriber.putNext(Void())
        })
        return ActionDisposable {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

// MARK: Regram — emits on real settings/rule changes plus ad-inference results impacting `scope`.
public func rgContentFiltersDidChange(forAdScope scope: RGAdFilterSession.Scope) -> Signal<Void, NoError> {
    return Signal { subscriber in
        let observer = NotificationCenter.default.addObserver(forName: RGSimpleSettings.contentFiltersDidChangeNotification, object: nil, queue: nil, using: { notification in
            if notification.userInfo?[RGAdFilterSession.adInferenceOnlyUserInfoKey] as? Bool == true,
               let scopes = notification.userInfo?[RGAdFilterSession.adScopeUserInfoKey] as? Set<RGAdFilterSession.Scope>,
               !scopes.contains(scope) {
                return
            }
            subscriber.putNext(Void())
        })
        return ActionDisposable {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

/// Computes the verdicts for `candidates` on `queue`, so that a following main-thread pass over the
/// same messages (`chatHistoryEntriesForView`) only reads the cache.
///
/// Matching is a case-insensitive search or a regex per rule per message. Done inline on the main
/// thread, as it used to be, every history window that moved while scrolling matched its newly
/// loaded messages right inside the frame — the stutter of slow scrolling. Completes synchronously,
/// with no queue hop, when the filter is off or every candidate already has a verdict, so the
/// common case costs nothing. Meant for `mapToQueue`, which keeps updates in order and never drops
/// one: the first update of a history view carries its scroll position.
public func rgPrepareContentFilter(candidates: [RGContentFilterCandidate], accountPeerId: EnginePeer.Id, queue: Queue) -> Signal<Void, NoError> {
    let filter = RGContentFilterState(accountPeerId: accountPeerId)
    if filter.isEmpty {
        return .single(Void())
    }
    let cache = RGContentFilterVerdictCache.shared
    let missing = cache.missing(candidates, accountPeerId: accountPeerId, generation: filter.generation)
    if missing.isEmpty {
        return .single(Void())
    }
    return Signal { subscriber in
        queue.async {
            for candidate in missing {
                let _ = filter.shouldHide(candidate)
            }
            subscriber.putNext(Void())
            subscriber.putCompletion()
        }
        return EmptyDisposable
    }
}
