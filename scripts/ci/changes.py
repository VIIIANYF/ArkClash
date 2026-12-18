#!/usr/bin/env python3
"""判断这次 CI 要跑哪些任务，按 GITHUB_OUTPUT 格式输出到 stdout。

  core=true|false     内核代码、补丁、NDK 工具链或 Go 架构/宿主测试有变更
  ui=true|false       ArkTS/ArkUI、HAP 打包、Geo 锁文件或客户端宿主单测有变更
  build=true|false    core 或 ui 任一为 true（需要内核产物与 HAP 检查）
  website=true|false  官网或同步到官网的文档/资源有变更
  deps=true|false     内核依赖或 Go 版本有变更（决定是否跑依赖检查）

环境变量（由 ci.yml 传入）：EVENT、BASE、BEFORE、HEAD、HEAD_MESSAGE。
本机调试：changes.py --files README.md docs/ci.md
"""
import os
import re
import subprocess
import sys

DEPS_FILES = {
    "core/go.mod", "core/go.sum", ".go-version", ".gitmodules", "third_party/mahoro",
    "core/rust/Cargo.toml", "core/rust/Cargo.lock", "core/rust/arkstore/Cargo.toml",
}
SHARED_BUILD_FILES = {"Makefile", "scripts/env.sh", ".github/workflows/ci.yml"}
ZERO_SHA = "0" * 40

# 合并发版 PR 产生的提交（兼容 merge commit 与 squash 合并）：release.yml 会从 tag 干净构建，
# pages.yml 会同步 CHANGELOG.md，ci.yml 不重复构建。
RELEASE_MERGE = re.compile(
    r"^(?:Merge pull request #\d+ from [^/\s]+/release-please--|"
    r"chore(?:\([^)]+\))?: release v?\d+\.\d+\.\d+)"
)

WEBSITE_FILES = {
    "README.md",
    "CHANGELOG.md",
    "CONTRIBUTING.md",
    "SECURITY.md",
    "GLOSSARY.md",
    ".release-please-manifest.json",
    ".go-version",
    ".github/workflows/pages.yml",
}

NON_BUILD_FILES = {
    "LICENSE",
    "release-please-config.json",
    ".release-please-manifest.json",
    ".github/CODEOWNERS",
    ".github/dependabot.yml",
    ".github/pull_request_template.md",
    ".github/zizmor.yml",
    ".github/workflows/pages.yml",
    ".github/workflows/release.yml",
    ".github/workflows/maintenance.yml",
    "scripts/lint.sh",
    "scripts/ci/check-commits.py",
    "scripts/ci/dispatch-bot-ci.sh",
    "scripts/ci/format-release-notes.py",
    "scripts/ci/install-actionlint.sh",
    "scripts/ci/notify-telegram.py",
    "scripts/ci/open-bot-pr.sh",
    "scripts/ci/override-release-version.py",
    "scripts/ci/publish-release.sh",
    "scripts/ci/build-codeql.sh",
    "scripts/ci/changes.py",
    "scripts/tests/ci.test.mjs",
}

UI_FILES = {
    "hvigorfile.ts",
    "oh-package.json5",
    "oh-package-lock.json5",
    "build-profile.json5",
    "code-linter.json5",
    "geodata.lock",
    "scripts/build-hap.sh",
    "scripts/check-arch.py",
    "scripts/test.sh",
    "scripts/ci/check-hap.py",
    "scripts/ci/fetch-harmonyos-tools.sh",
    "scripts/ci/ohpm-install.sh",
}

CORE_FILES = {
    ".gitmodules",
    "third_party/mahoro",
    ".go-version",
    "scripts/tests/core.test.mjs",
    "scripts/ci/fetch-ohos-ndk.sh",
    "scripts/ci/check-rust-core-arch.py",
}


