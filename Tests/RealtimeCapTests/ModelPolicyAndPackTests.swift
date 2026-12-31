import XCTest
import Foundation
import RTCore
import RTModel
import RTPipeline
import RTTranslation
import RTVerify
import RTModels

final class ModelPolicyAndPackTests: XCTestCase {
    private var temp: URL!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("rtcap-modelpack-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let t = temp { try? FileManager.default.removeItem(at: t) }
    }

    // MARK: helpers

    private func sha(_ data: Data) -> String { ModelPackManifest.sha256Hex(data) }

    private func makeSourcePack(at root: URL, packID: String = "test-pack", version: String = "1.0.0",
                                asrBytes: String = "asr-weights", mtBytes: String = "mt-weights",
                                asrModel: ASRTransformerModel = .qwen3_0_6b,
                                mtModel: TranslateTransformerModel = .qwen3_0_8b) throws {
        let fm = FileManager.default
        let asrDir = root.appendingPathComponent("models/asr/\(asrModel.dirName)", isDirectory: true)
        let mtDir = root.appendingPathComponent("models/mt/\(mtModel.rawValue)", isDirectory: true)
        try fm.createDirectory(at: asrDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: mtDir, withIntermediateDirectories: true)
        let asrURL = asrDir.appendingPathComponent("weights.safetensors")
        let mtURL = mtDir.appendingPathComponent("Qwen3.5-Q4_K_M.gguf")
        let ad = Data(asrBytes.utf8), md = Data(mtBytes.utf8)
        try ad.write(to: asrURL); try md.write(to: mtURL)
        let asrRel = "models/asr/\(asrModel.dirName)/weights.safetensors"
        let mtRel = "models/mt/\(mtModel.rawValue)/Qwen3.5-Q4_K_M.gguf"
        let files = [ModelPackFile(path: asrRel, bytes: Int64(ad.count), sha256: sha(ad)),
                     ModelPackFile(path: mtRel, bytes: Int64(md.count), sha256: sha(md))]
        let manifest = ModelPackManifest(packID: packID, version: version, displayName: "测试模型包",
                                         summary: "单测用", components: [
            ModelPackComponent(id: "asr", role: .asrTransformer, modelID: asrModel.rawValue,
                               name: asrModel.label, variant: .official, sizeBytes: Int64(ad.count),
                               supportedLanguages: ["zh", "en"], relativePath: "models/asr/\(asrModel.dirName)", minMemoryGB: 8),
            ModelPackComponent(id: "mt", role: .translation, modelID: mtModel.rawValue,
                               name: mtModel.label, variant: mtModel.variant, sizeBytes: Int64(md.count),
                               supportedLanguages: ["zh", "en"], relativePath: "models/mt/\(mtModel.rawValue)", minMemoryGB: 4),
        ], files: files, totalSize: Int64(ad.count + md.count), minMemoryGB: 8,
            supportedLanguages: ["zh", "en"], license: "Apache-2.0", tags: [.standard], variant: .official)
        try ModelPackInstaller.writeManifestAndChecksums(manifest, in: root)
    }

    private func makeStagedFromSource(_ root: URL) throws -> ModelPackInstaller.Staged {
        let work = temp.appendingPathComponent("work-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        return try ModelPackInstaller.stage(source: root, workRoot: work)
    }

    // MARK: 模型策略

    func testASRManifestMustBeOfficial() throws {
        let c = ModelPackComponent(id: "asr", role: .asrTransformer, modelID: ASRTransformerModel.qwen3_0_6b.rawValue,
                                   name: "uncensored", variant: .uncensored, sizeBytes: 1)
        let m = ModelPackManifest(packID: "bad-asr", version: "1.0.0", displayName: "bad",
                                  components: [c], files: [], minMemoryGB: 4)
        XCTAssertThrowsError(try m.validate()) { err in
            XCTAssertTrue("\(err)".contains("ASR") || "\(err)".contains("自由版"))
        }
        let fb = ModelPackComponent(id: "fb", role: .asrFallback, modelID: ASRFallbackModel.senseVoice.rawValue,
                                    name: "bad-fallback", variant: .uncensored, sizeBytes: 1)
        let m2 = ModelPackManifest(packID: "bad-fb", version: "1.0.0", displayName: "bad",
                                   components: [fb], files: [], minMemoryGB: 4)
        XCTAssertThrowsError(try m2.validate())
    }

    func testManifestRejectsTraversalAndBadHash() {
        let badPath = ModelPackFile(path: "../evil.bin", bytes: 1, sha256: String(repeating: "a", count: 64))
        let c = ModelPackComponent(id: "asr", role: .asrTransformer, modelID: ASRTransformerModel.qwen3_0_6b.rawValue,
                                   name: "asr", variant: .official, sizeBytes: 1)
        XCTAssertThrowsError(try ModelPackManifest(packID: "p", version: "1", displayName: "p",
                                                   components: [c], files: [badPath], minMemoryGB: 4).validate())
        let absPath = ModelPackFile(path: "/tmp/evil.bin", bytes: 1, sha256: String(repeating: "a", count: 64))
        XCTAssertThrowsError(try ModelPackManifest(packID: "p", version: "1", displayName: "p",
                                                   components: [c], files: [absPath], minMemoryGB: 4).validate())
        let badHash = ModelPackFile(path: "models/asr/a.bin", bytes: 1, sha256: "xyz")
        XCTAssertThrowsError(try ModelPackManifest(packID: "p", version: "1", displayName: "p",
                                                   components: [c], files: [badHash], minMemoryGB: 4).validate())
    }

    func testPathSafetyResolve() throws {
        XCTAssertTrue(ModelPackPathSafety.isSafeRelativePath("models/asr/a.bin"))
        XCTAssertFalse(ModelPackPathSafety.isSafeRelativePath("../a.bin"))
        XCTAssertFalse(ModelPackPathSafety.isSafeRelativePath("/etc/passwd"))
        XCTAssertFalse(ModelPackPathSafety.isSafeRelativePath("models/../../a"))
        let root = temp.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ModelPackPathSafety.resolve(root: root, relativePath: "../x"))
        let ok = try ModelPackPathSafety.resolve(root: root, relativePath: "models/asr/a.bin")
        XCTAssertTrue(ok.path.hasPrefix(root.path))
    }

