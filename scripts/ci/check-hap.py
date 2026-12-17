#!/usr/bin/env python3
"""检查 HAP 的内容、清单与体积，输出 Markdown 表格（CI 里追加到运行摘要）。

用法：check-hap.py <hap> [--variant default|tablet-pc] [--baseline <sizes.json>] [--write <sizes.json>]
  --variant   校验 module.json 的 deviceTypes 与权限声明（默认 default）
  --baseline  上一次 main 构建的体积，用来显示增减
  --write     把这次的体积写出去，main 上保存为下一次的基线

内核体积直接影响加载耗时（产品底线里的连接速度），所以设上限：超出时构建失败。
增长是有意的，就在 PR 里说明原因，再调高 BUDGET。
"""
import argparse
import json
import pathlib
import sys
import zipfile

REQUIRED = [
    "module.json",
    "ets/modules.abc",
    "libs/arm64-v8a/libclash.so",
    "libs/arm64-v8a/libarkclash.so",
    "libs/arm64-v8a/libarkstore.so",
    "libs/arm64-v8a/libarkstore_impl.so",
    "libs/arm64-v8a/libc++_shared.so",
    "resources/rawfile/geo/geoip.metadb.zip",
    "resources/rawfile/geo/geosite.dat.zip",
    "resources/rawfile/geo/GeoIP.dat.zip",
    "resources/rawfile/geo/ASN.mmdb.zip",
    "resources/rawfile/geo/VERSION",
    "resources/rawfile/contributors.json",
    "resources/rawfile/oss-licenses.json",
    "resources/rawfile/licenses/quickjs.txt",
    "resources/rawfile/script-editor/index.html",
    "resources/rawfile/script-editor/style.css",
    "resources/rawfile/script-editor/editor.js",
    "resources/rawfile/script-editor/third-party.txt",
]
# 字节。0.6.4 的 debug HAP 约 100.7 MB（ArkTS 字节码 8.5 MB、sourceMap 4.0 MB），独立库约 7.4 MB。
# 转发内核保留原限额：它的体积影响连接耗时，HAP 总量主要随界面功能增长。
BUDGET = {
    "HAP": 105_000_000,
    "libs/arm64-v8a/libclash.so": 70_000_000,
    "libs/arm64-v8a/libarkstore_impl.so": 8_000_000,
}
TRACKED = ["HAP", "libs/arm64-v8a/libclash.so", "libs/arm64-v8a/libarkstore_impl.so",
           "resources/rawfile/geo/geoip.metadb.zip", "resources/rawfile/geo/geosite.dat.zip",
           "resources/rawfile/geo/GeoIP.dat.zip", "resources/rawfile/geo/ASN.mmdb.zip"]


def mb(n: int) -> str:
    return f"{n / 1_000_000:.2f} MB"


def delta(now: int, before: int | None) -> str:
    if before is None:
        return "—"
    d = now - before
    if d == 0:
        return "不变"
    return f"{'+' if d > 0 else '−'}{abs(d) / 1_000_000:.2f} MB"


RESTRICTED_APP_PICKER = "ohos.permission.USE_FRAUD_APP_PICKER"
RESTRICTED_TASK_KEEPING = "ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM"


def check_manifest(z: zipfile.ZipFile, variant: str) -> list[str]:
    if "module.json" not in z.namelist():
        return []
    manifest = json.loads(z.read("module.json"))
    module = manifest.get("module") or {}
    devices = set(module.get("deviceTypes") or [])
    perms = {item.get("name") for item in (module.get("requestPermissions") or []) if isinstance(item, dict)}
    abilities = {item.get("name"): item for item in (module.get("abilities") or []) if isinstance(item, dict)}
    bg_modes = set((abilities.get("EntryAbility") or {}).get("backgroundModes") or [])
    errors: list[str] = []

    if not {"dataTransfer", "taskKeeping", "audioPlayback", "location"}.issubset(bg_modes):
        errors.append(f"`EntryAbility.backgroundModes` 缺少预期保活模式：{sorted(bg_modes)}")

    if variant == "tablet-pc":
        if devices != {"tablet", "2in1"}:
            errors.append(f"`tablet-pc` 包的 `deviceTypes` 应仅为 tablet/2in1，实际为 {sorted(devices)}")
        for perm in (RESTRICTED_APP_PICKER, RESTRICTED_TASK_KEEPING):
            if perm in perms:
                errors.append(f"`tablet-pc` 包不得声明受限权限 `{perm}`")
    else:
        if not {"phone", "tablet", "2in1"}.issubset(devices):
            errors.append(f"`default` 包的 `deviceTypes` 缺少预期设备类型：{sorted(devices)}")
        for perm in (RESTRICTED_APP_PICKER, RESTRICTED_TASK_KEEPING):
            if perm not in perms:
                errors.append(f"`default` 包缺少预期权限 `{perm}`")
    return errors


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("hap")
    ap.add_argument("--variant", choices=["default", "tablet-pc"], default="default")
    ap.add_argument("--baseline")
    ap.add_argument("--write")
    args = ap.parse_args()

    hap = pathlib.Path(args.hap)
    with zipfile.ZipFile(hap) as z:
        entries = {i.filename: i.file_size for i in z.infolist()}
        manifest_errors = check_manifest(z, args.variant)
    sizes = {"HAP": hap.stat().st_size, **{k: v for k, v in entries.items() if k in TRACKED}}

    baseline = {}
    if args.baseline and pathlib.Path(args.baseline).is_file():
        baseline = json.loads(pathlib.Path(args.baseline).read_text())

    errors = [f"缺少 `{name}`" for name in REQUIRED if name not in entries]
    errors.extend(manifest_errors)
    print(f"### {hap.name}\n")
    print("| 内容 | 大小 | 相比 main | 上限 |")
    print("|---|---|---|---|")
    for name in TRACKED:
        if name not in sizes:
            continue
        limit = BUDGET.get(name)
        if limit is not None and sizes[name] > limit:
            errors.append(f"`{name}` 是 {mb(sizes[name])}，超过上限 {mb(limit)}")
        print(f"| `{name}` | {mb(sizes[name])} | {delta(sizes[name], baseline.get(name))} | {mb(limit) if limit else '—'} |")
    print()

    if args.write:
        pathlib.Path(args.write).parent.mkdir(parents=True, exist_ok=True)
        pathlib.Path(args.write).write_text(json.dumps(sizes, indent=2))

    if errors:
        print("**检查失败：**\n")
        for e in errors:
            print(f"- {e}")
        print()
        for e in errors:
            print(f"::error title=HAP 检查::{e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
