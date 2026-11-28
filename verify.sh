#!/usr/bin/env bash
# 刷入后验收 v3: 内核配置 / vendor 模块加载 / 容器命名空间 / root
# 用法: ./verify.v3.sh [设备序列号]
# 修正点: 命名空间是否生效改查运行时 /proc/self/ns 节点, 不再按 .config 符号名判断
set -u
SERIAL="${1:-}"
ADB="adb"
[ -n "$SERIAL" ] && ADB="adb -s $SERIAL"

echo "=== 1. 设备与内核 ==="
$ADB shell 'getprop ro.product.model; uname -r; cat /proc/version' || { echo "adb 连不上"; exit 1; }

echo
echo "=== 2. 容器相关 CONFIG (应为 y/m) ==="
echo "  注: MNT_NS 无独立符号; IPC_NS 依赖 SYSVIPC/POSIX_MQUEUE, 不在此段查符号"
$ADB shell 'zcat /proc/config.gz 2>/dev/null | grep -E "CONFIG_(NAMESPACES|PID_NS|UTS_NS|NET_NS|USER_NS|SYSVIPC|POSIX_MQUEUE|IPC_NS|CGROUPS|OVERLAY_FS|FUSE_FS|BPF_SYSCALL|VETH|BRIDGE|SECCOMP|DEVTMPFS|BLK_DEV_LOOP|EXT4_FS|KPROBES|MODULES)="' \
  || echo "/proc/config.gz 不可用 -> 在 PC 上对本包 kernel 跑 extract-ikconfig"

echo
echo "=== 3. 运行时命名空间节点 (应能看到 pid/ipc/user/mnt/net/uts) ==="
$ADB shell 'ls -l /proc/self/ns/' || echo "读取 /proc/self/ns 失败"
echo "  判定: 缺少 pid => PID_NS 没生效; 缺少 user => USER_NS 没生效; 缺少 ipc => IPC_NS 没生效"

echo
echo "=== 4. vendor_dlkm 模块是否加载失败 (vermagic / 符号保护) ==="
$ADB shell 'dmesg 2>/dev/null | grep -iE "vermagic|disagrees about version|Protected symbol|Unknown symbol|module.*failed to load" | tail -30' \
  || echo "(无输出即正常)"
echo "--- 已加载模块数 / vendor 模块总数 ---"
$ADB shell 'cat /proc/modules | wc -l; ls /vendor/lib/modules/ 2>/dev/null | wc -l'

echo
echo "=== 5. root 状态 ==="
$ADB shell 'su -c "id; echo KSU=$KSU_VERSION"' 2>/dev/null || echo "root 未就绪: 若编译时 INTEGRATE_KSU=0, 需重新装 LKM / Magisk"

echo
echo "=== 6. DroidSpaces 要求检查 (应全绿) ==="
$ADB shell 'su -c "droidspaces check"' 2>/dev/null || echo "未安装 DroidSpaces 或 root 未就绪"

echo
echo "=== 7. 自检项对照 ==="
cat <<'EOF'
[ ] 触摸 / 144Hz / WiFi qca6490 / JBL 声音 / 双 Type-C DP 输出全部正常
[ ] 第 4 段没有 vermagic / Unknown symbol / Protected symbol 报错 (有则 KMI 未对齐, 立刻刷回原厂)
[ ] /proc/self/ns 下存在 pid / ipc / user / mnt / net / uts 节点
[ ] OverlayFS 存在 (否则 DroidSpaces 只是没有"用后即焚"模式, 不致命)
[ ] root 可用 (DroidSpaces 依赖 root)
[ ] 装 Debian/Ubuntu arm64 容器能启动 systemd
EOF
