#!/usr/bin/env bash
#
# ABK storage rollback suite.
#
# This script is sourced by setup.sh (see module.conf / ABK custom external
# module stage `after_patch`). It rolls back the storage stack of a kernel
# tree to the baseline that ABK's storage patches were written against, using
# pre-generated monthly patches stored under patches/<subdir>/<tag>.patch.
#
# Design rules (learned from run #2 / run #8 / the 2026-11 diagnosis):
#   1. The old script probed candidates with `>/dev/null 2>&1` and then died
#      with an unbound `$patch_file`; the real git error was swallowed. Every
#      probe here captures stderr and prints it on failure.
#   2. `git apply --allow-empty` does not exist before git 2.45. Hosted ABK
#      runners ship git 2.34/2.43, so every candidate probe failed with
#      "unknown option 'allow-empty'". Empty patches are handled with `-s`.
#   3. A whole `git apply --reverse` is atomic: either every hunk applies or
#      nothing is written. If the whole patch does not match, the suite splits
#      it per file, checks each file, and reports exactly which files failed.
#      It never silently replaces a directory.
#   4. Full-directory baseline replacement (the old implicit fallback that
#      overwrote fs/f2fs with android14-6.1-2024-01_r24) is OPT-IN only:
#      ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE=1. It is a large semantic
#      change, so it is never the default and it prints loud warnings.
#   5. The rollback set is selectable per submodule with
#      ABK_STORAGE_ROLLBACK_SUBMODULES, because rolling back block but not
#      dm/core (or vice versa) can leave FBE / inline-crypto expectations
#      inconsistent.
#
# Environment knobs (all optional):
#   ABK_STORAGE_ROLLBACK_SUBMODULES        comma/space list, default all:
#                                          ufs,block,dm,f2fs (aliases accepted;
#                                          `none` disables the whole suite)
#   ABK_STORAGE_ROLLBACK_ALLOW_NEIGHBOR    default 0. Use a patch from another
#                                          month when the exact month does not
#                                          apply (loud warning: baseline month
#                                          != kernel source month).
#   ABK_STORAGE_ROLLBACK_ALLOW_PARTIAL     default 0. Apply the files that do
#                                          apply and leave the rest untouched.
#                                          A partial rollback can produce a tree
#                                          that does not compile; diagnostic only.
#   ABK_STORAGE_ROLLBACK_ALLOW_FUZZ        default 1. For per-file degradation,
#                                          fall back to GNU patch with fuzz=3
#                                          when git apply refuses a single file.
#   ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE
#                                          default 0. Replace a whole submodule
#                                          directory with the upstream baseline
#                                          archive. Destructive and opt-in.
#   ABK_STORAGE_ROLLBACK_BASELINE_TAR      optional local baseline tar.gz
#                                          (mainly for offline CI tests).
#   ABK_STORAGE_ROLLBACK_ARCHIVE_BASE      archive URL base, default
#                                          https://android.googlesource.com/kernel/common/+archive

ABK_STORAGE_ROLLBACK_RESOLVED_TARGET_TAG=""
ABK_STORAGE_ROLLBACK_RESOLVED_KERNEL_BRANCH=""

# Per-candidate probe state (set by abk_storage_rollback_probe_patch_file).
ABK_STORAGE_ROLLBACK_PROBE_MODE=""
ABK_STORAGE_ROLLBACK_PROBE_ERROR=""

# Selection / failure state, consumed by diagnostics and the final summary.
ABK_STORAGE_ROLLBACK_SELECTED_MODE=""
ABK_STORAGE_ROLLBACK_SELECTED_PATCH=""
ABK_STORAGE_ROLLBACK_EXACT_PATCH=""
ABK_STORAGE_ROLLBACK_EXACT_PATCH_ERROR=""
ABK_STORAGE_ROLLBACK_LAST_APPLY_ERROR=""
ABK_STORAGE_ROLLBACK_LAST_FUZZ_ERROR=""
ABK_STORAGE_ROLLBACK_LAST_CANDIDATE=""

# Per-file plan. The patch is split into one file per `diff --git` section.
ABK_STORAGE_ROLLBACK_SPLIT_DIR=""
ABK_STORAGE_ROLLBACK_PLAN_TARGET_DIR=""
ABK_STORAGE_ROLLBACK_PLAN_TOTAL=0
ABK_STORAGE_ROLLBACK_PLAN_CLEAN=0
ABK_STORAGE_ROLLBACK_PLAN_FUZZ=0
ABK_STORAGE_ROLLBACK_PLAN_DONE=0
declare -a ABK_STORAGE_ROLLBACK_PLAN_FILES=()
declare -a ABK_STORAGE_ROLLBACK_PLAN_PARTS=()
declare -a ABK_STORAGE_ROLLBACK_PLAN_MODES=()
declare -a ABK_STORAGE_ROLLBACK_PLAN_ERRORS=()
declare -a ABK_STORAGE_ROLLBACK_PLAN_FAILED_FILES=()
declare -a ABK_STORAGE_ROLLBACK_PLAN_FAILED_PARTS=()
declare -a ABK_STORAGE_ROLLBACK_PLAN_FAILED_ERRORS=()
declare -a ABK_STORAGE_ROLLBACK_FAILED_FILES=()

# The final summary is accumulated per submodule (one line per rollback
# submodule) and printed by setup.sh at the end, and by the failure path.
declare -a ABK_STORAGE_ROLLBACK_SUMMARY_SUBMODULE=()
declare -a ABK_STORAGE_ROLLBACK_SUMMARY_STATUS=()
declare -a ABK_STORAGE_ROLLBACK_SUMMARY_PATCH=()
declare -a ABK_STORAGE_ROLLBACK_SUMMARY_DIRECTION=()

# ---------------------------------------------------------------------------
# Kernel branch / target tag resolution
# ---------------------------------------------------------------------------

abk_storage_rollback_common_dir() {
  local common_dir root_dir

  root_dir="$KERNEL_ROOT"
  common_dir="$root_dir/common"

  if [ -d "$common_dir" ]; then
    printf '%s\n' "$common_dir"
    return 0
  fi

  printf '%s\n' "$root_dir"
}

abk_storage_rollback_kernel_version_key() {
  local version patchlevel

  version="$(abk_kernel_make_value VERSION)"
  patchlevel="$(abk_kernel_make_value PATCHLEVEL)"
  printf '%s.%s\n' "$version" "$patchlevel"
}

abk_storage_rollback_kernel_branch() {
  local key

  if [ -n "$ABK_STORAGE_ROLLBACK_RESOLVED_KERNEL_BRANCH" ]; then
    printf '%s\n' "$ABK_STORAGE_ROLLBACK_RESOLVED_KERNEL_BRANCH"
    return 0
  fi

  key="$(abk_storage_rollback_kernel_version_key)"
  case "$key" in
    5.15)
      ABK_STORAGE_ROLLBACK_RESOLVED_KERNEL_BRANCH='android13-5.15'
      ;;
    6.1)
      ABK_STORAGE_ROLLBACK_RESOLVED_KERNEL_BRANCH='android14-6.1'
      ;;
    *)
      return 1
      ;;
  esac

  printf '%s\n' "$ABK_STORAGE_ROLLBACK_RESOLVED_KERNEL_BRANCH"
}

abk_storage_rollback_resolve_target_tag_from_os_patch_level_5_15() {
  case "${ABK_BUILD_OS_PATCH_LEVEL:-}" in
    2024-09) printf '%s\n' 'android13-5.15-2024-09_r8' ;;
    2024-11) printf '%s\n' 'android13-5.15-2024-11_r14' ;;
    2025-01) printf '%s\n' 'android13-5.15-2025-01_r7' ;;
    2025-03) printf '%s\n' 'android13-5.15-2025-03_r13' ;;
    2025-05) printf '%s\n' 'android13-5.15-2025-05_r15' ;;
    2025-07) printf '%s\n' 'android13-5.15-2025-07_r7' ;;
    2025-09) printf '%s\n' 'android13-5.15-2025-09_r12' ;;
    2025-12) printf '%s\n' 'android13-5.15-2025-12_r9' ;;
    2026-03) printf '%s\n' 'android13-5.15-2026-03_r12' ;;
    *) return 1 ;;
  esac
}

