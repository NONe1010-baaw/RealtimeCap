#!/usr/bin/env python3
"""构建 RealtimeCap 内置模型包的离线下载源（.rtmodelpack）。

产物与 Sources/RTPipeline/ModelPackCatalog.swift 中内置包 ID/版本一致：
  ~/Library/Application Support/RealtimeCap/ModelPackSources/realtimecap-standard.rtmodelpack
  ~/Library/Application Support/RealtimeCap/ModelPackSources/realtimecap-high-precision.rtmodelpack
  ~/Library/Application Support/RealtimeCap/ModelPackSources/realtimecap-standard-uncensored.rtmodelpack
  ~/Library/Application Support/RealtimeCap/ModelPackSources/realtimecap-high-precision-uncensored.rtmodelpack

模型源优先读取 ~/Library/Application Support/RealtimeCap/Models 下已安装的模型包，
兼容旧仓库 models/ 目录（两者都没找到才报错）。

包格式：zip（顶层 pack/）包含 manifest.json、checksums.sha256、models/asr/...、models/mt/...
标准包/高精度包使用官方模型；标准包无审查版/高精度包无审查版仅含翻译/复核模型（识别仍为官方）。
默认只构建两个无审查版下载源，标准包/高精度包需用 --only 显式指定。校验阶段严格按 ModelPackInstaller 的规则（manifest、文件哈希/大小、路径）。
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import time
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
APP_SUPPORT = Path.home() / "Library" / "Application Support" / "RealtimeCap"
DEFAULT_OUT = APP_SUPPORT / "ModelPackSources"
CHUNK = 1024 * 1024


def model_source_dir(rel: str) -> Path:
    """按默认模型目录（AppSupport/Models 已安装包）→ 仓库 models/ 的顺序查找模型源目录。"""
    candidates = []
    models_root = APP_SUPPORT / "Models"
    if models_root.exists():
        # Models/<packID>/<version>/models/... 与 Models/<packID>/models/... 两种层级
        for manifest in sorted(models_root.glob("*/*/manifest.json")) + sorted(models_root.glob("*/manifest.json")):
            pack_root = manifest.parent
            candidates.append(pack_root / rel)
        candidates.append(models_root / rel)
    candidates.append(ROOT / rel)
    for p in candidates:
        if p.exists():
            return p
    raise FileNotFoundError(f"缺少模型目录：{rel}（已查找 AppSupport/Models 与仓库 models/）")

PACKS = {
    "standard": {
        "packID": "realtimecap-standard",
        "version": "1.0.0",
        "displayName": "标准包",
        "summary": "Qwen3-ASR 0.6B 官方 + Qwen3.5 0.8B 官方 · 适合大多数 Mac",
        "minMemoryGB": 8,
        "supportedLanguages": ["zh", "en", "ja", "ko", "yue", "multi"],
        "tags": ["standard", "fast"],
        "variant": "official",
        "license": "Apache-2.0 / Qwen License",
        "sources": [
            {
                "local": "models/asr/qwen3-asr-mlx-8bit",
                "rel": "models/asr/qwen3-asr-mlx-8bit",
                "component": {
                    "id": "asr-qwen3-asr-0.6b",
                    "role": "asr-transformer",
                    "modelID": "qwen3-asr-0.6b",
                    "name": "Qwen3-ASR 0.6B",
                    "variant": "official",
                    "required": True,
                    "supportedLanguages": ["zh", "en", "ja", "ko", "yue", "multi"],
                    "tags": ["standard", "fast"],
                    "license": "Apache-2.0",
                    "relativePath": "models/asr/qwen3-asr-mlx-8bit",
                    "minMemoryGB": 8,
                },
            },
            {
                "local": "models/mt/qwen3.5-0.8b",
                "rel": "models/mt/qwen3.5-0.8b",
                "component": {
                    "id": "mt-qwen3.5-0.8b",
                    "role": "translation",
                    "modelID": "qwen3.5-0.8b",
                    "name": "Qwen3.5 0.8B 官方",
                    "variant": "official",
                    "required": True,
                    "supportedLanguages": ["zh", "en", "ja", "ko", "multi"],
                    "tags": ["standard", "fast", "review"],
                    "license": "Qwen License",
                    "relativePath": "models/mt/qwen3.5-0.8b",
                    "minMemoryGB": 4,
                },
            },
        ],
    },
    "high": {
        "packID": "realtimecap-high-precision",
        "version": "1.0.0",
        "displayName": "高精度包",
        "summary": "Qwen3-ASR 1.7B 官方 + Qwen3.5 4B 官方（翻译/复核）· 需要 16GB+ 内存",
        "minMemoryGB": 16,
        "supportedLanguages": ["zh", "en", "ja", "ko", "yue", "multi"],
        "tags": ["high-precision", "review"],
        "variant": "official",
        "license": "Apache-2.0 / Qwen License",
        "sources": [
            {
                "local": "models/asr/qwen3-asr-mlx-8bit-1.7b",
                "rel": "models/asr/qwen3-asr-mlx-8bit-1.7b",
                "component": {
                    "id": "asr-qwen3-asr-1.7b",
                    "role": "asr-transformer",
                    "modelID": "qwen3-asr-1.7b",
                    "name": "Qwen3-ASR 1.7B",
                    "variant": "official",
                    "required": True,
                    "supportedLanguages": ["zh", "en", "ja", "ko", "yue", "multi"],
                    "tags": ["high-precision"],
                    "license": "Apache-2.0",
                    "relativePath": "models/asr/qwen3-asr-mlx-8bit-1.7b",
                    "minMemoryGB": 16,
                },
            },
            {
                "local": "models/mt/qwen3.5-4b-official",
                "rel": "models/mt/qwen3.5-4b-official",
                "component": {
                    "id": "mt-qwen3.5-4b-official",
                    "role": "translation",
                    "modelID": "qwen3.5-4b-official",
                    "name": "Qwen3.5 4B 官方",
                    "variant": "official",
                    "required": True,
                    "supportedLanguages": ["zh", "en", "ja", "ko", "multi"],
                    "tags": ["high-precision", "review"],
                    "license": "Qwen License",
                    "relativePath": "models/mt/qwen3.5-4b-official",
                    "minMemoryGB": 8,
                },
            },
        ],
    },
    "standard-uncensored": {
        "packID": "realtimecap-standard-uncensored",
        "version": "1.0.0",
        "displayName": "标准包无审查版",
        "summary": "Qwen3.5 0.8B 无审查（翻译/复核）· 需配合标准包或高精度包提供识别模型",
        "minMemoryGB": 8,
        "supportedLanguages": ["zh", "en", "ja", "ko", "multi"],
        "tags": ["uncensored", "review"],
        "variant": "uncensored",
        "license": "Qwen License",
        "sources": [
            {
                "local": "models/mt/qwen3.5-0.8b-abliterated",
                "rel": "models/mt/qwen3.5-0.8b-abliterated",
                "component": {
                    "id": "mt-qwen3.5-0.8b-uncensored",
                    "role": "translation",
                    "modelID": "qwen3.5-0.8b-uncensored",
                    "name": "Qwen3.5 0.8B 无审查",
                    "variant": "uncensored",
                    "required": True,
                    "supportedLanguages": ["zh", "en", "ja", "ko", "multi"],
                    "tags": ["uncensored", "review"],
                    "license": "Qwen License",
                    "relativePath": "models/mt/qwen3.5-0.8b-abliterated",
                    "minMemoryGB": 4,
                },
            },
        ],
    },
    "high-precision-uncensored": {
        "packID": "realtimecap-high-precision-uncensored",
        "version": "1.0.0",
        "displayName": "高精度包无审查版",
        "summary": "Qwen3.5 4B 无审查（翻译/复核）· 需配合标准包或高精度包提供识别模型",
        "minMemoryGB": 16,
        "supportedLanguages": ["zh", "en", "ja", "ko", "multi"],
        "tags": ["uncensored", "review"],
        "variant": "uncensored",
        "license": "Qwen License",
        "sources": [
            {
                "local": "models/mt/qwen3.5-4b-abliterated",
                "rel": "models/mt/qwen3.5-4b-abliterated",
                "component": {
                    "id": "mt-qwen3.5-4b-uncensored",
                    "role": "translation",
                    "modelID": "qwen3.5-4b",
                    "name": "Qwen3.5 4B 无审查",
                    "variant": "uncensored",
                    "required": True,
                    "supportedLanguages": ["zh", "en", "ja", "ko", "multi"],
                    "tags": ["uncensored", "review"],
                    "license": "Qwen License",
                    "relativePath": "models/mt/qwen3.5-4b-abliterated",
                    "minMemoryGB": 8,
                },
            },
        ],
    },
}


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while True:
            b = f.read(CHUNK)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


def collect_files(src_dir: Path, rel_prefix: str) -> list[tuple[Path, str]]:
    if not src_dir.exists():
        raise FileNotFoundError(f"缺少模型目录：{src_dir}")
    out: list[tuple[Path, str]] = []
    for dirpath, dirnames, filenames in os.walk(src_dir, followlinks=False):
        dirnames[:] = sorted(d for d in dirnames if not d.startswith("."))
        for name in sorted(filenames):
            if name == ".DS_Store":
                continue
            p = Path(dirpath) / name
            if p.is_symlink():
                raise RuntimeError(f"拒绝符号链接：{p}")
            rel = rel_prefix + "/" + p.relative_to(src_dir).as_posix()
            out.append((p, rel))
    return out


def build_pack(name: str, out_dir: Path) -> Path:
    spec = PACKS[name]
    started = time.time()
    entries: list[tuple[Path, str]] = []
    for src in spec["sources"]:
        entries.extend(collect_files(model_source_dir(src["local"]), src["rel"]))
    entries.sort(key=lambda x: x[1])

    files = []
    comp_size = 0
    for path, rel in entries:
        size = path.stat().st_size
        digest = sha256_file(path)
        files.append({"path": rel, "bytes": size, "sha256": digest})
        comp_size += size
    canon = hashlib.sha256()
    for f in sorted(files, key=lambda x: x["path"]):
        canon.update(f["path"].encode("utf-8"))
        canon.update(b"\0")
        canon.update(f["sha256"].encode("utf-8"))
        canon.update(b"\n")
    checksum = canon.hexdigest()

    components = []
    for src in spec["sources"]:
        prefix = src["rel"] + "/"
        size = sum(f["bytes"] for f in files if f["path"].startswith(prefix))
        comp = dict(src["component"])
        comp["sizeBytes"] = size
        components.append(comp)

    manifest = {
        "schemaVersion": 1,
        "packID": spec["packID"],
        "version": spec["version"],
        "displayName": spec["displayName"],
        "summary": spec["summary"],
        "components": components,
        "files": files,
        "totalSize": comp_size,
        "minMemoryGB": spec["minMemoryGB"],
        "supportedLanguages": spec["supportedLanguages"],
        "checksum": checksum,
        "createdAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "license": spec["license"],
        "tags": spec["tags"],
        "variant": spec["variant"],
    }
    manifest_bytes = (json.dumps(manifest, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode("utf-8")
    checksums_bytes = "".join(f"{f['sha256']}  {f['path']}\n" for f in files).encode("utf-8")

    out_dir.mkdir(parents=True, exist_ok=True)
    out = out_dir / f"{spec['packID']}.rtmodelpack"
    tmp = out.with_suffix(".rtmodelpack.tmp")
    if tmp.exists():
        tmp.unlink()
    print(f"[{name}] 打包 {len(files)} 个文件，{comp_size / 1_000_000_000:.2f} GB -> {out}")
    with zipfile.ZipFile(tmp, "w", compression=zipfile.ZIP_STORED, allowZip64=True) as zf:
        zf.writestr("pack/manifest.json", manifest_bytes)
        zf.writestr("pack/checksums.sha256", checksums_bytes)
        written = 0
        for path, rel in entries:
            # zip 内路径固定为 pack/models/...
            zf.write(path, "pack/" + rel)
            written += 1
            if written % 5 == 0 or written == len(entries):
                print(f"[{name}] {written}/{len(entries)} 文件，已用 {time.time() - started:.0f}s", flush=True)
    os.replace(tmp, out)
    print(f"[{name}] 完成：{out}（{out.stat().st_size} 字节，校验和 {checksum}）")
    return out


def verify_pack(path: Path) -> None:
    """按 ModelPackInstaller 的规则校验 zip 包（manifest/checksums/文件大小与 SHA-256/无额外文件）。"""
    manifest = json.loads(zipfile.ZipFile(path).read("pack/manifest.json"))
    checksums = {}
    for line in zipfile.ZipFile(path).read("pack/checksums.sha256").decode().splitlines():
        if not line.strip():
            continue
        h, p = line.split(" ", 1)
        checksums[p.strip()] = h.lower()
    declared = {f["path"]: f for f in manifest["files"]}
    if set(checksums) != set(declared):
        raise RuntimeError("checksums.sha256 与 manifest.files 不一致")
    canon = hashlib.sha256()
    for p in sorted(declared):
        canon.update(p.encode()); canon.update(b"\0"); canon.update(declared[p]["sha256"].encode()); canon.update(b"\n")
    if canon.hexdigest() != manifest["checksum"]:
        raise RuntimeError("manifest checksum 不一致")
    if sum(f["bytes"] for f in declared.values()) != manifest["totalSize"]:
        raise RuntimeError("totalSize 不一致")
    with zipfile.ZipFile(path) as zf:
        names = set(zf.namelist())
        actual = {n[len("pack/"):] for n in names if n.startswith("pack/models/") and not n.endswith("/")}
        if actual != set(declared):
            raise RuntimeError(f"zip 文件列表与清单不一致：缺 {sorted(set(declared)-actual)[:3]} 多 {sorted(actual-set(declared))[:3]}")
        for p, f in declared.items():
            info = zf.getinfo("pack/" + p)
            if info.file_size != f["bytes"] or info.file_size != declared[p]["bytes"]:
                raise RuntimeError(f"文件大小不一致：{p}")
            # 校验 CRC 已由 zip 结构承担；流式读取核对 SHA-256
            h = hashlib.sha256()
            with zf.open(info) as fp:
                while True:
                    b = fp.read(CHUNK)
                    if not b:
                        break
                    h.update(b)
            if h.hexdigest() != f["sha256"]:
                raise RuntimeError(f"SHA-256 不一致：{p}")
    print(f"[verify] PASS {path.name}：{len(declared)} 个文件，{manifest['totalSize'] / 1_000_000_000:.2f} GB")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out-dir", default=str(DEFAULT_OUT))
    ap.add_argument("--only", choices=["standard", "high", "standard-uncensored", "high-precision-uncensored"], action="append")
    ap.add_argument("--verify-only", action="store_true")
    ap.add_argument("--verify", action="store_true")
    args = ap.parse_args()
    out_dir = Path(args.out_dir)
    names = args.only or ["standard-uncensored", "high-precision-uncensored"]
    if not args.verify_only:
        for n in names:
            build_pack(n, out_dir)
    if args.verify or args.verify_only:
        for n in names:
            verify_pack(out_dir / f"{PACKS[n]['packID']}.rtmodelpack")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:
        print(f"ERROR: {e}", file=sys.stderr)
        sys.exit(1)
