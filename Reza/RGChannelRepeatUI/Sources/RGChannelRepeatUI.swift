// MARK: Regram — 一键无引用复读的设置页、进度详情页和横幅。
import Foundation
import UIKit
import AsyncDisplayKit
import Display
import SwiftSignalKit
import Postbox
import TelegramCore
import TelegramPresentationData
import AccountContext
import LocalizedPeerData
import RGSimpleSettings
import RGStrings

// mycode 语言码简写。
private func rgLang(_ context: AccountContext) -> String {
    return context.sharedContext.currentPresentationData.with { $0 }.strings.rgLanguageCode
}

private func rgStatusText(_ status: RGChannelRepeatStatus, lang: String) -> String {
    switch status {
    case .collecting: return "ChannelRepeat.Status.Collecting".i18n(lang)
    case .running: return "ChannelRepeat.Status.Running".i18n(lang)
    case .paused: return "ChannelRepeat.Status.Paused".i18n(lang)
    case .finished: return "ChannelRepeat.Status.Finished".i18n(lang)
    case .cancelled: return "ChannelRepeat.Status.Cancelled".i18n(lang)
    case .collectFailed: return "ChannelRepeat.Status.CollectFailed".i18n(lang)
    }
}

// mycode 状态原因提示：限流自动暂停、慢速模式、断网、长等待等，横幅和详情状态行共用。
private func rgStatusNoteText(_ task: RGChannelRepeatTaskState, lang: String) -> String? {
    guard let note = task.statusNote else { return nil }
    if note.hasPrefix("slowmodeWait") {
        let seconds = note.split(separator: ":").last.map(String.init) ?? ""
        return seconds.isEmpty ? "ChannelRepeat.Note.SlowmodeWait".i18n(lang, args: "?") : "ChannelRepeat.Note.SlowmodeWait".i18n(lang, args: seconds)
    }
    switch note {
    case "peerFlood": return "ChannelRepeat.Note.PeerFlood".i18n(lang)
    case "sendingTooFast": return "ChannelRepeat.Note.SendingTooFast".i18n(lang)
    case "networkWaiting": return "ChannelRepeat.Note.NetworkWaiting".i18n(lang)
    case "networkConnecting": return "ChannelRepeat.Note.NetworkConnecting".i18n(lang)
    case "longWait": return "ChannelRepeat.Note.LongWait".i18n(lang)
    case "collectFailed": return "ChannelRepeat.Note.CollectFailed".i18n(lang)
    default: return nil
    }
}

private func rgReasonText(_ reason: String, lang: String) -> String {
    if reason.hasPrefix("slowmodeWait") {
        let seconds = reason.split(separator: ":").last.map(String.init) ?? ""
        return seconds.isEmpty ? "ChannelRepeat.Reason.SlowmodeWait".i18n(lang, args: "?") : "ChannelRepeat.Reason.SlowmodeWait".i18n(lang, args: seconds)
    }
    if reason.hasPrefix("server:") {
        return "ChannelRepeat.Reason.ServerCode".i18n(lang, args: String(reason.dropFirst("server:".count)))
    }
    switch reason {
    case "unsupported": return "ChannelRepeat.Reason.Unsupported".i18n(lang)
    case "wouldDownload": return "ChannelRepeat.Reason.WouldDownload".i18n(lang)
    case "enqueueFailed": return "ChannelRepeat.Reason.EnqueueFailed".i18n(lang)
    case "timeout": return "ChannelRepeat.Reason.Timeout".i18n(lang)
    case "sourceMissing": return "ChannelRepeat.Reason.SourceMissing".i18n(lang)
    case "peerFlood": return "ChannelRepeat.Reason.PeerFlood".i18n(lang)
    case "sendingTooFast": return "ChannelRepeat.Reason.SendingTooFast".i18n(lang)
    case "protectedRejected": return "ChannelRepeat.Reason.ProtectedRejected".i18n(lang)
    case "referenceExpired": return "ChannelRepeat.Reason.ReferenceExpired".i18n(lang)
    case "noPermission": return "ChannelRepeat.Reason.NoPermission".i18n(lang)
    default: return "ChannelRepeat.Reason.SendFailed".i18n(lang)
    }
}

private func rgProgressText(_ task: RGChannelRepeatTaskState, lang: String) -> String {
    return "ChannelRepeat.Progress".i18n(lang, args: String(task.processed), String(task.total), String(task.success), String(task.failedCount), String(task.skippedCount))
}

// MARK: - 设置页

// mycode 资料页入口工厂，源频道传进来选目标后开始。
public func rgChannelRepeatSetupController(context: AccountContext, sourcePeer: EnginePeer) -> ViewController {
    RGChannelRepeatManager.shared.configure(context: context)
    return RGChannelRepeatSetupController(context: context, sourcePeer: sourcePeer)
}

private final class RGChannelRepeatSetupController: ViewController, UITableViewDataSource, UITableViewDelegate {
    private let context: AccountContext
    private let sourcePeer: EnginePeer
    private var presentationData: PresentationData
    private let table = UITableView(frame: .zero, style: .insetGrouped)
    private var targetPeer: EnginePeer?
    private var delayMin = 0.0
    private var delayMax = 0.0
    private var incremental = true
    private var lastCursor: Int32?

