# ikconfig.orig.txt 说明（原厂内嵌 .config 基线）

## 这份基线是什么

从 TB320FC 原厂 `boot.img` 的 kernel 二进制里解出的 **IKCFG 内嵌配置**，即原厂编译该内核时使用的完整 `.config`（6729 行）。它只用于和 `container.fragment` 做差异核对，**编译流程不读取本文件**，因此没有随仓库分发。

| 项 | 值 |
|---|---|
| 来源内核 | `5.10.233-android12-9-g9d81188ebb2f-ab178` |
| 行数 | 6729 |
| 大小 | 181490 字节 |
| MD5 | `0a9b29054f4d84a05b12b66d068fc773` |
| SHA1 | `253deb17c455ab911b4835828ef21f470cdbe5c9` |
| 工具链 | Android (7284624, r416183b) clang 12.0.5 |
| LTO | `CONFIG_LTO_CLANG_FULL=y`（原厂 Full LTO） |

差异核对结论已固化在 `reference/gap-report.txt` 与 `reference/boot-analysis.md`，无需本基线即可复现编译。

## 需要复现这份基线时

前提：拿到原厂 `boot.img`（官方完整 ROM 用 payload-dumper-go 解出，或 root 后 `dd /dev/block/by-name/boot_a`）。

### 方法一：内核源码自带的 extract-ikconfig

```bash
# 1. 先从 boot.img 取出 kernel（可用本仓库 patch-boot.py 同布局，或 magiskboot unpack）
magiskboot unpack boot_orig.img   # 产出 ./kernel

# 2. 用内核源码脚本解出内嵌 config
#    scripts/extract-ikconfig 位于任意 5.10 内核源码树
scripts/extract-ikconfig kernel > ikconfig.orig.txt

# 3. 校验
md5sum ikconfig.orig.txt    # 应等于 0a9b29054f4d84a05b12b66d068fc773
wc -l  ikconfig.orig.txt    # 应为 6729
```

### 方法二：设备上直接读（若 `/proc/config.gz` 可用）

```bash
adb shell 'zcat /proc/config.gz' > ikconfig.orig.txt
```

> 注：TB320FC 原厂未提供 `/proc/config.gz`，故方法二在本机不可用，走方法一从 boot 二进制提取。

## 关键已核对结论（摘要）

- 致命缺失：`CONFIG_PID_NS`、`CONFIG_USER_NS`（容器直接起不来）。
- IPC 链：`CONFIG_SYSVIPC=n`、`CONFIG_POSIX_MQUEUE=n`，导致 `CONFIG_IPC_NS` 被隐藏；v3 fragment 已补齐三者。
- 原厂已具备：`NAMESPACES / NET_NS / UTS_NS / CGROUPS / MEMCG / BLK_CGROUP / VETH / BRIDGE / OVERLAY_FS / FUSE_FS / BPF_SYSCALL / TUN / NETFILTER / IP_NF_NAT / MASQUERADE / MODULES / KALLSYMS(_ALL)` 等。
- 模块通道可用：`CONFIG_MODULES=y`、`CONFIG_MODULE_UNLOAD=y`，未强制模块签名（`MODULE_SIG` 未启用）。