abk_storage_rollback_resolve_target_tag_from_os_patch_level_6_1() {
  case "${ABK_BUILD_OS_PATCH_LEVEL:-}" in
    2024-09) printf '%s\n' 'android14-6.1-2024-09_r14' ;;
    2024-10) printf '%s\n' 'android14-6.1-2024-10_r26' ;;
    2024-11) printf '%s\n' 'android14-6.1-2024-11_r14' ;;
    2024-12) printf '%s\n' 'android14-6.1-2024-12_r17' ;;
    2025-01) printf '%s\n' 'android14-6.1-2025-01_r29' ;;
    2025-02) printf '%s\n' 'android14-6.1-2025-02_r20' ;;
    2025-03) printf '%s\n' 'android14-6.1-2025-03_r15' ;;
    2025-04) printf '%s\n' 'android14-6.1-2025-04_r16' ;;
    2025-05) printf '%s\n' 'android14-6.1-2025-05_r13' ;;
    2025-06) printf '%s\n' 'android14-6.1-2025-06_r17' ;;
    2025-07) printf '%s\n' 'android14-6.1-2025-07_r12' ;;
    2025-08) printf '%s\n' 'android14-6.1-2025-08_r11' ;;
    2025-09) printf '%s\n' 'android14-6.1-2025-09_r32' ;;
    2025-12) printf '%s\n' 'android14-6.1-2025-12_r22' ;;
    2026-03) printf '%s\n' 'android14-6.1-2026-03_r15' ;;
    *) return 1 ;;
  esac
}

abk_storage_rollback_resolve_target_tag_from_os_patch_level() {
  local kernel_branch

  kernel_branch="$(abk_storage_rollback_kernel_branch)" || return 1
  case "$kernel_branch" in
    android13-5.15) abk_storage_rollback_resolve_target_tag_from_os_patch_level_5_15 ;;
    android14-6.1) abk_storage_rollback_resolve_target_tag_from_os_patch_level_6_1 ;;
    *) return 1 ;;
  esac
}

abk_storage_rollback_resolve_target_tag_from_sublevel_5_15() {
  case "$1" in
    153) printf '%s\n' 'android13-5.15-2024-09_r8' ;;
    167) printf '%s\n' 'android13-5.15-2024-11_r14' ;;
    170) printf '%s\n' 'android13-5.15-2025-01_r7' ;;
    178) printf '%s\n' 'android13-5.15-2025-03_r13' ;;
    180) printf '%s\n' 'android13-5.15-2025-05_r15' ;;
    185) printf '%s\n' 'android13-5.15-2025-07_r7' ;;
    189) printf '%s\n' 'android13-5.15-2025-09_r12' ;;
    194) printf '%s\n' 'android13-5.15-2025-12_r9' ;;
    197) printf '%s\n' 'android13-5.15-2026-03_r12' ;;
    *) return 1 ;;
  esac
}

abk_storage_rollback_resolve_target_tag_from_sublevel_6_1() {
  case "$1" in
    9[3-8]) printf '%s\n' 'android14-6.1-2024-09_r14' ;;
    99|10[0-9]|11[01]) printf '%s\n' 'android14-6.1-2024-10_r26' ;;
    11[2-4]) printf '%s\n' 'android14-6.1-2024-11_r14' ;;
    11[5-7]) printf '%s\n' 'android14-6.1-2024-12_r17' ;;
    11[89]|12[0-3]) printf '%s\n' 'android14-6.1-2025-01_r29' ;;
    12[4-7]) printf '%s\n' 'android14-6.1-2025-02_r20' ;;
    128) printf '%s\n' 'android14-6.1-2025-03_r15' ;;
    12[9]|13[0-3]) printf '%s\n' 'android14-6.1-2025-04_r16' ;;
    13[4-7]) printf '%s\n' 'android14-6.1-2025-05_r13' ;;
    13[89]|140) printf '%s\n' 'android14-6.1-2025-06_r17' ;;
    14[1-4]) printf '%s\n' 'android14-6.1-2025-07_r12' ;;
    14[5-6]) printf '%s\n' 'android14-6.1-2025-09_r32' ;;
    15[7-9]|160|161) printf '%s\n' 'android14-6.1-2025-12_r22' ;;
    162) printf '%s\n' 'android14-6.1-2026-03_r15' ;;
    *) return 1 ;;
  esac
}

abk_storage_rollback_resolve_target_tag_from_sublevel() {
  local sublevel="${1:-}"
  local kernel_branch

  kernel_branch="$(abk_storage_rollback_kernel_branch)" || return 1
  case "$kernel_branch" in
    android13-5.15) abk_storage_rollback_resolve_target_tag_from_sublevel_5_15 "$sublevel" ;;
    android14-6.1) abk_storage_rollback_resolve_target_tag_from_sublevel_6_1 "$sublevel" ;;
    *) return 1 ;;
  esac
}

abk_storage_rollback_resolve_target_tag() {
  local tag sublevel

  if [ -n "$ABK_STORAGE_ROLLBACK_RESOLVED_TARGET_TAG" ]; then
    printf '%s\n' "$ABK_STORAGE_ROLLBACK_RESOLVED_TARGET_TAG"
    return 0
  fi

  if tag="$(abk_storage_rollback_resolve_target_tag_from_os_patch_level)"; then
    ABK_STORAGE_ROLLBACK_RESOLVED_TARGET_TAG="$tag"
    printf '%s\n' "$ABK_STORAGE_ROLLBACK_RESOLVED_TARGET_TAG"
    return 0
  fi

  sublevel="${ABK_BUILD_SUB_LEVEL:-$(abk_kernel_sublevel)}"
  if tag="$(abk_storage_rollback_resolve_target_tag_from_sublevel "$sublevel")"; then
    ABK_STORAGE_ROLLBACK_RESOLVED_TARGET_TAG="$tag"
    printf '%s\n' "$ABK_STORAGE_ROLLBACK_RESOLVED_TARGET_TAG"
    return 0
  fi

  abk_die "unsupported storage rollback target for kernel=${ABK_BUILD_SUB_LEVEL:-unknown}: os_patch_level=${ABK_BUILD_OS_PATCH_LEVEL:-unknown}, sublevel=${sublevel:-unknown}"
}

abk_storage_rollback_require_git() {
  command -v git >/dev/null 2>&1 ||
    abk_die "git is required for the storage rollback suite but was not found in PATH"
}

# ---------------------------------------------------------------------------
# Patch discovery
# ---------------------------------------------------------------------------

abk_storage_rollback_patch_file() {
  local patch_subdir="$1"
  local target_tag patch_file

  target_tag="$(abk_storage_rollback_resolve_target_tag)"
  abk_log "resolved target tag: $target_tag"
  patch_file="$MODULE_DIR/patches/$patch_subdir/${target_tag}.patch"
  abk_require_file "$patch_file"
  printf '%s\n' "$patch_file"
}

# Print all patches of the given kernel branch, ordered from the target month
# outwards (nearest month first).
abk_storage_rollback_patch_candidates() {
  local patch_subdir="$1"
  local target_tag kernel_branch patch_dir
  local -a candidates=() ordered=()
  local total index left right found

  target_tag="$(abk_storage_rollback_resolve_target_tag)"
  kernel_branch="$(abk_storage_rollback_kernel_branch)"
  patch_dir="$MODULE_DIR/patches/$patch_subdir"

  mapfile -t ordered < <(
    find "$patch_dir" -maxdepth 1 -type f -name "${kernel_branch}-*.patch" -printf '%f\n' |
      LC_ALL=C sort
  )

  total="${#ordered[@]}"
  if [ "$total" -eq 0 ]; then
    return 1
  fi

  found=-1
  for index in "${!ordered[@]}"; do
    if [ "${ordered[$index]}" = "${target_tag}.patch" ]; then
      found="$index"
      break
    fi
  done

  if [ "$found" -lt 0 ]; then
    for index in "${!ordered[@]}"; do
      if [[ "${ordered[$index]}" > "${target_tag}.patch" ]]; then
        found="$index"
        break
      fi
    done
    if [ "$found" -lt 0 ]; then
      found=$((total - 1))
    fi
  fi

  left="$found"
  right=$((found + 1))

  while [ "$left" -ge 0 ] || [ "$right" -lt "$total" ]; do
    if [ "$left" -ge 0 ]; then
      candidates+=("$patch_dir/${ordered[$left]}")
      left=$((left - 1))
    fi
    if [ "$right" -lt "$total" ]; then
      candidates+=("$patch_dir/${ordered[$right]}")
      right=$((right + 1))
    fi
  done

  printf '%s\n' "${candidates[@]}"
}

