# 路线乙 (Route B) · 整套源码重编 vmlinux + vendor ko —— 草案 v0

> 状态：**本地草案，未在 CI 实跑**。参数已按 lolipuru `lineage-24.0` 三仓与
> `BoardConfigCommon.mk` 落定；标 [TODO] 的编译期问题需首次 CI 验证逐项解决。

## 背景：为什么换路线

路线甲（`build-local.sh`，ACK 裸树重编 vmlinux + 保留本机原厂 ko）静态已证不成立：

- 自编 vmlinux 导出符号 CRC 与本机 vendor ko 可比对 14,607 条中 **6,928 条不符（47.4%）**，
  313/324 ko early 拒载，两次单刷 boot 卡砖、9008 救回。
- 根因：源码树/配置不同导致结构体与原型 CRC 漂移，不是工具链版本问题。

路线乙反过来：**同一份社区树重编 vmlinux 和全部板级/vendor ko，产物整套替换 `vendor_dlkm`**，
不再挂本机 233 基线的 ko。只要 vmlinux 与 ko 同树同配置编出，符号 CRC 自洽，就不存在跨树拒载。

## 起始树（lineage-24.0，三仓同名配套）

| 角色 | 仓 | 本地目录 |
|---|---|---|
| kernel 完整树 | `lolipuru/kernel_lenovo_sm8475` | `work/kernel` |
| external modules | `lolipuru/kernel_lenovo_sm8475-modules` | `work/modules` |
| devicetrees | `lolipuru/kernel_lenovo_sm8475-devicetrees` | `work/devicetrees` |
| 设备树/模块清单 | `lolipuru/android_device_lenovo_asphalt` | `work/device` |

- 基线：kernel Makefile `SUBLEVEL=260`（本机原厂 233，偏离 27；乙路线不依赖本机 ko，偏离主要影响硬件适配，靠真机验收）。
- 世代：Android15，与本机 `AQ3A.240812.002` 匹配。

## defconfig 链

`gki_defconfig` → `vendor/waipio_GKI.config` → `vendor/asphalt_GKI.config` → `container.fragment`（容器开关）。

## external modules 挂载清单

见 `ext-modules.list`（来自 BoardConfigCommon.mk `TARGET_KERNEL_EXT_MODULES`）：
mmrm / audio / camera / cvp / ipa / rmnet core + ext 七子项 / display-msm / eva / video / wlan qca6490 + 6750。

## 草案文件

```
route-b/
├── build-eth.sh       # 四仓 clone → defconfig 合并 → 编 Image/modules/dtbs → 逐族编 external ko → 收集
├── build-eth.yml      # GitHub Actions 草案（磁盘/swap/依赖/编译/产物上传）
├── ext-modules.list   # external modules 权威清单
└── README.md         # 本说明
```

## 首次 CI 验证顺序

1. **工具链预检**：runner 自带 clang 能否编 5.10 android12-9 GKI；不行则下 ACK prebuilt
   clang r416183b，脚本里 `CC/AR/LD/STRIP` 指过去（`build-eth.sh` 第 2 节 [TODO]）。
2. **内核源码自包含性**：确认 `work/kernel` 根是完整 Kbuild 树、裸 `make Image modules dtbs`
   不缺 common 子树符号；若根是 msm-kernel 视图，需另拉 ACK common 260 基线做 mixed-tree。
3. **ko 清单核对**：产物 `built-modules.list` 与本机 `VENDOR_KO_UNION_380.txt` 比对，
   列出缺编 ko 与多余变体；缺源码项回渠道审计 4.9 缺口清单复核。
4. **external ko 依赖**：逐族编 ko 时校验对 vmlinux `Module.symvers`/headers 的引用路径。
5. ko 齐全后再做 `vendor_dlkm.img` 打包、dtbo 落点与 boot/vbmeta 配套；**首版不刷写**。

## 待决/风险项

- [TODO] 工具链 clang 版本与下载方式。
- [TODO] kernel 仓是否自包含裸 make（vs 必须 mixed-tree 拉 common）。
- [TODO] devicetrees 仓 dts 如何挂进 `arch/arm64/boot/dts/vendor`（dtbo 生成）。
- [TODO] LTO：草案默认 `none`（社区 Lineage 口径、防 OOM）；原厂为 FULL，整套自洽下 none/full 均可。
- [TODO] 4.9 列的未命中源码 ko：`bt_fm_slim/btpower`、`gsim`、`nt36523-spi`、`qcedev-mod`、
  `sps_drv`、`ep_pcie_drv`、`dwc3-msm`、`qseecom-mod`、`mem_buf*`、`gh_*`、`qcom_dma_heaps`、
  `qcom_lpm`、`sched-walt` —— modules.list.msm.waipio 已含其中多数（树内源码、模块名与 .c 名不同），
  其余需在编译树 Kbuild 复核；缺源码项另找高通 waipio 仓，或过渡复用本机 prebuilt ko（混用会重新引入 ABI 问题）。
- 基线 260 vs 233 的硬件适配差异（触摸/显示/音频/WiFi/调制解调器）只能真机验收兜底。

## 刷机纪律（沿用）

- 先临时引导验证（`fastboot boot`），通过后再固化。
- 固化须 boot + vbmeta 一对配套；电脑侧留存原厂 boot/vbmeta/完整固件包。
- 救砖通道：9008 EDL 全量包（渠道见渠道审计 4.7）。
