#!/usr/bin/env python3
"""将 GitHub Release 说明格式化为简洁正式的双层结构（无表情、无安装包说明表）。

上层为面向用户的应用商店风格更新日志（可直接复制到应用市场）：
  - 若存在 --notes-file（如 docs/releases/v0.7.0.md），直接采用其中的手写/润色正文；
  - 否则自动清洗 release-please 原始正文：去除英文 scope 与 commit SHA 链接、去重、
    隐藏重构与纯内部维护项，按「新增功能 / 体验优化 / 问题修复」归类。

下层折叠在 <details> 内，保留原始技术变更列表以及 SHA256 与来源证明校验命令。
"""
import argparse
import pathlib
import re
import sys

MARKER = "<!-- arkclash-release-notes -->"

SECTION_ORDER = ("新增功能", "体验优化", "问题修复")
SECTION_ALIASES = {
    "新增": "新增功能",
    "新增功能": "新增功能",
    "功能": "新增功能",
    "features": "新增功能",
    "性能": "体验优化",
    "优化": "体验优化",
    "体验优化": "体验优化",
    "performance": "体验优化",
    "performance improvements": "体验优化",
    "修复": "问题修复",
    "问题修复": "问题修复",
    "bug fixes": "问题修复",
}

HIDDEN_SECTIONS = {
    "重构",
    "code refactoring",
    "文档",
    "documentation",
    "构建",
    "build system",
    "ci",
    "continuous integration",
    "内部维护",
    "杂项",
    "miscellaneous chores",
    "测试",
    "tests",
    "样式",
    "styles",
}

# 仅开发者关心的内部 scope：不放进上层用户摘要，保留在底部折叠的技术变更中。
INTERNAL_SCOPES = {
    "toolchain",
    "tests",
    "test",
    "ci",
    "build",
    "deps",
    "chore",
    "docs",
    "repo",
    "scripts",
}

AUTO_SECTIONS = {"what's changed"}
CONVENTIONAL_TYPE_MAP = {
    "feat": "新增功能",
    "perf": "体验优化",
    "fix": "问题修复",
}

HEADING_RE = re.compile(r"^#{2,3}\s+(.+?)\s*$")
BULLET_RE = re.compile(r"^\s*[*-]\s+(?:\*\*([^:*]+):\*\*\s*)?(.*\S)\s*$")
CONVENTIONAL_PREFIX_RE = re.compile(r"^([a-z]+)(?:\(([^)]+)\))?!?:\s*(.*\S)\s*$")
TRAILING_GH_PR_ATTRIB_RE = re.compile(r"\s+by\s+@[^\s]+\s+in\s+https?://\S+\s*$")
TRAILING_COMMIT_LINK_RE = re.compile(r"(?:\s*\(\[[0-9a-f]{7,40}\]\([^)]+\)\))+\s*$")
TRAILING_PR_LINK_RE = re.compile(r"(?:\s*\(\[#\d+\]\([^)]+\)\))+\s*$")
TRAILING_ISSUE_REF_RE = re.compile(r"(?:,\s*|\s+)(?:closes|fixes|resolves)\s+\[#\d+\]\([^)]+\)\s*$", re.I)
VERIFY_HEADING_RE = re.compile(r"\n+###\s*校验\b.*$", re.S)


def strip_existing_verify(raw: str) -> str:
    return VERIFY_HEADING_RE.sub("", raw).strip()


def clean_item(text: str) -> str:
    cleaned = text.strip()
    while True:
        updated = TRAILING_GH_PR_ATTRIB_RE.sub("", cleaned)
        updated = TRAILING_COMMIT_LINK_RE.sub("", updated)
        updated = TRAILING_ISSUE_REF_RE.sub("", updated)
        updated = TRAILING_PR_LINK_RE.sub("", updated)
        updated = updated.strip()
        if updated == cleaned:
            break
        cleaned = updated
    cleaned = re.sub(r"\s{2,}", " ", cleaned)
    return cleaned.rstrip("。.")


def append_unique_item(buckets: dict[str, list[str]], seen: set[str], section: str, text: str) -> None:
    item = clean_item(text)
    if not item:
        return
    dedup_key = re.sub(r"\s+", "", item).lower()
    if dedup_key in seen:
        return
    seen.add(dedup_key)
    buckets[section].append(item)


def add_conventional_item(buckets: dict[str, list[str]], seen: set[str], raw_subject: str) -> None:
    cm = CONVENTIONAL_PREFIX_RE.match(raw_subject.strip())
    if not cm:
        return
    section = CONVENTIONAL_TYPE_MAP.get(cm.group(1).lower())
    if section is None:
        return
    scope = (cm.group(2) or "").strip().lower()
    if scope and scope in INTERNAL_SCOPES:
        return
    append_unique_item(buckets, seen, section, cm.group(3))


