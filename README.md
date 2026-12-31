# vivo X200 Pro (`PD2405` / `MT6991`) 第三方 GKI 2.0 定制内核工程

专为 **vivo X200 Pro**（天玑 9400 `MT6991` · OriginOS 6 · `6.6.89-android15-8-4k`）构建的 **纯正 Google AOSP GKI 2.0 云端编译内核仓库**。

无需在本地电脑安装 50GB+ 的 Linux / Bazel 编译环境，推送到 GitHub 后即可通过 **GitHub Actions** 一键云端编译，同时产出 **`AnyKernel3` 卡刷包（`.zip`）** 与 **完整可线刷 `boot.img`（含 `.img.xz`）**，并内置 **严格 KMI ABI 符号 CRC 校验门禁**，确保联发科与 vivo 闭源 `.ko` 驱动（`mtk_gpufreqv2`、`ged`、`fpsgo`、相机、基带、Wi-Fi）100% 原生加载不翻车。

---

## 一、定制特性一览

| 模块分类 | 集成特性 | 说明与针对 X200 Pro 的调校策略 |
|---|---|---|
| **Root 与深度隐藏** | **SukiSU-Nova / Ultra (`builtin`)** + **SUSFS (`susfs4ksu`)** + **Baseband Guard (`BBG`)** + **Unicode 零宽字符漏洞修复** + **NoMount 内置引擎 (`CONFIG_NOMOUNT=y`)** + **KPM (`CONFIG_KPM=y` + `patch_linux`)** | 原生信任你手机上已安装的 `com.sukisu.nova` 管理器证书（刷入后无需重装管理器，直接无缝接管 Root）；集成内核级 `SUSFS` 隐藏、`BBG` 联发科基带/NV 分区防写保护、`fs/unicode/utf8-norm.c` 零宽字符空分解绕过修复、`NoMount-Suite` 无挂载 VFS 内置引擎（零 `.ko` 加载），并内嵌 `kpimg` 支持加载 `.kpm` 模块。*(刷前请按下方迁移步骤卸载旧版 `maxsteeel/nomount v2.4.0` 并改配 `00_NoMount-Module`。)* |
| **内存与后台留存** | **内置增强 ZRAM (`LZ4KD` 默认 + `LZ4 1.9.4 / LZ4HC / LZ4K / ZSTD / 842 / DEFLATE`)** + **MGLRU (`CONFIG_LRU_GEN=y`)** | 默认启用 `builtin_lz4kd` 模式，将华为高压缩低延迟算法 **`lz4kd`** 设为默认 ZRAM 算法，并在 `kernel/module/main.c` 内置平滑返回 `0` 的模块拦截垫片，刷入 `boot` 即可立即生效，无需动 `system_dlkm`。若后续系统更新需回退原厂 `zram.ko`，可在工作流下拉框一键切为 `module_compatible`。 |
| **调度与丝滑流畅** | **BORE 交互突发 CPU 调度器 (`CONFIG_SCHED_BORE=y`)** + **ADIOS UFS 4.0 I/O 调度器 (`CONFIG_MQ_IOSCHED_ADIOS=y`)** + **完整保留 eBPF / BTF** | 经 `Module.symvers` 全量校验为 **0 KMI 符号漂移**：BORE 利用 `ANDROID_KABI_RESERVE` 预留槽位为触控、UI 渲染与游戏主线程提供突发低延迟优先权；ADIOS 针对 UFS 4.0 闪存自适应优化读写延迟；同时完整保留 GKI eBPF/BTF 栈，完美配合 **Scene (`com.omarea.vtools`)** 与联发科 `fpsgo` / `sugov_ext`。<br>*(注：Linux 6.12 主线的 `CONFIG_SCHED_CLASS_EXT` 在 `android15-6.6` 上会改动 `struct task_struct` KABI 导致联发科 `fpsgo.ko`/`ged.ko` 崩溃卡开机，因此采用零 KMI 漂移的 BORE + ADIOS + eBPF 组合替代。)* |
| **网络协议栈** | **BBRv3 (`bbr3`) + BBR (`bbr`) + `FQ / CAKE` 队列 + `WireGuard / IP_SET / IPv6 NAT / TTL`** | 全部编译进内核供随时按需调用，但 **内核默认拥塞控制严格锁定为 `cubic` (`CONFIG_DEFAULT_TCP_CONG="cubic"`)**——彻底避免联发科 `ccmni` 蜂窝网卡（`qdisc uprio`）下 BBR 抢发包导致的 4G/5G 重传飙升与视频卡加载问题！ |

---

## 二、3 步开启 GitHub Actions 云编译

