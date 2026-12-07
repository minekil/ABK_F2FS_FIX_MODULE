#!/usr/bin/env bash
set -euo pipefail

MODULE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if [ -f "$MODULE_DIR/module.conf" ]; then
  # shellcheck disable=SC1091
  source "$MODULE_DIR/module.conf"
fi

# ---------------------------------------------------------------------------
# 实验 C 预设：只回滚 fs/f2fs（不动 ufs / block / dm-core-crypto）。
#
# 用途：在 6.1.157(android14-6.1-2025-12 分支头) 上验证「卡开机界面」是否
# 由 f2fs 回滚造成，还是由 block / ufs 回滚造成。所有值都可以在 ABK 的
# custom_external_modules 之外的 CI env 里覆盖（这里用 :- 只在未设置时生效）。
#
# 注意：当前分支头比 r22 tag 多两个 2026-05 的 f2fs 提交，任何预生成的
# 月度补丁都无法精确匹配 fs/f2fs/compress.c，所以这一档**必须**开
# ALLOW_BASELINE_RESTORE 才能编过 —— 也就是用 2024-01_r24 的 fs/f2fs 整目录
# 覆盖当前树（等价于 run#8 实际走过的路径，但范围只剩 f2fs）。
# ---------------------------------------------------------------------------
export ABK_STORAGE_ROLLBACK_SUBMODULES="${ABK_STORAGE_ROLLBACK_SUBMODULES:-ufs block dm f2fs fixups}"
export ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE="${ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE:-1}"
export ABK_STORAGE_ROLLBACK_ALLOW_NEIGHBOR="${ABK_STORAGE_ROLLBACK_ALLOW_NEIGHBOR:-0}"
export ABK_STORAGE_ROLLBACK_ALLOW_PARTIAL="${ABK_STORAGE_ROLLBACK_ALLOW_PARTIAL:-0}"
export ABK_STORAGE_ROLLBACK_ALLOW_FUZZ="${ABK_STORAGE_ROLLBACK_ALLOW_FUZZ:-1}"

# shellcheck disable=SC1091
source "$MODULE_DIR/scripts/libabk.sh"
# shellcheck disable=SC1091
source "$MODULE_DIR/scripts/abk_storage_rollback_suite.sh"

abk_require_env KERNEL_ROOT CUSTOM_EXTERNAL_MODULE_STAGE

module_name="${ABK_MODULE_SET_NAME:-${ABK_MODULE_NAME:-ABK external module}}"
module_version="${ABK_MODULE_SET_VERSION:-${ABK_MODULE_VERSION:-unknown}}"

abk_log "module: $module_name"
abk_log "version: $module_version"
abk_log "stage: $CUSTOM_EXTERNAL_MODULE_STAGE"
abk_log "kernel root: $KERNEL_ROOT"
if [ -n "${ABK_MODULE_CHILD_ID:-}" ]; then
  abk_log "module-set child: ${ABK_MODULE_CHILD_ID}"
fi

case "$CUSTOM_EXTERNAL_MODULE_STAGE" in
  after_patch)
    abk_storage_rollback_suite_apply_selected
    ;;
  *)
    abk_die "unsupported CUSTOM_EXTERNAL_MODULE_STAGE: $CUSTOM_EXTERNAL_MODULE_STAGE"
    ;;
esac

# Always end with an explicit path summary (exact / neighbor / baseline /
# no-op / skipped / failed) so a failed build log tells which route was taken
# and which patch file was used, and in which direction.
abk_storage_rollback_print_summary

abk_log "done"