    init(context: AccountContext, sourcePeer: EnginePeer) {
        self.context = context
        self.sourcePeer = sourcePeer
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }
        super.init(navigationBarPresentationData: NavigationBarPresentationData(presentationTheme: self.presentationData.theme, presentationStrings: self.presentationData.strings, glassStyle: .default))
        self._hasGlassStyle = true
        self.title = "ChannelRepeat.Title".i18n(rgLang(context))
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var sourceTitle: String {
        return self.sourcePeer.displayTitle(strings: self.presentationData.strings, displayOrder: self.presentationData.nameDisplayOrder)
    }

    private var protectedBlocked: Bool {
        if case let .channel(channel) = self.sourcePeer, channel.flags.contains(.copyProtectionEnabled) {
            return !RGSimpleSettings.shared.allowSavingProtectedContent
        }
        return false
    }

    override func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNode.backgroundColor = self.presentationData.theme.list.blocksBackgroundColor
        self.table.dataSource = self
        self.table.delegate = self
        self.table.backgroundColor = .clear
        self.displayNode.view.addSubview(self.table)
        self.displayNodeDidLoad()
        self.preselectLastTarget()
    }

    // mycode 预选上次目标频道，增量开关直接带上次游标，退出重进也能接上次续复读。
    private func preselectLastTarget() {
        guard self.targetPeer == nil,
              let lastTask = rgChannelRepeatLastTask(accountPeerId: self.context.account.peerId, sourcePeerId: self.sourcePeer.id) else {
            return
        }
        let context = self.context
        let targetPeerId = lastTask.targetPeerId
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: targetPeerId))
            |> deliverOnMainQueue).start(next: { [weak self] peer in
            guard let self, self.targetPeer == nil, let peer else { return }
            self.targetPeer = peer
            self.lastCursor = rgChannelRepeatLastCursor(accountPeerId: self.context.account.peerId, sourcePeerId: self.sourcePeer.id, targetPeerId: peer.id)
            self.incremental = self.lastCursor != nil
            self.table.reloadData()
        })
    }

    // mycode 本源频道有任务（含已完成）时设置页留详情入口。
    private var hasDetailForSource: Bool {
        if let task = RGChannelRepeatManager.shared.task, task.sourcePeerId == self.sourcePeer.id {
            return true
        }
        return rgChannelRepeatLastTask(accountPeerId: self.context.account.peerId, sourcePeerId: self.sourcePeer.id) != nil
    }

    // mycode 返回设置页时刷新，任务开始后进度入口行要出现。
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.table.reloadData()
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.table.frame = CGRect(origin: .zero, size: layout.size)
        self.table.contentInset = UIEdgeInsets(top: self.navigationLayout(layout: layout).navigationFrame.maxY, left: 0.0, bottom: layout.insets(options: [.input]).bottom, right: 0.0)
    }

    func numberOfSections(in tableView: UITableView) -> Int { return self.hasDetailForSource ? 4 : 3 }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch section {
        case 0: return 2
        case 1: return self.lastCursor != nil && self.targetPeer != nil ? 3 : 2
        default: return 1
        }
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        let lang = rgLang(self.context)
        switch section {
        case 0: return nil
        case 1: return "ChannelRepeat.Delay".i18n(lang)
        default: return nil
        }
    }

    func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        let lang = rgLang(self.context)
        if section == 2 {
            return self.protectedBlocked ? "ChannelRepeat.ProtectedBlocked".i18n(lang) : "ChannelRepeat.Note".i18n(lang)
        }
        return nil
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let lang = rgLang(self.context)
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        cell.backgroundColor = self.presentationData.theme.list.itemBlocksBackgroundColor
        cell.textLabel?.textColor = self.presentationData.theme.list.itemPrimaryTextColor
        cell.detailTextLabel?.textColor = self.presentationData.theme.list.itemSecondaryTextColor
        switch (indexPath.section, indexPath.row) {
        case (0, 0):
            cell.textLabel?.text = "ChannelRepeat.Source".i18n(lang, args: self.sourceTitle)
            cell.selectionStyle = .none
        case (0, 1):
            cell.textLabel?.text = "ChannelRepeat.Target".i18n(lang)
            cell.detailTextLabel?.text = self.targetPeer?.displayTitle(strings: self.presentationData.strings, displayOrder: self.presentationData.nameDisplayOrder) ?? "ChannelRepeat.SelectTarget".i18n(lang)
            cell.accessoryType = .disclosureIndicator
        case (1, 0), (1, 1):
            let isMin = indexPath.row == 0
            cell.textLabel?.text = (isMin ? "ChannelRepeat.DelayMin" : "ChannelRepeat.DelayMax").i18n(lang)
            cell.detailTextLabel?.text = String(format: "%.0f", isMin ? self.delayMin : self.delayMax)
            let stepper = UIStepper()
            stepper.minimumValue = 0.0
            stepper.maximumValue = 60.0
            stepper.stepValue = 1.0
            stepper.value = isMin ? self.delayMin : self.delayMax
            stepper.tag = isMin ? 0 : 1
            stepper.addTarget(self, action: #selector(self.stepperChanged(_:)), for: .valueChanged)
            cell.accessoryView = stepper
            cell.selectionStyle = .none
        case (1, 2):
            cell.textLabel?.text = self.incremental
                ? "ChannelRepeat.Incremental".i18n(lang, args: String(self.lastCursor ?? 0))
                : "ChannelRepeat.RestartAll".i18n(lang)
            let toggle = UISwitch()
            toggle.isOn = self.incremental
            toggle.addTarget(self, action: #selector(self.incrementalChanged(_:)), for: .valueChanged)
            cell.accessoryView = toggle
            cell.selectionStyle = .none
        case (3, 0):
            // mycode 已有任务时设置页留进度入口，退出开始页也能从资料页回来进详情。
            cell.textLabel?.text = "ChannelRepeat.OpenDetail".i18n(lang)
            cell.textLabel?.textAlignment = .center
            cell.textLabel?.textColor = self.presentationData.theme.list.itemAccentColor
            cell.accessoryType = .disclosureIndicator
        default:
            cell.textLabel?.text = "ChannelRepeat.Start".i18n(lang)
            cell.textLabel?.textAlignment = .center
            cell.textLabel?.textColor = self.presentationData.theme.list.itemAccentColor
            let enabled = self.targetPeer != nil && !self.protectedBlocked
            cell.textLabel?.alpha = enabled ? 1.0 : 0.4
        }
        return cell
    }

    @objc private func stepperChanged(_ sender: UIStepper) {
        if sender.tag == 0 {
            self.delayMin = sender.value
            if self.delayMax < self.delayMin { self.delayMax = self.delayMin }
        } else {
            self.delayMax = sender.value
            if self.delayMin > self.delayMax { self.delayMin = self.delayMax }
        }
        self.table.reloadData()
    }

    @objc private func incrementalChanged(_ sender: UISwitch) {
        self.incremental = sender.isOn
        self.table.reloadData()
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let lang = rgLang(self.context)
        if indexPath.section == 0 && indexPath.row == 1 {
            // mycode 只选可发帖频道，目标是自己频道。
            let filter: ChatListNodePeersFilter = [.onlyChannels, .onlyWriteable, .excludeDisabled, .doNotSearchMessages, .displayChatListRows]
            let selector = self.context.sharedContext.makePeerSelectionController(PeerSelectionControllerParams(
                context: self.context,
                filter: filter,
                title: "ChannelRepeat.SelectTarget".i18n(lang)
            ))
            selector.peerSelected = { [weak self, weak selector] peer, _ in
                selector?.dismiss()
                guard let self else { return }
                self.targetPeer = peer
                self.lastCursor = rgChannelRepeatLastCursor(accountPeerId: self.context.account.peerId, sourcePeerId: self.sourcePeer.id, targetPeerId: peer.id)
                self.incremental = self.lastCursor != nil
                self.table.reloadData()
            }
            (self.navigationController as? NavigationController)?.pushViewController(selector)
        } else if indexPath.section == 3 {
            RGChannelRepeatManager.shared.activateLastTaskForSource(context: self.context, sourcePeerId: self.sourcePeer.id)
            let detail = RGChannelRepeatDetailController(context: self.context)
            (self.navigationController as? NavigationController)?.pushViewController(detail)
        } else if indexPath.section == 2 {
            guard let targetPeer = self.targetPeer, !self.protectedBlocked else { return }
            let targetTitle = targetPeer.displayTitle(strings: self.presentationData.strings, displayOrder: self.presentationData.nameDisplayOrder)
            RGChannelRepeatManager.shared.start(
                context: self.context,
                sourcePeer: self.sourcePeer,
                sourceTitle: self.sourceTitle,
                targetPeer: targetPeer,
                targetTitle: targetTitle,
                delayMin: self.delayMin,
                delayMax: self.delayMax,
                baseId: self.incremental ? (self.lastCursor ?? 0) : 0
            )
            // mycode 开始后进详情页看进度，横幅同时常驻。
            let detail = RGChannelRepeatDetailController(context: self.context)
            (self.navigationController as? NavigationController)?.pushViewController(detail)
        }
    }
}