# ---------------------------------------------------------------------------
# Environment flags / submodule selection
# ---------------------------------------------------------------------------

abk_storage_rollback_env_flag() {
  local name="$1"
  local default="$2"
  local value

  value="${!name:-}"
  if [ -z "$value" ]; then
    printf '%s\n' "$default"
    return 0
  fi

  case "$value" in
    1|true|TRUE|yes|YES|on|ON) printf '1\n' ;;
    0|false|FALSE|no|NO|off|OFF) printf '0\n' ;;
    *)
      abk_die "invalid boolean value for $name: '$value' (use 1 or 0)"
      ;;
  esac
}

abk_storage_rollback_allow_neighbor() {
  [ "$(abk_storage_rollback_env_flag ABK_STORAGE_ROLLBACK_ALLOW_NEIGHBOR 0)" = "1" ]
}

abk_storage_rollback_allow_partial() {
  [ "$(abk_storage_rollback_env_flag ABK_STORAGE_ROLLBACK_ALLOW_PARTIAL 0)" = "1" ]
}

abk_storage_rollback_allow_fuzz() {
  [ "$(abk_storage_rollback_env_flag ABK_STORAGE_ROLLBACK_ALLOW_FUZZ 1)" = "1" ]
}

abk_storage_rollback_allow_baseline_restore() {
  [ "$(abk_storage_rollback_env_flag ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE 0)" = "1" ]
}

abk_storage_rollback_submodule_arg() {
  local submodule="$1"

  case "$submodule" in
    ufs) printf '%s\n' 'storage_ufs_rollback' ;;
    block) printf '%s\n' 'storage_block_rollback' ;;
    dm|dm_core_crypto) printf '%s\n' 'storage_dm_core_crypto_rollback' ;;
    f2fs) printf '%s\n' 'storage_f2fs_rollback' ;;
    fixups|common_fixups) printf '%s\n' 'storage_common_fixups' ;;
    *) printf '%s\n' "$submodule" ;;
  esac
}

abk_storage_rollback_submodule_enabled() {
  local wanted child_id
  local selection="${ABK_STORAGE_ROLLBACK_SUBMODULES:-all}"

  wanted="$(abk_storage_rollback_submodule_arg "$1")"

  case ",$selection," in
    *,none,*|*,no,*)
      return 1
      ;;
    *,all,*)
      return 0
      ;;
  esac

  selection="${selection//,/ }"
  for child_id in $selection; do
    [ "$(abk_storage_rollback_submodule_arg "$child_id")" = "$wanted" ] && return 0
  done
  return 1
}

# ---------------------------------------------------------------------------
# Summary bookkeeping
# ---------------------------------------------------------------------------

abk_storage_rollback_record_summary() {
  local submodule="$1"
  local status="$2"
  local patch="$3"
  local direction="$4"

  ABK_STORAGE_ROLLBACK_SUMMARY_SUBMODULE+=("$submodule")
  ABK_STORAGE_ROLLBACK_SUMMARY_STATUS+=("$status")
  ABK_STORAGE_ROLLBACK_SUMMARY_PATCH+=("$patch")
  ABK_STORAGE_ROLLBACK_SUMMARY_DIRECTION+=("$direction")
}

abk_storage_rollback_print_summary() {
  local index total target_tag

  target_tag="$(abk_storage_rollback_resolve_target_tag 2>/dev/null || printf 'unknown')"
  total="${#ABK_STORAGE_ROLLBACK_SUMMARY_SUBMODULE[@]}"

  abk_log "summary: target tag=${target_tag}, kernel branch=$(abk_storage_rollback_kernel_branch 2>/dev/null || printf 'unknown')"
  abk_log "summary: submodule selection=${ABK_STORAGE_ROLLBACK_SUBMODULES:-all}"
  if [ "$total" -eq 0 ]; then
    abk_log "summary: (no rollback submodule was executed)"
    return 0
  fi
  abk_log "summary: SUBMODULE | STATUS | PATCH | DIRECTION"
  for index in "${!ABK_STORAGE_ROLLBACK_SUMMARY_SUBMODULE[@]}"; do
    printf '[ABK storage rollback]   %s | %s | %s | %s\n' \
      "${ABK_STORAGE_ROLLBACK_SUMMARY_SUBMODULE[$index]}" \
      "${ABK_STORAGE_ROLLBACK_SUMMARY_STATUS[$index]}" \
      "${ABK_STORAGE_ROLLBACK_SUMMARY_PATCH[$index]}" \
      "${ABK_STORAGE_ROLLBACK_SUMMARY_DIRECTION[$index]}"
  done
}

abk_storage_rollback_fail() {
  abk_storage_rollback_print_summary >&2 || true
  abk_die "$@"
}

# ---------------------------------------------------------------------------
# Whole-patch probing (atomic)
# ---------------------------------------------------------------------------

abk_storage_rollback_log_git_output() {
  local label="$1"
  local output="$2"
  local line

  [ -n "$output" ] || return 0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    abk_log "  [$label] $line" >&2
  done <<< "$output"
}

abk_storage_rollback_log_probe_failure() {
  local patch_file="$1"
  local tag_name
  tag_name="$(basename "$patch_file" .patch)"
  abk_warn "candidate $tag_name did not match ($patch_file)"
  abk_storage_rollback_log_git_output "git apply" "$ABK_STORAGE_ROLLBACK_PROBE_ERROR"
}

# Probe one whole patch without writing anything.
# Sets ABK_STORAGE_ROLLBACK_PROBE_MODE (reverse|already) and
# ABK_STORAGE_ROLLBACK_PROBE_ERROR on failure.
abk_storage_rollback_probe_patch_file() {
  local patch_file="$1"
  local target_dir="$2"
  local output

  ABK_STORAGE_ROLLBACK_PROBE_MODE=""
  ABK_STORAGE_ROLLBACK_PROBE_ERROR=""

  # An empty patch means "this month had no difference for this submodule";
  # git apply rejects empty input ("No valid patches in input"), and
  # `--allow-empty` only exists on git >= 2.45. Treat it as a no-op here.
  if [ ! -s "$patch_file" ]; then
    ABK_STORAGE_ROLLBACK_PROBE_MODE="empty"
    return 0
  fi

  if output="$(git -C "$target_dir" apply --reverse --check "$patch_file" 2>&1)"; then
    ABK_STORAGE_ROLLBACK_PROBE_MODE="reverse"
    ABK_STORAGE_ROLLBACK_PROBE_ERROR=""
    return 0
  fi
  ABK_STORAGE_ROLLBACK_PROBE_ERROR="$output"

  if output="$(git -C "$target_dir" apply --check "$patch_file" 2>&1)"; then
    ABK_STORAGE_ROLLBACK_PROBE_MODE="already"
    ABK_STORAGE_ROLLBACK_PROBE_ERROR=""
    return 0
  fi
  ABK_STORAGE_ROLLBACK_PROBE_ERROR="${ABK_STORAGE_ROLLBACK_PROBE_ERROR}"$'\n'"${output}"

  return 1
}

abk_storage_rollback_apply_whole_patch() {
  local patch_file="$1"
  local target_dir="$2"
  local output

  if output="$(git -C "$target_dir" apply --reverse "$patch_file" 2>&1)"; then
    [ -z "$output" ] || abk_log "git apply: $output"
    return 0
  fi

  ABK_STORAGE_ROLLBACK_LAST_APPLY_ERROR="$output"
  abk_warn "git apply --reverse failed for $patch_file"
  abk_storage_rollback_log_git_output "git apply" "$output"
  return 1
}

# ---------------------------------------------------------------------------
# Per-file degradation
# ---------------------------------------------------------------------------

