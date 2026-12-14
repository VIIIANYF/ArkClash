#!/usr/bin/env bash
# 发布未签名 HAP 到指定的 Release（不再产出调试签名包，见 ADR-0052）。
#   publish-release.sh prepare <tag>：把 dist/ 里 release 模式的未签名 HAP 改成发布文件名并生成 SHA256SUMS
#   publish-release.sh upload <tag>：上传 dist/release/ 里的文件，并格式化 Release 更新日志
#   publish-release.sh prerelease <tag> <上个正式版 tag>：为 GITHUB_SHA 创建预发布草稿并上传。
# upload 和 prerelease 需要 GH_TOKEN 有 contents: write。
set -euo pipefail

STEP="$1"
TAG="$2"
VERSION="${TAG#v}"
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT="$ROOT/dist/release"
MAIN_HAP="ArkClash-${VERSION}-ohos-arm64-unsigned.hap"
TABLET_HAP="ArkClash-${VERSION}-ohos-tablet-2in1-arm64-unsigned.hap"
repo="${GITHUB_REPOSITORY:-VOD-Studio/ArkClash}"

upload_prerelease() {
  local previous_tag="$1" release assets file digest remote_digest tag_status
  local -a files=("$MAIN_HAP" "$TABLET_HAP" SHA256SUMS) missing=()

  # 已公开后撤回草稿的版本仍保留 tag，同一编号不能重发。
  tag_status=0
  git ls-remote --exit-code --refs origin "refs/tags/$TAG" >/dev/null || tag_status=$?
  case "$tag_status" in
    0) echo "::error::${TAG} 已打 tag，请增加 beta 编号" >&2; return 1 ;;
    2) ;;
    *) return "$tag_status" ;;
  esac

  if ! release="$(gh release view "$TAG" --json databaseId,isDraft,isPrerelease,targetCommitish 2>/dev/null)"; then
    gh release create "$TAG" --draft --prerelease --latest=false --target "$GITHUB_SHA" \
      --title "$TAG" --generate-notes --notes-start-tag "$previous_tag"
    release="$(gh release view "$TAG" --json databaseId,isDraft,isPrerelease,targetCommitish)"
  fi
  if ! jq -e --arg sha "$GITHUB_SHA" '.isDraft and .isPrerelease and .targetCommitish == $sha' <<<"$release" >/dev/null; then
    echo "::error::${TAG} 必须是指向 ${GITHUB_SHA} 的预发布草稿" >&2
    return 1
  fi

  # 重试时只补缺失文件。已有文件的校验和须一致，避免混用两次构建的产物。
  assets="$(gh api "repos/$repo/releases/$(jq -er '.databaseId' <<<"$release")" --jq '.assets')"
  for file in "${files[@]}"; do
    remote_digest="$(jq -r --arg name "${file##*/}" '.[] | select(.name == $name) | (.digest // "unknown")' <<<"$assets")"
    if [[ -z "$remote_digest" ]]; then
      missing+=("$file")
      continue
    fi
    digest="$(sha256sum "$file")"
    if [[ "$remote_digest" != "sha256:${digest%% *}" ]]; then
      echo "::error::${TAG} 已有 ${file##*/}，校验和与本次产物不同，请从原构建重试上传" >&2
      return 1
    fi
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    gh release upload "$TAG" "${missing[@]}"
  fi
}

case "$STEP" in
  prepare)
    rm -rf "$OUT"
    mkdir -p "$OUT"
    cp "$ROOT/dist/ArkClash-${VERSION}-release-unsigned.hap" "$OUT/$MAIN_HAP"
    cp "$ROOT/dist/ArkClash-${VERSION}-release-tablet-pc-unsigned.hap" "$OUT/$TABLET_HAP"
    (cd "$OUT" && sha256sum "$MAIN_HAP" "$TABLET_HAP" > SHA256SUMS && cat SHA256SUMS)
    ;;
  upload|prerelease)
    cd "$OUT"
    if [[ "$STEP" == 'prerelease' ]]; then
      upload_prerelease "$3"
    else
      gh release upload "$TAG" "$MAIN_HAP" "$TABLET_HAP" SHA256SUMS --clobber
    fi
    raw_file="$(mktemp)"
    notes_file="$(mktemp)"
    commits_file="$(mktemp)"
    trap 'rm -f "$raw_file" "$notes_file" "$commits_file"' EXIT
    gh release view "$TAG" --json body --jq .body > "$raw_file"
    if ! grep -q '<!-- arkclash-release-notes -->' "$raw_file"; then
      format_args=(
        --tag "$TAG"
        --repo "$repo"
        --notes-file "$ROOT/docs/releases/${TAG}.md"
        --raw-file "$raw_file"
        --output "$notes_file"
      )
      # GitHub --generate-notes 只列已合并 PR；预发布若存在候选分支直推提交，补传 git 提交范围供汇总。
      if [[ "$STEP" == 'prerelease' ]] && git -C "$ROOT" rev-parse --verify --quiet "${3}^{commit}" >/dev/null 2>&1; then
        git -C "$ROOT" log --no-merges --format=$'%h\t%s' "${3}..HEAD" > "$commits_file"
        if [[ -s "$commits_file" ]]; then
          format_args+=(--commits-file "$commits_file")
        fi
      fi
      python3 "$ROOT/scripts/ci/format-release-notes.py" "${format_args[@]}"
      gh release edit "$TAG" --notes-file "$notes_file"
    fi
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
      is_draft="$(gh release view "$TAG" --json isDraft --jq .isDraft 2>/dev/null || echo false)"
      release_url="$(gh release view "$TAG" --json url --jq .url 2>/dev/null || true)"
      if [[ "$is_draft" == "true" ]]; then
        printf '### Draft Release 已就绪\n\n已上传未签名安装包与校验和至草稿 [%s](%s)，确认更新说明和测试结果后点击 **Publish release** 公开此版本并打 tag。\n' \
          "$TAG" "$release_url" >> "$GITHUB_STEP_SUMMARY"
      fi
    fi
    ;;
  *)
    echo "用法：$0 prepare|upload <tag> 或 prerelease <tag> <上个正式版 tag>" >&2
    exit 1
    ;;
esac
