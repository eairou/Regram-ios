import Foundation
import SwiftSignalKit
import ManagedFile
import RGAppGroupIdentifier

private let queue = DispatchQueue(label: "app.reza.ios.trace", qos: .utility)

private var sharedLogger: RGLogger?

private let binaryEventMarker: UInt64 = 0xcadebabef00dcafe

private func rootPathForBasePath(_ appGroupPath: String) -> String {
    return appGroupPath + "/telegram-data"
}

// mycode 诊断明文日志：与 RG 日志同目录的 rg-diag.log，追加写、带时间戳，
// 超过 1MB 轮转为 rg-diag.1.log（只留一份旧文件），供真机定位累积泄漏时直接取文件看。
private let rgDiagQueue = DispatchQueue(label: "app.reza.ios.diag", qos: .utility)
private let rgDiagMaxLength = 1 * 1024 * 1024

// mycode blankLinesAround 为 true 时此行上下各加一个空行，方便在日志里找
public func rgDiagLog(_ message: String, blankLinesAround: Bool = false) {
    let basePath = RGLogger.shared.basePath
    guard !basePath.isEmpty else {
        return
    }
    var rawTime = time_t()
    time(&rawTime)
    var timeinfo = tm()
    localtime_r(&rawTime, &timeinfo)
    var curTime = timeval()
    gettimeofday(&curTime, nil)
    let milliseconds = curTime.tv_usec / 1000
    let line = String(format: "%d-%d-%d %02d:%02d:%02d.%03d %@\n", arguments: [Int(timeinfo.tm_year) + 1900, Int(timeinfo.tm_mon + 1), Int(timeinfo.tm_mday), Int(timeinfo.tm_hour), Int(timeinfo.tm_min), Int(timeinfo.tm_sec), Int(milliseconds), message])
    let content = blankLinesAround ? "\n" + line + "\n" : line
    rgDiagQueue.async {
        let fileManager = FileManager.default
        let _ = try? fileManager.createDirectory(atPath: basePath, withIntermediateDirectories: true, attributes: nil)
        let path = basePath + "/rg-diag.log"
        var value = stat()
        if stat(path, &value) == 0 && Int(value.st_size) >= rgDiagMaxLength {
            let rotatedPath = basePath + "/rg-diag.1.log"
            let _ = try? fileManager.removeItem(atPath: rotatedPath)
            let _ = try? fileManager.moveItem(atPath: path, toPath: rotatedPath)
        }
        if !fileManager.fileExists(atPath: path) {
            let _ = fileManager.createFile(atPath: path, contents: nil, attributes: nil)
        }
        guard let handle = FileHandle(forWritingAtPath: path), let data = content.data(using: .utf8) else {
            return
        }
        let _ = try? handle.seekToEnd()
        let _ = try? handle.write(contentsOf: data)
        let _ = try? handle.close()
    }
}

public class RGLogger {
    public let queue = Queue(name: "app.reza.ios.log", qos: .utility)
    private let maxLength: Int = 2 * 1024 * 1024
    private let maxShortLength: Int = 1 * 1024 * 1024
    private let maxFiles: Int = 20
    
    public let rootPath: String
    public let basePath: String
    private var file: (ManagedFile, Int)?
    private var shortFile: (ManagedFile, Int)?
    
    public static let rgLogsPath = "/logs/app-logs-sg"
    
    public var logToFile: Bool = true
    public var logToConsole: Bool = true
    public var redactSensitiveData: Bool = true
    
    public static func setSharedLogger(_ logger: RGLogger) {
        sharedLogger = logger
    }
    
    public static var shared: RGLogger {
        if let sharedLogger = sharedLogger {
            return sharedLogger
        } else {
            print("RGLogger setup...")
            guard Bundle.main.bundleIdentifier != nil else {
                print("Can't setup logger (1)!")
                return RGLogger(rootPath: "", basePath: "")
            }
            let maybeAppGroupUrl = rgDataContainerURL()
            guard let appGroupUrl = maybeAppGroupUrl else {
                print("Can't setup logger (2)!")
                return RGLogger(rootPath: "", basePath: "")
            }
            let newRootPath = rootPathForBasePath(appGroupUrl.path)
            let newLogsPath = newRootPath + rgLogsPath
            let _ = try? FileManager.default.createDirectory(atPath: newLogsPath, withIntermediateDirectories: true, attributes: nil)
            self.setSharedLogger(RGLogger(rootPath: newRootPath, basePath: newLogsPath))
            if let sharedLogger = sharedLogger {
                return sharedLogger
            } else {
                print("Can't setup logger (3)!")
                return RGLogger(rootPath: "", basePath: "")
            }
        }
    }
    