abk_storage_rollback_split_patch() {
  local patch_file="$1"
  local out_dir
  local split_status=0

  if [ ! -s "$patch_file" ]; then
    return 1
  fi

  abk_storage_rollback_reset_plan
  out_dir="$(mktemp -d)"
  ABK_STORAGE_ROLLBACK_SPLIT_DIR="$out_dir"

  python3 - "$patch_file" "$out_dir" <<'PY' || split_status=$?
import os
import re
import sys

src, out_dir = sys.argv[1], sys.argv[2]
with open(src, "rb") as fh:
    data = fh.read()

if b"\r\n" in data:
    sys.stderr.write("patch file has CRLF line endings; refusing to split\n")
    sys.exit(2)

chunks = []
current = None
for line in data.splitlines(keepends=True):
    match = re.match(rb"diff --git a/(.+) b/(.+?)\n?$", line)
    if match:
        current = {"name": match.group(2).decode("utf-8", "replace"), "lines": []}
        chunks.append(current)
    if current is not None:
        current["lines"].append(line)

if not chunks:
    sys.stderr.write("no diff --git sections found in patch\n")
    sys.exit(3)

manifest = []
for index, chunk in enumerate(chunks):
    part = "%04d.patch" % index
    with open(os.path.join(out_dir, part), "wb") as fh:
        fh.write(b"".join(chunk["lines"]))
    manifest.append(part + "\t" + chunk["name"])

with open(os.path.join(out_dir, "files.list"), "w", encoding="utf-8", newline="\n") as fh:
    fh.write("\n".join(manifest) + "\n")
PY
  if [ "$split_status" -ne 0 ] || [ ! -f "${ABK_STORAGE_ROLLBACK_SPLIT_DIR}/files.list" ]; then
    abk_warn "failed to split $patch_file into per-file patches"
    rm -rf "$out_dir"
    ABK_STORAGE_ROLLBACK_SPLIT_DIR=""
    return 1
  fi
}

abk_storage_rollback_patch_tool_available() {
  command -v patch >/dev/null 2>&1
}

# Dry-run GNU patch with fuzz, purely to classify one file. --batch keeps it
# non-interactive; a non-zero exit means the file cannot be rolled back even
# with fuzz.
abk_storage_rollback_fuzz_check() {
  local part="$1"
  local target_dir="$2"
  local output

  if ! abk_storage_rollback_patch_tool_available; then
    return 1
  fi

  if output="$(patch -R -p1 --fuzz=3 --batch --forward --dry-run --no-backup-if-mismatch -d "$target_dir" -i "$part" 2>&1)"; then
    ABK_STORAGE_ROLLBACK_LAST_FUZZ_ERROR=""
    return 0
  fi

  ABK_STORAGE_ROLLBACK_LAST_FUZZ_ERROR="$(printf '%s\n' "$output" | tail -n 3)"
  return 1
}

abk_storage_rollback_fuzz_apply() {
  local part="$1"
  local target_dir="$2"
  local output

  if output="$(patch -R -p1 --fuzz=3 --batch --forward --no-backup-if-mismatch -d "$target_dir" -i "$part" 2>&1)"; then
    [ -z "$output" ] || abk_log "patch: $(printf '%s\n' "$output" | tail -n 1)"
    return 0
  fi

  ABK_STORAGE_ROLLBACK_LAST_FUZZ_ERROR="$(printf '%s\n' "$output" | tail -n 5)"
  return 1
}

abk_storage_rollback_reset_plan() {
  ABK_STORAGE_ROLLBACK_PLAN_TOTAL=0
  ABK_STORAGE_ROLLBACK_PLAN_CLEAN=0
  ABK_STORAGE_ROLLBACK_PLAN_FUZZ=0
  ABK_STORAGE_ROLLBACK_PLAN_DONE=0
  ABK_STORAGE_ROLLBACK_PLAN_FILES=()
  ABK_STORAGE_ROLLBACK_PLAN_PARTS=()
  ABK_STORAGE_ROLLBACK_PLAN_MODES=()
  ABK_STORAGE_ROLLBACK_PLAN_ERRORS=()
  ABK_STORAGE_ROLLBACK_PLAN_FAILED_FILES=()
  ABK_STORAGE_ROLLBACK_PLAN_FAILED_PARTS=()
  ABK_STORAGE_ROLLBACK_PLAN_FAILED_ERRORS=()
  ABK_STORAGE_ROLLBACK_FAILED_FILES=()
  ABK_STORAGE_ROLLBACK_EXACT_PATCH_ERROR=""
  ABK_STORAGE_ROLLBACK_LAST_FUZZ_ERROR=""
}

abk_storage_rollback_cleanup_split() {
  if [ -n "$ABK_STORAGE_ROLLBACK_SPLIT_DIR" ] && [ -d "$ABK_STORAGE_ROLLBACK_SPLIT_DIR" ]; then
    rm -rf "$ABK_STORAGE_ROLLBACK_SPLIT_DIR"
  fi
  ABK_STORAGE_ROLLBACK_SPLIT_DIR=""
}

# Read-only classification of every file in the patch against target_dir.
# Clean files are applied later by abk_storage_rollback_apply_patch_by_file;
# failed files are reported with the exact git/patch stderr.
abk_storage_rollback_plan_patch_by_file() {
  local patch_file="$1"
  local target_dir="$2"
  local part path output reverse_output forward_output
  local -a failed_parts=()

  ABK_STORAGE_ROLLBACK_PLAN_TARGET_DIR="$target_dir"

  if ! abk_storage_rollback_split_patch "$patch_file"; then
    return 1
  fi

  while IFS=$'\t' read -r part path; do
    [ -n "$part" ] || continue
    [ -n "$path" ] || continue

    ABK_STORAGE_ROLLBACK_PLAN_TOTAL=$((ABK_STORAGE_ROLLBACK_PLAN_TOTAL + 1))

    if output="$(git -C "$target_dir" apply --reverse --check "$ABK_STORAGE_ROLLBACK_SPLIT_DIR/$part" 2>&1)"; then
      ABK_STORAGE_ROLLBACK_PLAN_CLEAN=$((ABK_STORAGE_ROLLBACK_PLAN_CLEAN + 1))
      ABK_STORAGE_ROLLBACK_PLAN_FILES+=("$path")
      ABK_STORAGE_ROLLBACK_PLAN_PARTS+=("$part")
      ABK_STORAGE_ROLLBACK_PLAN_MODES+=("reverse")
      ABK_STORAGE_ROLLBACK_PLAN_ERRORS+=("")
      continue
    fi
    reverse_output="$output"

    if output="$(git -C "$target_dir" apply --check "$ABK_STORAGE_ROLLBACK_SPLIT_DIR/$part" 2>&1)"; then
      ABK_STORAGE_ROLLBACK_PLAN_CLEAN=$((ABK_STORAGE_ROLLBACK_PLAN_CLEAN + 1))
      ABK_STORAGE_ROLLBACK_PLAN_FILES+=("$path")
      ABK_STORAGE_ROLLBACK_PLAN_PARTS+=("$part")
      ABK_STORAGE_ROLLBACK_PLAN_MODES+=("already")
      ABK_STORAGE_ROLLBACK_PLAN_ERRORS+=("")
      continue
    fi
    forward_output="$output"

    if abk_storage_rollback_allow_fuzz && abk_storage_rollback_fuzz_check "$ABK_STORAGE_ROLLBACK_SPLIT_DIR/$part" "$target_dir"; then
      ABK_STORAGE_ROLLBACK_PLAN_FUZZ=$((ABK_STORAGE_ROLLBACK_PLAN_FUZZ + 1))
      ABK_STORAGE_ROLLBACK_PLAN_FILES+=("$path")
      ABK_STORAGE_ROLLBACK_PLAN_PARTS+=("$part")
      ABK_STORAGE_ROLLBACK_PLAN_MODES+=("fuzz")
      ABK_STORAGE_ROLLBACK_PLAN_ERRORS+=("")
      continue
    fi

    ABK_STORAGE_ROLLBACK_PLAN_FAILED_FILES+=("$path")
    ABK_STORAGE_ROLLBACK_PLAN_FAILED_PARTS+=("$part")
    ABK_STORAGE_ROLLBACK_PLAN_FAILED_ERRORS+=("git reverse: ${reverse_output}"$'\n'"git forward: ${forward_output}"$'\n'"patch fuzz: ${ABK_STORAGE_ROLLBACK_LAST_FUZZ_ERROR:-unavailable}")
  done < "$ABK_STORAGE_ROLLBACK_SPLIT_DIR/files.list"

  if [ "${#ABK_STORAGE_ROLLBACK_PLAN_FAILED_FILES[@]}" -eq 0 ]; then
    abk_log "per-file check: all ${ABK_STORAGE_ROLLBACK_PLAN_TOTAL} files can be rolled back"
    return 0
  fi

  return 1
}

