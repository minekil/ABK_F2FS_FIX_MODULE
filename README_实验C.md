# 实验 C：只回滚 fs/f2fs（最小实验构建）

这个目录 = 已修复的 ABK 外部模块 0.3.5 + 一份**预置好参数的 setup.sh**，
用来在小米平板7（6.1.157 / android14 / 2025-12，澎湃OS4）上做一次对照实验：

> 上一次内核能编过、刷入后卡在开机界面，是在「ufs + block + dm-core-crypto + f2fs 全量回滚」的情况下。
> 这次**只回滚 fs/f2fs**，其它存储路径保持 ABK 原样。

## 这一档到底改了什么

`setup.sh` 里注入了 5 个开关（ABK 侧 env 里同名变量仍可覆盖）：

| 开关 | 值 | 作用 |
| --- | --- | --- |
| `ABK_STORAGE_ROLLBACK_SUBMODULES` | `f2fs fixups` | 只跑 f2fs 回滚 + 头文件 fixup，跳过 ufs / block / dm |
| `ABK_STORAGE_ROLLBACK_ALLOW_BASELINE_RESTORE` | `1` | 允许整目录用基线覆盖（这一档**必须**开，见下） |
| `ABK_STORAGE_ROLLBACK_ALLOW_NEIGHBOR` | `0` | 不拿邻月补丁凑（避免"看起来成功其实半套"） |
| `ABK_STORAGE_ROLLBACK_ALLOW_PARTIAL` | `0` | 不做按文件部分应用（部分应用的树基本编不过） |
| `ABK_STORAGE_ROLLBACK_ALLOW_FUZZ` | `1` | 单文件退化时允许 GNU patch fuzz=3 |

**为什么必须开 baseline restore**：ABK 用 `repo init -b common-android14-6.1-2025-12` 拿的是**分支头**，
分支头在 r22 tag 之后又合入了两个 2026-05 的 f2fs 提交（`5ee5d72356` 把
`page_array_{alloc,free}` 首参改成 `sbi`、`fcc0db764e` 修 `f2fs_free_dic` 的 UAF），
所以任何预生成的月度补丁都无法精确匹配 `fs/f2fs/compress.c`。
0.3.5 的默认策略此时会**明确失败**并打印失败 hunk；
这一档选择的是"沿用 run#8 那条已证明能编过的路"——把 `fs/f2fs` 用
`android14-6.1-2024-01_r24` 基线整目录覆盖（CI 里从 googlesource archive 拉，runner 可达）。

## 在 ABK 里怎么用

`kernel-custom.yml` 的 `custom_external_modules` 填（一键只跑 f2fs 那个 child，最省事）：

```
set:https://github.com/<你的账号>/ABK_F2FS_FIX_MODULE#storage_f2fs_rollback;after_patch
```

或者用整仓把 setup.sh 的预设交给它（推荐，直接指向本目录所在仓库）：

```
https://github.com/<你的账号>/ABK_F2FS_FIX_MODULE;after_patch
```

其余参数保持与上次**完全一致**，否则又不是对照实验了：

- android_version `android14`、kernel_version `6.1`、sub_level `157`、os_patch_level `2025-12`
- kernelsu_variant `BakaSU`、kernelsu_branch `Latest`
- use_zram / 其它功能开关：与 run#10 一致（若上次开了 zram，这次也开着，别动第二个变量）

## 看日志的三行关键字

CI 在 `执行自定义外部模块 (after_patch)` 步骤里应当只看到 f2fs 这一条链：

```
[ABK storage rollback] summary: submodule selection=f2fs fixups
skipped: storage_ufs_rollback is not in ABK_STORAGE_ROLLBACK_SUBMODULES
skipped: storage_block_rollback is not in ABK_STORAGE_ROLLBACK_SUBMODULES
skipped: storage_dm_core_crypto_rollback is not in ABK_STORAGE_ROLLBACK_SUBMODULES
[ABK storage rollback] restored fs/f2fs from baseline android14-6.1-2024-01_r24
[ABK storage rollback] summary: ... f2fs ... applied-baseline ...
```

如果还出现 `error:` / `failed` / `abk_die`，那这次的树又变了，把整段日志发我。

## 结果怎么读（三种可能）

1. **还是卡开机界面** → 卡死是 fs/f2fs 回滚本身造成的（或与它强相关）。
   下一步：把 f2fs 也去掉（等价 V0 对照），确认 ABK 原生 6.1.157 能不能开机；
   能开机就说明"存储回滚这条路在当前 ABK 上不可用"，应该改成"只回滚少数几个可疑提交"而不是整目录。
2. **能开机** → 卡死来自 ufs / block / dm 的回滚（最可能是 block：块层是内建的，
   而 `drivers/ufs`、`drivers/md` 在小米上是 vendor 模块、ABK 只刷 boot.img，源码回滚本来就可能不生效）。
   下一步：block+dm 成对加回来测一次，再单独加 ufs。
3. **能开机但 f2fs 性能没恢复** → 回滚在运行时没真正生效（vendor 模块/挂载参数层面），
   需要换思路（挂载选项、runtime 调优模块），而不是继续折腾源码回滚。

## 出事怎么救

内核刷坏了用 fastboot 刷回官方 boot.img 即可（`fastboot flash boot boot.img`，
澎湃OS4 记得先 `fastboot flashing unlock` 且保留原厂 boot 备份）。
本模块只改源码，**不含**任何会写 /data 分区的运行时逻辑；
`files/abk_storage_runtime_policy_module.zip`（Magisk 模块，UFS PM=0 + scheduler=none）
是可选件，这一档**不要装**，它会把变量搅乱。
