import Foundation
import Postbox
import SwiftSignalKit
internal import TelegramApi
import MtProtoKit

private typealias SignalKitTimer = SwiftSignalKit.Timer

extension AccountStateManager.Impl {
    /// Runs a batch of pushed update groups that waits to be processed: a timer on the queue lets groups
    /// pushed meanwhile join it (`addUpdateGroups`); when it fires, the operation is taken off the head and its groups
    /// are processed next.
    //mycode 窗口由 0 拉长到 40ms：稳态收消息原本每包一事务一轮全量广播，突发时多包并成一批；固定窗口不滑动，最大新增延迟就是 40ms，顺序与 absorb 规则不变
    func runBatchUpdates() {
        self.operationTimer?.invalidate()
        let operationTimer = SignalKitTimer(timeout: 0.04, repeat: false, completion: { [weak self] in
            if let strongSelf = self {
                if let groups = strongSelf.operations.popBatchUpdates() {
                    strongSelf.addOperation(.processBatch(groups), position: .first)
                    strongSelf.startFirstOperation()
                }
            }
        }, queue: self.queue)
        self.operationTimer = operationTimer
        operationTimer.start()
    }
}