# Apply the clean/fuzz parts of the plan. Files already at the baseline are
# skipped. Any unexpected apply failure is collected in ABK_..._FAILED_FILES.
abk_storage_rollback_apply_patch_by_file() {
  local index path part mode output

  for index in "${!ABK_STORAGE_ROLLBACK_PLAN_FILES[@]}"; do
    path="${ABK_STORAGE_ROLLBACK_PLAN_FILES[$index]}"
    part="${ABK_STORAGE_ROLLBACK_PLAN_PARTS[$index]}"
    mode="${ABK_STORAGE_ROLLBACK_PLAN_MODES[$index]}"

    if [ ! -f "$ABK_STORAGE_ROLLBACK_SPLIT_DIR/$part" ]; then
      ABK_STORAGE_ROLLBACK_FAILED_FILES+=("$path")
      continue
    fi

    case "$mode" in
      already)
        abk_log "file already at baseline: $path"
        ;;
      reverse)
        if ! output="$(git -C "$ABK_STORAGE_ROLLBACK_PLAN_TARGET_DIR" apply --reverse "$ABK_STORAGE_ROLLBACK_SPLIT_DIR/$part" 2>&1)"; then
          abk_warn "git apply --reverse failed for $path"
          abk_storage_rollback_log_git_output "git apply" "$output"
          ABK_STORAGE_ROLLBACK_FAILED_FILES+=("$path")
          continue
        fi
        [ -z "$output" ] || abk_log "git apply: $(printf '%s\n' "$output" | tail -n 1)"
        ;;
      fuzz)
        abk_warn "file needed patch fuzz=3 to roll back: $path (review the result)"
        if ! abk_storage_rollback_fuzz_apply "$ABK_STORAGE_ROLLBACK_SPLIT_DIR/$part" "$ABK_STORAGE_ROLLBACK_PLAN_TARGET_DIR"; then
          abk_warn "patch -R --fuzz=3 failed for $path"
          abk_storage_rollback_log_git_output "patch" "$ABK_STORAGE_ROLLBACK_LAST_FUZZ_ERROR"
          ABK_STORAGE_ROLLBACK_FAILED_FILES+=("$path")
          continue
        fi
        ;;
      *)
        abk_warn "internal error: unknown plan mode '$mode' for $path"
        ABK_STORAGE_ROLLBACK_FAILED_FILES+=("$path")
        ;;
    esac
    ABK_STORAGE_ROLLBACK_PLAN_DONE=$((ABK_STORAGE_ROLLBACK_PLAN_DONE + 1))
  done

  [ "${#ABK_STORAGE_ROLLBACK_FAILED_FILES[@]}" -eq 0 ]
}

# Print the failed files and the failing hunk headers of the patch.
abk_storage_rollback_report_patch_plan() {
  local patch_file="$1"
  local index path part

  if [ "${#ABK_STORAGE_ROLLBACK_PLAN_FAILED_FILES[@]}" -eq 0 ]; then
    return 0
  fi

  abk_warn "rollback patch does not fully apply: $patch_file"
  abk_warn "clean files: $ABK_STORAGE_ROLLBACK_PLAN_CLEAN, fuzz-needed files: $ABK_STORAGE_ROLLBACK_PLAN_FUZZ, failed files: ${#ABK_STORAGE_ROLLBACK_PLAN_FAILED_FILES[@]}"

  for index in "${!ABK_STORAGE_ROLLBACK_PLAN_FAILED_FILES[@]}"; do
    path="${ABK_STORAGE_ROLLBACK_PLAN_FAILED_FILES[$index]}"
    part="${ABK_STORAGE_ROLLBACK_PLAN_FAILED_PARTS[$index]}"
    abk_warn "  FAILED FILE: $path"
    if [ -f "$ABK_STORAGE_ROLLBACK_SPLIT_DIR/$part" ]; then
      abk_warn "    failing hunks:"
      awk '/^@@/ { print "      " $0 }' "$ABK_STORAGE_ROLLBACK_SPLIT_DIR/$part" | head -n 8 >&2
    fi
    printf '%s\n' "${ABK_STORAGE_ROLLBACK_PLAN_FAILED_ERRORS[$index]}" |
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        abk_warn "    $line"
      done
  done

  case "$patch_file" in
    *storage_f2fs_rollback*)
      if printf '%s\n' "${ABK_STORAGE_ROLLBACK_PLAN_FAILED_FILES[*]}" | grep -q 'fs/f2fs/compress.c'; then
        abk_warn "fs/f2fs/compress.c is the usual mismatch on 6.1.157 / 2025-12. The"
        abk_warn "2025-12 branch head carries two 2026-05 f2fs commits"
        abk_warn "(5ee5d72356 page_array_alloc/free take sbi, fcc0db764e dic->sbi UAF"
        abk_warn "fix) that post-date the android14-6.1-2025-12_r22 tag, so the r22"
        abk_warn "patch cannot reverse cleanly. Options: set"
        abk_warn "ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE=1 to replace fs/f2fs"
        abk_warn "with the android14-6.1-2024-01_r24 baseline (explicit, loud, and"
        abk_warn "reverts the 2026-05 fixes), drop f2fs from"
        abk_warn "ABK_STORAGE_ROLLBACK_SUBMODULES, or build from tag r22 instead of"
        abk_warn "the branch head."
      fi
      ;;
  esac
}

abk_storage_rollback_failure_summary() {
  local target_tag kernel_branch sublevel

  target_tag="$(abk_storage_rollback_resolve_target_tag 2>/dev/null || printf 'unknown')"
  kernel_branch="$(abk_storage_rollback_kernel_branch 2>/dev/null || printf 'unknown')"
  sublevel="${ABK_BUILD_SUB_LEVEL:-$(abk_kernel_sublevel 2>/dev/null || printf 'unknown')}"

  printf '%s\n' "storage rollback failed" >&2
  printf '%s\n' "  kernel branch: ${kernel_branch}, sublevel: ${sublevel}, os_patch_level: ${ABK_BUILD_OS_PATCH_LEVEL:-unknown}" >&2
  printf '%s\n' "  target tag: ${target_tag}" >&2
  if [ -n "$ABK_STORAGE_ROLLBACK_LAST_CANDIDATE" ]; then
    printf '%s\n' "  last candidate: $(basename "$ABK_STORAGE_ROLLBACK_LAST_CANDIDATE")" >&2
  fi
  if [ -n "$ABK_STORAGE_ROLLBACK_EXACT_PATCH_ERROR" ]; then
    printf '%s\n' "  exact patch git error:" >&2
    printf '%s\n' "$ABK_STORAGE_ROLLBACK_EXACT_PATCH_ERROR" | sed 's/^/    /' >&2
  fi
  if [ -n "$ABK_STORAGE_ROLLBACK_LAST_APPLY_ERROR" ]; then
    printf '%s\n' "  last apply error:" >&2
    printf '%s\n' "$ABK_STORAGE_ROLLBACK_LAST_APPLY_ERROR" | sed 's/^/    /' >&2
  fi
  if [ "${#ABK_STORAGE_ROLLBACK_PLAN_FAILED_FILES[@]}" -gt 0 ]; then
    printf '%s\n' "  files that could not be rolled back:" >&2
    printf '%s\n' "${ABK_STORAGE_ROLLBACK_PLAN_FAILED_FILES[@]}" | sed 's/^/    /' >&2
  fi
  printf '%s\n' "hints:" >&2
  printf '%s\n' "  - run in a clean kernel tree (git apply is used, not patch on a dirty tree)" >&2
  printf '%s\n' "  - ABK_STORAGE_ROLLBACK_ALLOW_NEIGHBOR=1 tries another month (risk: baseline month != source month)" >&2
  printf '%s\n' "  - ABK_STORAGE_ROLLBACK_ALLOW_PARTIAL=1 applies only the files that match (may not compile)" >&2
  printf '%s\n' "  - ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE=1 replaces the whole submodule with the 2024-01 baseline (destructive)" >&2
}

# ---------------------------------------------------------------------------
# Baseline tree restore (opt-in, destructive)
# ---------------------------------------------------------------------------

abk_storage_rollback_baseline_tag() {
  case "$(abk_storage_rollback_kernel_branch)" in
    android13-5.15) printf '%s\n' 'android13-5.15-2024-08_r6' ;;
    android14-6.1) printf '%s\n' 'android14-6.1-2024-01_r24' ;;
    *) return 1 ;;
  esac
}

