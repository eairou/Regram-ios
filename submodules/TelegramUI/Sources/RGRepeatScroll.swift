// MARK: Regram — scroll to end after repeat, kept with the chat controller.
import Foundation
import TelegramCore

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
