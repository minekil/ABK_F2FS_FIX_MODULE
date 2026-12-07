# ABK F2FS / Storage Rollback Suite

This ABK external module set rolls back the Android 13 / Linux 5.15 and
Android 14 / Linux 6.1 storage paths for the supported ranges:

- `drivers/ufs`
- `block`
- `fs/f2fs`
- minimal compatibility fixups required after the partial rollback

Rollback source baseline:

- 5.15 target behavior: `android13-5.15-2024-08_r6`
- 6.1 target behavior: `android14-6.1-2024-01_r24`

Supported target window:

- `android13-5.15-2024-09_r8` (`SUBLEVEL=153`)
- ...
- `android13-5.15-2026-03_r12` (`SUBLEVEL=197`)
- `android14-6.1-2024-09_r14` (`SUBLEVEL=93`)
- ...
- `android14-6.1-2026-03_r15` (`SUBLEVEL=162`)

At runtime the module resolves the target monthly tag from:

1. `ABK_BUILD_OS_PATCH_LEVEL`, if available
2. `ABK_BUILD_SUB_LEVEL`
3. `common/Makefile` `SUBLEVEL`, as a fallback

It then selects the matching pre-generated rollback patch set stored in this
repository and applies it with `git apply --reverse`.

Some 5.15 monthly targets intentionally carry empty patch files for a child
module when that child has no delta at that month; these are treated as no-op
patches (never passed to `git apply`, which predates `--allow-empty` on the
ABK runner git 2.34/2.43).

## Apply strategy (deterministic, fail-loud)

For each selected submodule the suite walks the following ladder and records
the route it actually took:

1. **Empty patch** - no-op.
2. **Exact monthly patch, whole-tree apply** - the only fully atomic route:
   `git apply --reverse --check` then `git apply --reverse`. If the whole
   patch does not apply cleanly, the tree is left untouched (git apply is
   atomic) and the suite degrades to step 3.
3. **Per-file degradation** - the patch is split per `diff --git` section and
   each file is checked in reverse; files that apply cleanly are applied,
   files that do not are attempted with `patch -R -p1 --fuzz=3 --dry-run`
   (only when `ABK_STORAGE_ROLLBACK_ALLOW_FUZZ=1`, default on; set `0` to
   require exact context). Files that still fail are listed with their hunk
   headers and the real git/patch stderr.
4. **Partial rollback** - if some files are still unresolved, the suite fails
   by default. `ABK_STORAGE_ROLLBACK_ALLOW_PARTIAL=1` applies only the
   resolved files and loudly warns about the mixed baseline. It never reports
   success.
5. **Neighbor month fallback** - off by default. If
   `ABK_STORAGE_ROLLBACK_ALLOW_NEIGHBOR=1`, the nearest stored patch of the
   same kernel branch is tried (whole-patch atomic apply only) with a loud
   "rollback baseline month != actual source" warning.
6. **Baseline tree restore** - off by default. If
   `ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE=1` and all monthly patches
   are unusable, the suite downloads the pinned `+archive` baseline tarball
   (or uses `ABK_STORAGE_ROLLBACK_BASELINE_TAR` for offline/CI tests),
   verifies it, extracts it into a staging directory, moves the current
   subdirectory aside, and moves the baseline in. Any failure restores the
   previous tree. This route deliberately reverts *every* fix made after the
   baseline month, including later upstream bug fixes (for 6.1, the
   2026-05 f2fs UAF fix); the log states this explicitly.

A failed submodule prints the target tag, the kernel branch, the candidate
patch used, the unresolved files and the exact stderr, then aborts the build
with a non-zero status. No path exists that silently overwrites a whole
directory.

## Submodule selection

`ABK_STORAGE_ROLLBACK_SUBMODULES` (default `all`, comma or space separated)
limits the rollback to specific children, e.g. `fs/f2fs` / `f2fs`, or
`ufs,block`. This is useful for testing a single affected subsystem instead of
rolling back the whole storage stack (a whole-stack rollback can leave
dm/core on a newer version than block and risks FBE/inline-crypto mismatch).

The module is intended for `after_patch` only. If `ABK_MODULE_CHILD_ID` is not
set, all children are applied in this order:

1. `storage_ufs_rollback`
2. `storage_block_rollback`
3. `storage_f2fs_rollback`
4. `storage_common_fixups`

Optional child kept out of default apply-all:

- `storage_dm_core_crypto_rollback`
  This preserves the low-risk dm core + fs/crypto/fname rollback experiment without changing the suite's default behavior.

After applying, `setup.sh` prints a summary table of every submodule:
status (`exact` / `already` / `fuzz` / `partial` / `baseline-restore` /
`neighbor` / `no-op` / `skipped` / `failed`), the patch file used, and whether
it was applied with `--reverse` or found already applied.

## Integration

```bash
export USE_CUSTOM_EXTERNAL_MODULES="true"
export CUSTOM_EXTERNAL_MODULES="https://github.com/xingguangcuican6666/ABK_F2FS_FIX_MODULE.git;after_patch"
```

For a local checkout:

```bash
export USE_CUSTOM_EXTERNAL_MODULES="true"
export CUSTOM_EXTERNAL_MODULES="/run/media/xingguangcuican/Project/testa/ABK_F2FS_FIX_MODULE;after_patch"
```

## Runtime knobs

| Variable | Default | Meaning |
| --- | --- | --- |
| `ABK_STORAGE_ROLLBACK_SUBMODULES` | `all` | comma/space separated `ufs,block,dm,f2fs` or `all` / `none` |
| `ABK_STORAGE_ROLLBACK_ALLOW_NEIGHBOR` | `0` | allow nearest-month patch fallback |
| `ABK_STORAGE_ROLLBACK_ALLOW_PARTIAL` | `0` | allow applying only the clean files |
| `ABK_STORAGE_ROLLBACK_ALLOW_FUZZ` | `1` | allow `patch --fuzz=3` for per-file degrade |
| `ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE` | `0` | allow gated baseline tarball restore |
| `ABK_STORAGE_ROLLBACK_ARCHIVE_BASE` | android.googlesource.com | baseline archive URL base |
| `ABK_STORAGE_ROLLBACK_BASELINE_TAR` | unset | local baseline tarball (offline/CI) |

## Magisk Runtime Policy

The existing Magisk-side dependency is preserved:

- name: `ABK Storage Runtime Policy`
- file: `files/abk_storage_runtime_policy_module.zip`

The ABK metadata exposes the Magisk zip URL for each child entry so frontends
can keep the dependency relationship.
