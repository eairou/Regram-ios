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

// mycode 某源到某目标上次完成游标，增量补新靠它。
public func rgChannelRepeatLastCursor(accountPeerId: PeerId, sourcePeerId: PeerId, targetPeerId: PeerId) -> Int32? {
    let tasks = rgLoadChannelRepeatTasks().filter {
        $0.accountPeerId == accountPeerId && $0.sourcePeerId == sourcePeerId && $0.targetPeerId == targetPeerId && $0.status == .finished
    }
    return tasks.max(by: { $0.updatedAt < $1.updatedAt })?.cursorId
}

public final class RGChannelRepeatManager {
    public static let shared = RGChannelRepeatManager()

    public private(set) var task: RGChannelRepeatTaskState?
    private var context: AccountContext?
    // mycode 横幅打开详情需要当前账号 context。
    public var rgContext: AccountContext? { self.context }
    private var collected: [Int32: Message] = [:]
    private var units: [[Message]] = []
    private var unitIndex = 0
    private var searchState: SearchMessagesState?
    private var collectDisposable: Disposable?
    private var pollDisposable: Disposable?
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

    // mycode 绑定当前账号并恢复未完成任务，横幅靠观察者刷新。
    public func configure(context: AccountContext) {
        self.context = context
        if self.task == nil {
            let pending = rgLoadChannelRepeatTasks()
                .filter { $0.accountPeerId == context.account.peerId && $0.status != .finished && $0.status != .cancelled }
                .max(by: { $0.updatedAt < $1.updatedAt })
            if var pending {
                // mycode 杀进程恢复后先停在暂停，等用户点继续，不擅自发。
                pending.status = .paused
                self.task = pending
                self.persist()
            }
        }
        self.notify()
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
        mutate(&task)
        self.task = task
        self.persist()
        self.notify()
    }