// MARK: - 详情页

public func rgChannelRepeatDetailController(context: AccountContext) -> ViewController {
    RGChannelRepeatManager.shared.configure(context: context)
    return RGChannelRepeatDetailController(context: context)
}

// mycode 设置里“频道内容免流复刻”列表工厂，列全部已复读频道。
public func rgChannelRepeatListController(context: AccountContext) -> ViewController {
    RGChannelRepeatManager.shared.configure(context: context)
    return RGChannelRepeatListController(context: context)
}

private final class RGChannelRepeatDetailController: ViewController, UITableViewDataSource, UITableViewDelegate {
    private let context: AccountContext
    private var presentationData: PresentationData
    private let table = UITableView(frame: .zero, style: .insetGrouped)
    private var observerId: UUID?
    // mycode 源频道链接前缀：公开频道 t.me/用户名，私密频道 t.me/c/内部id，拉到源 peer 后填。
    private var sourceLinkBase: String?
    private var sourceLinkPeerId: PeerId?
    // mycode 从已复读列表点进来时指定任务，当前有别的任务在跑时只读显示这条记录。
    private var storedTaskId: String?

    init(context: AccountContext, storedTaskId: String? = nil) {
        self.context = context
        self.storedTaskId = storedTaskId
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }
        super.init(navigationBarPresentationData: NavigationBarPresentationData(presentationTheme: self.presentationData.theme, presentationStrings: self.presentationData.strings, glassStyle: .default))
        self._hasGlassStyle = true
        self.title = "ChannelRepeat.Title".i18n(rgLang(context))
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observerId = self.observerId {
            RGChannelRepeatManager.shared.removeObserver(observerId)
        }
    }

    override func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNode.backgroundColor = self.presentationData.theme.list.blocksBackgroundColor
        self.table.dataSource = self
        self.table.delegate = self
        self.table.backgroundColor = .clear
        self.displayNode.view.addSubview(self.table)
        self.displayNodeDidLoad()
        self.observerId = RGChannelRepeatManager.shared.addObserver { [weak self] _ in
            self?.refreshSourceLinkBase()
            self?.table.reloadData()
        }
        self.refreshSourceLinkBase()
    }

    // mycode 拉源 peer 拼 t.me 链接前缀，和资料页话题链接同一拼法；基本群没有 t.me 消息链接，前缀留空只保留点行直达。
    private func refreshSourceLinkBase() {
        guard let task = self.task, self.sourceLinkPeerId != task.sourcePeerId else { return }
        self.sourceLinkPeerId = task.sourcePeerId
        self.sourceLinkBase = nil
        let context = self.context
        let sourcePeerId = task.sourcePeerId
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: sourcePeerId))
            |> deliverOnMainQueue).start(next: { [weak self] peer in
            guard let self, self.sourceLinkPeerId == sourcePeerId, let peer else { return }
            if let addressName = peer.addressName {
                self.sourceLinkBase = "https://t.me/\(addressName)"
            } else if case .channel = peer {
                self.sourceLinkBase = "https://t.me/c/\(sourcePeerId.id._internalGetInt64Value())"
            }
            self.table.reloadData()
        })
    }

    // mycode 明细原消息 t.me 链接，公开 t.me/用户名/消息id，私密 t.me/c/内部id/消息id。
    private func originalLink(sourceId: Int32) -> String? {
        guard let sourceLinkBase = self.sourceLinkBase else { return nil }
        return "\(sourceLinkBase)/\(sourceId)"
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.table.frame = CGRect(origin: .zero, size: layout.size)
        self.table.contentInset = UIEdgeInsets(top: self.navigationLayout(layout: layout).navigationFrame.maxY, left: 0.0, bottom: layout.insets(options: [.input]).bottom, right: 0.0)
    }

    private var task: RGChannelRepeatTaskState? {
        if let storedTaskId = self.storedTaskId,
           RGChannelRepeatManager.shared.task?.id != storedTaskId,
           let stored = rgChannelRepeatTask(accountPeerId: self.context.account.peerId, taskId: storedTaskId) {
            return stored
        }
        return RGChannelRepeatManager.shared.task
    }

    // mycode 这条记录是不是当前活动任务；不是时操作先尝试载入，载入不了（别的任务在跑）操作置灰。
    private var isActiveTask: Bool {
        guard let task = self.task else { return false }
        return RGChannelRepeatManager.shared.task?.id == task.id
    }

    // mycode 分区：0 概要 1 操作 2 重试记录 3 失败 4 跳过。
    func numberOfSections(in tableView: UITableView) -> Int { return 5 }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        guard let task = self.task else { return section == 0 ? 1 : 0 }
        switch section {
        case 0: return 3
        case 1: return 4
        case 2: return task.retryRounds.count
        case 3: return task.failedItems.count
        default: return task.skippedItems.count
        }
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        let lang = rgLang(self.context)
        switch section {
        case 2: return self.task?.retryRounds.isEmpty == false ? "ChannelRepeat.RetryRounds".i18n(lang) : nil
        case 3: return self.task?.failedItems.isEmpty == false ? "ChannelRepeat.FailedList".i18n(lang) : nil
        case 4: return self.task?.skippedItems.isEmpty == false ? "ChannelRepeat.SkippedList".i18n(lang) : nil
        default: return nil
        }
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let lang = rgLang(self.context)
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.backgroundColor = self.presentationData.theme.list.itemBlocksBackgroundColor
        cell.textLabel?.textColor = self.presentationData.theme.list.itemPrimaryTextColor
        cell.detailTextLabel?.textColor = self.presentationData.theme.list.itemSecondaryTextColor
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0
        guard let task = self.task else {
            cell.textLabel?.text = rgStatusText(.paused, lang: lang)
            return cell
        }
        switch indexPath.section {
        case 0:
            cell.selectionStyle = .none
            if indexPath.row == 0 {
                cell.textLabel?.text = "ChannelRepeat.Summary".i18n(lang, args: task.sourceTitle, task.targetTitle)
            } else if indexPath.row == 1 {
                cell.textLabel?.text = rgStatusText(task.status, lang: lang)
                // mycode 详情状态行附原因提示，限流/断网/长等待一眼能看到。
                if let noteText = rgStatusNoteText(task, lang: lang) {
                    cell.detailTextLabel?.text = noteText + "\n" + rgProgressText(task, lang: lang)
                } else {
                    cell.detailTextLabel?.text = rgProgressText(task, lang: lang)
                }
            } else {
                let progress = task.total > 0 ? Float(task.processed) / Float(task.total) : 0.0
                let bar = UIProgressView(progressViewStyle: .default)
                bar.progress = progress
                bar.frame = CGRect(x: 16.0, y: 18.0, width: max(0.0, tableView.bounds.width - 64.0), height: 4.0)
                cell.contentView.addSubview(bar)
                cell.textLabel?.text = " "
            }
        case 1:
            let titles: [String]
            if task.status == .running || task.status == .collecting {
                titles = ["ChannelRepeat.Pause".i18n(lang), "ChannelRepeat.Cancel".i18n(lang), "ChannelRepeat.RetryFailed".i18n(lang, args: String(task.failedCount)), "ChannelRepeat.IncrementalResume".i18n(lang)]
            } else {
                titles = ["ChannelRepeat.Resume".i18n(lang), "ChannelRepeat.Cancel".i18n(lang), "ChannelRepeat.RetryFailed".i18n(lang, args: String(task.failedCount)), "ChannelRepeat.IncrementalResume".i18n(lang)]
            }
            cell.textLabel?.text = titles[indexPath.row]
            cell.textLabel?.textAlignment = .center
            cell.textLabel?.textColor = self.presentationData.theme.list.itemAccentColor
            if indexPath.row == 2 && task.failedItems.isEmpty {
                cell.textLabel?.alpha = 0.4
            }
            // mycode 已完成详情留失败重试和增量续接，继续/取消置灰。
            if task.status == .finished && indexPath.row < 2 {
                cell.textLabel?.alpha = 0.4
            }
            // mycode 增量续接只在完成/取消后可用，运行中置灰。
            if indexPath.row == 3 && task.status != .finished && task.status != .cancelled {
                cell.textLabel?.alpha = 0.4
            }
            // mycode 非当前任务且别的任务在跑时操作置灰，只读看明细。
            if !self.isActiveTask, let active = RGChannelRepeatManager.shared.task, active.status == .running || active.status == .collecting {
                cell.textLabel?.alpha = 0.4
            }
        case 2:
            let round = task.retryRounds[indexPath.row]
            cell.selectionStyle = .none
            cell.textLabel?.text = "ChannelRepeat.Round".i18n(lang, args: String(round.index), String(round.total), String(round.success), String(round.failed))
        case 3, 4:
            let item = indexPath.section == 3 ? task.failedItems[indexPath.row] : task.skippedItems[indexPath.row]
            cell.textLabel?.text = "#\(item.sourceId) \(item.preview)"
            // mycode 明细附原消息 t.me 链接文字，链接段用强调色，点行直达原消息，长按复制链接。
            let reasonText = rgReasonText(item.reason, lang: lang)
            if let link = self.originalLink(sourceId: item.sourceId) {
                let detailText = NSMutableAttributedString(string: reasonText + "\n", attributes: [.foregroundColor: self.presentationData.theme.list.itemSecondaryTextColor])
                detailText.append(NSAttributedString(string: link, attributes: [.foregroundColor: self.presentationData.theme.list.itemAccentColor]))
                cell.detailTextLabel?.attributedText = detailText
            } else {
                cell.detailTextLabel?.text = reasonText
            }
            // mycode 明细附可点击链接文字，点链接直达原消息，整行点也一样。
            let linkButton = UIButton(type: .system)
            linkButton.setTitle("ChannelRepeat.OpenOriginal".i18n(lang), for: .normal)
            linkButton.titleLabel?.font = Font.regular(14.0)
            linkButton.tag = indexPath.section * 100000 + indexPath.row
            linkButton.addTarget(self, action: #selector(self.openOriginalLinkTapped(_:)), for: .touchUpInside)
            linkButton.sizeToFit()
            cell.accessoryView = linkButton
        default:
            break
        }
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let task = self.task else { return }
        if indexPath.section == 1 {
            if indexPath.row == 3 {
                // mycode 增量续接：接上次游标只补原频道新消息，目标和随机等待沿用上次。
                guard task.status == .finished || task.status == .cancelled else { return }
                self.startIncremental(task: task)
                return
            }
            // mycode 非当前任务先载入再操作，别的任务在跑载入不了就不动。
            if !self.isActiveTask && !RGChannelRepeatManager.shared.activateTask(context: self.context, taskId: task.id) {
                return
            }
            switch indexPath.row {
            case 0:
                if task.status == .running || task.status == .collecting {
                    RGChannelRepeatManager.shared.pause()
                } else {
                    RGChannelRepeatManager.shared.resume()
                }
            case 1:
                RGChannelRepeatManager.shared.cancel()
            default:
                RGChannelRepeatManager.shared.retryFailed()
            }
            return
        }
        if indexPath.section == 3 || indexPath.section == 4 {
            let item = indexPath.section == 3 ? task.failedItems[indexPath.row] : task.skippedItems[indexPath.row]
            self.openOriginal(sourcePeerId: task.sourcePeerId, sourceId: item.sourceId)
        }
    }

    // mycode 明细长按复制原消息 t.me 链接。
    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath, point: CGPoint) -> UIContextMenuConfiguration? {
        guard indexPath.section == 3 || indexPath.section == 4, let task = self.task else { return nil }
        let items = indexPath.section == 3 ? task.failedItems : task.skippedItems
        guard indexPath.row >= 0 && indexPath.row < items.count,
              let link = self.originalLink(sourceId: items[indexPath.row].sourceId) else { return nil }
        let lang = rgLang(self.context)
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil, actionProvider: { _ in
            return UIMenu(children: [UIAction(title: "ChannelRepeat.CopyLink".i18n(lang), image: UIImage(systemName: "link"), handler: { _ in
                UIPasteboard.general.string = link
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            })])
        })
    }

    // mycode 增量续接开始：拉源/目标 peer 后用上次游标启动新一轮，详情页原地刷新看新进度。
    private func startIncremental(task: RGChannelRepeatTaskState) {
        if let active = RGChannelRepeatManager.shared.task, active.id != task.id, active.status == .running || active.status == .collecting {
            return
        }
        let context = self.context
        let sourcePeerId = task.sourcePeerId
        let targetPeerId = task.targetPeerId
        let _ = (combineLatest(
            context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: sourcePeerId)),
            context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: targetPeerId))
        ) |> deliverOnMainQueue).start(next: { [weak self] sourcePeer, targetPeer in
            guard let self, let sourcePeer, let targetPeer else { return }
            // mycode 新一轮开始后详情跟随新任务，不再显示列表点进来的旧记录。
            self.storedTaskId = nil
            RGChannelRepeatManager.shared.start(
                context: context,
                sourcePeer: sourcePeer,
                sourceTitle: task.sourceTitle,
                targetPeer: targetPeer,
                targetTitle: task.targetTitle,
                delayMin: task.delayMin,
                delayMax: task.delayMax,
                baseId: task.cursorId
            )
            self.table.reloadData()
        })
    }

    // mycode 明细链接文字点击直达原消息。
    @objc private func openOriginalLinkTapped(_ sender: UIButton) {
        guard let task = self.task else { return }
        let section = sender.tag / 100000
        let row = sender.tag % 100000
        let items = section == 3 ? task.failedItems : task.skippedItems
        guard row >= 0 && row < items.count else { return }
        self.openOriginal(sourcePeerId: task.sourcePeerId, sourceId: items[row].sourceId)
    }

    // mycode 失败/跳过明细点开直达原消息。
    private func openOriginal(sourcePeerId: PeerId, sourceId: Int32) {
        let context = self.context
        let messageId = MessageId(peerId: sourcePeerId, namespace: Namespaces.Message.Cloud, id: sourceId)
        let _ = (context.engine.data.get(TelegramEngine.EngineData.Item.Peer.Peer(id: sourcePeerId))
            |> deliverOnMainQueue).start(next: { [weak self] peer in
            guard let self, let peer, let navigation = self.navigationController as? NavigationController else { return }
            context.sharedContext.navigateToChatController(NavigateToChatControllerParams(
                navigationController: navigation,
                context: context,
                chatLocation: .peer(peer),
                subject: .message(id: .id(messageId), highlight: ChatControllerSubject.MessageHighlight(quote: nil), timecode: nil, setupReply: false),
                keepStack: .always,
                useExisting: false
            ))
        })
    }
}

