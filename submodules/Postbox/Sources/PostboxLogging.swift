import Foundation

private var postboxLogger: (String) -> Void = { _ in }
private var postboxLoggerSync: () -> Void = {}

public func setPostboxLogger(_ f: @escaping (String) -> Void, sync: @escaping () -> Void) {
    postboxLogger = f
    postboxLoggerSync = sync
}

public func postboxLog(_ what: @autoclosure () -> String) {
    postboxLogger(what())
}

public func postboxLogSync() {
    postboxLoggerSync()
}

// mycode 诊断明文日志注入点：Postbox 不直接依赖 RGLogging，由上层把 rgDiagLog 接进来，
// 诊断计数落到 RG 日志同目录的 rg-diag.log，不进加密的 app 日志。
private var postboxDiagLogger: (String) -> Void = { _ in }

public func setPostboxDiagLogger(_ f: @escaping (String) -> Void) {
    postboxDiagLogger = f
}

public func postboxDiagLog(_ what: @autoclosure () -> String) {
    postboxDiagLogger(what())
}
