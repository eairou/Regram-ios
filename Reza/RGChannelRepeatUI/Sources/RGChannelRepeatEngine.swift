// MARK: Regram — 一键无引用复读整个频道：拉历史、逐条串行复读、进度/失败/跳过统计、断点续传。
import Foundation
import UIKit
import Postbox
import TelegramCore
import AccountContext
import SwiftSignalKit
import RGSimpleSettings
import RGStrings

// mycode 任务状态枚举，存盘用字符串，避免版本变化对不上。
public enum RGChannelRepeatStatus: String, Codable {
    case collecting
    case running
    case paused
    case finished
    case cancelled
    case collectFailed
}

// mycode 失败/跳过明细一条，带原消息 id 供直达链接。
public struct RGChannelRepeatItemRecord: Codable, Equatable {
    public var sourceId: Int32
    public var reason: String
    public var preview: String
    public var timestamp: Int32
    public var groupingKey: Int64?
    public var attempts: Int
    // mycode 整组成员 id，重试时核对整组到齐，残缺相册不发；旧记录没有此字段解码为 nil。
    public var sourceIds: [Int32]?
}

// mycode 每轮失败重试单独统计。
public struct RGChannelRepeatRetryRound: Codable, Equatable {
    public var index: Int
    public var total: Int
    public var success: Int
    public var failed: Int
}

// mycode 任务全状态存盘，杀进程后靠它恢复游标和明细。
public struct RGChannelRepeatTaskState: Codable, Equatable {
    public var id: String
    public var accountPeerId: PeerId
    public var sourcePeerId: PeerId
    public var sourceTitle: String
    public var targetPeerId: PeerId
    public var targetTitle: String
    public var delayMin: Double
    public var delayMax: Double
    public var status: RGChannelRepeatStatus
    public var total: Int
    public var processed: Int
    public var success: Int
    public var snapshotTopId: Int32
    public var baseId: Int32
    public var cursorId: Int32
    public var failedItems: [RGChannelRepeatItemRecord]
    public var skippedItems: [RGChannelRepeatItemRecord]
    public var retryRounds: [RGChannelRepeatRetryRound]
    // mycode 本轮最后一条原消息 id，收尾链接指向它；旧记录没有此字段解码为 nil。
    public var lastSourceMessageId: Int32?
    // mycode 收尾链接已为哪个快照顶发送过，同一轮只发一次，重启恢复和失败重试完成都不重发。
    public var trailingLinkSentSnapshotTopId: Int32?
    // mycode 当前状态原因提示码，如 peerFlood/sendingTooFast/slowmodeWait:60/networkWaiting/longWait；旧记录解码为 nil。
    public var statusNote: String?
    // mycode 上次复读完成时间，设置列表显示完成日期；旧记录没有此字段解码为 nil，显示时退回 updatedAt。
    public var finishedAt: Double?
    public var createdAt: Double
    public var updatedAt: Double

    public var failedCount: Int { self.failedItems.count }
    public var skippedCount: Int { self.skippedItems.count }
}

private let rgChannelRepeatDefaultsKey = "rgChannelRepeatTasks.v1"

// mycode 读全部已存任务，解码失败当没有，不崩。
private func rgLoadChannelRepeatTasks() -> [RGChannelRepeatTaskState] {
    guard let data = UserDefaults.standard.data(forKey: rgChannelRepeatDefaultsKey),
          let tasks = try? JSONDecoder().decode([RGChannelRepeatTaskState].self, from: data) else {
        return []
    }
    return tasks
}

private func rgSaveChannelRepeatTasks(_ tasks: [RGChannelRepeatTaskState]) {
    if let data = try? JSONEncoder().encode(tasks) {
        UserDefaults.standard.set(data, forKey: rgChannelRepeatDefaultsKey)
    }
}

// mycode 旧记录按媒体成员存的失败/跳过合并成一条消息单元，计数口径统一按消息。
private func rgNormalizeChannelRepeatRecords(_ records: [RGChannelRepeatItemRecord]) -> [RGChannelRepeatItemRecord] {
    var result: [RGChannelRepeatItemRecord] = []
    var seenKeys: Set<Int64> = []
    var seenIds: Set<Int32> = []
    for record in records {
        if let key = record.groupingKey {
            if seenKeys.contains(key) { continue }
            seenKeys.insert(key)
        } else {
            if seenIds.contains(record.sourceId) { continue }
            seenIds.insert(record.sourceId)
        }
        result.append(record)
    }
    return result
}

// mycode 某源到某目标上次完成游标，增量补新靠它。
public func rgChannelRepeatLastCursor(accountPeerId: PeerId, sourcePeerId: PeerId, targetPeerId: PeerId) -> Int32? {
    let tasks = rgLoadChannelRepeatTasks().filter {
        $0.accountPeerId == accountPeerId && $0.sourcePeerId == sourcePeerId && $0.targetPeerId == targetPeerId && $0.status == .finished
    }
    return tasks.max(by: { $0.updatedAt < $1.updatedAt })?.cursorId
}