// MARK: - 已复读列表

// mycode 设置里“频道内容免流复刻”列表：每行一个已复读频道，点开进进度详情，可增量续接。
private final class RGChannelRepeatListController: ViewController, UITableViewDataSource, UITableViewDelegate {
    private let context: AccountContext
    private var presentationData: PresentationData
    private let table = UITableView(frame: .zero, style: .insetGrouped)
    private var tasks: [RGChannelRepeatTaskState] = []
    private var observerId: UUID?

    init(context: AccountContext) {
        self.context = context
        self.presentationData = context.sharedContext.currentPresentationData.with { $0 }
        super.init(navigationBarPresentationData: NavigationBarPresentationData(presentationTheme: self.presentationData.theme, presentationStrings: self.presentationData.strings, glassStyle: .default))
        self._hasGlassStyle = true
        self.title = "ChannelRepeat.SettingsTitle".i18n(rgLang(context))
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let observerId = self.observerId {
            RGChannelRepeatManager.shared.removeObserver(observerId)
        }
    }

    override func loadDisplayNode() {
        self.displayNode = ASDisplayNode()
        self.displayNode.backgroundColor = self.presentationData.theme.list.blocksBackgroundColor
        self.table.dataSource = self
        self.table.delegate = self
        self.table.backgroundColor = .clear
        self.displayNode.view.addSubview(self.table)
        self.displayNodeDidLoad()
        self.observerId = RGChannelRepeatManager.shared.addObserver { [weak self] _ in
            self?.reloadTasks()
        }
        self.reloadTasks()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        self.reloadTasks()
    }