    func testReviewModelsHaveNoDefaultBadge() {
        for choice in ReviewModelPreference.allCases {
            XCTAssertFalse(choice.label.contains("默认"))
            XCTAssertFalse(choice.shortLabel.contains("默认"))
        }
        XCTAssertEqual(ReviewModelPreference.official4b.label, "Qwen3.5 4B（官方）")
        var row = ModelAssetRow(id: "review", modelID: "4b", name: "Qwen3.5 4B", role: .review,
                                variant: .official, isInstalled: true, isDefault: true)
        XCTAssertEqual(row.statusText, "已安装")
        XCTAssertEqual(row.selectionActionLabel, "设为复核模型")
        row.isDefault = false
        XCTAssertEqual(row.statusText, "已安装")
        row.isInstalled = false
        XCTAssertEqual(row.statusText, "缺失")
        row.role = .translation
        row.isDefault = true
        row.isInstalled = true
        XCTAssertEqual(row.statusText, "已安装 · 默认")
        XCTAssertEqual(row.selectionActionLabel, "设为默认")
    }

    func testReviewPreferenceDefaultsAndEncoding() {
        XCTAssertEqual(ReviewModelPreference.defaultChoice, .official4b)
        XCTAssertEqual(ReviewModelPreference.allCases.count, 5)
        XCTAssertEqual(ReviewModelPreference.official08b.fixedModel, .qwen3_0_8b)
        XCTAssertEqual(ReviewModelPreference.official4b.fixedModel, .qwen3_4b_official)
        XCTAssertEqual(ReviewModelPreference.uncensored4b.fixedModel, .qwen3_4b)
        XCTAssertEqual(ReviewModelPreference.uncensored08b.fixedModel, .qwen3_0_8b_uncensored)
        XCTAssertNil(ReviewModelPreference.sameAsTranslation.fixedModel)
        // 旧 rawValue 保持兼容：qwen3.5-4b 仍是自由版 4B
        XCTAssertEqual(TranslateTransformerModel(rawValue: "qwen3.5-4b"), .qwen3_4b)
        XCTAssertEqual(TranslateTransformerModel(rawValue: "qwen3.5-4b-official"), .qwen3_4b_official)
        XCTAssertEqual(TranslateTransformerModel(rawValue: "qwen3.5-0.8b-uncensored"), .qwen3_0_8b_uncensored)
        XCTAssertNotEqual(TranslateTransformerModel.qwen3_4b.variant, .official)
        XCTAssertEqual(TranslateTransformerModel.qwen3_4b_official.variant, .official)
        XCTAssertEqual(TranslateTransformerModel.qwen3_0_8b.variant, .official)
        XCTAssertEqual(TranslateTransformerModel.qwen3_0_8b_uncensored.variant, .uncensored)
    }

    @MainActor
    func testReviewAndTranslationSelectionsAreIndependent() {
        let engine = TranslationEngine()
        engine.configure(runMode: .transformer, model: .qwen3_0_8b, policy: .default)
        engine.setReviewPreference(.official4b)
        XCTAssertEqual(engine.reviewModelForTest, .qwen3_4b_official)
        XCTAssertNotEqual(engine.reviewModelForTest, .qwen3_0_8b)
        engine.selectTranslateModel(.qwen3_4b)
        XCTAssertEqual(engine.reviewModelForTest, .qwen3_4b_official)
        XCTAssertEqual(engine.reviewModelForTest, .qwen3_4b_official)
        engine.setReviewPreference(.uncensored08b)
        XCTAssertEqual(engine.reviewModelForTest, .qwen3_0_8b_uncensored)
        engine.setReviewPreference(.sameAsTranslation)
        XCTAssertEqual(engine.reviewModelForTest, .qwen3_4b)
        // 每次切翻译模型都应保留先前复核选择
        engine.setReviewPreference(.official08b)
        engine.selectTranslateModel(.qwen3_0_8b)
        XCTAssertEqual(engine.reviewModelForTest, .qwen3_0_8b)
    }

    func testReviewMissingModelThrowsInsteadOfSilentFallback() async {
        let translator = LocalLLMTranslator(model: .qwen3_0_8b)
        translator.reviewPreferenceProvider = { .uncensored08b }
        let target = translator.preferredReviewTarget()
        if !target.isInstalled {
            do {
                _ = try await translator.review(source: "hello", translation: "你好")
                XCTFail("所选复核模型缺失时必须报错，不能静默换模型")
            } catch {
                XCTAssertTrue("\(error)".contains("所选复核模型未安装"), "错误应明确提示缺失：\(error)")
            }
        } else {
            // 本机意外装了 0.8B 自由版：改用未安装的官方 4B 验证同一路径
            let t2 = LocalLLMTranslator(model: .qwen3_0_8b)
            t2.reviewPreferenceProvider = { .official4b }
            if !t2.preferredReviewTarget().isInstalled {
                do {
                    _ = try await t2.review(source: "hello", translation: "你好")
                    XCTFail("所选复核模型缺失时必须报错")
                } catch {
                    XCTAssertTrue("\(error)".contains("所选复核模型未安装"))
                }
            }
        }
    }

    func testLocalModelFilesRelevantUsesNewReviewPreference() {
        let files = [
            LocalModelFile(kind: .mtTransformer(.qwen3_0_8b), name: "0.8B", role: "翻译", path: "/x", exists: true, bytes: 10),
            LocalModelFile(kind: .mtTransformer(.qwen3_4b_official), name: "4B 官方", role: "翻译", path: "/y", exists: false, bytes: 20),
        ]
        let r = LocalModelFiles.relevant(files, runMode: .transformer, asrTransformer: .qwen3_0_6b,
                                         asrFallback: .senseVoice, mtTransformer: .qwen3_0_8b,
                                         reviewPreference: .official4b)
        XCTAssertTrue(r.contains { $0.kind == .mtTransformer(.qwen3_4b_official) })
        let r2 = LocalModelFiles.relevant(files, runMode: .transformer, asrTransformer: .qwen3_0_6b,
                                          asrFallback: .senseVoice, mtTransformer: .qwen3_0_8b,
                                          reviewPreference: .official08b)
        XCTAssertFalse(r2.contains { $0.kind == .mtTransformer(.qwen3_4b_official) })
    }