// mycode 全部已存任务按最近更新排，设置里已复读列表靠它；同源同目标只留最近一次，旧轮次不重复列。
public func rgChannelRepeatAllTasks(accountPeerId: PeerId) -> [RGChannelRepeatTaskState] {
    let sorted = rgLoadChannelRepeatTasks()
        .filter { $0.accountPeerId == accountPeerId }
        .sorted(by: { $0.updatedAt > $1.updatedAt })
    // mycode 增量无新消息的空轮次不盖掉上一轮有计数的记录。
    let keysWithCounts: Set<String> = Set(sorted.filter { $0.total > 0 }.map { "\($0.sourcePeerId.id._internalGetInt64Value())_\($0.targetPeerId.id._internalGetInt64Value())" })
    var seen: Set<String> = []
    var result: [RGChannelRepeatTaskState] = []
    for task in sorted {
        let key = "\(task.sourcePeerId.id._internalGetInt64Value())_\(task.targetPeerId.id._internalGetInt64Value())"
        if task.total == 0 && task.status == .finished && keysWithCounts.contains(key) { continue }
        if seen.contains(key) { continue }
        seen.insert(key)
        result.append(task)
    }
    return result
}

// mycode 按任务 id 取已存任务，列表点开非当前任务详情靠它。
public func rgChannelRepeatTask(accountPeerId: PeerId, taskId: String) -> RGChannelRepeatTaskState? {
    return rgLoadChannelRepeatTasks().first(where: { $0.accountPeerId == accountPeerId && $0.id == taskId })
}

// mycode 某源最近一次任务，设置页预选上次目标、进上次详情靠它。
public func rgChannelRepeatLastTask(accountPeerId: PeerId, sourcePeerId: PeerId) -> RGChannelRepeatTaskState? {
    return rgLoadChannelRepeatTasks()
        .filter { $0.accountPeerId == accountPeerId && $0.sourcePeerId == sourcePeerId }
        .max(by: { $0.updatedAt < $1.updatedAt })
}

// mycode 服务消息（建频道、改名、换头像、置顶通知等）不是真实消息，不计数、不进跳过明细。
private func rgIsChannelRepeatServiceMessage(_ message: Message) -> Bool {
    return message.media.contains(where: { $0 is TelegramMediaAction })
}

public final class RGChannelRepeatManager {
    public static let shared = RGChannelRepeatManager()

    public private(set) var task: RGChannelRepeatTaskState?
    // mycode 重启恢复的已完成/已取消任务不弹横幅，详情仍可从资料页进。
    var bannerSuppressedTaskId: String?
    private var context: AccountContext?
    // mycode 横幅打开详情需要当前账号 context。
    public var rgContext: AccountContext? { self.context }
    private var collected: [Int32: Message] = [:]
    private var units: [[Message]] = []
    private var unitIndex = 0
    private var searchState: SearchMessagesState?
    private var collectDisposable: Disposable?
    private var pollDisposable: Disposable?
    // mycode 发送失败错误码订阅、连接状态订阅，限流/断网原因提示靠它们。
    private var failureDisposable: Disposable?
    private var connectionDisposable: Disposable?
    private var lastSendErrorReason: String?
    private var autoPauseNote: String?
    private var unitInFlight = false
    private var connectionOnline = true
    private var delayWorkItem: DispatchWorkItem?
    private var autoPausedByBackground = false
    private var retryMode = false
    private var retryQueue: [RGChannelRepeatItemRecord] = []
    private var observers: [UUID: (RGChannelRepeatTaskState?) -> Void] = [:]
    private var lifecycleObservers: [NSObjectProtocol] = []

