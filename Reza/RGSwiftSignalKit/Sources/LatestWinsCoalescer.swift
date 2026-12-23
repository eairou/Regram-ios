import Foundation

//mycode 主线程 latest-wins 合并器：调用方传的必须是全量快照，丢中间帧不丢信息。throttle 不是 debounce——安静期首帧零延迟，突发期后续帧压到窗口末只投最新，延迟有界；持续突发时每窗口至少投一帧。收消息突发时过期帧原本在主队列排队逐个全量重建，是后台切回连卡/滑不动的共用机制，聊天列表、资料页、聊天内、gif 页共用这一份
public final class LatestWinsCoalescer<Value> {
    private let window: TimeInterval
    private let deliver: (Value, Int) -> Void
    private var pending: Value?
    private var pendingDroppedCount = 0
    private var lastDeliveredAt: UInt64?
    private var flushScheduled = false
    //mycode 定时器失效代数：immediate/cancel/flush 时递增，旧定时器醒来校验不过直接作废，保证投递严格保序、旧 pending 永不后投
    private var generation = 0

    //mycode deliver 第二参是被合并掉的中间帧数，供调用方决定是否关动画等
    public init(window: TimeInterval = 0.033, deliver: @escaping (Value, Int) -> Void) {
        self.window = window
        self.deliver = deliver
    }

    //mycode 作废已排的 flush 定时器并放开排程标记：只递增代数不够，旧定时器醒来作废时若不放开标记，窗口内新入槽的 pending 会误以为已有定时器、不再排新的，突发停止后最后一帧永不投递
    private func invalidateScheduledFlush() {
        self.generation += 1
        self.flushScheduled = false
    }

    private static func now() -> UInt64 {
        return DispatchTime.now().uptimeNanoseconds
    }

    //mycode 入槽：首帧、immediate、窗口已过时同步投递并清 pending；其余只覆盖 pending 槽（merge 给定时与旧 pending 合并，如资料页 component 吸收 relayout），排一次窗口末 flush。只在主线程调用
    public func enqueue(_ value: Value, immediate: Bool = false, merge: ((Value, Value) -> Value)? = nil) {
        assert(Thread.isMainThread)
        let now = Self.now()
        if immediate || self.lastDeliveredAt == nil || Double(now - self.lastDeliveredAt!) / 1_000_000_000.0 >= self.window {
            self.invalidateScheduledFlush()
            self.pending = nil
            self.pendingDroppedCount = 0
            self.lastDeliveredAt = now
            self.deliver(value, 0)
            return
        }
        if let pending = self.pending {
            self.pendingDroppedCount += 1
            self.pending = merge?(pending, value) ?? value
        } else {
            self.pending = value
        }
        if !self.flushScheduled {
            self.flushScheduled = true
            let generation = self.generation
            let elapsed = Double(now - self.lastDeliveredAt!) / 1_000_000_000.0
            DispatchQueue.main.asyncAfter(deadline: .now() + (self.window - elapsed)) { [weak self] in
                guard let self else {
                    return
                }
                //mycode 代数对不上说明这颗定时器已被作废，flushScheduled 可能已属于更新的定时器，不能清
                guard generation == self.generation else {
                    return
                }
                self.flushScheduled = false
                guard let pending = self.pending else {
                    return
                }
                let dropped = self.pendingDroppedCount
                self.pending = nil
                self.pendingDroppedCount = 0
                self.lastDeliveredAt = Self.now()
                self.deliver(pending, dropped)
            }
        }
    }

    //mycode pending 立即投递（如 gif 分页换订阅前，避免旧帧在新首帧前 flush 造成尺寸先缩后长）
    public func flush() {
        assert(Thread.isMainThread)
        self.invalidateScheduledFlush()
        guard let pending = self.pending else {
            return
        }
        let dropped = self.pendingDroppedCount
        self.pending = nil
        self.pendingDroppedCount = 0
        self.lastDeliveredAt = Self.now()
        self.deliver(pending, dropped)
    }

    //mycode 丢弃 pending 不投递（如聊天内管线重建/停止时，旧 source 的帧不能投进新管线）
    public func cancelPending() {
        //mycode 订阅取消可能不在主线程：转回主线程再清，避免与 flush 竞态
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.cancelPending()
            }
            return
        }
        self.invalidateScheduledFlush()
        self.pending = nil
        self.pendingDroppedCount = 0
    }

    //mycode 外部已绕过合并器投递（如资料页 force/animated 直达）：清 pending 并刷新窗口起点，pending 的需求已被这次投递吸收
    public func noteExternalDelivery() {
        assert(Thread.isMainThread)
        self.invalidateScheduledFlush()
        self.pending = nil
        self.pendingDroppedCount = 0
        self.lastDeliveredAt = Self.now()
    }
}

//mycode 信号版合并：上游必须已在主队列发射。订阅取消时丢弃 pending，旧管线的帧不投进新管线；上游完成时先 flush 再完成，不丢最后一帧
public func coalesceLatestWins<T>(window: TimeInterval = 0.033, immediate: @escaping (T) -> Bool) -> (Signal<T, NoError>) -> Signal<T, NoError> {
    return { signal in
        return Signal { subscriber in
            let coalescer = LatestWinsCoalescer<T>(window: window) { value, _ in
                subscriber.putNext(value)
            }
            let disposable = signal.start(next: { value in
                coalescer.enqueue(value, immediate: immediate(value))
            }, completed: {
                coalescer.flush()
                subscriber.putCompletion()
            })
            return ActionDisposable {
                disposable.dispose()
                coalescer.cancelPending()
            }
        }
    }
}