    // P1-1：场景预设默认（高精度包 4B 官方 / 标准包 0.8B；自由版包不覆盖官方默认）
    func testScenePresetDefaults() {
        XCTAssertEqual(ModelScenePreset.highFidelity.mtTransformer, .qwen3_4b_official)
        XCTAssertEqual(ModelScenePreset.highFidelity.asrTransformer, .qwen3_1_7b)
        XCTAssertEqual(ModelScenePreset.lightweight.mtTransformer, .qwen3_0_8b)
        XCTAssertEqual(ModelScenePreset.lightweight.asrTransformer, .qwen3_0_6b)
        XCTAssertEqual(ModelScenePreset.highFidelity.reviewPreference, .official4b)
        XCTAssertEqual(ModelScenePreset.highFidelity.reviewBudgetRatio, 0.5)
        XCTAssertEqual(ModelScenePreset.lightweight.reviewBudgetRatio, 0.25)
        XCTAssertEqual(ModelScenePreset.recommended(memoryGB: 16), .highFidelity)
        XCTAssertEqual(ModelScenePreset.recommended(memoryGB: 8), .lightweight)
        XCTAssertEqual(ModelPackCatalog.scenePreset(forPackID: "realtimecap-high-precision"), .highFidelity)
        XCTAssertEqual(ModelPackCatalog.scenePreset(forPackID: "realtimecap-standard"), .lightweight)
        XCTAssertNil(ModelPackCatalog.scenePreset(forPackID: ModelPackCatalog.highPrecisionUncensoredPackID))
        XCTAssertNil(ModelPackCatalog.scenePreset(forPackID: ModelPackCatalog.standardUncensoredPackID))
    }

    // MARK: 模型包校验 / 安装 / 导出