    private init() {
        // mycode 切后台暂停、回前台续，挂起期间不喂料。
        let center = NotificationCenter.default
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, let task = self.task, task.status == .running || task.status == .collecting else { return }
            self.autoPausedByBackground = true
            self.pause()
        })
        self.lifecycleObservers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.autoPausedByBackground else { return }
            self.autoPausedByBackground = false
            self.resume()
        })
    }

    // mycode 绑定当前账号并恢复最近任务：未完成停暂停等继续，已完成保留详情可再进。
    public func configure(context: AccountContext) {
        self.context = context
        if self.task == nil {
            let restored = rgLoadChannelRepeatTasks()
                .filter { $0.accountPeerId == context.account.peerId }
                .max(by: { $0.updatedAt < $1.updatedAt })
            if var restored {
                if restored.status != .finished && restored.status != .cancelled {
                    // mycode 杀进程恢复后先停在暂停，等用户点继续，不擅自发。
                    restored.status = .paused
                } else {
                    // mycode 已完成/已取消只恢复详情，不在重启后弹横幅。
                    self.bannerSuppressedTaskId = restored.id
                }
                restored.failedItems = rgNormalizeChannelRepeatRecords(restored.failedItems)
                restored.skippedItems = rgNormalizeChannelRepeatRecords(restored.skippedItems)
                self.task = restored
                self.persist()
            }
        }
        self.notify()
    }

    // mycode 资料页进本源上次详情：当前任务不是本源且不在运行时，载入本源最近任务。
    public func activateLastTaskForSource(context: AccountContext, sourcePeerId: PeerId) {
        self.context = context
        if let task = self.task, task.sourcePeerId == sourcePeerId {
            return
        }
        if let task = self.task, task.status == .running || task.status == .collecting {
            return
        }
        guard var lastTask = rgChannelRepeatLastTask(accountPeerId: context.account.peerId, sourcePeerId: sourcePeerId) else {
            return
        }
        if lastTask.status != .finished && lastTask.status != .cancelled {
            lastTask.status = .paused
            self.bannerSuppressedTaskId = nil
        } else {
            self.bannerSuppressedTaskId = lastTask.id
        }
        lastTask.failedItems = rgNormalizeChannelRepeatRecords(lastTask.failedItems)
        lastTask.skippedItems = rgNormalizeChannelRepeatRecords(lastTask.skippedItems)
        self.collected = [:]
        self.units = []
        self.unitIndex = 0
        self.task = lastTask
        self.persist()
        self.notify()
    }

    // mycode 列表点开某个已存任务：当前有任务在跑且不是它时不切换，详情页只读显示那条记录。
    @discardableResult
    public func activateTask(context: AccountContext, taskId: String) -> Bool {
        self.context = context
        if let task = self.task, task.id == taskId {
            return true
        }
        if let task = self.task, task.status == .running || task.status == .collecting {
            return false
        }
        guard var stored = rgChannelRepeatTask(accountPeerId: context.account.peerId, taskId: taskId) else {
            return false
        }
        if stored.status != .finished && stored.status != .cancelled {
            stored.status = .paused
            self.bannerSuppressedTaskId = nil
        } else {
            self.bannerSuppressedTaskId = stored.id
        }
        stored.failedItems = rgNormalizeChannelRepeatRecords(stored.failedItems)
        stored.skippedItems = rgNormalizeChannelRepeatRecords(stored.skippedItems)
        self.stopWork()
        self.collected = [:]
        self.units = []
        self.unitIndex = 0
        self.retryMode = false
        self.retryQueue = []
        self.task = stored
        self.persist()
        self.notify()
        return true
    }

    public func addObserver(_ observer: @escaping (RGChannelRepeatTaskState?) -> Void) -> UUID {
        let id = UUID()
        self.observers[id] = observer
        observer(self.task)
        return id
    }

    public func removeObserver(_ id: UUID) {
        self.observers.removeValue(forKey: id)
    }

    private func notify() {
        let task = self.task
        for observer in self.observers.values {
            observer(task)
        }
        rgChannelRepeatBannerUpdate(manager: self)
    }

    private func persist() {
        guard var task = self.task else { return }
        task.updatedAt = Date().timeIntervalSince1970
        self.task = task
        var tasks = rgLoadChannelRepeatTasks().filter { $0.id != task.id }
        tasks.append(task)
        // mycode 只留最近 20 个任务记录，明细不无限涨。
        tasks.sort(by: { $0.updatedAt > $1.updatedAt })
        rgSaveChannelRepeatTasks(Array(tasks.prefix(20)))
    }

    private func update(_ mutate: (inout RGChannelRepeatTaskState) -> Void) {
        guard var task = self.task else { return }
        let wasFinished = task.status == .finished
        mutate(&task)
        // mycode 刚变完成时记完成时间，设置列表显示上次完成日期。
        if task.status == .finished && !wasFinished {
            task.finishedAt = Date().timeIntervalSince1970
        }
        self.task = task
        self.persist()
        self.notify()
    }

    // mycode 开始新任务，baseId 大于 0 表示增量只补它之后的新消息。
    public func start(context: AccountContext, sourcePeer: EnginePeer, sourceTitle: String, targetPeer: EnginePeer, targetTitle: String, delayMin: Double, delayMax: Double, baseId: Int32) {
        self.context = context
        self.bannerSuppressedTaskId = nil
        self.stopWork()
        self.collected = [:]
        self.units = []
        self.unitIndex = 0
        self.searchState = nil
        self.retryMode = false
        let now = Date().timeIntervalSince1970
        self.task = RGChannelRepeatTaskState(
            id: UUID().uuidString,
            accountPeerId: context.account.peerId,
            sourcePeerId: sourcePeer.id,
            sourceTitle: sourceTitle,
            targetPeerId: targetPeer.id,
            targetTitle: targetTitle,
            delayMin: max(0.0, min(delayMin, delayMax)),
            delayMax: max(delayMin, delayMax),
            status: .collecting,
            total: 0,
            processed: 0,
            success: 0,
            snapshotTopId: 0,
            baseId: baseId,
            cursorId: baseId,
            failedItems: [],
            skippedItems: [],
            retryRounds: [],
            lastSourceMessageId: nil,
            trailingLinkSentSnapshotTopId: nil,
            statusNote: nil,
            finishedAt: nil,
            createdAt: now,
            updatedAt: now
        )
        self.persist()
        self.notify()
        self.subscribeHints()
        self.collectNextPage()
    }

    public func pause() {
        guard let task = self.task, task.status == .running || task.status == .collecting else { return }
        self.stopWork()
        self.update { $0.status = .paused }
    }

    public func resume() {
        guard let context = self.context, let task = self.task, task.status == .paused || task.status == .collectFailed || task.status == .cancelled else { return }
        _ = context
        self.bannerSuppressedTaskId = nil
        self.autoPauseNote = nil
        self.update { $0.statusNote = nil }
        self.subscribeHints()
        // mycode 限流自动暂停发生在失败重试轮时，继续要接重试队列，不能切回普通队列重发。
        if self.retryMode && !self.retryQueue.isEmpty {
            self.update { $0.status = .running }
            self.processNextRetry()
            return
        }
        self.retryMode = false
        if self.units.isEmpty {
            self.update { $0.status = .collecting }
            self.searchState = nil
            self.collected = [:]
            self.collectNextPage()
        } else {
            self.update { $0.status = .running }
            self.processNextUnit()
        }
    }

    public func cancel() {
        self.stopWork()
        self.update { $0.status = .cancelled }
    }

    // mycode 完成/取消后关横幅，记录保留供增量和明细。
    public func dismissBanner() {
        rgChannelRepeatBannerHide()
    }

    private func stopWork() {
        self.failureDisposable?.dispose()
        self.failureDisposable = nil
        self.connectionDisposable?.dispose()
        self.connectionDisposable = nil
        self.unitInFlight = false
        self.collectDisposable?.dispose()
        self.collectDisposable = nil
        self.pollDisposable?.dispose()
        self.pollDisposable = nil
        self.delayWorkItem?.cancel()
        self.delayWorkItem = nil
    }

    // mycode 服务器错误码映射成明细原因；限流类同时记自动暂停，避免整批继续撞永久失败。
    private func mapSendError(_ code: String) -> (reason: String, autoPauseNote: String?) {
        if code.hasPrefix("PEER_FLOOD") {
            return ("peerFlood", "peerFlood")
        }
        if code.hasPrefix("SENDING_TOO_FAST") {
            return ("sendingTooFast", "sendingTooFast")
        }
        if code.hasPrefix("SLOWMODE_WAIT") {
            let seconds = code.split(separator: "_").last.map(String.init) ?? ""
            let note = seconds.isEmpty ? "slowmodeWait" : "slowmodeWait:\(seconds)"
            return (note, note)
        }
        if code == "CHAT_FORWARDS_RESTRICTED" {
            return ("protectedRejected", nil)
        }
        if code.hasPrefix("FILE_REFERENCE_") || code.hasPrefix("FILEREF_INVALID") || code == "MEDIA_INVALID" || code == "PHOTO_INVALID" || code == "DOCUMENT_INVALID" {
            return ("referenceExpired", nil)
        }
        if code.hasPrefix("CHAT_WRITE_FORBIDDEN") || code.hasPrefix("USER_BANNED_IN_CHANNEL") || (code.hasPrefix("CHAT_SEND_") && code.hasSuffix("_FORBIDDEN")) || code == "VOICE_MESSAGES_FORBIDDEN" {
            return ("noPermission", nil)
        }
        if code == "internal" {
            return ("sendFailed", nil)
        }
        // mycode 未知错误码原样带上，明细里能看到服务器到底报什么。
        return ("server:\(code)", nil)
    }

    // mycode 订阅目标频道发送失败错误码和连接状态，横幅/详情状态行据此显示原因。
    // mycode FLOOD_WAIT 在网络层自动等待重试、不报失败事件，长等待时用 longWait 提示可能在限流等待。
    private func subscribeHints() {
        guard let context = self.context, let task = self.task else { return }
        self.failureDisposable?.dispose()
        self.connectionDisposable?.dispose()
        let targetPeerId = task.targetPeerId
        self.failureDisposable = (context.account.pendingMessageManager.failedMessageErrorEvents(peerId: targetPeerId, isScheduled: false)
            |> deliverOnMainQueue).start(next: { [weak self] code in
            guard let self, self.unitInFlight, let current = self.task, current.status == .running else { return }
            let mapped = self.mapSendError(code)
            self.lastSendErrorReason = mapped.reason
            if let note = mapped.autoPauseNote {
                self.autoPauseNote = note
                self.update { $0.statusNote = note }
            }
        })
        self.connectionDisposable = (context.account.network.connectionStatus
            |> deliverOnMainQueue).start(next: { [weak self] status in
            guard let self, let current = self.task, current.status == .running || current.status == .collecting else { return }
            switch status {
            case .online:
                self.connectionOnline = true
                if current.statusNote == "networkWaiting" || current.statusNote == "networkConnecting" {
                    self.update { $0.statusNote = nil }
                }
            case .waitingForNetwork:
                self.connectionOnline = false
                self.update { $0.statusNote = "networkWaiting" }
            case .connecting, .updating:
                self.connectionOnline = false
                self.update { $0.statusNote = "networkConnecting" }
            }
        })
    }

    // mycode 分页拉全部历史，频道空搜索走 getHistory，状态累积消息。
    private func collectNextPage() {
        guard let context = self.context, let task = self.task, task.status == .collecting else { return }
        let location = SearchMessagesLocation.peer(peerId: task.sourcePeerId, fromId: nil, tags: nil, reactions: nil, threadId: nil, minDate: nil, maxDate: nil)
        let signal = context.engine.messages.searchMessages(location: location, query: "", state: self.searchState, limit: 100)
            |> deliverOnMainQueue
        self.collectDisposable = signal.start(next: { [weak self] result, state in
            guard let self, var current = self.task, current.status == .collecting else { return }
            if result.rgRequestFailed {
                self.update { state in
                    state.status = .collectFailed
                    state.statusNote = "collectFailed"
                }
                return
            }
            self.searchState = state
            if current.snapshotTopId == 0 {
                current.snapshotTopId = result.messages.map { $0.id.id }.max() ?? 0
                self.task = current
            }
            let beforeCount = self.collected.count
            for message in result.messages where message.id.peerId == current.sourcePeerId && message.id.namespace == Namespaces.Message.Cloud {
                // mycode 服务消息不收集：不计总数、不算跳过，游标完成时推进到快照顶。
                if message.id.id <= current.snapshotTopId && message.id.id > current.baseId && !rgIsChannelRepeatServiceMessage(message) {
                    self.collected[message.id.id] = message
                }
            }
            // mycode 计数按消息单元计，相册整组算一条，收集期总数先按已拉到的单元数。
            if var updated = self.task {
                updated.total = self.groupUnits(self.collected.values.sorted(by: { $0.id.id < $1.id.id })).count
                self.task = updated
            }
            self.persist()
            self.notify()
            if result.completed || self.collected.count == beforeCount {
                self.finishCollecting()
            } else {
                self.collectNextPage()
            }
        })
    }

    private func finishCollecting() {
        guard let task = self.task else { return }
        let sorted = self.collected.values.sorted(by: { $0.id.id < $1.id.id })
        // mycode 总数以实际拉到为准且按消息单元计，相册整组算一条，不按媒体数。
        let allUnits = self.groupUnits(sorted)
        if allUnits.isEmpty {
            // mycode 增量续接无新消息：保留原计数直接完成，不把总数成功清零。
            self.units = []
            self.unitIndex = 0
            self.update { state in
                state.status = .finished
                state.statusNote = nil
                state.cursorId = max(state.cursorId, state.snapshotTopId)
            }
            return
        }
        self.units = allUnits.filter { unit in (unit.map { $0.id.id }.max() ?? 0) > task.cursorId }
        self.unitIndex = 0
        let alreadyProcessed = allUnits.count - self.units.count
        self.update {
            $0.total = allUnits.count
            // mycode 收尾链接指向本轮最后一条真实原消息，服务消息已在收集时排除；增量无新消息时为空、不发。
            $0.lastSourceMessageId = sorted.last?.id.id
            $0.processed = alreadyProcessed
            $0.failedItems = rgNormalizeChannelRepeatRecords($0.failedItems)
            $0.skippedItems = rgNormalizeChannelRepeatRecords($0.skippedItems)
            // mycode 旧 success 按媒体计，用已处理减失败跳过反推消息口径。
            $0.success = max(0, alreadyProcessed - $0.failedItems.count - $0.skippedItems.count)
            $0.status = .running
        }
        self.processNextUnit()
    }

    // mycode 相册整组：同 groupingKey 全部成员合成一个单元，跨页/不相邻也不拆，组内按 id 保序。
    private func groupUnits(_ messages: [Message]) -> [[Message]] {
        var units: [[Message]] = []
        var indexByKey: [Int64: Int] = [:]
        for message in messages {
            if let key = message.groupingKey, let index = indexByKey[key] {
                units[index].append(message)
            } else {
                if let key = message.groupingKey {
                    indexByKey[key] = units.count
                }
                units.append([message])
            }
        }
        return units.map { $0.sorted(by: { $0.id.id < $1.id.id }) }
    }

    // mycode 单元明细只记一条：代表消息取带说明文字的，没有取第一条，直达链接开整组。
    private func unitRecord(_ unit: [Message], reason: String, attempts: Int) -> RGChannelRepeatItemRecord {
        let representative = unit.first(where: { !$0.text.isEmpty }) ?? unit[0]
        var preview = self.preview(of: representative)
        if unit.count > 1 && representative.text.isEmpty {
            preview = "[相册]"
        }
        return RGChannelRepeatItemRecord(sourceId: representative.id.id, reason: reason, preview: preview, timestamp: representative.timestamp, groupingKey: representative.groupingKey, attempts: attempts, sourceIds: unit.map { $0.id.id })
    }

    private func preview(of message: Message) -> String {
        if !message.text.isEmpty {
            return String(message.text.prefix(80))
        }
        // mycode 跳过明细写清是什么类型，不只写笼统的 [消息]。
        if message.media.contains(where: { $0 is TelegramMediaPoll }) { return "[投票]" }
        if message.media.contains(where: { $0 is TelegramMediaGame }) { return "[游戏]" }
        if message.media.contains(where: { $0 is TelegramMediaInvoice }) { return "[发票]" }
        if message.media.contains(where: { $0 is TelegramMediaDice }) { return "[骰子]" }
        if message.media.contains(where: { $0 is TelegramMediaStory }) { return "[故事]" }
        if message.media.contains(where: { $0 is TelegramMediaAction }) { return "[服务消息]" }
        if message.media.contains(where: { $0 is TelegramMediaImage }) { return "[图片]" }
        if message.media.contains(where: { $0 is TelegramMediaFile }) { return "[文件]" }
        return "[消息]"
    }

    // mycode 预筛会走下载分支的媒体，守住不下载硬规则。
    private func wouldDownload(_ message: Message) -> Bool {
        for media in message.media {
            if let image = media as? TelegramMediaImage {
                if let reference = image.reference, case .cloud = reference {
                    continue
                }
                if image.partialReference != nil {
                    continue
                }
                return true
            }
            if let file = media as? TelegramMediaFile {
                if file.resource is CloudDocumentMediaResource {
                    continue
                }
                if file.partialReference != nil {
                    continue
                }
                return true
            }
        }
        return false
    }

    private func processNextUnit() {
        guard let task = self.task, task.status == .running else { return }
        if self.retryMode {
            self.processNextRetry()
            return
        }
        guard self.unitIndex < self.units.count else {
            // mycode 游标推进到快照顶，顶部的服务消息下次增量不再重复收集。
            self.update { state in
                state.status = .finished
                state.statusNote = nil
                state.cursorId = max(state.cursorId, state.snapshotTopId)
            }
            // mycode 本轮全部处理完后，在目标频道最后一条复读消息后面再发一条原消息链接。
            self.sendTrailingLinkIfNeeded()
            return
        }
        let unit = self.units[self.unitIndex]
        self.unitIndex += 1
        self.sendUnit(unit, isRetry: false)
    }

    private func sendUnit(_ unit: [Message], isRetry: Bool) {
        guard let context = self.context, let task = self.task else { return }
        self.unitInFlight = true
        self.lastSendErrorReason = nil
        // mycode 不支持类型或会下载的整组跳过并记明细。
        // mycode 单条多媒体原核心只取第一个，整组跳过不丢媒体、不拆排版。
        let unsupported = unit.contains { rgRepeatCopyItems([$0]) == nil || $0.media.filter { !($0 is TelegramMediaWebpage) }.count > 1 }
        let downloadRisk = unit.contains { self.wouldDownload($0) }
        if unsupported || downloadRisk {
            let reason = downloadRisk ? "wouldDownload" : "unsupported"
            if isRetry {
                self.finishRetryUnit(unit, success: false, reason: reason)
            } else {
                self.update { state in
                    state.skippedItems.append(self.unitRecord(unit, reason: reason, attempts: 0))
                    state.processed += 1
                    state.cursorId = max(state.cursorId, unit.map { $0.id.id }.max() ?? state.cursorId)
                }
                self.scheduleNext()
            }
            return
        }
        guard let items = rgRepeatCopyItems(unit) else {
            // mycode 整组组装失败按不支持跳过，不递归重试。
            if isRetry {
                self.finishRetryUnit(unit, success: false, reason: "unsupported")
            } else {
                self.update { state in
                    state.skippedItems.append(self.unitRecord(unit, reason: "unsupported", attempts: 0))
                    state.processed += 1
                    state.cursorId = max(state.cursorId, unit.map { $0.id.id }.max() ?? state.cursorId)
                }
            }
            self.scheduleNext()
            return
        }
        var enqueuedIds: [EngineMessage.Id] = []
        var settled = false
        rgSendRepeatCopy(context: context, peerId: task.targetPeerId, threadId: nil, items: items, enqueued: { [weak self] in
            guard let self, !settled else { return }
            settled = true
            self.pollSendResult(unit: unit, localIds: enqueuedIds, isRetry: isRetry)
        }, failed: { [weak self] in
            guard let self, !settled else { return }
            settled = true
            self.finishUnit(unit, success: false, reason: "enqueueFailed", isRetry: isRetry)
        }, enqueuedIds: { ids in
            enqueuedIds = ids
        })
    }

    // mycode 轮询入队本地消息：消失或变云端 id 为成功，Failed 为失败，超时为失败。
    private func pollSendResult(unit: [Message], localIds: [EngineMessage.Id], isRetry: Bool) {
        guard let context = self.context else { return }
        if localIds.isEmpty {
            self.finishUnit(unit, success: true, reason: "", isRetry: isRetry)
            return
        }
        var deadline = Date().addingTimeInterval(180.0)
        let pollStart = Date()
        var longWaitNoted = false
        let signal = Signal<[Message?], NoError> { subscriber in
            let timer = SwiftSignalKit.Timer(timeout: 0.5, repeat: true, completion: {
                let _ = (context.account.postbox.transaction { transaction -> [Message?] in
                    localIds.map { transaction.getMessage($0) }
                } |> deliverOnMainQueue).start(next: { messages in
                    subscriber.putNext(messages)
                })
            }, queue: .mainQueue())
            timer.start()
            return ActionDisposable { timer.invalidate() }
        } |> deliverOnMainQueue
        self.pollDisposable = signal.start(next: { [weak self] messages in
            guard let self, let task = self.task, task.status == .running else { return }
            if messages.contains(where: { $0?.flags.contains(.Failed) == true }) {
                self.pollDisposable?.dispose()
                self.pollDisposable = nil
                // mycode 明细原因用服务器错误码映射的具体原因，没有才用笼统发送失败。
                self.finishUnit(unit, success: false, reason: self.lastSendErrorReason ?? "sendFailed", isRetry: isRetry)
                return
            }
            let allDone = messages.allSatisfy { message in
                guard let message else { return true }
                return message.id.namespace == Namespaces.Message.Cloud && !message.flags.isSending
            }
            if allDone {
                self.pollDisposable?.dispose()
                self.pollDisposable = nil
                self.finishUnit(unit, success: true, reason: "", isRetry: isRetry)
                return
            }
            // mycode 单条发送超过 25 秒还没结果，多半在限流自动等待或网络慢，状态行给出提示，不误报卡死。
            if !longWaitNoted && Date().timeIntervalSince(pollStart) > 25.0 && self.connectionOnline {
                longWaitNoted = true
                self.update { $0.statusNote = "longWait" }
            }
            if Date() > deadline {
                if !self.connectionOnline {
                    // mycode 断网期间不算超时，恢复后继续等这一条。
                    deadline = Date().addingTimeInterval(60.0)
                    return
                }
                self.pollDisposable?.dispose()
                self.pollDisposable = nil
                self.finishUnit(unit, success: false, reason: "timeout", isRetry: isRetry)
            }
        })
    }

    private func finishUnit(_ unit: [Message], success: Bool, reason: String, isRetry: Bool) {
        self.unitInFlight = false
        if success && self.task?.statusNote == "longWait" {
            self.update { $0.statusNote = nil }
        }
        if isRetry {
            self.finishRetryUnit(unit, success: success, reason: reason)
            return
        }
        self.update { state in
            state.processed += 1
            if success {
                state.success += 1
            } else {
                state.failedItems.append(self.unitRecord(unit, reason: reason, attempts: 1))
            }
            state.cursorId = max(state.cursorId, unit.map { $0.id.id }.max() ?? state.cursorId)
        }
        self.scheduleNext()
    }

    // mycode 随机等待自定义范围，逐条串行不并发。
    private func scheduleNext() {
        guard let task = self.task, task.status == .running else { return }
        self.unitInFlight = false
        // mycode 撞限流/慢速模式自动暂停，状态行写明原因，用户等一会点继续，避免整批永久失败。
        if let note = self.autoPauseNote {
            self.autoPauseNote = nil
            self.stopWork()
            self.update { state in
                state.status = .paused
                state.statusNote = note
            }
            return
        }
        let delay = task.delayMax > task.delayMin ? Double.random(in: task.delayMin ... task.delayMax) : task.delayMin
        if delay <= 0.0 {
            self.processNextUnit()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            self?.processNextUnit()
        }
        self.delayWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // mycode 收尾链接：本轮完成时在目标频道最后一条复读消息后面发一条原消息 t.me 链接。
    // mycode 每轮（每次开始/增量续接）完成发一次；有失败项未清、取消、收集失败不发，等失败重试全成功再发；增量无新消息不发。跳过项是永久不支持，不挡收尾链接。
    // mycode 发送前先存盘标记本快照已发，同一轮重试完成、重启恢复都不会重发；入队全失败才清标记等下次重试完成再补。
    private func sendTrailingLinkIfNeeded() {
        guard let context = self.context, let task = self.task, task.status == .finished, task.failedItems.isEmpty,
              task.snapshotTopId > 0, task.trailingLinkSentSnapshotTopId != task.snapshotTopId,
              let lastSourceMessageId = task.lastSourceMessageId, lastSourceMessageId > 0 else {
            return
        }
        let taskId = task.id
        let snapshotTopId = task.snapshotTopId
        let sourcePeerId = task.sourcePeerId
        let targetPeerId = task.targetPeerId
        self.update { $0.trailingLinkSentSnapshotTopId = snapshotTopId }
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: sourcePeerId))
            |> deliverOnMainQueue).start(next: { [weak self] peer in
            guard let self, let current = self.task, current.id == taskId, current.status == .finished,
                  current.trailingLinkSentSnapshotTopId == snapshotTopId, let peer else {
                return
            }
            // mycode 拼法同明细链接：公开频道 t.me/用户名/消息id，私密频道 t.me/c/内部id/消息id；基本群没有 t.me 消息链接，不发。
            let link: String
            if let addressName = peer.addressName {
                link = "https://t.me/\(addressName)/\(lastSourceMessageId)"
            } else if case .channel = peer {
                link = "https://t.me/c/\(sourcePeerId.id._internalGetInt64Value())/\(lastSourceMessageId)"
            } else {
                return
            }
            rgSendRepeatTrailingLink(context: context, peerId: targetPeerId, link: link, failed: { [weak self] in
                guard let self, let current = self.task, current.id == taskId,
                      current.trailingLinkSentSnapshotTopId == snapshotTopId else {
                    return
                }
                // mycode 入队全失败清标记，之后失败重试完成时会再补发一次。
                self.update { $0.trailingLinkSentSnapshotTopId = nil }
            })
        })
    }

    // mycode 失败一键全部重试，每轮单独统计，还失败留清单可再重试。
    public func retryFailed() {
        guard let task = self.task, !task.failedItems.isEmpty, task.status != .running, task.status != .collecting else { return }
        self.bannerSuppressedTaskId = nil
        self.retryMode = true
        self.autoPauseNote = nil
        self.subscribeHints()
        self.retryQueue = rgNormalizeChannelRepeatRecords(task.failedItems)
        self.update { state in
            state.failedItems = rgNormalizeChannelRepeatRecords(state.failedItems)
            state.skippedItems = rgNormalizeChannelRepeatRecords(state.skippedItems)
            state.status = .running
            state.retryRounds.append(RGChannelRepeatRetryRound(index: state.retryRounds.count + 1, total: self.retryQueue.count, success: 0, failed: 0))
        }
        if self.collected.isEmpty {
            // mycode 重启后重试先重新收集历史拿消息内容。
            self.update { $0.status = .collecting }
            self.searchState = nil
            self.collectForRetry()
        } else {
            self.processNextRetry()
        }
    }

    private func collectForRetry() {
        guard let context = self.context, let task = self.task, task.status == .collecting else { return }
        let location = SearchMessagesLocation.peer(peerId: task.sourcePeerId, fromId: nil, tags: nil, reactions: nil, threadId: nil, minDate: nil, maxDate: nil)
        let signal = context.engine.messages.searchMessages(location: location, query: "", state: self.searchState, limit: 100)
            |> deliverOnMainQueue
        self.collectDisposable = signal.start(next: { [weak self] result, state in
            guard let self, let current = self.task, current.status == .collecting else { return }
            if result.rgRequestFailed {
                self.retryMode = false
                self.update { state in
                    state.status = .collectFailed
                    state.statusNote = "collectFailed"
                }
                return
            }
            self.searchState = state
            for message in result.messages where message.id.peerId == current.sourcePeerId && message.id.namespace == Namespaces.Message.Cloud && !rgIsChannelRepeatServiceMessage(message) {
                self.collected[message.id.id] = message
            }
            let needed = Set(self.retryQueue.flatMap { $0.sourceIds ?? [$0.sourceId] })
            // mycode 相册重试要整组成员，代表 id 到齐不等于整组到齐，有相册就拉完再重试。
            let hasAlbum = self.retryQueue.contains(where: { $0.groupingKey != nil })
            if (!hasAlbum && needed.isSubset(of: Set(self.collected.keys))) || result.completed {
                self.update { $0.status = .running }
                self.processNextRetry()
            } else {
                self.collectForRetry()
            }
        })
    }

    private func processNextRetry() {
        guard let task = self.task, task.status == .running, self.retryMode else { return }
        guard !self.retryQueue.isEmpty else {
            self.retryMode = false
            self.update { $0.status = .finished }
            // mycode 重试轮完成也走收尾链接，但同一快照已发过会被标记挡住，不重发。
            self.sendTrailingLinkIfNeeded()
            return
        }
        // mycode 同相册失败项整组重试。
        let first = self.retryQueue.removeFirst()
        var records = [first]
        if let key = first.groupingKey {
            let sameGroup = self.retryQueue.filter { $0.groupingKey == key }
            records.append(contentsOf: sameGroup)
            self.retryQueue.removeAll(where: { $0.groupingKey == key })
        }
        let unit: [Message]
        if let key = first.groupingKey {
            unit = self.collected.values.filter { $0.groupingKey == key }.sorted(by: { $0.id.id < $1.id.id })
        } else {
            unit = records.compactMap { self.collected[$0.sourceId] }.sorted(by: { $0.id.id < $1.id.id })
        }
        let expectedIds = Set(records.flatMap { $0.sourceIds ?? [$0.sourceId] })
        if unit.isEmpty || !expectedIds.isSubset(of: Set(unit.map { $0.id.id })) || (first.groupingKey == nil && unit.count != records.count) {
            // mycode 原消息已删或拉不到，记失败保留清单。
            self.finishRetryRecords(records, success: false, reason: "sourceMissing")
            self.scheduleNext()
            return
        }
        self.sendUnit(unit, isRetry: true)
    }

    private func finishRetryUnit(_ unit: [Message], success: Bool, reason: String) {
        let ids = Set(unit.map { $0.id.id })
        let key = unit.first?.groupingKey
        guard let task = self.task else { return }
        let records = task.failedItems.filter { ids.contains($0.sourceId) || (key != nil && $0.groupingKey == key) }
        self.finishRetryRecords(records, success: success, reason: reason)
        self.scheduleNext()
    }

    private func finishRetryRecords(_ records: [RGChannelRepeatItemRecord], success: Bool, reason: String) {
        let ids = Set(records.map { $0.sourceId })
        let keys = Set(records.compactMap { $0.groupingKey })
        self.update { state in
            if success {
                state.failedItems.removeAll(where: { ids.contains($0.sourceId) || ($0.groupingKey.map { keys.contains($0) } ?? false) })
                state.success += 1
            } else {
                for index in state.failedItems.indices where ids.contains(state.failedItems[index].sourceId) || (state.failedItems[index].groupingKey.map { keys.contains($0) } ?? false) {
                    state.failedItems[index].attempts += 1
                    state.failedItems[index].reason = reason
                }
            }
            if !state.retryRounds.isEmpty {
                let last = state.retryRounds.count - 1
                if success {
                    state.retryRounds[last].success += 1
                } else {
                    state.retryRounds[last].failed += 1
                }
            }
        }
    }
}