    public init(rootPath: String, basePath: String) {
        self.rootPath = rootPath
        self.basePath = basePath
    }
    
    public func log(_ tag: String, _ what: @autoclosure () -> String) {
        if !self.logToFile && !self.logToConsole {
            return
        }
        
        let string = what()
        
        var rawTime = time_t()
        time(&rawTime)
        var timeinfo = tm()
        localtime_r(&rawTime, &timeinfo)
        
        var curTime = timeval()
        gettimeofday(&curTime, nil)
        let milliseconds = curTime.tv_usec / 1000
        
        var consoleContent: String?
        if self.logToConsole {
            let content = String(format: "[RG.%@] %d-%d-%d %02d:%02d:%02d.%03d %@", arguments: [tag, Int(timeinfo.tm_year) + 1900, Int(timeinfo.tm_mon + 1), Int(timeinfo.tm_mday), Int(timeinfo.tm_hour), Int(timeinfo.tm_min), Int(timeinfo.tm_sec), Int(milliseconds), string])
            consoleContent = content
            print(content)
        }
        
        if self.logToFile {
            self.queue.async {
                let content: String
                if let consoleContent = consoleContent {
                    content = consoleContent
                } else {
                    content = String(format: "[RG.%@] %d-%d-%d %02d:%02d:%02d.%03d %@", arguments: [tag, Int(timeinfo.tm_year) + 1900, Int(timeinfo.tm_mon + 1), Int(timeinfo.tm_mday), Int(timeinfo.tm_hour), Int(timeinfo.tm_min), Int(timeinfo.tm_sec), Int(milliseconds), string])
                }
                
                var currentFile: ManagedFile?
                var openNew = false
                if let (file, length) = self.file {
                    if length >= self.maxLength {
                        self.file = nil
                        openNew = true
                    } else {
                        currentFile = file
                    }
                } else {
                    openNew = true
                }
                if openNew {
                    let _ = try? FileManager.default.createDirectory(atPath: self.basePath, withIntermediateDirectories: true, attributes: nil)
                    
                    var createNew = false
                    if let files = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: self.basePath), includingPropertiesForKeys: [URLResourceKey.creationDateKey], options: []) {
                        var minCreationDate: (Date, URL)?
                        var maxCreationDate: (Date, URL)?
                        var count = 0
                        for url in files {
                            if url.lastPathComponent.hasPrefix("log-") {
                                if let values = try? url.resourceValues(forKeys: Set([URLResourceKey.creationDateKey])), let creationDate = values.creationDate {
                                    count += 1
                                    if minCreationDate == nil || minCreationDate!.0 > creationDate {
                                        minCreationDate = (creationDate, url)
                                    }
                                    if maxCreationDate == nil || maxCreationDate!.0 < creationDate {
                                        maxCreationDate = (creationDate, url)
                                    }
                                }
                            }
                        }
                        if let (_, url) = minCreationDate, count >= self.maxFiles {
                            let _ = try? FileManager.default.removeItem(at: url)
                        }
                        if let (_, url) = maxCreationDate {
                            var value = stat()
                            if stat(url.path, &value) == 0 && Int(value.st_size) < self.maxLength {
                                if let file = ManagedFile(queue: self.queue, path: url.path, mode: .append) {
                                    self.file = (file, Int(value.st_size))
                                    currentFile = file
                                }
                            } else {
                                createNew = true
                            }
                        } else {
                            createNew = true
                        }
                    }
                    
                    if createNew {
                        let fileName = String(format: "log-%d-%d-%d_%02d-%02d-%02d.%03d.txt", arguments: [Int(timeinfo.tm_year) + 1900, Int(timeinfo.tm_mon + 1), Int(timeinfo.tm_mday), Int(timeinfo.tm_hour), Int(timeinfo.tm_min), Int(timeinfo.tm_sec), Int(milliseconds)])
                        
                        let path = self.basePath + "/" + fileName
                        
                        if let file = ManagedFile(queue: self.queue, path: path, mode: .append) {
                            self.file = (file, 0)
                            currentFile = file
                        }
                    }
                }
                
                if let currentFile = currentFile {
                    if let data = content.data(using: .utf8) {
                        data.withUnsafeBytes { rawBytes -> Void in
                            let bytes = rawBytes.baseAddress!.assumingMemoryBound(to: UInt8.self)

                            let _ = currentFile.write(bytes, count: data.count)
                        }
                        var newline: UInt8 = 0x0a
                        let _ = currentFile.write(&newline, count: 1)
                        if let file = self.file {
                            self.file = (file.0, file.1 + data.count + 1)
                        } else {
                            assertionFailure()
                        }
                    }
                }
            }
        }
    }
}
