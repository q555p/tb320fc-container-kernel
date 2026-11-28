# TB320FC 原厂 boot.img 实测报告

来源：QQ 闪传 `https://qfile.qq.com/q/RUHIBxgGSm`（文件名 `boot.img`，单文件）
下载后保留在沙盒 `boot_orig.img`。

## 1. 完整性

| 项 | 值 |
|---|---|
| 大小 | 100663296 B = **96.00 MiB**（boot 分区整镜像，尾部大量零填充） |
| MD5 | `91e38fb2fa14cbd0acb8ff46aab541e1` ✅ 与闪传元数据一致 |
| SHA1 | `3833dcd8f18f13edeef812b41e0a1371f3ceb8e6` ✅ 与闪传元数据一致 |

## 2. boot header 与布局

| 项 | 实测值 |
|---|---|
| magic / header | `ANDROID!` / **v4**，header_size 1584，signature_size 0 |
| page size | 4096 |
| os_version | `0x1a000192`（Android 13 字段；补丁级别 2025-02） |
| cmdline | 空 |
| kernel | offset 4096，46991268 B（44.81 MiB），**裸 arm64 Image** `4d5a0091ff3f9214`，未压缩 |
| ramdisk | offset 46997504，2414201 B（2.30 MiB），magic `02214c18` = lz4-legacy |
| AVB vbmeta blob | offset 49414144（页对齐），magic `AVB0`，avbtool 1.3.0 |
| AVB footer | 末尾 64 B，magic `AVBf` |

> 结论：原厂 kernel 是**未压缩的裸 Image**。云编译产物 `arch/arm64/boot/Image` 可直接替换，
> 不需要 gzip/lz4 重压缩，也不会有双重压缩黑屏风险。

## 3. 内核与 KMI

从 kernel 二进制里直接读到版本串：

```
Linux version 5.10.233-android12-9-g9d81188ebb2f-ab178
(build-user@build-host) (Android (7284624, based on r416183b)
clang version 12.0.5 ...)
```

与用户截图里的「内核版本 `5.10.233-android12-9-g9d81188ebb2f-ab178`」**逐字一致**，确认是这台机器的原厂内核。

- **KMI = `android12-5.10` generation 9**，aarch64，4 KiB page
- `.233` 只是 LTS 小版本，选包只看前者
- 原厂编译：**clang 12.0.5 / r416183b**，`CONFIG_LTO_CLANG_FULL=y`
- 原厂 commit 短 hash：`9d81188ebb2f`（可选作编译对齐锚点）

## 4. AVB blob 里的构建属性（防回滚关键）

```
com.android.build.boot.fingerprint =
  Lenovo/TB320FC/TB320FC:13/SKQ1.221119.001/ZUXOS_1.1.478_251224_PRC:user/release-keys
com.android.build.boot.os_version = 13
com.android.build.boot.security_patch = 2025-02-05
```

注意这是 **boot 分区**的指纹（Android 13 / 2025-02-05），而截图里的系统指纹是 **system 分区**的 Android 15 / `AQ3A.240812.002`。
这正好印证「系统 OTA 升级后内核不变」：刷包只认内核 KMI，不认 Android 15。

⚠️ **防回滚门槛 = 2025-02-05**。同 KMI 下刷安全补丁更旧的包会被拒收；`patch-boot.py` 会原样保留这段 AVB blob，避免把门槛信息弄丢。

## 5. 内嵌 IKCONFIG（原厂 .config）

从 kernel 里解出 gzip 的 `IKCFG` 块，得到 `ikconfig.orig.txt`（6729 行），可直接查看原厂所有 CONFIG。

与 `container.fragment` 对比结果见 `gap-report.txt`：

- 53 项里 **42 项已满足**，只需改 **10 项**
- 真正卡住容器的只有两项：**`CONFIG_PID_NS`、`CONFIG_USER_NS`**（原厂明确 `is not set`）
- `CONFIG_NAMESPACES=y` 已开；`MNT_NS` 无独立 Kconfig 符号，随 NAMESPACES 内置。注意：`IPC_NS` 在 5.10 **有**独立符号，依赖 `NAMESPACES && (SYSVIPC || POSIX_MQUEUE)`；原厂 `SYSVIPC=n`、`POSIX_MQUEUE=n`，故 IPC_NS 被隐藏。v3 fragment 已补 `SYSVIPC / POSIX_MQUEUE / IPC_NS` 依赖链。
- `CONFIG_OVERLAY_FS / FUSE_FS / BPF_SYSCALL / VETH / BRIDGE / NET_NS / BLK_DEV_LOOP / EXT4_FS` 原厂**都已经是 y** —— 补内核主要是补命名空间和 devtmpfs，工作量比预期小
- `CONFIG_TCP_CONG_ADVANCED` 没开，所以 BBR 要先开它；`CONFIG_DEBUG_INFO_BTF` 有意不开（避免 pahole 依赖）

## 6. 结论

✅ 这份 `boot.img` 就是 B 方案需要的原厂输入，已校验、已解析、已留存。

仍缺**编译产物 `Image`**。拿到后可直接：

```bash
python3 patch-boot.py --kernel Image --stock boot_orig.img --out tb320fc-container-boot.img
```

脚本会自动选择：
- **模式 A**（新 kernel ≤ 44.81 MiB）：原地覆盖 + 补零，整镜像 96 MiB 只有 kernel 区域变化，header / ramdisk / AVB blob / footer 全不动
- **模式 B**（新 kernel 更大）：重建布局，仍保留 ramdisk / AVB blob / footer，只改 header 的 `kernel_size`

两种模式都已用截断内核做过回读自检（ramdisk、AVB blob、footer、header 逐字节一致）。