# Replace one submodule directory with the upstream baseline archive.
#
# This is the old implicit fallback: before v0.3.5 the suite silently
# downloaded fs/f2fs from android.googlesource.com and overwrote the tree when
# no monthly patch matched. That hides the real patch mismatch and reverts every
# post-baseline fix, so it is now gated behind
# ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE=1 and always verifies + stages
# the archive before touching the tree.
abk_storage_rollback_restore_baseline_tree() {
  local subdir="$1"
  local common_dir tag base url tarfile tmp tree anchor bak
  local -a listing=()

  common_dir="$(abk_storage_rollback_common_dir)"
  tag="$(abk_storage_rollback_baseline_tag)" || {
    abk_warn "no baseline tag is defined for $(abk_storage_rollback_kernel_branch)"
    return 1
  }

  if ! abk_storage_rollback_allow_baseline_restore; then
    abk_warn "baseline tree restore is disabled (set ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE=1 to opt in)"
    return 1
  fi

  base="${ABK_STORAGE_ROLLBACK_ARCHIVE_BASE:-https://android.googlesource.com/kernel/common/+archive}"
  url="$base/$tag/$subdir.tar.gz"

  abk_warn "OPT-IN baseline restore: replacing $common_dir/$subdir with $tag"
  abk_warn "this reverts every fix merged after $tag (including 2026-05 f2fs fixes)"
  abk_warn "and can change on-disk format behavior; it is not a patch rollback"

  tmp="$(mktemp -d)"
  tarfile="$tmp/baseline.tar.gz"

  if [ -n "${ABK_STORAGE_ROLLBACK_BASELINE_TAR:-}" ]; then
    if [ ! -f "$ABK_STORAGE_ROLLBACK_BASELINE_TAR" ]; then
      abk_warn "ABK_STORAGE_ROLLBACK_BASELINE_TAR does not exist: $ABK_STORAGE_ROLLBACK_BASELINE_TAR"
      rm -rf "$tmp"
      return 1
    fi
    if ! cp -f "$ABK_STORAGE_ROLLBACK_BASELINE_TAR" "$tarfile"; then
      abk_warn "failed to copy baseline archive: $ABK_STORAGE_ROLLBACK_BASELINE_TAR"
      rm -rf "$tmp"
      return 1
    fi
    abk_log "using local baseline archive: $ABK_STORAGE_ROLLBACK_BASELINE_TAR"
  elif command -v curl >/dev/null 2>&1; then
    if ! curl -fsSL --retry 3 --connect-timeout 30 "$url" -o "$tarfile"; then
      abk_warn "baseline archive download failed: $url"
      rm -rf "$tmp"
      return 1
    fi
  elif command -v wget >/dev/null 2>&1; then
    if ! wget -q -O "$tarfile" "$url"; then
      abk_warn "baseline archive download failed: $url"
      rm -rf "$tmp"
      return 1
    fi
  else
    abk_warn "neither curl nor wget is available for baseline restore"
    rm -rf "$tmp"
    return 1
  fi

  if [ ! -s "$tarfile" ]; then
    abk_warn "baseline archive is empty"
    rm -rf "$tmp"
    return 1
  fi

  if ! tar -tzf "$tarfile" > "$tmp/listing.txt" 2>"$tmp/tar.err"; then
    abk_warn "baseline archive is not a readable tar.gz"
    abk_storage_rollback_log_git_output "tar" "$(cat "$tmp/tar.err")"
    rm -rf "$tmp"
    return 1
  fi
  mapfile -t listing < "$tmp/listing.txt"

  case "$subdir" in
    fs/f2fs) anchor="f2fs.h" ;;
    *) anchor="" ;;
  esac
  if [ "${#listing[@]}" -eq 0 ]; then
    abk_warn "baseline archive is empty"
    rm -rf "$tmp"
    return 1
  fi
  if [ -n "$anchor" ] && ! printf '%s\n' "${listing[@]}" | grep -qxE "(\./)?${anchor//./\\.}"; then
    abk_warn "baseline archive does not look like $subdir (missing $anchor)"
    rm -rf "$tmp"
    return 1
  fi

  tree="$tmp/tree"
  mkdir -p "$tree"
  if ! tar -xzf "$tarfile" -C "$tree"; then
    abk_warn "baseline archive extraction failed"
    rm -rf "$tmp"
    return 1
  fi
  if [ -z "$(ls -A "$tree")" ]; then
    abk_warn "baseline archive extracted nothing"
    rm -rf "$tmp"
    return 1
  fi
  if [ -n "$anchor" ] && [ ! -f "$tree/$anchor" ]; then
    abk_warn "extracted baseline is missing $anchor"
    rm -rf "$tmp"
    return 1
  fi

  # Stage-then-move so a failed restore never leaves a half-overwritten tree.
  bak="$common_dir/.abk-rollback-backup-$$"
  if [ -e "$bak" ]; then
    rm -rf "$bak"
  fi
  if ! mv "$common_dir/$subdir" "$bak"; then
    abk_warn "failed to move $common_dir/$subdir out of the way"
    rm -rf "$tmp"
    return 1
  fi
  if ! mv "$tree" "$common_dir/$subdir"; then
    abk_warn "failed to install baseline tree; restoring previous tree"
    mv "$bak" "$common_dir/$subdir" || abk_warn "manual recovery needed: previous tree is at $bak"
    rm -rf "$tmp"
    return 1
  fi
  rm -rf "$bak" "$tmp"

  abk_log "restored $subdir from baseline $tag"
}

# ---------------------------------------------------------------------------
# Neighbour-month fallback (opt-in)
# ---------------------------------------------------------------------------

abk_storage_rollback_try_neighbor_patch() {
  local patch_subdir="$1"
  local target_dir="$2"
  local target_tag kernel_branch patch_file tag_name result mode

  target_tag="$(abk_storage_rollback_resolve_target_tag)"
  kernel_branch="$(abk_storage_rollback_kernel_branch)"

  while IFS= read -r patch_file; do
    [ -n "$patch_file" ] || continue
    [ "$(basename "$patch_file" .patch)" != "$target_tag" ] || continue
    [ -s "$patch_file" ] || continue

    abk_storage_rollback_last_candidate "$patch_file"
    result="$(abk_storage_rollback_probe_patch_file "$patch_file" "$target_dir" || true)"
    if [ -z "$result" ]; then
      continue
    fi
    mode="$ABK_STORAGE_ROLLBACK_PROBE_MODE"
    if [ "$mode" = "already" ]; then
      tag_name="$(basename "$patch_file" .patch)"
      abk_warn "MONTH MISMATCH: rollback already applied from a different month: $tag_name (wanted $target_tag)"
      ABK_STORAGE_ROLLBACK_SELECTED_MODE="already"
      ABK_STORAGE_ROLLBACK_SELECTED_PATCH="$patch_file"
      return 0
    fi
    if [ "$mode" = "reverse" ]; then
      tag_name="$(basename "$patch_file" .patch)"
      abk_warn "MONTH MISMATCH: patching $target_tag with rollback patch $tag_name"
      abk_warn "the resulting baseline is NOT the baseline of the kernel source month"
      if abk_storage_rollback_apply_whole_patch "$patch_file" "$target_dir"; then
        ABK_STORAGE_ROLLBACK_SELECTED_MODE="neighbor"
        ABK_STORAGE_ROLLBACK_SELECTED_PATCH="$patch_file"
        return 0
      fi
    fi
  done < <(abk_storage_rollback_patch_candidates "$patch_subdir")

  return 1
}

abk_storage_rollback_last_candidate() {
  ABK_STORAGE_ROLLBACK_LAST_CANDIDATE="$1"
}

# ---------------------------------------------------------------------------
# Main rollback driver
# ---------------------------------------------------------------------------