    // mycode 开始新任务，baseId 大于 0 表示增量只补它之后的新消息。
    public func start(context: AccountContext, sourcePeer: EnginePeer, sourceTitle: String, targetPeer: EnginePeer, targetTitle: String, delayMin: Double, delayMax: Double, baseId: Int32) {
        self.context = context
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
            createdAt: now,
            updatedAt: now
        )
        self.persist()
        self.notify()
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
        self.collectDisposable?.dispose()
        self.collectDisposable = nil
        self.pollDisposable?.dispose()
        self.pollDisposable = nil
        self.delayWorkItem?.cancel()
        self.delayWorkItem = nil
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
                self.update { $0.status = .collectFailed }
                return
            }
            self.searchState = state
            if current.snapshotTopId == 0 {
                current.snapshotTopId = result.messages.map { $0.id.id }.max() ?? 0
                current.total = max(0, Int(result.totalCount))
                self.task = current
            }
            let beforeCount = self.collected.count
            for message in result.messages where message.id.peerId == current.sourcePeerId && message.id.namespace == Namespaces.Message.Cloud {
                if message.id.id <= current.snapshotTopId && message.id.id > current.baseId {
                    self.collected[message.id.id] = message
                }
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
        // mycode 总数以实际拉到为准，服务器估算数只作收集期参考。
        let remaining = sorted.filter { $0.id.id > task.cursorId }
        self.units = self.groupUnits(remaining)
        self.unitIndex = 0
        let alreadyProcessed = sorted.count - remaining.count
        self.update {
            $0.total = sorted.count
            $0.processed = max($0.processed, alreadyProcessed)
            $0.status = .running
        }
        self.processNextUnit()
    }

    // mycode 相册整组：相邻同 groupingKey 合成一个单元。
    private func groupUnits(_ messages: [Message]) -> [[Message]] {
        var units: [[Message]] = []
        for message in messages {
            if let key = message.groupingKey, let last = units.last, last.first?.groupingKey == key {
                units[units.count - 1].append(message)
            } else {
                units.append([message])
            }
        }
        return units
    }

    private func preview(of message: Message) -> String {
        if !message.text.isEmpty {
            return String(message.text.prefix(80))
        }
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
            self.update { $0.status = .finished }
            return
        }
        let unit = self.units[self.unitIndex]
        self.unitIndex += 1
        self.sendUnit(unit, isRetry: false)
    }

    private func sendUnit(_ unit: [Message], isRetry: Bool) {
        guard let context = self.context, let task = self.task else { return }
        // mycode 不支持类型或会下载的整组跳过并记明细。
        let unsupported = unit.contains { rgRepeatCopyItems([$0]) == nil }
        let downloadRisk = unit.contains { self.wouldDownload($0) }
        if unsupported || downloadRisk {
            let reason = downloadRisk ? "wouldDownload" : "unsupported"
            if isRetry {
                self.finishRetryUnit(unit, success: false, reason: reason)
            } else {
                self.update { state in
                    for message in unit {
                        state.skippedItems.append(RGChannelRepeatItemRecord(sourceId: message.id.id, reason: reason, preview: self.preview(of: message), timestamp: message.timestamp, groupingKey: message.groupingKey, attempts: 0))
                    }
                    state.processed += unit.count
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
                    for message in unit {
                        state.skippedItems.append(RGChannelRepeatItemRecord(sourceId: message.id.id, reason: "unsupported", preview: self.preview(of: message), timestamp: message.timestamp, groupingKey: message.groupingKey, attempts: 0))
                    }
                    state.processed += unit.count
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
        let deadline = Date().addingTimeInterval(180.0)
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
                self.finishUnit(unit, success: false, reason: "sendFailed", isRetry: isRetry)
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
            if Date() > deadline {
                self.pollDisposable?.dispose()
                self.pollDisposable = nil
                self.finishUnit(unit, success: false, reason: "timeout", isRetry: isRetry)
            }
        })
    }

    private func finishUnit(_ unit: [Message], success: Bool, reason: String, isRetry: Bool) {
        if isRetry {
            self.finishRetryUnit(unit, success: success, reason: reason)
            return
        }
        self.update { state in
            state.processed += unit.count
            if success {
                state.success += unit.count
            } else {
                for message in unit {
                    state.failedItems.append(RGChannelRepeatItemRecord(sourceId: message.id.id, reason: reason, preview: self.preview(of: message), timestamp: message.timestamp, groupingKey: message.groupingKey, attempts: 1))
                }
            }
            state.cursorId = max(state.cursorId, unit.map { $0.id.id }.max() ?? state.cursorId)
        }
        self.scheduleNext()
    }

    // mycode 随机等待自定义范围，逐条串行不并发。
    private func scheduleNext() {
        guard let task = self.task, task.status == .running else { return }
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

    // mycode 失败一键全部重试，每轮单独统计，还失败留清单可再重试。
    public func retryFailed() {
        guard let task = self.task, !task.failedItems.isEmpty, task.status != .running, task.status != .collecting else { return }
        self.retryMode = true
        self.retryQueue = task.failedItems
        self.update { state in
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
                self.update { $0.status = .collectFailed }
                return
            }
            self.searchState = state
            for message in result.messages where message.id.peerId == current.sourcePeerId {
                self.collected[message.id.id] = message
            }
            let needed = Set(self.retryQueue.map { $0.sourceId })
            if needed.isSubset(of: Set(self.collected.keys)) || result.completed {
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
        let unit = records.compactMap { self.collected[$0.sourceId] }.sorted(by: { $0.id.id < $1.id.id })
        if unit.count != records.count {
            // mycode 原消息已删或拉不到，记失败保留清单。
            self.finishRetryRecords(records, success: false, reason: "sourceMissing")
            self.scheduleNext()
            return
        }
        self.sendUnit(unit, isRetry: true)
    }

    private func finishRetryUnit(_ unit: [Message], success: Bool, reason: String) {
        let ids = Set(unit.map { $0.id.id })
        guard let task = self.task else { return }
        let records = task.failedItems.filter { ids.contains($0.sourceId) }
        self.finishRetryRecords(records, success: success, reason: reason)
        self.scheduleNext()
    }

    private func finishRetryRecords(_ records: [RGChannelRepeatItemRecord], success: Bool, reason: String) {
        let ids = Set(records.map { $0.sourceId })
        self.update { state in
            if success {
                state.failedItems.removeAll(where: { ids.contains($0.sourceId) })
                state.success += records.count
            } else {
                for index in state.failedItems.indices where ids.contains(state.failedItems[index].sourceId) {
                    state.failedItems[index].attempts += 1
                    state.failedItems[index].reason = reason
                }
            }
            if !state.retryRounds.isEmpty {
                let last = state.retryRounds.count - 1
                if success {
                    state.retryRounds[last].success += records.count
                } else {
                    state.retryRounds[last].failed += records.count
                }
            }
        }
    }
}
