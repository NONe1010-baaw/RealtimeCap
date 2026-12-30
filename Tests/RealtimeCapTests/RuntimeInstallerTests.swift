import XCTest
import Foundation
import RTCore
import RTModels

final class RuntimeInstallerTests: XCTestCase {
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("rtcap-runtime-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    private func withEnv<T>(_ key: String, _ value: String?, _ body: () throws -> T) rethrows -> T {
        let old = ProcessInfo.processInfo.environment[key]
        if let value { setenv(key, value, 1) } else { unsetenv(key) }
        defer {
            if let old { setenv(key, old, 1) } else { unsetenv(key) }
        }
        return try body()
    }

    func testBundledModelsLinkJSONContainsRuntimeConfig() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("Resources/models_link.json")
        let data = try Data(contentsOf: url)
        let config = try JSONDecoder().decode(ModelsLinkConfig.self, from: data)
        let runtime = try XCTUnwrap(config.runtime)
        let uv = try XCTUnwrap(runtime.uv)
        let llama = try XCTUnwrap(runtime.llama)
        XCTAssertTrue(uv.url.hasPrefix("https://github.com/astral-sh/uv/"))
        XCTAssertTrue(llama.url.hasPrefix("https://github.com/ggml-org/llama.cpp/"))
        XCTAssertEqual(uv.sha256?.count, 64)
        XCTAssertEqual(llama.sha256?.count, 64)
        XCTAssertEqual(runtime.pythonVersion, "3.12")
        XCTAssertTrue(runtime.pythonPackages?.contains(where: { $0.hasPrefix("mlx-qwen3-asr") }) ?? false)
        XCTAssertTrue(runtime.pythonPackages?.contains(where: { $0.hasPrefix("sherpa-onnx") }) ?? false)
    }

    func testRuntimeLinksRejectsInvalidChecksumAndMissingEntry() throws {
        let cfg = temp.appendingPathComponent("models_link.json")
        try """
        {"schemaVersion":1,"models":{},"runtime":{"uv":{"url":"https://example.com/uv.tar.gz","sha256":"bad"},"llama":{"url":"https://example.com/llama.tar.gz"}}}
        """.write(to: cfg, atomically: true, encoding: .utf8)
        let bad = withEnv(ModelLinksConfigLoader.envKey, cfg.path) {
            ModelLinksConfigLoader.runtimeLinks()
        }
        guard case .invalidEntry(let msg) = bad else {
            XCTFail("应拒绝非法 sha256，实际 \(bad)"); return
        }
        XCTAssertTrue(msg.contains("runtime.uv"))

        try """
        {"schemaVersion":1,"models":{},"runtime":{"uv":{"url":"https://example.com/uv.tar.gz"}}}
        """.write(to: cfg, atomically: true, encoding: .utf8)
        let missing = withEnv(ModelLinksConfigLoader.envKey, cfg.path) {
            ModelLinksConfigLoader.runtimeLinks()
        }
        guard case .missingEntry(let key) = missing else {
            XCTFail("应报缺失 llama，实际 \(missing)"); return
        }
        XCTAssertEqual(key, "runtime.llama")
    }

    func testMakeVenvRelocatableCreatesRelativeLinksAndConfig() throws {
        let venv = temp.appendingPathComponent("python-3.12/python", isDirectory: true)
        let bin = venv.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: bin.appendingPathComponent("python").path, contents: Data())
        try "home = /Users/example/runtime/base/bin\nimplementation = CPython\nrelocatable = false\n"
            .write(to: venv.appendingPathComponent("pyvenv.cfg"), atomically: true, encoding: .utf8)
        try RuntimeInstaller.makeVenvRelocatable(venv: venv)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: bin.appendingPathComponent("python").path),
                       "../../base/bin/python3.12")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: bin.appendingPathComponent("python3.12").path),
                       "python")
        let cfg = try String(contentsOf: venv.appendingPathComponent("pyvenv.cfg"), encoding: .utf8)
        XCTAssertTrue(cfg.contains("home = ../../base/bin"))
        XCTAssertTrue(cfg.contains("relocatable = true"))
        XCTAssertFalse(cfg.contains("/Users/example"))
    }

    func testRuntimePathsFindsAppInstalledLayoutAndSourceLabel() throws {
        let root = temp.appendingPathComponent("AppSupport", isDirectory: true)
        let rt = root.appendingPathComponent("Runtime", isDirectory: true)
        let py = rt.appendingPathComponent("python-3.12/python/bin/python3.12")
        let llama = rt.appendingPathComponent("llama-b13171/llama-server")
        try FileManager.default.createDirectory(at: py.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: llama.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\n".write(to: py, atomically: true, encoding: .utf8)
        try "#!/bin/sh\n".write(to: llama, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: py.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: llama.path)

        try withEnv(ModelPackPaths.envRootKey, root.path) {
            XCTAssertEqual(RuntimePaths.pythonURL?.standardizedFileURL.path, py.standardizedFileURL.path)
            XCTAssertEqual(RuntimePaths.llamaServerBinary?.standardizedFileURL.path, llama.standardizedFileURL.path)
            let rows = ModelPackScan.runtimeRows(defaults: nil)
            XCTAssertEqual(rows.first(where: { $0.id == "python" })?.source, "App 内安装")
            XCTAssertEqual(rows.first(where: { $0.id == "llama" })?.source, "App 内安装")
            XCTAssertEqual(rows.first(where: { $0.id == "python" })?.version, "Python 3.12")
        }
    }

    func testSystemAssetCleanerWhitelistAndTempRootDeletion() async throws {
        let assets = temp.appendingPathComponent("AssetsV2", isDirectory: true)
        let family = "com_apple_MobileAsset_UAF_Speech_AutomaticSpeechRecognition"
        let asset = assets.appendingPathComponent("\(family)/purpose_auto/abc123.asset", isDirectory: true)
        try FileManager.default.createDirectory(at: asset, withIntermediateDirectories: true)
        let payload = asset.appendingPathComponent("weights.bin")
        try Data(count: 4096).write(to: payload)
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>CFBundleName</key><string>com.apple.speech.asr.transcription.en</string></dict></plist>
        """.write(to: asset.appendingPathComponent("Info.plist"), atomically: true, encoding: .utf8)

        let summary = withEnv("RTCAP_SYSTEM_ASSETS_ROOT", assets.path) { OfflineModels.scan() }
        XCTAssertEqual(summary.packs.count, 1)
        let pack = try XCTUnwrap(summary.packs.first)
        XCTAssertEqual(pack.title, "语音识别 en")
        XCTAssertNotNil(SystemAssetCleaner.assetDirectory(for: pack, assetsRoot: assets.path))
        let evil = OfflineAssetPack(id: "\(family)/../evil.asset", title: "evil", bytes: 1, kind: .speech, family: .speech)
        XCTAssertNil(SystemAssetCleaner.assetDirectory(for: evil, assetsRoot: assets.path))

        let outcome = try await SystemAssetCleaner.remove([pack], assetsRoot: assets.path)
        XCTAssertEqual(outcome.removedCount, 1)
        XCTAssertGreaterThan(outcome.freedBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: asset.path))

        let script = SystemAssetCleaner.appleScript(for: [asset])
        XCTAssertTrue(script.contains("with administrator privileges"))
        XCTAssertTrue(script.contains("/bin/rm -rf --"))
    }
}
