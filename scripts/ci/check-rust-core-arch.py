#!/usr/bin/env python3
"""检查 cargo metadata --no-deps 给出的工作区边界，包括宿主未启用的 OHOS 依赖。"""

import json
from pathlib import Path
import re
import sys

# 只列生产依赖；跨层集成测试在 ark-api 的 dev-dependencies 中组装。
ALLOWED = {
    "arkstore_impl": {"ark-backup-core"},
    "ark-backup-core": set(),
    "ark-ctrl": set(),
    "ark-proxylink": set(),
    "ark-script": set(),
    "ark-ruleset": {"mahoro-rules"},
    "ark-ruletunnel": {"mahoro-core", "mahoro-tls"},
    "ark-platform": {"mahoro-dns", "mahoro-net", "mahoro-outbound"},
    "ark-geo": {"ark-backup-core", "ark-ctrl", "ark-ruletunnel", "mahoro-core"},
    "ark-providers": {"ark-ctrl", "ark-ruleset", "mahoro-core"},
    "ark-probe": {"ark-ctrl", "ark-ruletunnel", "mahoro-core", "mahoro-common", "mahoro-dns"},
    "ark-subfetch": {"ark-proxylink", "ark-ruletunnel", "ark-ruleset", "mahoro-common", "mahoro-crypto"},
    "ark-diagnostics": {"ark-ctrl", "ark-ruletunnel", "mahoro-common", "mahoro-core", "mahoro-dns"},
    "ark-usage": {"ark-ctrl", "mahoro-common", "mahoro-core"},
    "ark-config": {
        "ark-backup-core", "ark-geo", "ark-proxylink", "ark-ruleset", "ark-ruletunnel", "ark-script",
        "mahoro-common", "mahoro-core", "mahoro-crypto", "mahoro-outbound",
    },
    "ark-api": {"mahoro-api", "mahoro-core", "mahoro-outbound"},
}
EXPORT = re.compile(r"#\s*\[\s*(?:unsafe\s*\(\s*)?(?:no_mangle\b|export_name\s*=)")
OHOS = re.compile(r'(?:link\s*\(\s*name\s*=\s*"|rustc-link-lib=(?:dylib=)?|dlopen\(c"lib)(?:oh|net_|hilog|hidebug|ace_)')


def violations(packages):
    members = {package["name"] for package in packages}
    for package in packages:
        name = package["name"]
        if name not in ALLOWED:
            yield f"{name} 未登记依赖边界"
            continue
        for dep in package["dependencies"]:
            target = dep["name"]
            if target == "mahoro-cli":
                yield f"{name} 不能依赖独立 CLI"
            elif dep["kind"] != "dev" and (target in members or target.startswith("mahoro-")):
                if target not in ALLOWED[name]:
                    yield f"{name} 不能依赖 {target}"
        root = Path(package["manifest_path"]).parent
        for path in root.rglob("*.rs"):
            source = path.read_text(encoding="utf-8")
            if name not in {"arkstore_impl", "arkclash-core", "ark-platform"} and EXPORT.search(source):
                yield f"{path}: 只有动态库入口和平台回调能导出原生符号"
            if name != "ark-platform" and OHOS.search(source):
                yield f"{path}: OHOS 系统库必须由 ark-platform 调用"


if __name__ == "__main__":
    # Cargo 已拒绝循环生产依赖；使用原始包名，依赖改名不能绕过边界。
    errors = list(violations(json.load(sys.stdin)["packages"]))
    if errors:
        sys.exit("\n".join(errors))