abk_storage_rollback_apply_selected_patch() {
  local patch_subdir="$1"
  local target_dir="$2"
  local label="$3"
  local target_tag exact_file selected_file
  local failed_count

  target_tag="$(abk_storage_rollback_resolve_target_tag)"
  exact_file="$MODULE_DIR/patches/$patch_subdir/${target_tag}.patch"
  ABK_STORAGE_ROLLBACK_EXACT_PATCH="$exact_file"
  ABK_STORAGE_ROLLBACK_LAST_CANDIDATE="$exact_file"

  abk_storage_rollback_reset_plan

  # Empty patch: this month has no changes for this submodule.
  if [ -f "$exact_file" ] && [ ! -s "$exact_file" ]; then
    abk_log "no $label rollback for $target_tag (empty patch); nothing to do"
    abk_storage_rollback_record_summary "$label" "empty-noop" "none (empty patch)" "n/a"
    return 0
  fi

  # 1) exact monthly patch, whole-patch probe, atomic apply.
  if [ -f "$exact_file" ]; then
    if abk_storage_rollback_probe_patch_file "$exact_file" "$target_dir"; then
      case "$ABK_STORAGE_ROLLBACK_PROBE_MODE" in
        reverse)
          abk_log "exact patch applies cleanly: $exact_file"
          if abk_storage_rollback_apply_whole_patch "$exact_file" "$target_dir"; then
            abk_storage_rollback_record_summary "$label" "applied-exact" "$patch_subdir/$(basename "$exact_file")" "reverse (monthly -> baseline)"
            return 0
          fi
          abk_storage_rollback_record_summary "$label" "apply-failed" "$patch_subdir/$(basename "$exact_file")" "reverse"
          return 1
          ;;
        already)
          abk_log "rollback already applied: $exact_file"
          abk_storage_rollback_record_summary "$label" "already" "$patch_subdir/$(basename "$exact_file")" "forward (already at baseline)"
          return 0
          ;;
        empty)
          abk_storage_rollback_record_summary "$label" "empty-noop" "none (empty patch)" "n/a"
          return 0
          ;;
      esac
    fi
    ABK_STORAGE_ROLLBACK_EXACT_PATCH_ERROR="$ABK_STORAGE_ROLLBACK_PROBE_ERROR"
    abk_storage_rollback_log_probe_failure "$exact_file"
  else
    abk_warn "exact rollback patch not found: $exact_file"
  fi

  # 2) per-file degradation (still the same month, still a patch).
  if [ -f "$exact_file" ] && [ -s "$exact_file" ]; then
    if abk_storage_rollback_plan_patch_by_file "$exact_file" "$target_dir"; then
      if abk_storage_rollback_apply_patch_by_file; then
        abk_storage_rollback_cleanup_split
        abk_storage_rollback_record_summary "$label" "applied-filewise" "$patch_subdir/$(basename "$exact_file")" "reverse, per-file"
        return 0
      fi
      abk_storage_rollback_cleanup_split
      abk_warn "per-file apply unexpectedly failed for $label"
      abk_storage_rollback_record_summary "$label" "apply-failed" "$patch_subdir/$(basename "$exact_file")" "reverse, per-file"
      return 1
    fi

    abk_storage_rollback_report_patch_plan "$exact_file"
    failed_count="${#ABK_STORAGE_ROLLBACK_PLAN_FAILED_FILES[@]}"

    # 2a) explicit partial rollback (diagnostic; may not compile).
    if abk_storage_rollback_allow_partial; then
      abk_storage_rollback_apply_patch_by_file || true
      abk_storage_rollback_cleanup_split
      if [ "$ABK_STORAGE_ROLLBACK_PLAN_DONE" -gt 0 ]; then
        abk_warn "PARTIAL rollback applied for $label: ${ABK_STORAGE_ROLLBACK_PLAN_DONE}/${ABK_STORAGE_ROLLBACK_PLAN_TOTAL} files; $failed_count file(s) left untouched"
        abk_warn "the tree is now a mixed baseline/monthly state and may not compile"
        abk_storage_rollback_record_summary "$label" "partial" "$patch_subdir/$(basename "$exact_file")" "reverse, per-file (partial)"
        return 0
      fi
    else
      abk_storage_rollback_cleanup_split
    fi

    # 2b) opt-in baseline directory restore (fs/f2fs only in practice).
    case "$patch_subdir" in
      storage_f2fs_rollback)
        if abk_storage_rollback_restore_baseline_tree "fs/f2fs"; then
          abk_storage_rollback_record_summary "$label" "baseline-restored" "fs/f2fs.tar.gz ($(abk_storage_rollback_baseline_tag))" "baseline tree replace (not a patch)"
          return 0
        fi
        ;;
    esac
  fi

  # 3) neighbour-month fallback (opt-in).
  if abk_storage_rollback_allow_neighbor; then
    abk_warn "trying rollback patches from neighbouring months (ABK_STORAGE_ROLLBACK_ALLOW_NEIGHBOR=1)"
    if abk_storage_rollback_try_neighbor_patch "$patch_subdir" "$target_dir"; then
      selected_file="$ABK_STORAGE_ROLLBACK_SELECTED_PATCH"
      abk_storage_rollback_record_summary "$label" "applied-neighbor" "$patch_subdir/$(basename "$selected_file")" "reverse (BASELINE MONTH MISMATCH)"
      return 0
    fi
  else
    abk_warn "not trying neighbouring months (ABK_STORAGE_ROLLBACK_ALLOW_NEIGHBOR=0)"
  fi

  abk_storage_rollback_record_summary "$label" "failed" "$patch_subdir/$(basename "$exact_file")" "reverse"
  return 1
}

# ---------------------------------------------------------------------------
# Submodule entry points
# ---------------------------------------------------------------------------

abk_storage_rollback_patch() {
  local patch_subdir="$1"
  local label="${2:-$patch_subdir}"
  local common_dir

  common_dir="$(abk_storage_rollback_common_dir)"
  abk_require_dir "$common_dir"
  abk_storage_rollback_require_git

  if abk_storage_rollback_apply_selected_patch "$patch_subdir" "$common_dir" "$label"; then
    return 0
  fi
  abk_storage_rollback_failure_summary
  abk_storage_rollback_fail "rollback patch does not match current kernel tree: $(abk_storage_rollback_resolve_target_tag)"
}

abk_storage_rollback_optional_patch() {
  local patch_subdir="$1"
  local label="${2:-$patch_subdir}"
  local common_dir

  common_dir="$(abk_storage_rollback_common_dir)"
  abk_require_dir "$common_dir"
  abk_storage_rollback_require_git

  abk_storage_rollback_apply_selected_patch "$patch_subdir" "$common_dir" "$label"
}

abk_storage_rollback_f2fs_is_applied() {
  local common_dir f2fs_header

  common_dir="$(abk_storage_rollback_common_dir)"
  f2fs_header="$common_dir/fs/f2fs/f2fs.h"

  abk_require_file "$f2fs_header"

  grep -qF "FI_INLINE_DOTS" "$f2fs_header" &&
    ! grep -qF "FI_ATOMIC_DIRTIED" "$f2fs_header"
}

abk_storage_rollback_f2fs_patch() {
  local common_dir

  common_dir="$(abk_storage_rollback_common_dir)"
  abk_require_dir "$common_dir"
  abk_require_file "$common_dir/fs/f2fs/f2fs.h"
  abk_storage_rollback_require_git

  if abk_storage_rollback_apply_selected_patch "storage_f2fs_rollback" "$common_dir" "f2fs"; then
    return 0
  fi

  if abk_storage_rollback_f2fs_is_applied; then
    abk_log "F2FS rollback already applied with compatibility fixups"
    abk_storage_rollback_record_summary "f2fs" "already" "$(basename "$ABK_STORAGE_ROLLBACK_EXACT_PATCH")" "forward (already at baseline)"
    return 0
  fi

  abk_storage_rollback_failure_summary
  abk_storage_rollback_fail "rollback patch does not match current kernel tree: $(abk_storage_rollback_resolve_target_tag)"
}

# ---------------------------------------------------------------------------
# Compatibility fixups
# ---------------------------------------------------------------------------

abk_storage_rollback_fix_is_dot_dotdot_conflict() {
  local common_dir f2fs_header fs_header

  common_dir="$(abk_storage_rollback_common_dir)"
  f2fs_header="$common_dir/fs/f2fs/f2fs.h"
  fs_header="$common_dir/include/linux/fs.h"

  abk_require_file "$f2fs_header"
  abk_require_file "$fs_header"

  python3 - "$f2fs_header" "$fs_header" <<'PY'
from pathlib import Path
import sys

f2fs_header = Path(sys.argv[1])
fs_header = Path(sys.argv[2])
text = f2fs_header.read_text()
fs_text = fs_header.read_text()

if "static inline bool is_dot_dotdot(const char *name, size_t len)" not in fs_text:
    raise SystemExit(0)

block = """static inline bool is_dot_dotdot(const u8 *name, size_t len)
{
\tif (len == 1 && name[0] == '.')
\t\treturn true;

\tif (len == 2 && name[0] == '.' && name[1] == '.')
\t\treturn true;

\treturn false;
}

"""

if block in text:
    f2fs_header.write_text(text.replace(block, "", 1))
PY
}