### 第 1 步：在 GitHub 新建仓库并推送本项目
在 GitHub 创建一个新仓库（公开或私有均可，例如 `X200Pro-GKI-Kernel`），然后在本目录打开终端执行：

```powershell
cd d:\zhuomianyingyong\ai\Gemini\X200Pro-GKI-Kernel
git remote add origin https://github.com/<你的GitHub用户名>/X200Pro-GKI-Kernel.git
git push -u origin main
```

> **提示**：检查仓库 **Settings -> Actions -> General -> Workflow permissions**，确认勾选了 **Read and write permissions**（这样编译完成后会自动在 **Releases** 页面发布固件包）。

### 第 2 步：在网页端点击 `Run workflow`
1. 进入 GitHub 仓库顶部的 **Actions** 标签页，点击左侧 **Build vivo X200 Pro Custom GKI Kernel**。
2. 点击右侧 **Run workflow** 按钮，所有参数均已按你的 `vivo X200 Pro` (`6.6.89-android15-8`) 预设好最佳默认值：
   - **`ack_release_month`**：默认 `2025-06`（精准对应当前 `6.6.89-android15-8`；日后若 OriginOS OTA 升级内核小版本，只需在下拉框选对应月份即可）。
   - **`enable_susfs` / `enable_bbg` / `enable_unicode_fix` / `enable_nomount` / `enable_kpm` / `enable_sched_opt` / `enable_net_opt`**：默认全开（`true`）。
   - **`zram_mode`**：默认 `builtin_lz4kd`。
   - **`stock_boot_url`**：可留空（留空时自动拉取 Google 官方认证 GKI v4 `boot-6.6.img` 进行 `magiskboot` 重打包；也可填入你备份的原厂 `boot.img` 直链，或用下方本地脚本一键重打包）。
3. 点击绿色的 **Run workflow** 开始云端编译（完整拉取 AOSP 源码 + ThinLTO 编译约需 35~55 分钟）。

### 第 3 步：下载编译产物
编译绿灯完成后，可直接在仓库 **Releases**（或该次 Action 运行页底部的 **Artifacts**）下载：
- `AnyKernel3_X200Pro_6.6.89-android15-2025-06-SUSFS-BBG-NoMount-KPM.zip`（推荐：直接在 Root 刷机工具中刷入，自动保留本机原厂 `boot` 头与签名结构）
- `boot_X200Pro_6.6.89-android15-2025-06-SUSFS-BBG-NoMount-KPM.img.xz`（解压即得完整 `boot.img`）
- `abi-gate_*.txt` & `built_*.config` & `SHA256SUMS.txt`（KMI 0 漂移报告与校验值）

---

## 三、刷入前必做的原厂备份与刷入教程（安全第一！）

> ⚠️ **刷入任何第三方内核前，请务必先备份当前手机的原厂 `boot` 分区！** 只要手头有原厂 `boot.img`，哪怕遇到任何不兼容，进 Fastboot 5 秒钟即可无损恢复开机。

