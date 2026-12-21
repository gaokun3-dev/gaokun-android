# 指纹驱动设计（gaokun3 / FocalTech FTE7001、Goodix GDIX5125）

> **当前状态**：厂商签名的指纹TA已能加载进QSEE并收发命令；固定ioctl的内核驱动（[`linux-patches:patches/fingerprint/0002`](https://github.com/gaokun3-dev/linux-patches/blob/linux-7.4.y/patches/fingerprint/0002-firmware-qcom-gaokun3-fingerprint-ioctl.patch)，Goodix分支[`0003`](https://github.com/gaokun3-dev/linux-patches/blob/linux-7.4.y/patches/fingerprint/0003-firmware-qcom-gaokun3-fpcmd-add-the-Goodix-GDIX5125-sensor.patch)）和Android HAL（[`device/huawei/gaokun3/fingerprint/`](https://github.com/gaokun3-dev/android_device_huawei_gaokun3/blob/lineage-24.0/fingerprint/README.md)）由[PR #92](https://github.com/vahiru/gaokun-android/pull/92)、[PR #123](https://github.com/vahiru/gaokun-android/pull/123)合入，随镜像构建（`CONFIG_GAOKUN3_FPCMD`由linux-patches的`flavors/android/config/kernel-config-android.sh`打开）。解码、匹配和模板存储都在HAL里，服务报告`STRONG`并签发HardwareAuthToken（见第3.3节）。实机验证的协议细节与行为见第5节；合并前逐条的逆向记录见git历史中的`docs/fingerprint-driver-design.md`（提交c902a34）。Windows侧专有二进制的本地逆向笔记说明见[`fingerprint/README.md`](fingerprint/README.md)。

## 1. 硬件与TrustZone边界

* **传感器型号**：ACPI PNP ID为`FTE7001`（电源键式小面阵，真实模组为FocalTech FT9769 + FT9391 AFE，帧40×196）；部分同系机型装Goodix `GDIX5125`（帧36×160），由GPIO61/62板级strap区分，HAL启动时读一次。
* **SPI总线归属TrustZone**：传感器MCU挂在高通签名的可信应用`fingerpr.mbn`（TA名`fingerprint`，单一secelf）后面，TA经QSEE-SPI持有SPI总线。非安全世界无法访问该SPI控制器，ACPI `\_SB.SPBA`只暴露中断脚**GPIO181**与复位脚**GPIO185**。
* **TA只负责传输**：Windows产品里，录入和识别由用户态的`ftWbioEngineAdapter.dll`（WinBio引擎适配器）完成，TA只存16字节的模板元数据（`0x8029`）；TA内的算法入口在该产品中不可达。所以Android侧也在主机上做解码和匹配：FocalTech的帧经TA以AES加密送出，HAL解密；Goodix的12位样本由内核解包后交给HAL。
* **加载方式**：通过高通QSEECOM SMC把厂商原样签名的`fingerpr.mbn`加载进QSEE（TrustZone逐段验签，不修改TA、不绕过安全启动）。

```
Android FingerprintService
        │  AIDL IFingerprint/ISession
   [指纹HAL（用户态）]  ── 解码、匹配、模板库；报告STRONG，签发HAT
        │  固定ioctl，/dev/gaokun3_fpcmd
   [fpcmd驱动（linux-patches:patches/fingerprint/0002–0005）]  ── LOAD、INIT、CAPTURE、GET_FINGER_STATUS等固定操作
        │  qcom_scm_qseecom_app_load / _app_send / listener（linux-patches:patches/fingerprint/0001）
   [QSEECOM / TZ]  ── 验签并映射TA，TA经QSEE-SPI直连传感器MCU
        │
   FocalTech FT9769（或Goodix GDIX5125），中断GPIO181 / 复位GPIO185
```

## 2. 已验证的内核加载约束

| 决策 | 技术依据 |
| --- | --- |
| 走**旧QSEECOM**接口而非QTEE/SMCInvoke | SC8280XP位于主线`qcom_scm_qseecom_allowlist`中，实机`qcom_qseecom`与`uefisecapp`正常probe |
| 移植samcday/Dawid的QSEECOM LOAD实现（`linux-patches:patches/fingerprint/0001`） | SMC参数布局与Windows `QcTrEE.sys`逆向结果逐字段一致 |
| 单一secelf（`mdt_len=0`）整文件传入 | `fingerpr.mbn`已是合并后的单secelf，无需在内核内做mdt分段拼接 |
| **将`qcom_scm`设备DMA掩码限制为32位** | 本机内存大于4 GiB且`dma-ranges`为40位，而QSEECOM LOAD的物理地址通过SMC32裸参数传递，超过4 GiB会被截断（实测32位DMA下镜像落于`0xec000000`） |
| 按物理地址核对4 MiB对齐，且整段低于4 GiB | 不能假设虚拟地址和物理地址的对齐偏移相同；分配不满足时在LOAD之前就退出 |
| APP_START之前清理并作废镜像所在页的线性映射缓存（`linux-patches:patches/fingerprint/0006`） | LOAD把镜像以物理地址交给TZ；tzmem的页来自CMA，保留着可缓存的线性映射别名。开启`init_on_alloc`时内核经这一别名清零，缓存中留下的零行会被TZ读到，APP_START每次都返回`-EINVAL`；作废这些行之后加载正常 |
| 未注册listener回调时自动返回失败与轮数上限 | `linux-patches:patches/fingerprint/0001`的`service_listeners`对未认领的listener自动回填FAILURE并限制最多256轮（`-ELOOP`）；这只限制已经返回的SMC循环，单次SMC不返回时无法中断 |
| 只发Windows客户端用到的命令 | Windows驱动的传输封装只有`0x8020`/`0x8021`/`0x8029`/`0x8031`四种；`0x8026`/`0x8027`/`0x802B`在该产品中没有调用，而且TA对应的工作区越界，不发送 |

## 3. 协议与驱动

### 3.1 命令协议

普通世界发给TA的是wire帧：12字节头`{cmd, dlen, rlen}`加载荷，命令号`0x80xx`。`InvokeCommand`的魔数`0x1255`是TA内部另一条路径的校验值，与wire帧无关。

* **第一条命令只发`0x8031`**（只读探测），返回`0x5aa5`表示收到。
* **`FF_CMD_TA_CREATE`（`0x1001`）、`FF_CMD_TA_INIT`（`0x1004`）不能当wire命令发**：它们走TA之间的GP内部通道，普通世界设不了那条路径的标志位；把`0x1001`当wire命令发会让TA的状态变量不可逆地进入错误状态。
* 采图只用`0x8020`/`0x8021`（SPI读/写）和MCU子命令；`0x8029`会写入或删除TA的安全存储文件，`0x802B`会删除已有的模板槽，二者都有副作用，不能当作只读查询。`0x8026`、`0x8027`分别进入TA内的按图录入和按图识别（EnrollByImage、IdentifyByImage），`0x8023`只写TA内部的一个布尔配置，并不复位传感器。

### 3.2 fpcmd驱动（`linux-patches:patches/fingerprint/0002`–`0005`）

* **`0002`**：字符设备`/dev/gaokun3_fpcmd`（`CONFIG_GAOKUN3_FPCMD`，编为built-in），只提供LOAD、UNLOAD、INIT、PROBE、WAKE、CAPTURE和GET_FINGER_STATUS几个固定操作，没有debugfs，也没有任意QSEE命令的入口。TA从`/vendor/firmware/fingerpr.mbn`读取。同一时刻只允许一个进程打开；进程退出时驱动关闭TA；关闭失败则保留共享缓冲并拒绝再次打开，避免安全环境仍在使用的内存被释放，重启后才能恢复。
* **`0003`**：在`0002`上加Goodix分支，`SET_SENSOR`在INIT前选型号，不调用时是FocalTech。INIT按Windows驱动开机时的顺序初始化MCU，DAC、tcode和FDT阈值由每台机器的OTP算出；传感器配置模板从`/vendor/firmware/gaokun3-goodix-cfg.bin`读取，只接受已知的那一份。MCU空闲约30秒后会睡眠，唤醒它的那条命令会丢，所以超过5秒没有命令时先发一个NOP。
* **`0004`**：FocalTech的睡眠模式初始化中有一次0x89间接读取（寄存器`0x1d`），驱动只要求这次安全通道交换完成，不检查回复内容。Windows驱动内嵌的MCU固件没有0x89的处理，不会准备回复，读回的是SPI的填充字节，因机器而异：一台为6个`0xf8`（上一条`0x20`回复末尾的XOR字节），另一台为6个`0x00`。驱动不使用读到的值，随后的`0x20`读取仍须返回合法帧。
* **`0005`**：Goodix的手指报告。`ARM_FDT`让MCU报告下一次按下（FDT down，3/1，阈值取自无手指读数）或抬起（FDT up，3/2，阈值取自最近一次看到的手指），与Windows驱动的gfFDTDownbase、gfFDTUPbase相同；MCU有待读的包时拉高GPIO181，`READ_FDT`读出报告。每条有回包的命令也会拉高这根线，读出后回落。驱动不占用这根线，由HAL经gpiolib字符设备等待。系统挂起期间MCU的报告会丢失（挂起时的触摸、以及挂起时放上并一直按到唤醒后的手指都没有报告），所以驱动在系统恢复后重新布防（可冻结的工作队列），手指已在键上时约60 ms后报告；收到报告、任何其他命令或`ARM_FDT`传`FDT_NONE`（HAL的等待没有等到报告就结束时）之后不再重新布防。FocalTech没有这样的报告：Windows的FocalTech驱动每30 ms查询一次状态寄存器，驱动内嵌的MCU固件运行时不改变任何连向主机的引脚。

### 3.3 Android HAL

HAL实现AIDL fingerprint V4，取图、解码、匹配、学习和模板存储都在用户态，细节见[HAL说明](https://github.com/gaokun3-dev/android_device_huawei_gaokun3/blob/lineage-24.0/fingerprint/README.md)。

服务报告`STRONG`并签发HardwareAuthToken，签名密钥由本机软件KeyMint与Gatekeeper的共享密钥协商参数推导，HAL不参与协商（[HAL说明](https://github.com/gaokun3-dev/android_device_huawei_gaokun3/blob/lineage-24.0/fingerprint/README.md)“令牌”一节）。这是本项目的取舍，不是CDD认证结论：图像离开TEE后在主机上解码和匹配，达不到CDD对Class 2、Class 3在隔离环境中匹配的要求。依据是本机的PIN校验和Keystore密钥本来就在普通世界，HAL在用户态签发令牌不会让密钥的保护比PIN更弱；同一机型的FocalTech机器在Windows上也由用户态的引擎适配器匹配（第1节），Windows Hello照常可用于登录以外的验证。指纹本身的局限（误识率依据有限、没有防伪、模板库没有TEE保护）见HAL说明“能力边界”一节。

## 4. TA内算法的离线执行（HAL未采用）

TA镜像里带有FocalTech的录入和识别算法。在离线装载器里完整装载TA镜像后，这套算法能执行：真实接触帧经原预处理后可以录入、导出模板、在新进程里重新导入并识别。要点：

* 录入后必须先把模板标记为有效，识别才会比对；导出模板的函数会顺带置位。
* 导出的模板（类型121，40×196时约239 KB）尾部是CRC16，但**导入时先写入内存库、后校验CRC**，所以调用方必须先自行校验长度和CRC（头部魔数`0x1415927D`，长度为`216 + 96×slot_bytes + 2`再加若干个44字节的特征，40×196时`slot_bytes`为2454；CRC16为反射多项式`0x8005`、初值0，覆盖除末尾2字节外的全部内容）；模板不记录帧尺寸（40×196与196×40的模板头部逐字节相同），几何和算法配置要由存储层另外保存。
* 默认配置下识别不会改写模板，不需要回写。

这条路线不经过TEE的保护，而且依赖对专有二进制的离线装载，HAL改用自己的匹配器（`gaokun3-matcher.c`）。

## 5. 实机验证

本节汇总在FocalTech FTE7001机器上实测确认的协议细节和行为，修改驱动或HAL时以此为准。Goodix机器上的录入、解锁与令牌验证见[HAL说明](https://github.com/gaokun3-dev/android_device_huawei_gaokun3/blob/lineage-24.0/fingerprint/README.md)“验证”一节。

### 5.1 TA加载与命令收发

* 同一次启动内可以反复LOAD和SHUTDOWN，LOAD返回的app_id逐次递增。驱动始终使用LOAD返回的值，不假定固定的id。
* LOAD之后按名字`fingerprint`做LOOKUP返回`-ENOENT`，这个TA的注册名尚未查明，所以驱动不使用LOOKUP。
* TA执行完一条wire命令后，把请求头的`cmd`改写为`0x5aa5`、`rlen`改写为0，读出的数据从响应缓冲偏移12开始；驱动以请求头的这两个值判断TA已执行。只读探测`0x8031`（请求12字节、响应16字节）返回这一完成标记和状态0，正式驱动不发送它。

### 5.2 复位与MCU通信

* 开机后两根线均未被占用：GPIO181为输入、高电平，GPIO185为输入、低电平，均为func0、2 mA、下拉。
* 不先复位时MCU没有有效应答，版本查询读回全0（长度字段为0）。复位顺序取自Windows驱动：GPIO185设为输出并加上拉，拉高10 ms后拉低，等待400 ms后再与MCU通信（HAL先LOAD，再复位，然后INIT）。HAL在TA使用期间一直持有这根线，成功SHUTDOWN后恢复为输入、下拉再释放。只输出电平而不设上拉、且查询期间不持有该线时，INIT出现过帧头错误；两项同时改正后恢复正常，单独哪一项起作用尚未区分。
* MCU帧经TA的`0x8021`发出、`0x8020`读回。主机发出的帧为`02`、大端16位长度（命令字节加载荷）、命令字节、载荷、XOR校验（覆盖长度到载荷）；MCU的回复为`02`、大端16位长度（状态字节加数据）、状态字节（`04`表示成功）、数据、XOR校验。Windows驱动每次TA调用返回后等待10 ms，驱动照此执行。
* 复位后，版本查询（命令`0x30`）返回40字节的`FT9769_APP_ST_SPI_ENC_SV0.1_202303152035`；寄存器读取（命令`0x88`）中，`0x14`、`0x15`分别为40和196（帧尺寸，共7840个样本），`0x20`为`a5 5a`。没有对应寄存器的序号（如`0x01`、`0x30`）读回相同的默认值`91 93`，不是配置值。
* Windows驱动内嵌的MCU固件（版本字符串与实机相同）中，`0x87`写配置只返回空ACK而不读取载荷，寄存器`0x20`固定返回`a5 5a`，也没有`0x89`的处理（见第3.2节`0004`）。因此`0x87`的ACK和`a5 5a`只说明MCU在应答，不能证明配置已生效或传感器已就绪。

### 5.3 取图

* 状态寄存器`0x1d`（`GET_FINGER_STATUS`读取的就是它）的bit0表示SRAM中有一帧新图：MCU在真实的传感器事件填好图像缓冲后置1，初始化时和这一帧被读出（命令`0x8b`）后清0。读`0x1d`会置位MCU中的一个主机确认标志，并非没有副作用的读取。无手指时连续读回0。
* 只能在bit0为1之后读图。不看这一位直接读SRAM，得到的是旧缓冲：帧的长度、状态和校验都正确，解码后却不是有效图像（前998个样本均超过4096，其余为0）。读到1之后取得的帧，7840个LE16样本在69～503之间，没有超过4096的样本（Windows驱动预处理前的检查最多允许100个）。HAL只在读到1之后调用`CAPTURE`。
* 40×196的帧编码后为15680字节，TA响应共15697字节，TA的I/O缓冲须能容纳这一长度。主机上的AES-128-CBC解码与Windows驱动DLL中的解码例程对同一帧的输出逐字节一致。
* 初始化后每100 ms查询一次`0x1d`，连续约26秒（150次）都得到合法回复；初始化后空闲15秒不发命令，下一次读`0x1d`返回6个`0x05`，无手指时同样如此，重新复位后恢复。所以等待手指期间要持续查询（HAL每300 ms一次）。
* 长时间查询中，`0x1d`的回复偶尔是重复的字节（如`0x06`、`0x66`、`0x07`），帧头或校验不对。驱动对这类错误最多读3次，HAL再最多重试5次，仍失败才报`HW_UNAVAILABLE`；校验不能放宽。

### 5.4 Android集成中的约束

* 驱动在HAL的ioctl上下文中用`kernel_read_file_from_path()`读取TA和Goodix模板，SELinux按HAL的域检查`firmware_load`，所以策略需要`allow hal_fingerprint_default gaokun3_firmware_file:system firmware_load`；复位和读strap还需要GPIO字符设备的`SET_CONFIG`、`GET_VALUES`等ioctl扩展权限（设备树的`sepolicy/hal_fingerprint_gaokun3.te`）。
* 框架的`FingerprintStartUserClient`调用`IFingerprint.createSession`时只捕获`RemoteException`。HAL若以`EX_ILLEGAL_STATE`拒绝创建会话（例如报`HW_UNAVAILABLE`之后仍保留旧会话），system_server会退出，整个框架随之重启。所以HAL总是用新会话替换旧会话，旧会话之后的调用返回`DEAD_OBJECT`。
* 设置的录入流程先在“找到传感器”页启动一次录入，取消后立即开始正式录入。HAL在整个会话期间保留已初始化的TA和GPIO，只在会话关闭或报`HW_UNAVAILABLE`时关闭，替换会话要等前一个会话完全释放硬件后才复位传感器。
* FocalTech的`0x1d`表示有帧待读，不表示手指抬起。按电源键唤醒时手指往往已在键上，认证开始时状态已经是1，HAL直接取这一帧，不先等它回到0。
* 指纹HAL由框架按需启动。锁屏或设置页有指纹操作进行时停止服务，框架会立即通过`ctl.interface_start`重新启动它，并留下一条HAL断开的记录（system_server并未重启）。需要独占`/dev/gaokun3_fpcmd`做实验时（同一时刻只允许一个进程打开），应在桌面、没有生物识别操作时停止服务。

### 5.5 已知限制

* FTE7001的像素间距尚未用真实手指标定，匹配器的阈值依据来自Goodix机器的数据（见HAL说明“传感器型号”“匹配”两节）。
* 第5.2节关于MCU固件的结论来自Windows驱动内嵌的副本；传感器自身的flash未读取。
* 单次secure call不返回时无法中断（第2节），只能重启恢复。

### 5.6 复现与检查

* **输入**：TA取自`uup-drivers-sc8280xp`发布包`QcTreeExtOem8280.cab`中的`fingerpr.mbn`（SHA256以`b081543c7b6ae4`开头），Goodix配置模板取自同一发布包的`gfspi.cab`。[`scripts/fingerprint/prepare-crdroid.py`](../../scripts/fingerprint/prepare-crdroid.py)校验哈希并写入vendor仓库的固件目录。
* **内核**：发布内核内置驱动（`CONFIG_GAOKUN3_FPCMD=y`），开机后应有`/dev/gaokun3_fpcmd`（system:system，0600）。驱动只在出错时打印以`fpcmd:`开头的日志；以`KCFLAGS=-DGAOKUN3_FPCMD_DEBUG`编译时另外打印每一步的结果和回复帧的首尾字节，仅用于开发。
* **设备上**：`adb shell dumpsys fingerprint`查看传感器属性、已录入手指数和认证统计；`adb logcat | grep -i fingerprint`查看HAL日志（HAL不记录图像、特征或分数）；`dmesg | grep fpcmd`查看驱动报错。
* **离线测试**：设备树的`tests/fingerprint/test-offline.sh`、`tests/fingerprint/test-transport.sh`和在设备上运行的`gaokun3-fingerprint-session-test`（见HAL说明“验证”一节）；本仓库的`GK3_DT=<设备树> python3 scripts/fingerprint/test-integration.py`核对驱动UAPI、AIDL V4接口与固件输入（可再设`GK3_KTREE`、`GK3_VENDOR`）。