abk_storage_rollback_apply_common_fixups() {
  local common_dir f2fs_header trace_header super_c data_c node_c

  common_dir="$(abk_storage_rollback_common_dir)"
  f2fs_header="$common_dir/fs/f2fs/f2fs.h"
  trace_header="$common_dir/include/trace/events/f2fs.h"
  super_c="$common_dir/fs/f2fs/super.c"
  data_c="$common_dir/fs/f2fs/data.c"
  node_c="$common_dir/fs/f2fs/node.c"

  abk_require_file "$f2fs_header"
  abk_require_file "$trace_header"
  abk_require_file "$super_c"
  abk_require_file "$data_c"
  abk_require_file "$node_c"

  python3 - "$f2fs_header" "$trace_header" "$super_c" "$data_c" "$node_c" <<'PY'
from pathlib import Path
import re
import sys

f2fs_header = Path(sys.argv[1])
trace_header = Path(sys.argv[2])
super_c = Path(sys.argv[3])
data_c = Path(sys.argv[4])
node_c = Path(sys.argv[5])

f2fs_text = f2fs_header.read_text()
trace_text = trace_header.read_text()
super_text = super_c.read_text()
data_text = data_c.read_text()
node_text = node_c.read_text()

changed = False

if "CP_XATTR_DIR" not in f2fs_text and "CP_XATTR_DIR" in trace_text:
    lines = trace_text.splitlines()
    for index, line in enumerate(lines[:-1]):
        if "CP_RECOVER_DIR" not in line:
            continue
        if "CP_XATTR_DIR" not in lines[index + 1]:
            continue
        lines[index] = re.sub(r",\s*\\\s*$", "", line.rstrip()) + ")"
        del lines[index + 1]
        trace_header.write_text("\n".join(lines) + "\n")
        changed = True
        break

if "PAGE_SIZE(%lu) != %d\\n" in super_text:
    super_text = super_text.replace("PAGE_SIZE(%lu) != %d\\n", "PAGE_SIZE(%lu) != %lu\\n", 1)
    super_text = super_text.replace(
        "PAGE_SIZE, F2FS_BLKSIZE);",
        "PAGE_SIZE, (unsigned long)F2FS_BLKSIZE);",
        1,
    )
    super_c.write_text(super_text)
    changed = True

if "fallocate(%u * N)" in data_text:
    data_text = data_text.replace("fallocate(%u * N)", "fallocate(%lu * N)", 1)
    data_text = data_text.replace(
        "not_aligned, blks_per_sec * F2FS_BLKSIZE);",
        "not_aligned, (unsigned long)(blks_per_sec * F2FS_BLKSIZE));",
        1,
    )
    data_c.write_text(data_text)
    changed = True

if "end = min(end, NIDS_PER_BLOCK);" in node_text:
    node_text = node_text.replace(
        "end = min(end, NIDS_PER_BLOCK);",
        "end = min(end, (int)NIDS_PER_BLOCK);",
        1,
    )
    node_c.write_text(node_text)
    changed = True

print("updated" if changed else "unchanged")
PY
}

# ---------------------------------------------------------------------------
# Child dispatch
# ---------------------------------------------------------------------------

abk_storage_rollback_child_enabled() {
  local child_id="$1"
  local canonical

  canonical="$(abk_storage_rollback_submodule_arg "$child_id")"
  abk_storage_rollback_submodule_enabled "$canonical"
}

abk_storage_rollback_apply_child() {
  local child_id="$1"

  case "$child_id" in
    storage_ufs_rollback)
      abk_log "apply child: $child_id"
      if ! abk_storage_rollback_child_enabled "$child_id"; then
        abk_log "skipped: $child_id is not in ABK_STORAGE_ROLLBACK_SUBMODULES (${ABK_STORAGE_ROLLBACK_SUBMODULES:-all})"
        abk_storage_rollback_record_summary "ufs" "skipped" "-" "-"
        return 0
      fi
      if ! abk_storage_rollback_optional_patch "storage_ufs_rollback" "ufs"; then
        local ufs_tag ufs_patch
        ufs_tag="$(abk_storage_rollback_resolve_target_tag)"
        ufs_patch="$MODULE_DIR/patches/storage_ufs_rollback/${ufs_tag}.patch"
        if [ "$(abk_storage_rollback_kernel_branch)" = "android13-5.15" ] && [ ! -f "$ufs_patch" ]; then
          abk_log "no UFS rollback patch for $ufs_tag; skipping (no patch stored for this month)"
          abk_storage_rollback_record_summary "ufs" "skipped" "-" "-"
          return 0
        fi
        abk_storage_rollback_failure_summary
        abk_storage_rollback_fail "UFS rollback patch does not match current kernel tree: $ufs_tag"
      fi
      ;;
    storage_block_rollback)
      abk_log "apply child: $child_id"
      if ! abk_storage_rollback_child_enabled "$child_id"; then
        abk_log "skipped: $child_id is not in ABK_STORAGE_ROLLBACK_SUBMODULES (${ABK_STORAGE_ROLLBACK_SUBMODULES:-all})"
        abk_storage_rollback_record_summary "block" "skipped" "-" "-"
        return 0
      fi
      abk_require_dir "$(abk_storage_rollback_common_dir)/block"
      abk_storage_rollback_patch "storage_block_rollback" "block"
      ;;
    storage_dm_core_crypto_rollback)
      abk_log "apply child: $child_id"
      if ! abk_storage_rollback_child_enabled "$child_id"; then
        abk_log "skipped: $child_id is not in ABK_STORAGE_ROLLBACK_SUBMODULES (${ABK_STORAGE_ROLLBACK_SUBMODULES:-all})"
        abk_storage_rollback_record_summary "dm-core-crypto" "skipped" "-" "-"
        return 0
      fi
      abk_require_dir "$(abk_storage_rollback_common_dir)/drivers/md"
      abk_storage_rollback_patch "storage_dm_core_crypto_rollback" "dm-core-crypto"
      ;;
    storage_f2fs_rollback)
      abk_log "apply child: $child_id"
      if ! abk_storage_rollback_child_enabled "$child_id"; then
        abk_log "skipped: $child_id is not in ABK_STORAGE_ROLLBACK_SUBMODULES (${ABK_STORAGE_ROLLBACK_SUBMODULES:-all})"
        abk_storage_rollback_record_summary "f2fs" "skipped" "-" "-"
        return 0
      fi
      abk_require_dir "$(abk_storage_rollback_common_dir)/fs/f2fs"
      abk_storage_rollback_f2fs_patch
      abk_storage_rollback_fix_is_dot_dotdot_conflict
      ;;
    storage_common_fixups)
      abk_log "apply child: $child_id"
      if ! abk_storage_rollback_submodule_enabled "storage_f2fs_rollback"; then
        abk_log "skipped: $child_id requires f2fs in ABK_STORAGE_ROLLBACK_SUBMODULES (${ABK_STORAGE_ROLLBACK_SUBMODULES:-all})"
        abk_storage_rollback_record_summary "common-fixups" "skipped" "-" "-"
        return 0
      fi
      if abk_storage_rollback_apply_common_fixups >/dev/null; then
        abk_storage_rollback_record_summary "common-fixups" "applied" "in-tree python3 fixups" "n/a"
      else
        abk_warn "common fixups script reported an error; inspect the f2fs tree before building"
      fi
      ;;
    *)
      abk_storage_rollback_fail "unsupported ABK module-set child id: $child_id"
      ;;
  esac
}

abk_storage_rollback_suite_apply_selected() {
  local child_id="${ABK_MODULE_CHILD_ID:-}"

  if [ -n "$child_id" ]; then
    abk_storage_rollback_apply_child "$child_id"
    return 0
  fi

  abk_log "no ABK_MODULE_CHILD_ID provided; apply all storage rollback children"
  abk_storage_rollback_apply_child "storage_ufs_rollback"
  abk_storage_rollback_apply_child "storage_block_rollback"
  abk_storage_rollback_apply_child "storage_dm_core_crypto_rollback"
  abk_storage_rollback_apply_child "storage_f2fs_rollback"
  abk_storage_rollback_apply_child "storage_common_fixups"
}
