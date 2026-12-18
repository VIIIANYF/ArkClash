#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
if [[ ! -f third_party/mahoro/Cargo.toml ]]; then
  echo '缺少 Mahoro 子模块，请执行 git submodule update --init third_party/mahoro' >&2
  exit 1
fi
if ! command -v cargo >/dev/null; then
  echo '未找到 cargo，请先安装 Rust 工具链' >&2
  exit 1
fi
manifest=core/rust/Cargo.toml
args=(--manifest-path "$manifest" --locked)
if [[ "$1" != arkstore ]]; then
  ARKCLASH_QUICKJS="$(bash "$ROOT/scripts/core/prepare-quickjs.sh")"
  export ARKCLASH_QUICKJS
fi
case "$1" in
  test) exec cargo test "${args[@]}" --workspace ;;
  lint)
    cargo fmt --manifest-path "$manifest" --check
    cargo metadata "${args[@]}" --no-deps --format-version 1 | python3 scripts/ci/check-rust-core-arch.py
    exec cargo clippy "${args[@]}" --workspace --all-targets --no-deps -- -D warnings
    ;;
  arkstore|mahoro-check|mahoro-smoke) ;;
  *) echo "未知 Rust 构建目标：$1" >&2; exit 2 ;;
esac

# shellcheck source=scripts/env.sh
source "$ROOT/scripts/env.sh"
use_abi
llvm="$OHOS_SDK/native/llvm/bin"
clang="$llvm/$ABI_TRIPLE-clang"
if [[ ! -x "$clang" ]]; then
  echo "OHOS NDK not found at $OHOS_SDK; set OHOS_SDK" >&2
  exit 1
fi
triple_env="${ABI_TRIPLE//-/_}"
target="CARGO_TARGET_$(printf '%s' "$triple_env" | tr '[:lower:]' '[:upper:]')"
export "CC_${triple_env}=$clang" "AR_${triple_env}=$llvm/llvm-ar" "${target}_LINKER=$clang"
args+=(--target "$ABI_TRIPLE" --target-dir "$ROOT/core/rust/target")

if [[ "$1" == arkstore ]]; then
  export "${target}_RUSTFLAGS=-C link-arg=-Wl,-soname,libarkstore_impl.so"
  cargo build "${args[@]}" -p arkstore_impl --profile arkstore
  mkdir -p "entry/libs/$ABI"
  cp "core/rust/target/$ABI_TRIPLE/arkstore/libarkstore_impl.so" "entry/libs/$ABI/"
  exit
fi

# 真正链接嵌入式测试程序。它不是 NAPI 的 libclash.so，绝不能进入 entry/libs。
args+=(-p ark-api --test mahoro)
if [[ "$1" == mahoro-check ]]; then
  exec cargo test "${args[@]}" --no-run
fi
export "${target}_RUNNER=scripts/core/smoke.sh"
exec cargo test "${args[@]}"
