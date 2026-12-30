import Foundation
import CryptoKit

/// 自管 llama-server 的进程监护（P1-1）：
///  - 父进程存活看门狗：/bin/sh 阻塞读 stdin 管道，App 退出（含 SIGKILL）管道 EOF 后 1s 内收掉 server；
///  - 持久化 spawn ledger（只存 key 的 SHA-256，不存明文）；下次启动/拉起前只清理精确匹配的自己遗留进程；
///  - 外部/用户自己起的 8088 服务不在 ledger 且命令行不匹配，永远不会被清理。
public enum LlamaServerSupervisor {
    public struct LedgerEntry: Codable, Equatable {
        public var pid: Int32
        public var startedAt: Double
        public var port: Int
        public var modelPath: String
        public var keyHash: String
    }

    public static let lock = NSLock()
    private static var watchdogs: [Int: (process: Process, writeEnd: FileHandle)] = [:]

    public static func keyHash(_ key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func ledgerURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["RTCAP_LLAMA_LEDGER_PATH"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let dir = base.appendingPathComponent("RealtimeCap", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("llama_ledger.json")
    }

    public static func loadLedger() -> [LedgerEntry] {
        let url = ledgerURL()
        guard let data = try? Data(contentsOf: url),
              let list = try? JSONDecoder().decode([LedgerEntry].self, from: data) else { return [] }
        return list
    }

    private static func saveLedger(_ list: [LedgerEntry]) {
        let url = ledgerURL()
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func recordSpawn(pid: Int32, port: Int, modelPath: String, key: String) {
        lock.lock()
        defer { lock.unlock() }
        var list = loadLedger().filter { $0.pid != pid }
        list.append(LedgerEntry(pid: pid, startedAt: Date().timeIntervalSince1970, port: port,
                                modelPath: modelPath, keyHash: keyHash(key)))
        saveLedger(list)
    }

    public static func removeRecord(pid: Int32) {
        lock.lock()
        defer { lock.unlock() }
        var list = loadLedger()
        let n = list.count
        list.removeAll { $0.pid == pid }
        if list.count != n { saveLedger(list) }
    }

    /// 判断某条进程命令行是否精确匹配 ledger 里本应用拉起的 llama-server。
    /// 8088 额外要求模型路径属于 RealtimeCap 且 ledger 有记录，避免误杀用户外部服务。
    public static func matchesOwnedProcess(entry: LedgerEntry, pid: Int32, port: Int, command: String,
                                           keyHash expectedKeyHash: String) -> Bool {
        guard entry.pid == pid, entry.port == port, entry.keyHash == expectedKeyHash else { return false }
        guard command.contains("llama-server"),
              command.contains("--port \(port)"),
              command.contains("--api-key rtcap-") else { return false }
        guard command.contains(entry.modelPath) else { return false }
        if port == 8088 {
            guard entry.modelPath.contains("RealtimeCap"), entry.modelPath.contains("Models") else { return false }
        }
        return true
    }

    /// 清理 ledger 中已不存在或遗留的本应用 llama-server。
    /// `currentKeys` 用于校验 ledger hash 与当前 key 一致（无当前 key 的旧模型只在 pid 精确匹配时清理）。
    public static func cleanupStaleLedger(reason: String, currentKeys: [Int: String] = [:],
                                          excludePIDs: Set<Int32> = []) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let entries = loadLedger()
        guard !entries.isEmpty else { return 0 }
        var kept: [LedgerEntry] = []
        var killed = 0
        for e in entries {
            if excludePIDs.contains(e.pid) { kept.append(e); continue }
            guard let cmd = processCommand(pid: e.pid),
                  let uidLine = processUID(pid: e.pid), uidLine == getuid() else {
                // 进程已不存在或无权限读取：记录失效
                continue
            }
            let expectedHash: String
            if let k = currentKeys[e.port] { expectedHash = keyHash(k) } else { expectedHash = e.keyHash }
            if matchesOwnedProcess(entry: e, pid: e.pid, port: e.port, command: cmd, keyHash: expectedHash) {
                kill(e.pid, SIGTERM)
                usleep(300_000)
                if kill(e.pid, 0) == 0 { kill(e.pid, SIGKILL) }
                killed += 1
                TranslationEngine.writeLog("llm: 清理 ledger 遗留 llama-server port=\(e.port) pid=\(e.pid)（\(reason)）")
            } else {
                TranslationEngine.writeLog("llm: ledger 条目不匹配当前进程/命令，保留不杀 port=\(e.port) pid=\(e.pid)")
                kept.append(e)
            }
        }
        saveLedger(kept)
        return killed
    }

    private static func processCommand(pid: Int32) -> String? {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-p", "\(pid)", "-o", "command="]
        let out = Pipe()
        ps.standardOutput = out
        ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return nil }
        let d = out.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        let s = (String(data: d, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private static func processUID(pid: Int32) -> UInt32? {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-p", "\(pid)", "-o", "uid="]
        let out = Pipe()
        ps.standardOutput = out
        ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return nil }
        let d = out.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        let s = (String(data: d, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return UInt32(s)
    }

    /// 为已启动的 server 安装父死亡看门狗：管道写端由 App 持有，App 异常退出（含 SIGKILL）时关闭 →
    /// 看门狗 `cat` 读到 EOF → SIGTERM server，1s 后仍存活则 SIGKILL。
    public static func installWatchdog(port: Int, serverPID: Int32) {
        let pipe = Pipe()
        let sh = Process()
        sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        // cat 阻塞读 stdin 直到 EOF；EOF 即父进程（持有写端者）已经退出。
        sh.arguments = ["-c", "cat >/dev/null 2>&1; kill -TERM \(serverPID) 2>/dev/null; sleep 1; kill -KILL \(serverPID) 2>/dev/null; exit 0"]
        sh.standardInput = pipe
        sh.standardOutput = FileHandle.nullDevice
        sh.standardError = FileHandle.nullDevice
        do {
            try sh.run()
        } catch {
            TranslationEngine.writeLog("llm: 安装 llama-server 看门狗失败 port=\(port)：\(error)")
            return
        }
        lock.lock()
        if let old = watchdogs.removeValue(forKey: port) {
            try? old.writeEnd.close()
            if old.process.isRunning { old.process.terminate() }
        }
        watchdogs[port] = (sh, pipe.fileHandleForWriting)
        lock.unlock()
    }

    /// 正常停掉自己拉起的 server 时调用：先关闭看门狗写端并结束看门狗，避免 pid 复用后被误伤。
    public static func cancelWatchdog(port: Int) {
        lock.lock()
        let old = watchdogs.removeValue(forKey: port)
        lock.unlock()
        guard let old else { return }
        try? old.writeEnd.close()
        if old.process.isRunning { old.process.terminate() }
    }

    public static func cancelAllWatchdogs() {
        lock.lock()
        let all = Array(watchdogs.values)
        watchdogs.removeAll()
        lock.unlock()
        for old in all {
            try? old.writeEnd.close()
            if old.process.isRunning { old.process.terminate() }
        }
    }
}