    func testDirectoryPackStageInstallAndChecksumTamper() throws {
        let src = temp.appendingPathComponent("src-pack", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try makeSourcePack(at: src, packID: "test-pack", version: "1.0.0")
        let staged = try makeStagedFromSource(src)
        XCTAssertEqual(staged.manifest.packID, "test-pack")
        let modelsRoot = temp.appendingPathComponent("Models", isDirectory: true)
        let dest = try ModelPackInstaller.install(staged, modelsRoot: modelsRoot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("manifest.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("checksums.sha256").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.appendingPathComponent("models/asr/qwen3-asr-mlx-8bit/weights.safetensors").path))

        // 文件篡改（大小不变）→ SHA-256 不一致
        let tampered = temp.appendingPathComponent("tampered", isDirectory: true)
        try FileManager.default.copyItem(at: src, to: tampered)
        let f = tampered.appendingPathComponent("models/asr/qwen3-asr-mlx-8bit/weights.safetensors")
        try Data("asr-WEIGHTS".utf8).write(to: f)
        XCTAssertThrowsError(try makeStagedFromSource(tampered)) { err in
            XCTAssertTrue("\(err)".contains("SHA-256") || "\(err)".contains("checksum") || "\(err)".contains("不一致"))
        }

        // checksums.sha256 缺失 → 明确报错
        let noChecksum = temp.appendingPathComponent("nocheck", isDirectory: true)
        try FileManager.default.copyItem(at: src, to: noChecksum)
        try FileManager.default.removeItem(at: noChecksum.appendingPathComponent("checksums.sha256"))
        XCTAssertThrowsError(try makeStagedFromSource(noChecksum))
    }

    func testUnsafeSymlinkRejected() throws {
        let src = temp.appendingPathComponent("symlink-pack", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try makeSourcePack(at: src, packID: "sym-pack", version: "1.0.0")
        try FileManager.default.createSymbolicLink(atPath: src.appendingPathComponent("models/leak").path,
                                                   withDestinationPath: "/etc/passwd")
        XCTAssertThrowsError(try makeStagedFromSource(src)) { err in
            XCTAssertTrue("\(err)".contains("符号链接") || "\(err)".contains("路径"))
        }
    }

    func testPlainFolderImportAutoManifestAndASRUncensoredRejected() throws {
        // 单个 ASR 模型文件夹 → 自动补 manifest，packID 来自目录名
        let folder = temp.appendingPathComponent("qwen3-asr-mlx-8bit", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: folder.appendingPathComponent("weights.safetensors"))
        let staged = try makeStagedFromSource(folder)
        XCTAssertEqual(staged.manifest.packID, "qwen3-asr-mlx-8bit")
        XCTAssertTrue(staged.manifest.components.contains { $0.role == .asrTransformer && $0.modelID == ASRTransformerModel.qwen3_0_6b.rawValue })
        XCTAssertEqual(staged.manifest.components.first?.variant, .official)

        // 名称带 abliterated/uncensored 的 ASR 文件夹必须拒绝（ASR 仅官方）
        let bad = temp.appendingPathComponent("qwen3-asr-uncensored", isDirectory: true)
        try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: bad.appendingPathComponent("config.json"))
        XCTAssertThrowsError(try makeStagedFromSource(bad)) { err in
            XCTAssertTrue("\(err)".contains("ASR") || "\(err)".contains("官方") || "\(err)".contains("自由版"))
        }
    }

    func testExportThenImportRoundTripZip() throws {
        let srcA = temp.appendingPathComponent("export-asr", isDirectory: true)
        let srcB = temp.appendingPathComponent("export-mt", isDirectory: true)
        try FileManager.default.createDirectory(at: srcA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: srcB, withIntermediateDirectories: true)
        try Data("asr-data".utf8).write(to: srcA.appendingPathComponent("weights.safetensors"))
        try Data("mt-data".utf8).write(to: srcB.appendingPathComponent("Qwen3.5-0.8B-Q4_K_M.gguf"))
        let req = ModelPackExportRequest(
            packID: "export-roundtrip", version: "1.0.0", displayName: "导出往返测试", summary: "test",
            minMemoryGB: 8, supportedLanguages: ["zh", "en"], variant: .official, tags: [.standard],
            sources: [
                .init(localURL: srcA, relativePath: "models/asr/qwen3-asr-mlx-8bit",
                      component: ModelPackComponent(id: "asr", role: .asrTransformer,
                                                    modelID: ASRTransformerModel.qwen3_0_6b.rawValue,
                                                    name: "Qwen3-ASR 0.6B", variant: .official,
                                                    sizeBytes: 0, supportedLanguages: ["zh", "en"],
                                                    relativePath: "models/asr/qwen3-asr-mlx-8bit", minMemoryGB: 8)),
                .init(localURL: srcB, relativePath: "models/mt/qwen3.5-0.8b",
                      component: ModelPackComponent(id: "mt", role: .translation,
                                                    modelID: TranslateTransformerModel.qwen3_0_8b.rawValue,
                                                    name: "Qwen3.5 0.8B", variant: .official,
                                                    sizeBytes: 0, supportedLanguages: ["zh", "en"],
                                                    relativePath: "models/mt/qwen3.5-0.8b", minMemoryGB: 4)),
            ])
        let dest = temp.appendingPathComponent("export-roundtrip.rtmodelpack")
        var seenProgress: [Double] = []
        let manifest = try ModelPackExporter.export(req, to: dest) { p in seenProgress.append(p) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: dest.path))
        XCTAssertEqual(manifest.packID, "export-roundtrip")
        XCTAssertEqual(manifest.files.count, 2)
        XCTAssertFalse(seenProgress.isEmpty)

        let staged = try makeStagedFromSource(dest)
        XCTAssertEqual(staged.manifest.packID, "export-roundtrip")
        XCTAssertEqual(staged.manifest.files.count, 2)
    }

    func testExtraUndeclaredFileRejected() throws {
        let src = temp.appendingPathComponent("extra-pack", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        try makeSourcePack(at: src, packID: "extra-pack", version: "1.0.0")
        try Data("sneaky".utf8).write(to: src.appendingPathComponent("models/asr/extra.bin"))
        XCTAssertThrowsError(try makeStagedFromSource(src))
    }

    // MARK: ModelPackStore（@MainActor）

    @MainActor
    func testStoreInstallMultipleVersionsRollbackRemoveAndHistory() async throws {
        let support = temp.appendingPathComponent("support", isDirectory: true)
        let store = ModelPackStore(appSupportRoot: support, includeLegacy: false)
        XCTAssertFalse(store.hasAnyInstalledModel)

        let v1 = temp.appendingPathComponent("src-v1", isDirectory: true)
        let v2 = temp.appendingPathComponent("src-v2", isDirectory: true)
        try FileManager.default.createDirectory(at: v1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: v2, withIntermediateDirectories: true)
        try makeSourcePack(at: v1, packID: "multi-pack", version: "1.0.0", asrBytes: "asr-v1", mtBytes: "mt-v1")
        try makeSourcePack(at: v2, packID: "multi-pack", version: "1.2.0", asrBytes: "asr-v2-long", mtBytes: "mt-v2-long")

        let ok1 = await store.importPackage(from: v1, action: "导入")
        XCTAssertTrue(ok1, "v1 导入失败：\(store.phase)")
        let ok2 = await store.importPackage(from: v2, action: "导入")
        XCTAssertTrue(ok2, "v2 导入失败：\(store.phase)")
        XCTAssertEqual(store.installedPacks.count, 2)
        XCTAssertTrue(store.hasAnyInstalledModel)
        XCTAssertEqual(store.activeVersion(packID: "multi-pack"), "1.2.0")
        XCTAssertTrue(store.canRollback(packID: "multi-pack"))

        // 回滚到上一版本 1.0.0
        let rb = await store.rollback(packID: "multi-pack")
        XCTAssertTrue(rb)
        XCTAssertEqual(store.activeVersion(packID: "multi-pack"), "1.0.0")
        XCTAssertTrue(store.history.contains { $0.action == "回滚" })

        // 设为默认：回调落到真实选择
        let row = store.assetRows.first { $0.role == .translation && $0.isInstalled && $0.modelID == TranslateTransformerModel.qwen3_0_8b.rawValue }
        XCTAssertNotNil(row)
        var applied: ModelAssetRow?
        store.applyDefaultHandler = { applied = $0 }
        XCTAssertTrue(store.setDefault(row!))
        XCTAssertEqual(applied?.role, .translation)
        XCTAssertTrue(store.history.contains { $0.action == "设为默认" })

        // 运行中禁止移除 / 回滚 / 下载
        store.isRunningProvider = { true }
        let deny = await store.removePack(packID: "multi-pack", version: "1.0.0")
        XCTAssertFalse(deny)
        XCTAssertTrue(store.phase.message?.contains("运行中") == true || store.phase.message?.contains("停止") == true)
        store.isRunningProvider = { false }

        // 移除其中一个版本，另一个版本保留
        let rm = await store.removePack(packID: "multi-pack", version: "1.2.0")
        XCTAssertTrue(rm)
        XCTAssertEqual(store.installedPacks.count, 1)
        XCTAssertTrue(store.history.contains { $0.action == "移除" })

        // 历史倒序，最新在前
        XCTAssertEqual(store.history.first?.action, "移除")
    }

    @MainActor
    func testFallbackPackIsFallbackOnlyAndNotRemovable() async throws {
        let support = temp.appendingPathComponent("support-fb", isDirectory: true)
        let store = ModelPackStore(appSupportRoot: support, includeLegacy: false)
        let ok = await store.installFallbackPack()
        XCTAssertTrue(ok)
        XCTAssertTrue(store.hasAnyInstalledModel)
        XCTAssertTrue(store.isPackInstalled(store.builtInPacks.first { $0.kind == .fallback }!))
        let warn = await store.removePack(packID: ModelPackCatalog.fallbackPackID, version: "1.0.0")
        XCTAssertFalse(warn)
    }

    @MainActor
    func testBuiltInCatalogMatchesModelStrategy() {
        let packs = ModelPackCatalog.builtInPacks()
        XCTAssertEqual(packs.count, 5)
        let standard = packs.first { $0.kind == .standard }!
        let high = packs.first { $0.kind == .highPrecision }!
        let standardUncensored = packs.first { $0.id == ModelPackCatalog.standardUncensoredPackID }!
        let highPrecisionUncensored = packs.first { $0.id == ModelPackCatalog.highPrecisionUncensoredPackID }!
        let fallback = packs.first { $0.kind == .fallback }!
        XCTAssertEqual(packs.filter { $0.kind == .uncensored }.count, 2)
        XCTAssertTrue(standard.isRecommended)
        XCTAssertEqual(standard.manifest.variant, .official)
        XCTAssertEqual(standard.manifest.displayName, "标准包")
        XCTAssertEqual(high.manifest.variant, .official)
        XCTAssertEqual(high.manifest.displayName, "高精度包")
        XCTAssertEqual(standardUncensored.manifest.displayName, "标准包自由版")
        XCTAssertEqual(highPrecisionUncensored.manifest.displayName, "高精度包自由版")
        for p in [standardUncensored, highPrecisionUncensored] {
            XCTAssertEqual(p.kind, .uncensored)
            XCTAssertEqual(p.manifest.variant, .uncensored)
            XCTAssertFalse(p.manifest.components.contains { $0.role == .asrTransformer || $0.role == .asrFallback })
        }
        XCTAssertTrue(standardUncensored.manifest.components.contains {
            $0.role == .translation && $0.modelID == TranslateTransformerModel.qwen3_0_8b_uncensored.rawValue && $0.variant == .uncensored
        })
        XCTAssertTrue(highPrecisionUncensored.manifest.components.contains {
            $0.role == .translation && $0.modelID == TranslateTransformerModel.qwen3_4b.rawValue && $0.variant == .uncensored
        })
        XCTAssertFalse(fallback.manifest.components.contains { $0.role == .translation })
        for p in packs {
            XCTAssertNoThrow(try p.manifest.validate(), "内置包清单必须合法：\(p.id)")
            XCTAssertFalse(p.manifest.components.contains { ($0.role == .asrTransformer || $0.role == .asrFallback) && $0.variant != .official })
        }
        XCTAssertTrue(standard.manifest.components.contains { $0.role == .asrTransformer && $0.modelID == ASRTransformerModel.qwen3_0_6b.rawValue })
        XCTAssertTrue(standard.manifest.components.contains { $0.role == .translation && $0.modelID == TranslateTransformerModel.qwen3_0_8b.rawValue })
        XCTAssertTrue(high.manifest.components.contains { $0.role == .translation && $0.modelID == TranslateTransformerModel.qwen3_4b_official.rawValue })
    }

    func testDownloadURLReadsModelsLinkJSON() throws {
        let key = ModelLinksConfigLoader.envKey
        let saved = ProcessInfo.processInfo.environment[key]
        defer {
            if let saved { setenv(key, saved, 1) } else { unsetenv(key) }
        }
        let cfgDir = temp.appendingPathComponent("cfg", isDirectory: true)
        try FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
        let cfg = cfgDir.appendingPathComponent("models_link.json")
        let packs = ModelPackCatalog.builtInPacks()
        let standard = packs.first { $0.kind == .standard }!
        let standardUncensored = packs.first { $0.id == ModelPackCatalog.standardUncensoredPackID }!
        let highUncensored = packs.first { $0.id == ModelPackCatalog.highPrecisionUncensoredPackID }!

        let absolutePack = temp.appendingPathComponent("packs/standard.rtmodelpack")
        try FileManager.default.createDirectory(at: absolutePack.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("pack".utf8).write(to: absolutePack)

        try """
        {
          "schemaVersion": 1,
          "models": {
            "realtimecap-standard": "https://example.com/models/realtimecap-standard.rtmodelpack?token=abc",
            "realtimecap-standard-uncensored": "../packs/standard.rtmodelpack",
            "realtimecap-high-precision-uncensored": "~/Library/Application Support/RealtimeCap/ModelPackSources/high.rtmodelpack",
            "realtimecap-high-precision": ""
          }
        }
        """.write(to: cfg, atomically: true, encoding: .utf8)
        setenv(key, cfg.path, 1)

        XCTAssertEqual(ModelPackCatalog.downloadURL(for: standard)?.absoluteString,
                       "https://example.com/models/realtimecap-standard.rtmodelpack?token=abc")
        XCTAssertEqual(ModelPackCatalog.downloadLink(for: standardUncensored).url?.standardizedFileURL.path,
                       absolutePack.standardizedFileURL.path,
                       "相对路径应按 models_link.json 所在目录解析")
        XCTAssertEqual(ModelPackCatalog.downloadLink(for: highUncensored).url?.standardizedFileURL.path,
                       URL(fileURLWithPath: (NSHomeDirectory() as NSString)
                           .appendingPathComponent("Library/Application Support/RealtimeCap/ModelPackSources/high.rtmodelpack")).standardizedFileURL.path,
                       "~/ 路径应展开为用户主目录")
        let high = packs.first { $0.id == "realtimecap-high-precision" }!
        XCTAssertEqual(ModelPackCatalog.downloadLink(for: high), .emptyEntry("realtimecap-high-precision"))
        let fallback = packs.first { $0.kind == .fallback }!
        XCTAssertEqual(ModelPackCatalog.downloadLink(for: fallback), .missingEntry("realtimecap-fallback"))

        // 下载时重新读取：改文件后无需重启/重新构造清单即可拿到新链接
        try """
        {"schemaVersion":1,"models":{"realtimecap-standard":"https://mirror.example.com/standard.rtmodelpack"}}
        """.write(to: cfg, atomically: true, encoding: .utf8)
        XCTAssertEqual(ModelPackCatalog.downloadURL(for: standard)?.absoluteString,
                       "https://mirror.example.com/standard.rtmodelpack")

        // 配置损坏 / 版本不支持 / 链接非法都明确返回具体原因，不静默变成别的源
        try "not json".write(to: cfg, atomically: true, encoding: .utf8)
        guard case .invalidConfig = ModelPackCatalog.downloadLink(for: standard) else {
            return XCTFail("坏 JSON 应返回 invalidConfig")
        }
        try """
        {"schemaVersion":2,"models":{"realtimecap-standard":"https://example.com/a.rtmodelpack"}}
        """.write(to: cfg, atomically: true, encoding: .utf8)
        guard case .invalidConfig = ModelPackCatalog.downloadLink(for: standard) else {
            return XCTFail("不支持的 schemaVersion 应返回 invalidConfig")
        }
        try """
        {"schemaVersion":1,"models":{"realtimecap-standard":"not-a-url-or-path://x"}}
        """.write(to: cfg, atomically: true, encoding: .utf8)
        guard case .invalidURL = ModelPackCatalog.downloadLink(for: standard) else {
            return XCTFail("非法链接应返回 invalidURL")
        }
    }

    func testBundledModelsLinkJSONExistsAndCoversBuiltInPacks() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let url = root.appendingPathComponent("Resources/models_link.json")
        let data = try Data(contentsOf: url)
        let config = try JSONDecoder().decode(ModelsLinkConfig.self, from: data)
        XCTAssertEqual(config.schemaVersion, ModelLinksConfigLoader.supportedSchemaVersion)
        for pack in ModelPackCatalog.builtInPacks() {
            XCTAssertNotNil(config.models[pack.id], "内置模型包 \(pack.id) 必须在 models_link.json 中有条目")
        }
        // 除仅兜底包外，所有内置模型包都必须配置真实可用来源（字符串归档或 files 多文件），且不能指向本机 home 路径。
        for pack in ModelPackCatalog.builtInPacks() where pack.kind != .fallback {
            XCTAssertTrue(config.models[pack.id]?.isRealRemoteSource ?? false, "\(pack.id) 必须配置公网下载链接")
        }
        let text = String(data: data, encoding: .utf8) ?? ""
        XCTAssertFalse(text.contains("~/Library"), "models_link.json 不得指向本机 Application Support")
        XCTAssertFalse(text.contains("/Users/"), "models_link.json 不得指向本机绝对路径")
        XCTAssertFalse(text.contains("file://"), "models_link.json 不得指向本机文件")
    }

    func testDownloadLinkSupportsMultiFileConfig() throws {
        let key = ModelLinksConfigLoader.envKey
        let saved = ProcessInfo.processInfo.environment[key]
        defer {
            if let saved { setenv(key, saved, 1) } else { unsetenv(key) }
        }
        let cfgDir = temp.appendingPathComponent("multi-cfg", isDirectory: true)
        try FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
        let cfg = cfgDir.appendingPathComponent("models_link.json")
        try """
        {
          "schemaVersion": 1,
          "models": {
            "realtimecap-standard": {
              "files": {
                "models/asr/qwen3-asr-mlx-8bit/weights.safetensors": "https://example.com/a/weights.safetensors",
                "models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf": "../packs/model.gguf"
              }
            },
            "realtimecap-high-precision": {
              "files": {"../evil": "https://example.com/x"}
            },
            "realtimecap-standard-uncensored": {
              "files": {"models/a/weights": "bad-scheme://x"}
            },
            "realtimecap-high-precision-uncensored": {
              "files": {}
            }
          }
        }
        """.write(to: cfg, atomically: true, encoding: .utf8)
        setenv(key, cfg.path, 1)
        let packs = ModelPackCatalog.builtInPacks()
        let standard = packs.first { $0.kind == .standard }!
        let files = try XCTUnwrap(ModelPackCatalog.downloadLink(for: standard).files)
        XCTAssertEqual(files.map(\.path), [
            "models/asr/qwen3-asr-mlx-8bit/weights.safetensors",
            "models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf",
        ])
        XCTAssertEqual(files[0].url.absoluteString, "https://example.com/a/weights.safetensors")
        XCTAssertEqual(files[1].url.standardizedFileURL.path,
                       temp.appendingPathComponent("packs/model.gguf").standardizedFileURL.path)
        let high = packs.first { $0.id == "realtimecap-high-precision" }!
        guard case .invalidConfig = ModelPackCatalog.downloadLink(for: high) else {
            return XCTFail("越界文件路径必须拒绝")
        }
        let unc = packs.first { $0.id == ModelPackCatalog.standardUncensoredPackID }!
        guard case .invalidURL = ModelPackCatalog.downloadLink(for: unc) else {
            return XCTFail("非法链接必须拒绝")
        }
        let unc4 = packs.first { $0.id == ModelPackCatalog.highPrecisionUncensoredPackID }!
        XCTAssertEqual(ModelPackCatalog.downloadLink(for: unc4), .emptyEntry(unc4.id))
    }

    @MainActor
    func testDownloadBuiltInFilesDownloadsBuildsManifestAndInstalls() async throws {
        let key = ModelLinksConfigLoader.envKey
        let saved = ProcessInfo.processInfo.environment[key]
        defer {
            if let saved { setenv(key, saved, 1) } else { unsetenv(key) }
        }
        let cfgDir = temp.appendingPathComponent("download-cfg", isDirectory: true)
        let srcDir = temp.appendingPathComponent("public-src", isDirectory: true)
        try FileManager.default.createDirectory(at: cfgDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        let asrData = Data("fake-mlx-weights".utf8)
        let mtData = Data("fake-gguf-weights".utf8)
        let asrSrc = srcDir.appendingPathComponent("weights.safetensors")
        let mtSrc = srcDir.appendingPathComponent("model.gguf")
        try asrData.write(to: asrSrc); try mtData.write(to: mtSrc)

        let cfg = cfgDir.appendingPathComponent("models_link.json")
        try """
        {
          "schemaVersion": 1,
          "models": {
            "realtimecap-standard": {
              "files": {
                "models/asr/qwen3-asr-mlx-8bit/weights.safetensors": "\(asrSrc.absoluteString)",
                "models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf": "\(mtSrc.absoluteString)"
              }
            }
          }
        }
        """.write(to: cfg, atomically: true, encoding: .utf8)
        setenv(key, cfg.path, 1)

        let support = temp.appendingPathComponent("support-files-dl", isDirectory: true)
        let store = ModelPackStore(appSupportRoot: support, includeLegacy: false)
        let standard = store.builtInPacks.first { $0.kind == .standard }!
        let ok = await store.downloadBuiltIn(standard)
        XCTAssertTrue(ok, "多文件下载应成功：\(store.phase)")
        XCTAssertTrue(store.isPackInstalled(standard))
        let root = store.modelsRoot.appendingPathComponent("realtimecap-standard/1.0.0", isDirectory: true)
        let installedAsr = root.appendingPathComponent("models/asr/qwen3-asr-mlx-8bit/weights.safetensors")
        let installedMt = root.appendingPathComponent("models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf")
        XCTAssertEqual(try Data(contentsOf: installedAsr), asrData)
        XCTAssertEqual(try Data(contentsOf: installedMt), mtData)
        let manifest = try JSONDecoder().decode(ModelPackManifest.self,
                                                from: Data(contentsOf: root.appendingPathComponent("manifest.json")))
        XCTAssertEqual(manifest.files.map(\.path), [
            "models/asr/qwen3-asr-mlx-8bit/weights.safetensors",
            "models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf",
        ])
        XCTAssertEqual(manifest.files[0].sha256, sha(asrData))
        XCTAssertEqual(manifest.files[1].sha256, sha(mtData))
        XCTAssertEqual(manifest.totalSize, Int64(asrData.count + mtData.count))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("checksums.sha256").path))
        XCTAssertNil(store.downloadProgress(for: standard.id))

        // 缺文件时明确失败且不能留在已安装状态
        let support2 = temp.appendingPathComponent("support-files-dl-fail", isDirectory: true)
        let store2 = ModelPackStore(appSupportRoot: support2, includeLegacy: false)
        try """
        {"schemaVersion":1,"models":{"realtimecap-standard":{"files":{
          "models/asr/qwen3-asr-mlx-8bit/weights.safetensors": "\(temp.appendingPathComponent("missing.bin").absoluteString)"
        }}}}
        """.write(to: cfg, atomically: true, encoding: .utf8)
        let ok2 = await store2.downloadBuiltIn(standard)
        XCTAssertFalse(ok2)
        XCTAssertFalse(store2.isPackInstalled(standard))
        if case .failed(let msg) = store2.phase {
            XCTAssertFalse(msg.isEmpty)
        } else {
            XCTFail("缺文件应为 failed")
        }
    }

    @MainActor
    func testBuiltInDownloadWithoutSourceFailsExplicitly() async throws {
        let key = ModelLinksConfigLoader.envKey
        let saved = ProcessInfo.processInfo.environment[key]
        defer {
            if let saved { setenv(key, saved, 1) } else { unsetenv(key) }
        }
        setenv(key, temp.appendingPathComponent("missing-models_link.json").path, 1)
        let support = temp.appendingPathComponent("support-dl", isDirectory: true)
        let store = ModelPackStore(appSupportRoot: support, includeLegacy: false)
        let standard = store.builtInPacks.first { $0.kind == .standard }!
        let ok = await store.downloadBuiltIn(standard)
        XCTAssertFalse(ok)
        XCTAssertTrue(store.history.first?.success == false)
        if case .failed(let msg) = store.phase {
            XCTAssertTrue(msg.contains("models_link.json") || msg.contains("配置"), "应明确指出 models_link.json 未配置：\(msg)")
        } else {
            XCTFail("未配置下载源时应为 failed 状态")
        }
    }
    // MARK: 验收补充：首次启动分支 / 旧目录兼容 / 仅兜底切换 / 运行时随包装

    @MainActor
    func testOnboardingDecisionInputsAndDismissedFlag() {
        let support = temp.appendingPathComponent("support-onboard-\(UUID().uuidString)", isDirectory: true)
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: ModelPackStore.dismissKey)
        defer {
            if let saved { defaults.set(saved, forKey: ModelPackStore.dismissKey) }
            else { defaults.removeObject(forKey: ModelPackStore.dismissKey) }
        }
        defaults.removeObject(forKey: ModelPackStore.dismissKey)
        let fresh = ModelPackStore(appSupportRoot: support, includeLegacy: false)
        XCTAssertFalse(fresh.hasAnyInstalledModel)
        XCTAssertFalse(fresh.dismissedOnboarding)
        fresh.dismissedOnboarding = true
        let reloaded = ModelPackStore(appSupportRoot: support, includeLegacy: false)
        XCTAssertTrue(reloaded.dismissedOnboarding)
    }

    func testLegacyAssetsDirectoryStillDiscoveredAndReadOnly() throws {
        try XCTSkipIf(ProcessInfo.processInfo.environment["RTCAP_ASSETS_DIR"] != nil,
                      "环境已指定 RTCAP_ASSETS_DIR，避免覆盖真实搜索顺序")
        let root = temp.appendingPathComponent("legacy-assets", isDirectory: true)
        let asrDir = root.appendingPathComponent("models/asr/qwen3-asr-mlx-8bit", isDirectory: true)
        let mtFile = root.appendingPathComponent("models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf")
        try FileManager.default.createDirectory(at: asrDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mtFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("asr".utf8).write(to: asrDir.appendingPathComponent("weights.safetensors"))
        try Data("gguf".utf8).write(to: mtFile)
        let defaults = UserDefaults.standard
        let oldAssets = defaults.string(forKey: "assetsDir")
        defaults.set(root.path, forKey: "assetsDir")
        defer {
            if let oldAssets { defaults.set(oldAssets, forKey: "assetsDir") }
            else { defaults.removeObject(forKey: "assetsDir") }
        }
        XCTAssertEqual(RuntimePaths.speechModelDirectory(named: ASRTransformerModel.qwen3_0_6b.dirName)?.resolvingSymlinksInPath().path,
                       asrDir.resolvingSymlinksInPath().path)
        XCTAssertEqual(RuntimePaths.translateModelFileURL(relativePath: LocalLLMTranslator.modelFile(for: .qwen3_0_8b))?.resolvingSymlinksInPath().path,
                       mtFile.resolvingSymlinksInPath().path)
        let scanned = LocalModelFiles.scan()
        XCTAssertTrue(scanned.contains { $0.kind == .asrTransformer(.qwen3_0_6b) && $0.exists })
        XCTAssertTrue(scanned.contains { $0.kind == .mtTransformer(.qwen3_0_8b) && $0.exists })
        let legacy = ModelPackScan.legacyPack()
        XCTAssertEqual(legacy?.source, "本机模型（兼容）")
        XCTAssertTrue(legacy?.manifest.components.contains { $0.modelID == ASRTransformerModel.qwen3_0_6b.rawValue } == true)
        XCTAssertTrue(legacy?.manifest.components.contains { $0.modelID == TranslateTransformerModel.qwen3_0_8b.rawValue } == true)
        // 只读：旧文件不被移动或删除
        XCTAssertTrue(FileManager.default.fileExists(atPath: asrDir.appendingPathComponent("weights.safetensors").path))
    }

    func testLocalModelFileIDsUniqueAndIndependentOfMissingPath() {
        let files = LocalModelFiles.scan()
        XCTAssertEqual(files.count, Set(files.map(\.id)).count, "每个模型文件行必须有唯一 id，缺失模型不能因 path 为空复用同一 id")
        let missing = files.filter { !$0.exists }
        XCTAssertEqual(missing.count, Set(missing.map(\.id)).count, "多个缺失模型的行 id 也应唯一")
        for f in files {
            XCTAssertFalse(f.id.isEmpty)
        }
        // 同一模型的 path 有无变化都不改变身份
        let a = LocalModelFile(kind: .mtTransformer(.qwen3_4b_official), name: "4B 官方", role: "翻译", path: "", exists: false, bytes: 0)
        let b = LocalModelFile(kind: .mtTransformer(.qwen3_4b_official), name: "4B 官方", role: "翻译", path: "/x/y.gguf", exists: true, bytes: 1)
        XCTAssertEqual(a.id, b.id)
        let c = LocalModelFile(kind: .mtTransformer(.qwen3_0_8b_uncensored), name: "0.8B 自由版", role: "翻译", path: "", exists: false, bytes: 0)
        XCTAssertNotEqual(a.id, c.id)
    }

    @MainActor
    func testFallbackActivationSwitchesHandlerAndGuardsRunning() async throws {
        let support = temp.appendingPathComponent("support-fb-act-\(UUID().uuidString)", isDirectory: true)
        let store = ModelPackStore(appSupportRoot: support, includeLegacy: false)
        var called = 0
        store.activateFallbackHandler = { called += 1 }
        let ok = await store.installFallbackPack()
        XCTAssertTrue(ok)
        XCTAssertEqual(called, 1, "安装仅兜底包后应立即切到仅兜底模式")
        XCTAssertTrue(store.activateFallbackMode())
        XCTAssertEqual(called, 2)
        store.isRunningProvider = { true }
        XCTAssertFalse(store.activateFallbackMode(), "运行中禁止切换仅兜底模式")
        XCTAssertEqual(called, 2)
    }

    func testRuntimeInPackInstallsToRuntimeRoot() throws {
        let src = temp.appendingPathComponent("runtime-pack", isDirectory: true)
        let support = temp.appendingPathComponent("support-rt-\(UUID().uuidString)", isDirectory: true)
        let modelsRoot = support.appendingPathComponent("Models", isDirectory: true)
        let fs = FileManager.default
        try fs.createDirectory(at: src.appendingPathComponent("models/mt/qwen3.5-0.8b", isDirectory: true),
                               withIntermediateDirectories: true)
        try fs.createDirectory(at: src.appendingPathComponent("runtime/python/bin", isDirectory: true),
                               withIntermediateDirectories: true)
        let ggufData = Data("gguf".utf8), pyData = Data("#!/bin/sh\n".utf8)
        try ggufData.write(to: src.appendingPathComponent("models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf"))
        try pyData.write(to: src.appendingPathComponent("runtime/python/bin/python3.12"))
        let component = ModelPackComponent(id: "mt", role: .translation, modelID: TranslateTransformerModel.qwen3_0_8b.rawValue,
                                           name: "Qwen3.5 0.8B", variant: .official, sizeBytes: Int64(ggufData.count),
                                           license: "Qwen License", relativePath: "models/mt/qwen3.5-0.8b", minMemoryGB: 4)
        let rt = ModelPackComponent(id: "runtime", role: .runtime, modelID: "python", name: "运行时", variant: .official,
                                    sizeBytes: Int64(pyData.count), license: "PSF", relativePath: "runtime/python")
        let files = [
            ModelPackFile(path: "models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf", bytes: Int64(ggufData.count), sha256: sha(ggufData)),
            ModelPackFile(path: "runtime/python/bin/python3.12", bytes: Int64(pyData.count), sha256: sha(pyData)),
        ]
        let manifest = ModelPackManifest(packID: "rt-pack", version: "1.0.0", displayName: "带运行时包",
                                         summary: "test", components: [component, rt], files: files,
                                         totalSize: Int64(ggufData.count + pyData.count), minMemoryGB: 8,
                                         supportedLanguages: ["zh"], license: "Qwen License", tags: [.highPrecision], variant: .official)
        try ModelPackInstaller.writeManifestAndChecksums(manifest, in: src)
        let work = temp.appendingPathComponent("rt-work-\(UUID().uuidString)", isDirectory: true)
        let staged = try ModelPackInstaller.stage(source: src, workRoot: work)
        let dest = try ModelPackInstaller.install(staged, modelsRoot: modelsRoot)
        XCTAssertTrue(fs.fileExists(atPath: dest.appendingPathComponent("models/mt/qwen3.5-0.8b/Qwen3.5-0.8B-Q4_K_M.gguf").path))
        XCTAssertTrue(fs.fileExists(atPath: support.appendingPathComponent("Runtime/rt-pack-1.0.0/python/bin/python3.12").path))
    }
    func testOfflineAssetFormatterZeroShowsZero() {
        XCTAssertEqual(OfflineAssetFormatter.bytes(0), "0 KB")
        XCTAssertEqual(OfflineAssetFormatter.bytes(-1), "0 KB")
    }

    func testExportDereferencesInternalSymlinksAndRejectsEscaping() throws {
        let fm = FileManager.default
        let tag = UUID().uuidString
        let src = temp.appendingPathComponent("export-src-\(tag)", isDirectory: true)
        let sub = src.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: src.appendingPathComponent("file.txt"))
        try Data("inner".utf8).write(to: sub.appendingPathComponent("inner.txt"))
        try fm.createSymbolicLink(at: src.appendingPathComponent("link.txt"), withDestinationURL: src.appendingPathComponent("file.txt"))
        try fm.createSymbolicLink(at: src.appendingPathComponent("subLink"), withDestinationURL: sub)
        let component = ModelPackComponent(id: "mt", role: .translation,
                                           modelID: TranslateTransformerModel.qwen3_0_8b.rawValue,
                                           name: "测试模型", variant: .official, sizeBytes: 0,
                                           license: "Apache-2.0", relativePath: "models/mt/test", minMemoryGB: 4)
        let req = ModelPackExportRequest(packID: "symlink-pack", version: "1.0.0", displayName: "符号链接测试",
                                         summary: "test", minMemoryGB: 4, supportedLanguages: ["zh"],
                                         variant: .official, tags: [.standard],
                                         sources: [.init(localURL: src, relativePath: "models/mt/test", component: component)])
        let dest = temp.appendingPathComponent("export-out-\(tag).rtmodelpack")
        let manifest = try ModelPackExporter.export(req, to: dest)
        let paths = Set(manifest.files.map(\.path))
        XCTAssertTrue(paths.contains("models/mt/test/file.txt"))
        XCTAssertTrue(paths.contains("models/mt/test/link.txt"), "内部文件符号链接应解引用为真实文件")
        XCTAssertTrue(paths.contains("models/mt/test/sub/inner.txt"))
        XCTAssertTrue(paths.contains("models/mt/test/subLink/inner.txt"), "内部目录符号链接应解引用为真实目录")
        let unpack = temp.appendingPathComponent("export-unpack-\(tag)", isDirectory: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-x", "-k", dest.path, unpack.path]
        try p.run(); p.waitUntilExit()
        XCTAssertEqual(p.terminationStatus, 0)
        let linkURL = unpack.appendingPathComponent("pack/models/mt/test/link.txt")
        let isLink = (try linkURL.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true
        XCTAssertFalse(isLink, "离线包内不得包含符号链接")
        XCTAssertEqual(try String(contentsOf: linkURL, encoding: .utf8), "hello")
        XCTAssertEqual(try String(contentsOf: unpack.appendingPathComponent("pack/models/mt/test/subLink/inner.txt"), encoding: .utf8), "inner")

        // 指向源根外部的符号链接必须拒绝，不得把外部文件带进包
        let outside = temp.appendingPathComponent("outside-\(tag).txt")
        try Data("secret".utf8).write(to: outside)
        let badSrc = temp.appendingPathComponent("export-bad-\(tag)", isDirectory: true)
        try fm.createDirectory(at: badSrc, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: badSrc.appendingPathComponent("escape.txt"), withDestinationURL: outside)
        let badReq = ModelPackExportRequest(packID: "symlink-bad", version: "1.0.0", displayName: "坏包",
                                            summary: "test", minMemoryGB: 4, supportedLanguages: ["zh"],
                                            variant: .official, tags: [.standard],
                                            sources: [.init(localURL: badSrc, relativePath: "models/mt/bad", component: component)])
        let badDest = temp.appendingPathComponent("export-bad-\(tag).rtmodelpack")
        XCTAssertThrowsError(try ModelPackExporter.export(badReq, to: badDest))
        XCTAssertFalse(fm.fileExists(atPath: badDest.path))
    }

}

private extension ModelsLinkEntry {
    var isRealRemoteSource: Bool {
        switch self {
        case .archive(let raw):
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return s.hasPrefix("https://") || s.hasPrefix("http://")
        case .files(let map):
            return !map.isEmpty && map.values.allSatisfy {
                let s = $0.trimmingCharacters(in: .whitespacesAndNewlines)
                return s.hasPrefix("https://") || s.hasPrefix("http://")
            }
        }
    }
}

private extension TranslationEngine {
    /// 测试用只读访问器：当前复核模型解析结果。
    var reviewModelForTest: TranslateTransformerModel { activeReviewModel }
}
