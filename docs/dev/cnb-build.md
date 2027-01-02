# CNB云构建与去R2化分发

本文说明如何在腾讯云原生构建（CNB，`cnb.cool`）上运行`gaokun3`的crDroid 17.0 ROM与Linux 7.4内核云构建，并通过CNB公开仓库替代Cloudflare R2进行OTA清单、发版说明与系统镜像分发。Live安装器与Windows安装器保留在GitHub的[installer](https://github.com/gaokun3-dev/installer)仓库构建。

## 一、三仓架构

CNB私有仓库的Release附件与raw文件不能匿名下载，而系统更新器（`Updater`）与安装器需要匿名访问，并且`Updater`的HTTP客户端设置了`.followRedirects(false)`（任何3xx重定向都会直接失败）。因此采用三仓分工：

| CNB仓库 | 可见性 | 用途 |
| --- | --- | --- |
| `gzx7301/gaokun-android` | 私有 | 接收GitHub Actions同步过来的`refs/heads/main`、`refs/heads/dev`与测试分支，运行[`.cnb.yml`](../../.cnb.yml)构建流水线，托管`kernel-*`、`test-*`、`candidate-*`、`staging-*`及L2跨节点缓存Release（`cache-crdroid-17.0`、`cache-ccache-17.0`） |
| `gzx7301/gaokun3-blobs` | 私有 | 可选的私有覆盖与密钥仓（例如开发构建所需的`adb_keys`）；为空时标准构建自动跳过 |
| `gzx7301/gaokun-android-dist` | 公开 | 纯对外分发仓（不含源码）：`main`分支托管`ota/gaokun3.json`与`relnotes/*.md`，Releases托管公开OTA包、`boot.img`、`super.img.zst`、`install-artifacts.sha256`与GPL源码附件 |

已验证CNB公开仓库的访问行为：

- 公开仓raw直链（如首次正式发布后的`https://cnb.cool/gzx7301/gaokun-android-dist/-/git/raw/main/ota/gaokun3.json`）直接返回`HTTP/2 200`（无3xx重定向），满足`Updater`约束（正式发布前该路径返回404属预期）。
- `https://cnb.cool/gzx7301/gaokun-android-dist/-/releases/download/<tag>/<file>`对`HEAD`返回`HTTP/2 200`与`Content-Length`，对带`Range`的`GET`经`302`跳转后返回`206`，支持安装器断点续传。

## 二、一次性配置

1. **在CNB创建上述3个仓库**（CNB将建仓限制为本人网页端操作，OAuth CLI令牌不含`group-resource:rw`）。
2. **创建CNB个人访问令牌（PAT）并写入GitHub Secret**：
   - 建议最小权限：`repo-code:rw`、`repo-cnb-trigger:rw`、`repo-cnb-detail:r`、`repo-release:rw`。
   - 在GitHub仓库的`Settings -> Secrets and variables -> Actions`中新增Secret：`CNB_TOKEN`。
   - 如更换CNB构建仓路径，可设置仓库变量`CNB_BUILD_REPO`（默认`gzx7301/gaokun-android`）。
3. **跨仓访问说明**：已实测CNB流水线内置的临时`CNB_TOKEN`可直接跨仓读取`gzx7301/gaokun3-blobs`与写入`gzx7301/gaokun-android-dist`；仅当后续权限策略收紧导致跨仓受限时，再在CNB密钥仓库中保存对应令牌，并在[`.cnb.yml`](../../.cnb.yml)的对应流水线中添加`imports`。

## 三、文件组成

| 路径 | 职责 |
| --- | --- |
| [`.cnb.yml`](../../.cnb.yml) | 定义`api_trigger_kernel`（16核）、`api_trigger_warmup_repo`（8核+`/cache/crdroid:read-write`，阶段超时`4h`）、`api_trigger_build`（64核+`/cache/crdroid:read-write`与`/cache/ccache:read-write`节点持久卷，因GitHub Actions已串行排队，直写可免去每次结束15–30分钟的CoW合并耗时与核时消耗；阶段超时`4h`以对齐CNB实测`maxPipelineRunTime: 4h`）与`api_trigger_publish`（4核）四个API触发流水线 |
| [`.cnb/Dockerfile`](../../.cnb/Dockerfile) | 基于`ubuntu:24.04`，固化AOSP宿主依赖、`repo`、`gcc-12.2.0-nolibc`、Rust `1.99.1`与`bindgen-cli@0.73.2` |
| [`.cnb/scripts/build-kernel.sh`](../../.cnb/scripts/build-kernel.sh) | 调用[`scripts/kernel-prepare.sh`](../../scripts/kernel-prepare.sh)准备并编译Linux 7.4内核与DTB |
| [`.cnb/scripts/build.sh`](../../.cnb/scripts/build.sh) | 支持`kernel-only`、`warmup-repo`、`test`、`canary`与`candidate`五种模式。采用两级缓存：L1为节点本地`read-write`持久卷（`/cache/crdroid`与`/cache/ccache`，实测共享配额`512G`；命中L1热缓存时仅对`$REPO_LREV`变动的仓库重置工作区，保留未变动已打补丁仓库的mtime以维持增量编译命中，并在重试时兜底全树清理）；因CNB节点卷仅在单节点内有效且平台按多节点调度并会定期回收空闲大卷，L2将`--depth=1`的`.repo`（约35G）与`ccache`（默认上限80G，可通过`GK3_CCACHE_MAX_SIZE`调整；无远端基线或新增未命中达到`GK3_CCACHE_UPLOAD_MIN_MISSES`默认200时才刷新L2快照，轻量增量仅靠L1本地卷保留，避免大容量重传拖慢构建）以`zstd -T0 -1`拆分为带独立快照标识的不可变`2000m`分卷托管在私有Release `cache-crdroid-17.0`与`cache-ccache-17.0`（`.sha256`清单仅在全部分卷校验上传成功后最后发布，随后清理更旧的废弃分卷），新节点或被回收后冷启动时内网并发下载校验并临时解压替换。拉取阶段自动探测AOSP源（`android.googlesource.com`→北外BFSU→中科大USTC），`git-repo`走GitHub镜像，先预拉取local manifest中新钉住的GitHub 40位SHA再按`-n`与`-l -d`顺序同步并每60秒打印同步心跳，`prepare-tree.sh`内置3次重试以应对高通/GitHub瞬时网络抖动。`out`必须作为`/cache/crdroid/out`真实目录配合相对`OUT_DIR=out`（Android 17 Siso要求相对`OUT_DIR`，且`vendor/addons/prebuilt/bootanimation`的`sbox`规则硬编码`../../../../../`相对路径，软链会跳出源码树）；`canary`/`test`模式保留`$SRC/out`供节点持久卷增量编译（持久化`.gk3-build-variant`标记，开发模式切换时自动清空；启动时预清旧`build.prop`、`adb_keys`与打包zip，在恢复ccache后检查剩余空间低于80 GiB自动清空；结束时仅清理超大打包zip与`target_files_intermediates`），`candidate`模式或`GK3_CLEAN_OUT=1`强制全量清空。`GK3_NO_CCACHE=1`在加载`envsetup.sh`后显式禁用ccache。64核/128 GiB（无Swap）下默认并发封顶`-j48`（可通过`GK3_BUILD_JOBS`覆盖）；构建期间每5分钟打印心跳，失败时输出`m.log`中的`FAILED:`块、`out/siso_output`、`out/siso_failed_commands.sh`与内存状态。`canary`模式强制拒绝`GK3_DEV_BUILD=1`、跳过私有blobs仓、校验`canary-*`标签命名空间与非开发ADB/待机/时间戳/内核/DTB/gk3boot产物门禁，以`--target main`和`--no-overwrite-diff`直接上传OTA包、`boot.img`、元数据、脱敏`build-info.txt`与`SHA256SUMS`至公开分发仓`gzx7301/gaokun-android-dist`的Pre-release（保留30天、滚动保留最新10个，不触碰正式版`ota/gaokun3.json`与`v*`） |
| [`.cnb/scripts/publish.sh`](../../.cnb/scripts/publish.sh) | 零重建晋升：下载私有候选Release，强校验`candidate-v<version>-<UTC>`标签与`vendor-build.prop`版本绑定、全部`SHA256SUMS`与GPL源码附件、A档验收报告、REL-13同名冲突及线上OTA清单时间戳防回退，再按“产物→发版说明与`ota/gaokun3.json`单提交原子推送”顺序发布至公开分发仓，最后匿名GET校验无重定向且内容一致 |
| [`scripts/cnb-release.py`](../../scripts/cnb-release.py) | 纯Python 3标准库工具，封装CNB Release 3步预签名上传、`ensure-release`预发布属性冲突校验、校验下载（均支持`--jobs`多线程并发）、Git分发仓推送、Release滚动清理与不可变L2分卷`prune-assets`清理；对外层对象存储URL的PUT/302跳转不透传`Authorization`头并对错误日志URL查询串脱敏 |
| [`scripts/release.sh`](../../scripts/release.sh) | 默认后端改为`GK3_DIST=cnb`，原生支持`GK3_STAGE_DIR`保留干跑产物目录；保留`GK3_DIST=r2`作为显式过渡选项 |
| [`.github/workflows/cnb-build.yml`](../../.github/workflows/cnb-build.yml) | 在GitHub `dev`分支有新推送时自动同步至CNB `refs/heads/dev`并触发`canary`构建（同组并发默认`cancel-in-progress: false`，运行中如连续推送多笔仅保留最新一笔排队以节省64核额度），等待完成后从CNB公开分发仓拉取并校验`SHA256SUMS`，再以内置`GITHUB_TOKEN`镜像发布至GitHub Pre-release（完整分页滚动保留最新10个）；透传`CNB_DIST_REPO`并对轮询加入超时与瞬时异常重试；也支持手动`workflow_dispatch`指定分支、模式（`canary`/`test`/`candidate`/`kernel-only`）与`clean_out`强制全量清理开关 |
| [`.github/workflows/cnb-publish.yml`](../../.github/workflows/cnb-publish.yml) | 在GitHub Actions手动触发零重建晋升发布（全局互斥并发组`cnb-publish-dist`，强校验候选标签并透传`CNB_DIST_REPO`） |
| [`.github/workflows/cnb-sync.yml`](../../.github/workflows/cnb-sync.yml) | 在GitHub `main`推送时自动镜像至CNB `refs/heads/main`（`dev`推送由`cnb-build.yml`原子同步并触发构建，避免并发抢推）；手动触发时同时同步`main`与`dev` |

## 四、使用流程

1. **源码缓存预热/刷新**：在CNB触发`api_trigger_warmup_repo`事件（8核），低成本执行`repo init --depth=1`与同步，并将`.repo`分卷打包上传至`cache-crdroid-17.0`供所有64核节点共享。
2. **快速内核冒烟**：在GitHub Actions运行`CNB Build`，选择`mode=kernel-only`，产物（`vmlinuz.efi`、`gaokun3.dtb`、`kernel-config.txt`、`SHA256SUMS`、`kernel.log`）将上传至私有仓`kernel-*` Release，日志同时输出构建节点磁盘与跨仓只读探测结果。
3. **测试与Canary构建**：选择`mode=test`时产物上传至私有仓`test-*` Release（保留30天）；推送`dev`或手动选择`mode=canary`时强制使用非开发配置，由CNB直接发布至公开分发仓`canary-*` Pre-release并由GitHub Actions校验镜像至GitHub Pre-release（两侧均滚动保留最新10个，CNB侧保留30天，不触碰正式版OTA）。当无基线或新增编译未命中达到阈值时同步刷新`cache-ccache-17.0`。
4. **候选版与正式发布**：
   - 运行`CNB Build`，选择`mode=candidate`并填入`version`（如`1.1.0`），构建完成后通过[`scripts/release.sh`](../../scripts/release.sh)全部发版断言并上传至私有仓`candidate-v<version>-<UTC>` Release（永久保留）。
   - 在实机上安装并执行`scripts/accept.sh --stamp <UTC>`，将通过的`report.txt`作为`accept-report.txt`上传到该候选Release。
   - 确认`docs/relnotes/v<version>.md`（及中文版）已提交至`main`后，运行`CNB Publish`，填入`staging_tag`与`version`，完成零重建晋升发布并自动校验`ota/gaokun3.json`返回HTTP 200。

## 五、拆分仓后续去R2化改动清单

以下仓库独立于本仓维护。在设备树与两种安装器尚未完成切换并验证前，正式版若需继续服务既有设备，仍应保留R2（`GK3_DIST=r2`）与GitHub正式Release过渡兼容发布：

- `gaokun3-dev/android_device_huawei_gaokun3`：`overlay/packages/apps/Updater/app/src/main/res/values/strings.xml`
  - `updater_server_url`改为`https://cnb.cool/gzx7301/gaokun-android-dist/-/git/raw/main/ota/{device}.json`
  - `menu_downloads_url`与`menu_changelog_url`改为`https://cnb.cool/gzx7301/gaokun-android-dist/-/git/raw/main/relnotes/latest.md`
  - `blocked_update_info_url`改为`https://cnb.cool/gzx7301/gaokun-android-dist/-/git/raw/main/relnotes/INSTALL.md`
- `gaokun3-dev/installer`：Windows安装器的`installer/windows/lib/backend/net.dart`与本地化文案（`app_en.arb`、`app_zh.arb`）
  - 将`otaJson`改为`https://cnb.cool/gzx7301/gaokun-android-dist/-/git/raw/main/ota/gaokun3.json`
  - 将安装载荷基地址解析适配为`https://cnb.cool/gzx7301/gaokun-android-dist/-/releases/download/v<version>/`
