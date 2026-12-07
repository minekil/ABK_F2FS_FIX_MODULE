#!/usr/bin/env bash
set -euo pipefail

MODULE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if [ -f "$MODULE_DIR/module.conf" ]; then
  # shellcheck disable=SC1091
  source "$MODULE_DIR/module.conf"
fi

# ---------------------------------------------------------------------------
# 实验 E 预设：只回滚 block/ 的请求提交与合并路径（blk-mq.c、blk-mq.h、
# blk-merge.c、elevator.c）。不碰 blk-crypto*、bdev.c、genhd.c、partitions/*、
# blk-settings.c —— 这些是 dm-default-key / inlinecrypt / 分区扫描的命门，
# 也是实验 D 无限重启的最可能来源。
#
# 任何一项失配都明确失败（不降级、不整目录覆盖），最坏结果只是 CI 编译前失败，
# 不会产出刷机包。
# ---------------------------------------------------------------------------
export ABK_STORAGE_ROLLBACK_SUBMODULES="${ABK_STORAGE_ROLLBACK_SUBMODULES:-block}"
export ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE=0
export ABK_STORAGE_ROLLBACK_ALLOW_NEIGHBOR=0
export ABK_STORAGE_ROLLBACK_ALLOW_PARTIAL=0
export ABK_STORAGE_ROLLBACK_ALLOW_FUZZ=1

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
abk_log "preset: experiment E (block request path only)"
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

abk_storage_rollback_print_summary

abk_log "done"
