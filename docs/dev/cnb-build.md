# CNB云构建与去R2化分发

本文说明如何在腾讯云原生构建（CNB，`cnb.cool`）上运行`gaokun3`的crDroid 17.0 ROM与Linux 7.4内核云构建，并通过CNB公开仓库替代Cloudflare R2进行OTA清单、发版说明与系统镜像分发。Live安装器与Windows安装器保留在GitHub的[installer](https://github.com/gaokun3-dev/installer)仓库构建。

## 一、三仓架构

CNB私有仓库的Release附件与raw文件不能匿名下载，而系统更新器（`Updater`）与安装器需要匿名访问，并且`Updater`的HTTP客户端设置了`.followRedirects(false)`（任何3xx重定向都会直接失败）。因此采用三仓分工：

| CNB仓库 | 可见性 | 用途 |
| --- | --- | --- |
| `gzx7301/gaokun-android` | 私有 | 接收GitHub Actions同步过来的`refs/heads/main`、`refs/heads/dev`与测试分支，运行[`.cnb.yml`](../../.cnb.yml)构建流水线，托管`kernel-*`、`test-*`、`candidate-*`、`staging-*`及L2跨节点缓存Release（`cache-crdroid-17.0`、`cache-ccache-17.0`、`cache-rbe-17.0`） |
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
| [`.cnb.yml`](../../.cnb.yml) | 定义`api_trigger_kernel`（16核）、`api_trigger_warmup_repo`（8核）、`api_trigger_build`（64核，两者阶段超时均为4小时）与`api_trigger_publish`（4核）四个API触发流水线 |
| [`.cnb/Dockerfile`](../../.cnb/Dockerfile) | 基于`ubuntu:24.04`，固化AOSP宿主依赖、`repo`、`gcc-12.2.0-nolibc`、Rust `1.99.1`、`bindgen-cli@0.73.2`与静态链接的`bazel-remote`（Go 1.26.12编译v2.6.4，校验amd64二进制SHA-256） |
| [`.cnb/scripts/build-kernel.sh`](../../.cnb/scripts/build-kernel.sh) | 调用[`scripts/kernel-prepare.sh`](../../scripts/kernel-prepare.sh)准备并编译Linux 7.4内核与DTB |
| [`.cnb/scripts/build.sh`](../../.cnb/scripts/build.sh) | 支持`kernel-only`、`warmup-repo`、`test`、`canary`与`candidate`五种模式。在临时工作目录中恢复私有Release快照，默认使用ccache，非开发测试构建可选用[本地REAPI缓存](../../.cnb/scripts/remote-cache.sh)。拉取阶段自动探测AOSP源（`android.googlesource.com`→北外BFSU→中科大USTC），`git-repo`走GitHub镜像，先预拉取local manifest中新钉住的GitHub 40位SHA再按`-n`与`-l -d`顺序同步并每60秒打印同步心跳，`prepare-tree.sh`内置3次重试以应对高通/GitHub瞬时网络抖动。`out`必须作为`$SRC/out`真实目录配合相对`OUT_DIR=out`（Android 17 Siso要求相对`OUT_DIR`，且`vendor/addons/prebuilt/bootanimation`的`sbox`规则硬编码`../../../../../`相对路径，软链会跳出源码树）。`GK3_NO_CCACHE=1`在加载`envsetup.sh`后显式禁用ccache。64核/128 GiB（无Swap）下默认并发封顶`-j48`（可通过`GK3_BUILD_JOBS`覆盖）；构建期间每5分钟打印心跳，失败时输出`m.log`中的`FAILED:`块、`out/siso_output`、`out/siso_failed_commands.sh`与内存状态。`canary`模式强制拒绝`GK3_DEV_BUILD=1`、跳过私有blobs仓、校验`canary-*`标签命名空间与非开发ADB/待机/时间戳/内核/DTB/gk3boot产物门禁，以`--target main`和`--no-overwrite-diff`直接上传OTA包、`boot.img`、元数据、脱敏`build-info.txt`与`SHA256SUMS`至公开分发仓`gzx7301/gaokun-android-dist`的Pre-release（保留30天、滚动保留最新10个，不触碰正式版`ota/gaokun3.json`与`v*`） |
| [`.cnb/scripts/publish.sh`](../../.cnb/scripts/publish.sh) | 零重建晋升：下载私有候选Release，强校验`candidate-v<version>-<UTC>`标签与`vendor-build.prop`版本绑定、全部`SHA256SUMS`与GPL源码附件、A档验收报告、REL-13同名冲突及线上OTA清单时间戳防回退，再按“产物→发版说明与`ota/gaokun3.json`单提交原子推送”顺序发布至公开分发仓，最后匿名GET校验无重定向且内容一致 |
| [`scripts/cnb-release.py`](../../scripts/cnb-release.py) | 纯Python 3标准库工具，封装CNB Release 3步预签名上传、`ensure-release`预发布属性冲突校验、校验下载（均支持`--jobs`多线程并发）、Git分发仓推送、Release滚动清理与不可变L2分卷`prune-assets`清理；对外层对象存储URL的PUT/302跳转不透传`Authorization`头并对错误日志URL查询串脱敏 |
| [`scripts/release.sh`](../../scripts/release.sh) | 默认后端改为`GK3_DIST=cnb`，原生支持`GK3_STAGE_DIR`保留干跑产物目录；保留`GK3_DIST=r2`作为显式过渡选项 |
| [`.github/workflows/cnb-build.yml`](../../.github/workflows/cnb-build.yml) | 在GitHub `dev`分支有新推送时自动同步至CNB `refs/heads/dev`并触发`canary`构建（同组并发默认`cancel-in-progress: false`，运行中如连续推送多笔仅保留最新一笔排队以节省64核额度），等待完成后从CNB公开分发仓拉取并校验`SHA256SUMS`，再以内置`GITHUB_TOKEN`镜像发布至GitHub Pre-release（完整分页滚动保留最新10个）；透传`CNB_DIST_REPO`并对轮询加入超时与瞬时异常重试；也支持手动`workflow_dispatch`指定分支、模式（`canary`/`test`/`candidate`/`kernel-only`）与`clean_out`强制全量清理开关 |
| [`.github/workflows/cnb-publish.yml`](../../.github/workflows/cnb-publish.yml) | 在GitHub Actions手动触发零重建晋升发布（全局互斥并发组`cnb-publish-dist`，强校验候选标签并透传`CNB_DIST_REPO`） |
| [`.github/workflows/cnb-sync.yml`](../../.github/workflows/cnb-sync.yml) | 在GitHub `main`推送时自动镜像至CNB `refs/heads/main`（`dev`推送由`cnb-build.yml`原子同步并触发构建，避免并发抢推）；手动触发时同时同步`main`与`dev` |

## 四、跨节点缓存与REAPI测试

CNB启用`userns: true`时，容器内root无法写入实测节点的`read-write`挂载。写时复制卷只在同一节点有效，空闲后可能被回收，合并`out/`还需13–29分钟。因此构建使用临时工作目录，不挂载节点卷，也不打包`out/`。

私有Release中的L2快照均使用`zstd -T0 -1`和带独立快照标识的`2000m`分卷。先上传不可变分卷，再发布SHA-256清单，最后用`prune-assets`保留本轮和上一轮分卷。恢复时并发下载，校验通过后解压。

| 标签 | 内容与刷新条件 |
| --- | --- |
| `cache-crdroid-17.0` | `repo init --depth=1`的`.repo`，由`warmup-repo`刷新 |
| `cache-ccache-17.0` | 默认C/C++缓存，容量上限`GK3_CCACHE_MAX_SIZE=80G`。无基线或新增未命中达到`GK3_CCACHE_UPLOAD_MIN_MISSES=200`时刷新 |
| `cache-rbe-17.0` | bazel-remote的动作缓存与内容寻址存储（CAS），上限60GiB。首次写入或新增写入达到`GK3_RBE_UPLOAD_MIN_WRITES=1000`时刷新 |

在GitHub Actions的`CNB Build`中选择`mode=test`，勾选`remote_cache`（`GK3_REMOTE_CACHE=1`），保持`dev_build`关闭。实验强制清空`out/`并关闭ccache，复用Canary的分区时间戳、ADB、待机、内核、DTB与gk3boot校验，产物只上传至私有测试Release。

crDroid 17.0的`build/soong/ui/build/ninja.go`在`USE_RBE=true`且`USE_REWRAPPER=true`时关闭Siso原生REAPI，由Soong启动reproxy。reproxy通过无鉴权明文gRPC访问`127.0.0.1:9092`，HTTP状态页仅监听`127.0.0.1:8080`。所有动作均在容器内执行。`build/make/core/rbe.mk`自动配置C/C++包装器，Javac、Turbine、R8、D8、metalava和Rust分别启用Soong规则并指定`local`。Siso的本地任务和包装任务分别限流，默认各24个。

冷跑和热跑应使用同一提交。查看日志中的`rbe restored`、`m elapsed`和`REAPI`分项统计。命中以reproxy的`valid_cache_hit`为准，写入以`updated_cache`为准。Rust规则借用`type=link,tool=clang`标签。构建结束后向bazel-remote发送SIGTERM并等待退出，产物校验通过后才允许打包快照。

64核、128GiB内存下，同一提交的两次非开发测试构建均通过产物校验。冷跑的`m`耗时2小时35分51秒，生成约17GiB缓存（8个分卷）。热跑恢复耗时119秒，`m`耗时38分11秒，CNB总耗时48分50秒，按64核折算约52.1核时。热跑命中126169/126311个包装动作（99.89%），新增142次写入，跳过重传。该命中率只统计reproxy接管的动作，未覆盖全部Siso任务。热跑仍未达到15–25分钟目标，Canary继续默认使用ccache。

## 五、使用流程

1. **源码缓存预热/刷新**：在CNB触发`api_trigger_warmup_repo`事件（8核），低成本执行`repo init --depth=1`与同步，并将`.repo`分卷打包上传至`cache-crdroid-17.0`供所有64核节点共享。
2. **快速内核冒烟**：在GitHub Actions运行`CNB Build`，选择`mode=kernel-only`，产物（`vmlinuz.efi`、`gaokun3.dtb`、`kernel-config.txt`、`SHA256SUMS`、`kernel.log`）将上传至私有仓`kernel-*` Release，日志同时输出构建节点磁盘与跨仓只读探测结果。
3. **测试与Canary构建**：选择`mode=test`时产物上传至私有仓`test-*` Release（保留30天）；推送`dev`或手动选择`mode=canary`时强制使用非开发配置，由CNB直接发布至公开分发仓`canary-*` Pre-release并由GitHub Actions校验镜像至GitHub Pre-release（两侧均滚动保留最新10个，CNB侧保留30天，不触碰正式版OTA）。当无基线或新增编译未命中达到阈值时同步刷新`cache-ccache-17.0`。
4. **候选版与正式发布**：
   - 运行`CNB Build`，选择`mode=candidate`并填入`version`（如`1.1.0`），构建完成后通过[`scripts/release.sh`](../../scripts/release.sh)全部发版断言并上传至私有仓`candidate-v<version>-<UTC>` Release（永久保留）。
   - 在实机上安装并执行`scripts/accept.sh --stamp <UTC>`，将通过的`report.txt`作为`accept-report.txt`上传到该候选Release。
   - 确认`docs/relnotes/v<version>.md`（及中文版）已提交至`main`后，运行`CNB Publish`，填入`staging_tag`与`version`，完成零重建晋升发布并自动校验`ota/gaokun3.json`返回HTTP 200。

## 六、拆分仓后续去R2化改动清单

以下仓库独立于本仓维护。在设备树与两种安装器尚未完成切换并验证前，正式版若需继续服务既有设备，仍应保留R2（`GK3_DIST=r2`）与GitHub正式Release过渡兼容发布：

- `gaokun3-dev/android_device_huawei_gaokun3`：`overlay/packages/apps/Updater/app/src/main/res/values/strings.xml`
  - `updater_server_url`改为`https://cnb.cool/gzx7301/gaokun-android-dist/-/git/raw/main/ota/{device}.json`
  - `menu_downloads_url`与`menu_changelog_url`改为`https://cnb.cool/gzx7301/gaokun-android-dist/-/git/raw/main/relnotes/latest.md`
  - `blocked_update_info_url`改为`https://cnb.cool/gzx7301/gaokun-android-dist/-/git/raw/main/relnotes/INSTALL.md`
- `gaokun3-dev/installer`：Windows安装器的`installer/windows/lib/backend/net.dart`与本地化文案（`app_en.arb`、`app_zh.arb`）
  - 将`otaJson`改为`https://cnb.cool/gzx7301/gaokun-android-dist/-/git/raw/main/ota/gaokun3.json`
  - 将安装载荷基地址解析适配为`https://cnb.cool/gzx7301/gaokun-android-dist/-/releases/download/v<version>/`