    private func reloadTasks() {
        self.tasks = rgChannelRepeatAllTasks(accountPeerId: self.context.account.peerId)
        self.table.reloadData()
    }

    override func containerLayoutUpdated(_ layout: ContainerViewLayout, transition: ContainedViewLayoutTransition) {
        super.containerLayoutUpdated(layout, transition: transition)
        self.table.frame = CGRect(origin: .zero, size: layout.size)
        self.table.contentInset = UIEdgeInsets(top: self.navigationLayout(layout: layout).navigationFrame.maxY, left: 0.0, bottom: layout.insets(options: [.input]).bottom, right: 0.0)
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        return max(1, self.tasks.count)
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let lang = rgLang(self.context)
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        cell.backgroundColor = self.presentationData.theme.list.itemBlocksBackgroundColor
        cell.textLabel?.textColor = self.presentationData.theme.list.itemPrimaryTextColor
        cell.detailTextLabel?.textColor = self.presentationData.theme.list.itemSecondaryTextColor
        cell.textLabel?.numberOfLines = 0
        cell.detailTextLabel?.numberOfLines = 0
        if self.tasks.isEmpty {
            cell.textLabel?.text = "ChannelRepeat.ListEmpty".i18n(lang)
            cell.detailTextLabel?.text = "ChannelRepeat.ListEmptyNote".i18n(lang)
            cell.selectionStyle = .none
            return cell
        }
        let task = self.tasks[indexPath.row]
        cell.textLabel?.text = task.sourceTitle
        // mycode 每行显示目标频道、上次完成日期、状态和计数，点开看详情明细。
        let dateValue = task.finishedAt ?? task.updatedAt
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        let dateText = formatter.string(from: Date(timeIntervalSince1970: dateValue))
        let dateLine = task.status == .finished
            ? "ChannelRepeat.ListFinishedAt".i18n(lang, args: dateText)
            : "ChannelRepeat.ListUpdatedAt".i18n(lang, args: dateText)
        cell.detailTextLabel?.text = "ChannelRepeat.Summary".i18n(lang, args: task.sourceTitle, task.targetTitle)
            + "\n" + dateLine
            + "\n" + rgStatusText(task.status, lang: lang) + " · " + rgProgressText(task, lang: lang)
        cell.accessoryType = .disclosureIndicator
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard indexPath.row >= 0 && indexPath.row < self.tasks.count else { return }
        let task = self.tasks[indexPath.row]
        // mycode 能载入就载入成当前任务，别的任务在跑时详情只读显示这条。
        RGChannelRepeatManager.shared.activateTask(context: self.context, taskId: task.id)
        let detail = RGChannelRepeatDetailController(context: self.context, storedTaskId: task.id)
        (self.navigationController as? NavigationController)?.pushViewController(detail)
    }
}

