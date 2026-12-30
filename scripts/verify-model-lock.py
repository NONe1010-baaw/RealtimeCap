#!/usr/bin/env python3
"""校验 releases/models.lock.json：结构/必填字段/哈希格式，并与本机已安装 manifest 实算比对。

用法：
  scripts/verify-model-lock.py                 # 必过结构校验；本机有模型包则逐包核对
  scripts/verify-model-lock.py --models-root PATH
  scripts/verify-model-lock.py --lock PATH
退出码 0 通过，非 0 失败。
"""
import argparse, glob, hashlib, json, os, re, sys
from pathlib import Path

REQUIRED = ["slot", "name", "version", "source", "license", "sha256", "bytes", "minMemoryGB", "mode"]
HEX64 = re.compile(r"^[0-9a-f]{64}$")
VALID_SLOTS = {"asr", "mt", "review", "fallback-asr", "runtime", "vad"}

def fail(msg):
    print(f"  [FAIL] {msg}")
    return False

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()

def main():
    root = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser()
    ap.add_argument("--lock", default=str(root / "releases/models.lock.json"))
    ap.add_argument("--models-root", default=os.path.expanduser("~/Library/Application Support/RealtimeCap/Models"))
    ap.add_argument("--no-local", action="store_true", help="只做结构校验，不比对本机模型文件")
    args = ap.parse_args()

    lock_path = Path(args.lock)
    if not lock_path.is_file():
        return 0 if fail(f"缺少锁清单 {lock_path}") else 1
    try:
        lock = json.loads(lock_path.read_text())
    except Exception as e:
        fail(f"锁清单不是合法 JSON：{e}")
        return 1
    ok = True
    if lock.get("schemaVersion") != 1:
        ok = fail("schemaVersion 必须为 1") and ok
    packs = lock.get("packs") or []
    if not packs:
        ok = fail("packs 不能为空") and ok
    pack_ids = set()
    for pack in packs:
        pid = pack.get("packID")
        if not pid or pid in pack_ids:
            ok = fail(f"packID 缺失或重复：{pid}") and ok
        pack_ids.add(pid)
        if not pack.get("version"):
            ok = fail(f"{pid}: 缺少 version") and ok
        if not HEX64.match(pack.get("manifestChecksum", "")):
            ok = fail(f"{pid}: manifestChecksum 不是 64 位 sha256") and ok
        models = pack.get("models") or []
        if not models:
            ok = fail(f"{pid}: models 不能为空") and ok
        slots = set()
        for m in models:
            slots.add(m.get("slot"))
            for field in REQUIRED:
                if field == "minMemoryGB":
                    if m.get(field) is None or not isinstance(m.get(field), (int, float)) or m.get(field) <= 0:
                        ok = fail(f"{pid}/{m.get('name')}: {field} 无效") and ok
                elif m.get(field) in (None, "", 0):
                    ok = fail(f"{pid}/{m.get('name')}: 缺少 {field}") and ok
            if m.get("slot") not in VALID_SLOTS:
                ok = fail(f"{pid}/{m.get('name')}: 未知 slot {m.get('slot')}") and ok
            if not HEX64.match(str(m.get("sha256", ""))):
                ok = fail(f"{pid}/{m.get('name')}: sha256 格式错误") and ok
            if not isinstance(m.get("bytes"), int) or m.get("bytes", 0) <= 0:
                ok = fail(f"{pid}/{m.get('name')}: bytes 必须 > 0") and ok
            if not m.get("version"):
                # 条目版本缺省继承 pack version；缺失时补查 pack
                pass
        if pid != "realtimecap-asr-fallback" and "mt" not in slots:
            ok = fail(f"{pid}: 缺少 mt（翻译）槽") and ok
        if not HEX64.match(str(m.get("version", ""))) and False:
            pass
        # 每个条目在 JSON 里必须带 version：缺省用 pack.version 视为结构错误提示
        for m in models:
            if "version" not in m or not str(m.get("version", "")).strip():
                ok = fail(f"{pid}/{m.get('name')}: 条目缺少显式 version 字段") and ok

    if ok:
        print(f"  [PASS] 锁清单结构校验：{len(packs)} 个模型包 / {sum(len(p['models']) for p in packs)} 条模型记录")
    if args.no_local:
        return 0 if ok else 1

    models_root = Path(args.models_root)
    manifests = {}
    if models_root.is_dir():
        for f in glob.glob(str(models_root / "*" / "*" / "manifest.json")):
            try:
                d = json.loads(Path(f).read_text())
                manifests[d.get("packID")] = (d, Path(f).parent)
            except Exception:
                pass
    if not manifests:
        print(f"  [SKIP] 本机未安装模型包（{models_root}），仅完成结构校验")
        return 0 if ok else 1

    checked = 0
    for pack in packs:
        pid = pack["packID"]
        if pid not in manifests:
            print(f"  [SKIP] {pid}: 本机未安装，跳过滤盘比对")
            continue
        man, rootdir = manifests[pid]
        if man.get("checksum") != pack.get("manifestChecksum"):
            ok = fail(f"{pid}: manifestChecksum 不一致（锁 {pack.get('manifestChecksum')} != 实际 {man.get('checksum')}）") and ok
        if man.get("totalSize") != pack.get("bundleSizeBytes"):
            ok = fail(f"{pid}: bundleSizeBytes 不一致（锁 {pack.get('bundleSizeBytes')} != 实际 {man.get('totalSize')}）") and ok
        files = {x["path"]: x for x in man.get("files", [])}
        for m in pack["models"]:
            wf = m.get("weightFile") or ""
            if wf not in files:
                ok = fail(f"{pid}/{m.get('name')}: weightFile {wf} 不在 manifest.files") and ok
                continue
            actual = files[wf]
            if actual["sha256"] != m["sha256"] or actual["bytes"] != m["bytes"]:
                ok = fail(f"{pid}/{m.get('name')}: 权重 sha256/bytes 与 manifest 不一致") and ok
            fp = rootdir / wf
            if fp.is_file():
                if fp.stat().st_size != m["bytes"]:
                    ok = fail(f"{pid}/{m.get('name')}: 磁盘文件字节数不一致 {fp.stat().st_size} != {m['bytes']}") and ok
                # 本机实算仅在文件存在时做（大文件也要真校验）
                digest = sha256_file(fp)
                if digest != m["sha256"]:
                    ok = fail(f"{pid}/{m.get('name')}: 磁盘实算 sha256 不一致") and ok
            checked += 1
    if ok:
        print(f"  [PASS] 模型锁与已安装模型包一致（{checked} 条权重校验）")
    return 0 if ok else 1

if __name__ == "__main__":
    sys.exit(main())
