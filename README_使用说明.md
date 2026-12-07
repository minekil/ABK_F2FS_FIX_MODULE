# ABK F2FS / Storage 回滚模块（0.3.5，可重新推送版）

这是从已删除的 `minekil/ABK_F2FS_FIX_MODULE` 与 `xingguangcuican6666/ABK_F2FS_FIX_MODULE@13bedfa`
恢复出来的模块，并包含 2026-12-07 这轮修复（0.3.4 → 0.3.5）。

## 目录结构

```
module.conf                     模块元数据（module_set，5 个 child）
setup.sh                        ABK 入口（after_patch 阶段）
scripts/abk_storage_rollback_suite.sh   回滚执行器（1444 行，0.3.5 重写）
scripts/libabk.sh               公共函数
patches/<child>/<androidNN-kernelNN-yyyy-mm_rNN>.patch   预生成月度回滚补丁
```

child 列表：`storage_ufs_rollback`、`storage_block_rollback`、
`storage_dm_core_crypto_rollback`（可选）、`storage_f2fs_rollback`、`storage_common_fixups`。

## 相对原版（0.3.4）的修复

1. 去掉 `git apply --allow-empty`。该选项是 git 2.45+ 才有，ABK 托管 runner 是 2.34/2.43，
   原版每个候选补丁都被判"不匹配"——模块在 GitHub Actions 上从未真正工作过。
   空补丁改为 `[ ! -s "$patch_file" ]` 直接 no-op。
2. 修 `$patch_file: unbound variable`（line 370，`set -u` 下掩盖了真实 git 错误）。
3. 探测失败时不再吞掉 git stderr，失败会打印候选补丁名、失败文件、失败 hunk。
4. **默认不再静默降级**：
   - `ABK_STORAGE_ROLLBACK_ALLOW_NEIGHBOR=0`  邻月补丁兜底（默认关）
   - `ABK_STORAGE_ROLLBACK_ALLOW_PARTIAL=0`   按文件部分应用（默认关）
   - `ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE=0`  整目录拉 2024-01 基线树覆盖（默认关）
   - `ABK_STORAGE_ROLLBACK_ALLOW_FUZZ=0`      fuzz 应用（默认关）
   全失配时**明确失败并输出诊断**，而不是把 f2fs 换成 2024-01 源码继续编译。
5. 新增子模块粒度控制：`ABK_STORAGE_ROLLBACK_SUBMODULES="storage_f2fs_rollback storage_common_fixups"`
   只回滚指定 child（逗号/空格分隔）。
6. setup.sh 结束时打印摘要：每个子模块走了哪条路径、用了哪个补丁、方向（reverse/forward）、是否部分应用。

## 与 ABK 集成

`kernel-custom.yml` 输入：

- `USE_CUSTOM_EXTERNAL_MODULES`：`true`
- `CUSTOM_EXTERNAL_MODULES`：
  - 整组：`https://github.com/<你>/ABK_F2FS_FIX_MODULE;after_patch`
  - 只跑某个 child（推荐做对照实验）：
    `set:https://github.com/<你>/ABK_F2FS_FIX_MODULE#storage_f2fs_rollback;after_patch`
  - 多个用 `|` 分隔

阶段只支持 `after_patch`（`before_build` 也可，但本模块只用 after_patch）。

## 三档推荐配置

| 档位 | 配置 | 说明 |
|---|---|---|
| A 保守（先验证能不能开机） | 不配置外部模块 | 对照组：ABK 原生内核 |
| B 标准 | 只 `storage_f2fs_rollback` + `storage_common_fixups` | 只动 f2fs，不碰 ufs/block/dm |
| C 原版行为 | 五个 child 全上 + `ALLOW_BASELINE_RESTORE=1` | 上一轮导致卡开机的配置 |

`ABK_STORAGE_ROLLBACK_*` 这些环境变量目前 ABK 没有 UI 入口，需要在你 fork 的
`kernel-custom.yml` 的 `build.yml` 调用处加 `env:`，或直接在 `setup.sh` 里 export 默认值。

## 已知限制

- 分支头漂移：ABK 用 `repo init -b common-android14-6.1-2025-12`（分支头，不是 r22 tag），
  6.1.157 的 f2fs 补丁在 `fs/f2fs/compress.c` 失配（2026-05 合入 `page_array_alloc/free` 改签名）。
  0.3.5 会明确失败并指出这个文件。
- `drivers/ufs`、`drivers/md` 在 GKI 设备上通常是 vendor 模块，ABK 只刷 boot.img 时源码回滚可能不生效。
- 回滚后 f2fs 是 2024-01 基线，若 /data 已被 6.1.157 的新 f2fs 写过，存在挂载失败风险 → 卡开机。