// MARK: - 横幅

// mycode 横幅本身是 UIControl 整块可点，关闭键独立按钮，避免手势和按钮抢触摸导致点不到。
private final class RGChannelRepeatBannerView: UIControl {
    let titleLabel = UILabel()
    let progressLabel = UILabel()
    let closeButton = UIButton(type: .system)
    var onTap: (() -> Void)?
    var onClose: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.layer.cornerRadius = 12.0
        self.layer.shadowOpacity = 0.18
        self.layer.shadowRadius = 8.0
        self.layer.shadowOffset = CGSize(width: 0.0, height: 2.0)
        self.titleLabel.font = Font.semibold(14.0)
        self.progressLabel.font = Font.regular(12.0)
        self.closeButton.setTitle("×", for: .normal)
        self.closeButton.titleLabel?.font = Font.regular(20.0)
        self.addSubview(self.titleLabel)
        self.addSubview(self.progressLabel)
        self.addSubview(self.closeButton)
        self.titleLabel.translatesAutoresizingMaskIntoConstraints = false
        self.progressLabel.translatesAutoresizingMaskIntoConstraints = false
        self.closeButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            self.titleLabel.leadingAnchor.constraint(equalTo: self.leadingAnchor, constant: 14.0),
            self.titleLabel.topAnchor.constraint(equalTo: self.topAnchor, constant: 8.0),
            self.titleLabel.trailingAnchor.constraint(equalTo: self.closeButton.leadingAnchor, constant: -8.0),
            self.progressLabel.leadingAnchor.constraint(equalTo: self.titleLabel.leadingAnchor),
            self.progressLabel.topAnchor.constraint(equalTo: self.titleLabel.bottomAnchor, constant: 2.0),
            self.progressLabel.trailingAnchor.constraint(equalTo: self.titleLabel.trailingAnchor),
            self.progressLabel.bottomAnchor.constraint(equalTo: self.bottomAnchor, constant: -8.0),
            self.closeButton.trailingAnchor.constraint(equalTo: self.trailingAnchor, constant: -8.0),
            self.closeButton.centerYAnchor.constraint(equalTo: self.centerYAnchor),
            self.closeButton.widthAnchor.constraint(equalToConstant: 44.0),
            self.closeButton.heightAnchor.constraint(equalToConstant: 44.0)
        ])
        self.isUserInteractionEnabled = true
        self.titleLabel.isUserInteractionEnabled = false
        self.progressLabel.isUserInteractionEnabled = false
        self.layer.zPosition = 999.0
        self.addTarget(self, action: #selector(self.tapped), for: .touchUpInside)
        self.closeButton.addTarget(self, action: #selector(self.closed), for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func tapped() { self.onTap?() }
    @objc private func closed() { self.onClose?() }

    // mycode 关闭键热区外扩，手指粗也点得到；其余区域整块进详情。
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if !self.closeButton.isHidden {
            let closeFrame = self.closeButton.frame.insetBy(dx: -8.0, dy: -8.0)
            if closeFrame.contains(point) {
                return self.closeButton
            }
        }
        return super.hitTest(point, with: event)
    }
}