def parse_commits_text(text: str) -> list[tuple[str, str]]:
    commits: list[tuple[str, str]] = []
    for line in text.splitlines():
        if not line.strip():
            continue
        if "\t" in line:
            sha, subject = line.split("\t", 1)
            sha = sha.strip()
            subject = subject.strip()
            if sha and subject:
                commits.append((sha, subject))
    return commits


def build_user_summary_from_raw(raw: str, commits: list[tuple[str, str]] | None = None) -> str:
    buckets: dict[str, list[str]] = {name: [] for name in SECTION_ORDER}
    seen: set[str] = set()
    current_section: str | None = None

    for line in raw.splitlines():
        hm = HEADING_RE.match(line)
        if hm:
            title = hm.group(1).strip()
            lowered = title.lower()
            if title in SECTION_ALIASES:
                current_section = SECTION_ALIASES[title]
            elif lowered in SECTION_ALIASES:
                current_section = SECTION_ALIASES[lowered]
            elif lowered in AUTO_SECTIONS:
                current_section = "auto"
            elif title in HIDDEN_SECTIONS or lowered in HIDDEN_SECTIONS:
                current_section = None
            else:
                # 顶部版本标题（## [0.6.9](...)）等不作为分组。
                current_section = None
            continue

        if current_section is None:
            continue

        bm = BULLET_RE.match(line)
        if not bm:
            continue

        if current_section == "auto":
            add_conventional_item(buckets, seen, bm.group(2))
            continue

        scope = (bm.group(1) or "").strip().lower()
        if scope and scope in INTERNAL_SCOPES:
            continue

        append_unique_item(buckets, seen, current_section, bm.group(2))

    for _sha, subject in commits or ():
        add_conventional_item(buckets, seen, subject)

    parts: list[str] = []
    for section in SECTION_ORDER:
        items = buckets[section]
        if not items:
            continue
        lines = [f"### {section}", ""]
        lines.extend(f"- {item}" for item in items)
        parts.append("\n".join(lines))

    if not parts:
        return "### 体验优化\n\n- 常规稳定性优化与问题修复"

    return "\n\n".join(parts)


def format_release_notes(
    tag: str,
    repo: str,
    raw_body: str,
    custom_notes: str | None = None,
    commits: list[tuple[str, str]] | None = None,
) -> str:
    if MARKER in raw_body:
        return raw_body.strip() + "\n"

    version = tag.removeprefix("v")
    raw_clean = strip_existing_verify(raw_body)

    if custom_notes is not None and custom_notes.strip():
        top_body = custom_notes.strip()
    else:
        top_body = build_user_summary_from_raw(raw_clean, commits)

    detail_blocks: list[str] = []
    if raw_clean:
        detail_blocks.append(raw_clean)
    if commits:
        commit_lines = ["### 提交记录", ""]
        commit_lines.extend(f"- `{sha}` {subject}" for sha, subject in commits)
        detail_blocks.append("\n".join(commit_lines))

    verify_block = "\n".join([
        "### 校验",
        "",
        "- 文件完整性：`sha256sum -c SHA256SUMS`",
        f"- 来源证明（通用包）：`gh attestation verify ArkClash-{version}-ohos-arm64-unsigned.hap -R {repo}`",
        f"- 来源证明（平板 / 2in1 专用包）：`gh attestation verify ArkClash-{version}-ohos-tablet-2in1-arm64-unsigned.hap -R {repo}`",
    ])
    detail_blocks.append(verify_block)

    details = (
        "<details>\n"
        "<summary>完整技术变更与校验方式</summary>\n\n"
        + "\n\n".join(detail_blocks)
        + "\n\n</details>"
    )

    return f"{MARKER}\n{top_body}\n\n{details}\n"


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--tag", required=True, help="Release tag，如 v0.7.0")
    ap.add_argument("--repo", default="VOD-Studio/ArkClash", help="仓库 owner/name")
    ap.add_argument("--notes-file", help="可选的手写商店级更新说明文件路径")
    ap.add_argument("--raw-file", help="原始 release-please 正文文件；省略时从 stdin 读取")
    ap.add_argument("--commits-file", help="可选的提交记录文件（每行 <sha>\\t<subject>），供预发布补全非 PR 提交")
    ap.add_argument("--output", help="输出文件路径；省略时打印到 stdout")
    args = ap.parse_args()

    raw_body = pathlib.Path(args.raw_file).read_text(encoding="utf-8") if args.raw_file else sys.stdin.read()
    custom_notes = None
    if args.notes_file:
        notes_path = pathlib.Path(args.notes_file)
        if notes_path.is_file():
            custom_notes = notes_path.read_text(encoding="utf-8")
    commits = None
    if args.commits_file:
        commits_path = pathlib.Path(args.commits_file)
        if commits_path.is_file():
            commits = parse_commits_text(commits_path.read_text(encoding="utf-8"))

    formatted = format_release_notes(args.tag, args.repo, raw_body, custom_notes, commits)
    if args.output:
        pathlib.Path(args.output).write_text(formatted, encoding="utf-8")
    else:
        sys.stdout.write(formatted)
    return 0


if __name__ == "__main__":
    sys.exit(main())
