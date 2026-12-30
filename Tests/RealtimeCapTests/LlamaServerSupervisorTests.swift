import XCTest
@testable import RTTranslation

/// P1-1 回归：ledger 不存明文 key、只清理精确匹配的本应用进程、外部 8088 不误杀。
final class LlamaServerSupervisorTests: XCTestCase {
    private var oldLedger: String?

    override func setUp() {
        super.setUp()
        oldLedger = ProcessInfo.processInfo.environment["RTCAP_LLAMA_LEDGER_PATH"]
        let path = NSTemporaryDirectory() + "rtcap-ledger-test-\(UUID().uuidString).json"
        setenv("RTCAP_LLAMA_LEDGER_PATH", path, 1)
    }

    override func tearDown() {
        if let oldLedger { setenv("RTCAP_LLAMA_LEDGER_PATH", oldLedger, 1) } else { unsetenv("RTCAP_LLAMA_LEDGER_PATH") }
        if let p = ProcessInfo.processInfo.environment["RTCAP_LLAMA_LEDGER_PATH"] { try? FileManager.default.removeItem(atPath: p) }
        super.tearDown()
    }

    func testLedgerStoresOnlyKeyHashAndPermissions0600() {
        let key = "rtcap-secret-test-key"
        LlamaServerSupervisor.recordSpawn(pid: 12345, port: 8089,
                                          modelPath: "/Users/x/Library/Application Support/RealtimeCap/Models/m/qwen3.5-4b.gguf",
                                          key: key)
        let entries = LlamaServerSupervisor.loadLedger()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0].pid, 12345)
        XCTAssertEqual(entries[0].port, 8089)
        XCTAssertEqual(entries[0].keyHash, LlamaServerSupervisor.keyHash(key))
        XCTAssertNotEqual(entries[0].keyHash, key)
        let url = LlamaServerSupervisor.ledgerURL()
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        XCTAssertFalse(text.contains(key), "ledger 不得落明文 key")
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let perm = (attrs?[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perm, 0o600)
        LlamaServerSupervisor.removeRecord(pid: 12345)
        XCTAssertTrue(LlamaServerSupervisor.loadLedger().isEmpty)
    }

    func testMatcherRejectsExternal8088AndAcceptsExactOwned() {
        let model = "/Users/x/Library/Application Support/RealtimeCap/Models/realtimecap-standard/1.0.0/models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf"
        let key = "rtcap-key8088"
        let entry = LlamaServerSupervisor.LedgerEntry(pid: 500, startedAt: 0, port: 8088,
                                                      modelPath: model, keyHash: LlamaServerSupervisor.keyHash(key))
        let ownedCmd = "/Users/x/LocalEngines/llama-b13171/llama-server -m \(model) --port 8088 --api-key \(key)"
        XCTAssertTrue(LlamaServerSupervisor.matchesOwnedProcess(entry: entry, pid: 500, port: 8088,
                                                                command: ownedCmd, keyHash: entry.keyHash))
        // 外部用户服务：同端口同 key 前缀，但 pid 不在 ledger / 模型路径不属于 RealtimeCap → 不匹配
        let externalCmd = "/usr/local/bin/llama-server -m /Users/x/my-model.gguf --port 8088 --api-key rtcap-user"
        XCTAssertFalse(LlamaServerSupervisor.matchesOwnedProcess(entry: entry, pid: 999, port: 8088,
                                                                 command: externalCmd, keyHash: entry.keyHash))
        let wrongModelEntry = LlamaServerSupervisor.LedgerEntry(pid: 500, startedAt: 0, port: 8088,
                                                                modelPath: "/Users/x/my-model.gguf",
                                                                keyHash: entry.keyHash)
        XCTAssertFalse(LlamaServerSupervisor.matchesOwnedProcess(entry: wrongModelEntry, pid: 500, port: 8088,
                                                                 command: externalCmd, keyHash: entry.keyHash),
                       "8088 模型路径不属于 RealtimeCap 时不得清理")
        XCTAssertFalse(LlamaServerSupervisor.matchesOwnedProcess(entry: entry, pid: 500, port: 8088,
                                                                 command: ownedCmd, keyHash: LlamaServerSupervisor.keyHash("other")))
    }

    func testCleanupSkipsLiveExcludedPIDAndDropsMissingPID() {
        LlamaServerSupervisor.recordSpawn(pid: 999999, port: 8090, modelPath: "/tmp/none.gguf", key: "k")
        XCTAssertEqual(LlamaServerSupervisor.cleanupStaleLedger(reason: "test"), 0)
        XCTAssertTrue(LlamaServerSupervisor.loadLedger().isEmpty, "不存在的遗留进程记录应被丢弃")
    }
}