### 1. 先从旧版 `maxsteeel/nomount v2.4.0` 迁移（仅首次刷内置 NoMount 版需做）
由于内核已默认集成 `NoMount-Suite` 内置引擎（`CONFIG_NOMOUNT=y`），与旧版 `maxsteeel/nomount v2.4.0 (875)` 协议互斥，按下面 3 步切换最干净：
1. 在 **SukiSU Nova** 中卸载旧版 `NoMount v2.4.0 (875)` 并**重启一次**（其他模块如墓碑、去开屏广告、相机滤镜、`extreme_gt` 全部保留不动）。
2. 按下方步骤备份原厂 `boot` 并刷入本定制内核后**重启**。
3. 前往 [Bouteillepleine/NoMount-Suite Releases](https://github.com/Bouteillepleine/NoMount-Suite/releases/latest) 下载安装配套元模块 **`00_NoMount-Module`** 并**重启**——它会自动识别内核内置的 `CONFIG_NOMOUNT=y` 引擎（零 `.ko` 加载）并接管所有模块的挂载，最后在新 WebUI 中重新勾选隐藏名单即可。

### 2. 一键备份你手机当前的原厂 `boot.img`
将 `vivo X200 Pro` 插上电脑（仅走 USB ADB，不跑任何手机流量），在 PowerShell 运行本项目自带脚本：

```powershell
cd d:\zhuomianyingyong\ai\Gemini\X200Pro-GKI-Kernel
.\tools\backup_and_flash.ps1 -Action Backup
```

脚本会自动识别当前活动槽位（`_a` 或 `_b`），把原厂 `boot` 和 `init_boot` 完整导出到 `stock\backup_<时间戳>\` 目录并记录 SHA256，同时复制一份到 `stock\boot.img`。

### 3. 推荐刷入方式 A：使用 `AnyKernel3.zip` 手机端直刷（最稳妥）
1. 将下载的 `AnyKernel3_X200Pro_*.zip` 传到手机存储。
2. 使用 **Horizon Kernel Flasher** 或 **Franco Kernel Manager (FKM)**（均支持 GKI 2.0 AnyKernel3），选择该 `.zip` 刷入后重启即可。
   - *优点*：在手机本地直接解包你当前的原厂 `boot` 分区、仅替换内核 `Image` 并原样重打包写回，100% 保留 vivo 原厂分区头参数。

### 4. 刷入方式 B：生成本机 1:1 `custom_boot.img` 走 Fastboot 线刷
如果你想用 `fastboot` 线刷本机 1:1 原厂基底的 `boot.img`，在执行完第 1 步备份后运行：

```powershell
.\tools\backup_and_flash.ps1 -Action Repack -AnyKernelZip .\AnyKernel3_X200Pro_6.6.89-android15-2025-06-SUSFS-NoMount-KPM.zip
```

脚本会生成 `custom_boot_X200Pro_*.img`，随后在 Fastboot 模式下刷入：

```powershell
adb reboot bootloader
fastboot flash boot .\custom_boot_X200Pro_<时间戳>.img
fastboot reboot
```

### 5. 万一需要回退原厂内核（5 秒无损救砖）
手机长按 **电源键 + 音量减**（或 `adb reboot bootloader`）进入 Fastboot，刷回第 1 步备份的原厂镜像即可：

```powershell
fastboot flash boot .\stock\boot.img
fastboot reboot
```

---

## 四、开机后各项定制功能的验证与运行时开关

开机进入系统、打开 **SukiSU Nova** 确认 Root 与 KPM 状态正常后，可通过 `adb shell su -c "..."` 查看或动态调整各项内核特性：

1. **查看 ZRAM 当前激活的压缩算法（验证 `lz4kd`）**：
   ```sh
   cat /sys/block/zram0/comp_algorithm
   # 预期输出包含: lzo lzo-rle lz4 lz4hc lz4k [lz4kd] deflate 842 zstd
   ```
2. **查看 MGLRU 多代页面回收状态**：
   ```sh
   cat /sys/kernel/mm/lru_gen/enabled
   # 预期输出: 0x0007 (全部开启)
   ```
3. **查看与动态开关 BORE CPU 调度器**：
   ```sh
   cat /proc/sys/kernel/sched_bore
   # 1 = 开启 (默认), 写入 0 可随时在线切回原生 EEVDF 对比手感:
   # echo 0 > /proc/sys/kernel/sched_bore
   ```
4. **查看与动态切换 ADIOS UFS 4.0 I/O 调度器**：
   ```sh
   cat /sys/block/sdc/queue/scheduler
   # 预期输出: [adios] mq-deadline kyber none
   ```
5. **查看可用 TCP 拥塞控制算法（默认严格保持 `cubic` 保流量稳定）**：
   ```sh
   cat /proc/sys/net/ipv4/tcp_available_congestion_control
   # 预期输出包含: reno cubic bbr bbr3 westwood htcp bic
   cat /proc/sys/net/ipv4/tcp_congestion_control
   # 预期输出: cubic (请勿全局改为 bbr/bbr3，以免影响联发科蜂窝网重传；仅在纯 Wi-Fi 测试或代理单连接 setsockopt 时按需调用 bbr3)
   ```
6. **查看 Baseband Guard (BBG) 基带分区防写保护状态**：
   ```sh
   cat /sys/kernel/security/lsm
   # 预期输出包含 baseband_guard（如 ...selinux,baseband_guard,...），自动锁死联发科 nvram/nvdata/protect1/protect2 非法写入
   ```
7. **关于 Unicode 零宽字符绕过漏洞修复**：
   - 内核侧已通过 `patches/perf/unicode_bypass_fix_6.1+.patch` 修复 `fs/unicode/utf8-norm.c` 中零宽字符空分解导致的绕过问题（`CONFIG` 与补丁在构建阶段强制校验）。
   - 如遇到部分风控 App 走用户态 **FUSE / MediaProvider** 用零宽字符探测 `/sdcard/Android/data` 应用列表，建议同时配合手机上的 **HMA-OSS**（或加装 **FuseFixer** Xposed 模块），实现内核态 + 用户态双重防护。
8. **SUSFS 伪装原厂内核版本号（防检测进阶）**：
   - 配合 SukiSU 中的 `susfs4ksu` 模块，可将 `uname -r` 伪装回你的原厂字符串：
     `6.6.89-android15-8-gb57af212129c-abogki457297774-4k`。