private var rgChannelRepeatBanner: RGChannelRepeatBannerView?
private var rgChannelRepeatBannerDismissedTaskId: String?

// mycode 横幅常驻顶部，切出频道做别的操作也能看进度，点开详情。
// mycode 宿主必须是根控制器 view：主窗口 hitTest 只认白名单，挂 UIWindow 的普通子视图看得见点不到。
func rgChannelRepeatBannerUpdate(manager: RGChannelRepeatManager) {
    DispatchQueue.main.async {
        guard let task = manager.task else {
            rgChannelRepeatBannerHide()
            return
        }
        if (rgChannelRepeatBannerDismissedTaskId == task.id || manager.bannerSuppressedTaskId == task.id) && (task.status == .finished || task.status == .cancelled) {
            rgChannelRepeatBannerHide()
            return
        }
        guard let hostView = manager.rgContext?.sharedContext.mainWindow?.viewController?.view else {
            return
        }
        let banner: RGChannelRepeatBannerView
        if let existing = rgChannelRepeatBanner, existing.superview === hostView {
            banner = existing
        } else {
            rgChannelRepeatBanner?.removeFromSuperview()
            banner = RGChannelRepeatBannerView()
            banner.translatesAutoresizingMaskIntoConstraints = false
            hostView.addSubview(banner)
            NSLayoutConstraint.activate([
                banner.leadingAnchor.constraint(equalTo: hostView.safeAreaLayoutGuide.leadingAnchor, constant: 12.0),
                banner.trailingAnchor.constraint(equalTo: hostView.safeAreaLayoutGuide.trailingAnchor, constant: -12.0),
                banner.topAnchor.constraint(equalTo: hostView.safeAreaLayoutGuide.topAnchor, constant: 6.0)
            ])
            rgChannelRepeatBanner = banner
        }
        banner.isUserInteractionEnabled = true
        hostView.bringSubviewToFront(banner)
        // mycode 横幅配色跟随当前主题。
        banner.backgroundColor = UIColor.secondarySystemBackground
        banner.titleLabel.textColor = UIColor.label
        banner.progressLabel.textColor = UIColor.secondaryLabel
        banner.closeButton.tintColor = UIColor.secondaryLabel
        banner.closeButton.isHidden = !(task.status == .finished || task.status == .cancelled)
        let lang = manager.rgContext.map { rgLang($0) } ?? RGFallbackLocale
        banner.titleLabel.text = "ChannelRepeat.Banner".i18n(lang, args: task.sourceTitle, task.targetTitle)
        // mycode 横幅进度行附原因提示，不进详情也知道为什么停/慢。
        if let noteText = rgStatusNoteText(task, lang: lang) {
            banner.progressLabel.text = rgStatusText(task.status, lang: lang) + " · " + noteText
        } else {
            banner.progressLabel.text = rgStatusText(task.status, lang: lang) + " · " + rgProgressText(task, lang: lang)
        }
        banner.onTap = {
            rgChannelRepeatBannerOpenDetail()
        }
        banner.onClose = {
            rgChannelRepeatBannerDismissedTaskId = task.id
            rgChannelRepeatBannerHide()
        }
    }
}

func rgChannelRepeatBannerHide() {
    DispatchQueue.main.async {
        rgChannelRepeatBanner?.removeFromSuperview()
        rgChannelRepeatBanner = nil
    }
}

// mycode 横幅点开详情：走根导航控制器推入，和设置页推详情同一条路。
private func rgChannelRepeatBannerOpenDetail() {
    guard let context = RGChannelRepeatManager.shared.rgContext,
          let navigation = context.sharedContext.mainWindow?.viewController as? NavigationController else {
        return
    }
    // mycode 已在详情页时横幅点击不重复推一层。
    if navigation.topViewController is RGChannelRepeatDetailController {
        return
    }
    let detail = RGChannelRepeatDetailController(context: context)
    navigation.pushViewController(detail)
}
