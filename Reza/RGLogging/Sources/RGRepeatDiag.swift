import Foundation

// MARK: Regram — mycode 复读到我的收藏全链路诊断日志助手。
// mycode 只打点不改行为：菜单点击时开一个会话，后续入队、transform、待发送、
// mycode 重验证、发送、下载各层带同一 sess 编号写 rg-diag.log，方便一次测试对齐整条链。
// mycode 日志不含消息文本、链接、频道名等隐私内容，只记类型、引用状态、错误码和耗时。
private let rgDiagSessionLock = NSLock()
private var rgDiagSessionCounter = 0
private var rgDiagSessionStartedAt: Double = 0

public func rgDiagNow() -> Double {
    return Date().timeIntervalSince1970
}

public func rgDiagMs(since start: Double) -> Int {
    return Int((rgDiagNow() - start) * 1000.0)
}

// mycode 开新会话并返回编号；手动重试也开新会话，方便和首次发送分开看。
@discardableResult
public func rgDiagBeginRepeatSession() -> Int {
    rgDiagSessionLock.lock()
    defer {
        rgDiagSessionLock.unlock()
    }
    rgDiagSessionCounter += 1
    rgDiagSessionStartedAt = rgDiagNow()
    return rgDiagSessionCounter
}

// mycode 会话 30 分钟内有效，覆盖复读后进收藏点图片下载；过期返回 0，各层不再打点。
public func rgDiagRepeatSession() -> Int {
    rgDiagSessionLock.lock()
    defer {
        rgDiagSessionLock.unlock()
    }
    if rgDiagSessionCounter == 0 || rgDiagNow() - rgDiagSessionStartedAt > 1800.0 {
        return 0
    }
    return rgDiagSessionCounter
}

public func rgDiagRepeatActive() -> Bool {
    return rgDiagRepeatSession() != 0
}

public func rgDiagSessionElapsedMs() -> Int {
    rgDiagSessionLock.lock()
    defer {
        rgDiagSessionLock.unlock()
    }
    if rgDiagSessionCounter == 0 {
        return -1
    }
    return Int((rgDiagNow() - rgDiagSessionStartedAt) * 1000.0)
}

// mycode groupingKey 只打短哈希做关联，不打原值。
public func rgDiagHash(_ value: Int64?) -> String {
    guard let value else {
        return "none"
    }
    let mixed = UInt32(truncatingIfNeeded: value ^ (value >> 32))
    return String(format: "%08x", mixed)
}

public func rgDiagRepeatLog(_ message: String) {
    rgDiagLog("RG-REPEAT sess=\(rgDiagRepeatSession()) t+\(rgDiagSessionElapsedMs())ms \(message)")
}