def is_website(path: str) -> bool:
    if path.startswith(("website/", "docs/")) or path in WEBSITE_FILES:
        return True
    return path.startswith("entry/src/main/resources/base/media/svc_") and path.endswith(".svg")


def is_core(path: str) -> bool:
    return (
        path in SHARED_BUILD_FILES
        or path in CORE_FILES
        or path.startswith((
            "core/",
            "scripts/core/",
            "scripts/tests/mihomo/",
            "scripts/ci/check-core-arch/",
            ".github/actions/setup-core-toolchain/",
            ".github/actions/build-core/",
        ))
    )


def is_ui(path: str) -> bool:
    if path in SHARED_BUILD_FILES or path in UI_FILES:
        return True
    if path.startswith((
        "entry/",
        "AppScope/",
        "hvigor/",
        "scripts/geodata/",
        "scripts/script-editor/",
        ".github/actions/setup-harmonyos-tools/",
        ".github/actions/build-hap/",
    )):
        return True
    if path.startswith("scripts/tests/") and path.endswith((".mjs", ".js")) and path not in {
        "scripts/tests/core.test.mjs",
        "scripts/tests/ci.test.mjs",
    }:
        return True
    return False


def is_known_non_build(path: str) -> bool:
    return (
        path.endswith(".md")
        or path.startswith(("docs/", "website/", ".github/ISSUE_TEMPLATE/", "scripts/bench/", "scripts/design/", "scripts/tools/"))
        or path in NON_BUILD_FILES
    )


def decide(files: list[str]) -> dict[str, bool]:
    cleaned = [f.strip() for f in files if f.strip()]
    if not cleaned:
        return {"core": False, "ui": False, "build": False, "website": False, "deps": False}

    core = False
    ui = False
    website = False
    deps = False

    for path in cleaned:
        if path in DEPS_FILES or re.fullmatch(r"core/rust/ark-[^/]+/Cargo\.toml", path):
            deps = True
        if is_website(path):
            website = True
        matched_core = is_core(path)
        matched_ui = is_ui(path)
        if matched_core:
            core = True
        if matched_ui:
            ui = True
        # 未登记的新增根文件或脚本保守触发完整构建，避免误跳过。
        if not matched_core and not matched_ui and not is_known_non_build(path):
            core = True
            ui = True

    return {
        "core": core,
        "ui": ui,
        "build": core or ui,
        "website": website,
        "deps": deps,
    }


def git_diff_files(rev_range: str) -> list[str] | None:
    proc = subprocess.run(
        ["git", "diff", "--name-only", rev_range],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return None
    return proc.stdout.splitlines()


def all_true() -> dict[str, bool]:
    return {"core": True, "ui": True, "build": True, "website": True, "deps": True}


def main() -> int:
    if len(sys.argv) > 1 and sys.argv[1] == "--files":
        result = decide(sys.argv[2:])
    else:
        event = os.environ.get("EVENT", "")
        head = os.environ.get("HEAD", "") or "HEAD"
        head_message = (os.environ.get("HEAD_MESSAGE", "") or "").splitlines()[0] if os.environ.get("HEAD_MESSAGE") else ""

        if event == "pull_request":
            base = os.environ["BASE"]
            files = git_diff_files(f"{base}...{head}")
            result = decide(files) if files is not None else all_true()
        elif event == "push":
            if RELEASE_MERGE.match(head_message):
                result = {"core": False, "ui": False, "build": False, "website": False, "deps": False}
            else:
                before = os.environ.get("BEFORE", "")
                files = git_diff_files(f"{before}..{head}") if before and before != ZERO_SHA else None
                result = decide(files) if files is not None else all_true()
        else:
            # workflow_dispatch（含机器人 PR 分支）：相对 origin/main 有差异时按差异跑，否则全量验证。
            files = git_diff_files(f"origin/main...{head}")
            result = decide(files) if files else all_true()

    for key, value in result.items():
        print(f"{key}={'true' if value else 'false'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
