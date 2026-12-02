#!/usr/bin/env bash
# =============================================================================
# 路线乙 (Route B) · TB320FC 整套源码重编 vmlinux + vendor ko
# -----------------------------------------------------------------------------
# 目标机: LENOVO TB320FC (Y700 2023, SM8475/waipio, aarch64, 4KiB)
# 起始树 : lolipuru kernel_lenovo_sm8475  +  kernel_lenovo_sm8475-modules
#          + kernel_lenovo_sm8475-devicetrees + android_device_lenovo_asphalt
# 分支   : lineage-24.0 (三仓同名配套, Android15 世代)
#
# 与路线甲 (build-local.sh) 的本质区别:
#   甲 = ACK 裸树重编 vmlinux, 保留本机原厂 vendor_dlkm ko → 静态已证 ABI 不成立
#       (自编 vmlinux 符号 CRC 与本机 ko 47.4% 不符, ko 被 early 拒载卡死)。
#   乙 = 同树重编 vmlinux + 全部板级/vendor ko, 产物整套替换 vendor_dlkm,
#       不再依赖本机 233 基线的 ko; CRC 自洽即可, 不跨树对齐 KMI。
#
# !!! 草案 v0.15 (2026-12-02): 收集段接 pack/strip_ko.sh 出 strip-debug 产物。
#     raw ko 仍留 ko/ 供 audit; strip-ko/ 另置并附 strip_size.tsv 前后尺寸。仅去 .debug_*
#     段, 保留 .symtab/__versions/__ksymtab*/重定位; 不用 --strip-unneeded。工具/失败降级
#     warning 不阻断。depmod 注释补打包机双侧分流口径 (ram /lib/modules, dlkm /vendor/lib/modules)。
# !!! 草案 v0.14 (2026-12-01): 收集段三项加固 (均降级不阻断编译):
#     ① Module.symvers 旧版 find|head -1 只收 vmlinux 一份, external ko 的 EXPORT 符号
#        未并入; 改为 vmlinux 份优先 + 并入各 external 目录符号表, 按符号名去重, 形成整套
#        权威符号表 (供 depmod/跨 ko CRC 校验)。
#     ② ko 收集后接 pack/depmod_index.sh 生成 modules.dep/alias/softdep; 无 kmod 降级跳过。
#     ③ 接 pack/audit_undef_syms.py 做全量悬空符号静态核查, 结果落 release/audit-undef-syms.txt;
#        缺 pyelftools 或有悬空均只 warning, 不阻断产物收集。
# !!! 草案 v0.13 (2026-11-30): #15 qca6490 ko 已 LD 成功、三层 Leaving 正常, make 全程零 error
#     输出, 但脚本在 make 返回后的诊断段静默退出: 无 ko 落点回显、无 die 文案、无 tail 尾部。
#     根因: 276 行诊断前 `set -e` 恢复, 而 283 行 `find ... | wc -l` 漏 `|| true`, pipefail 下
#     find 遍历断链/不存在起始目录返回非 0 → 管道非 0 → errexit 直接杀脚本, 退出码被误诊为
#     external 编译失败。改: ① 族循环内诊断段全程保持 set +e, find/wc/grep/sed 全部 || true 兜底,
#     非 0 只能由 make 的 rc 决定; ② 每族回显 exit/o/ko 计数到步骤日志; ③ workflow 上传步加
#     `if: always()`, 编译步 die 后也回收 debug-release (#15 artifact 空即上传步默认 success() 被跳过)。
# !!! 草案 v0.12 (2026-11-30): #14 内建跑完后首族 mmrm 8 秒 exit1, make 输出被
#     `>> $EXT_LOG 2>&1` 重定向进未回收文件, 步骤日志拿不到 stderr。改:
#     ① 回退 v0.11 新增的根软链 $HERE/sm8475-modules —— 它把 make 按 O/$(M) 自建的
#        实体盲区目录换成指向源码树的软链, staging 路径可能冲突 (#14 候选回归);
#        盲区仍由收集段整树 find 实体目录覆盖, 不靠软链。
#     ② make 输出 `2>&1 | tee -a $EXT_LOG`, stderr 同时回显步骤日志; 取 PIPESTATUS[0]。
#     ③ EXIT trap 把 EXT_LOG/diag 拷进 $HERE/debug-release, workflow 一并上传, 失败也回收。
#     ④ die 前 tail -50 EXT_LOG 打到 stderr。
# !!! 草案 v0.11 (2026-11-30): #13 诊断实证 18 族全编译成功、57 external ko 编出, 但落盘在
#     route-b 根的 sm8475-modules 盲区 (O=out-b 下 $(O)/$(M) 拼接), 收集/diag find 没扫到致
#     全漏收。修: 根目录补软链; find -L 纳入 $HERE/sm8475-modules; diag 按 rel 全路径过滤。
# !!! 草案 v0.10 (2026-11-30): 诊断落盘进 artifact —— 每族记录 make 命令行/退出码/stdout+stderr 到
#     external-build.log, ko/.o 计数与落点写 diag/<rel>.txt; 收集段拷进 release, 绕开 Actions
#     虚拟日志不可读。v0.9 补参后 #12 产物与 #10 逐字节一致(external 全空), 先取可观察证据再定位。
# !!! 草案 v0.9 (2026-11-30): external 族参数表补 Android.mk 里定义、顶层 Makefile 未带的
#     KBUILD_OPTIONS(CONFIG 选择 + MODNAME + BOARD_PLATFORM): display=CONFIG_DRM_MSM=m/msm_drm,
#     audio=CONFIG_SND_SOC_WAIPIO=m/audio_dlkm, video=CONFIG_MSM_VIDC_V4L2=m/msm_video;
#     GKI hidden 机制把 vendor CONFIG 排除在内核 .config 外, 须命令行经 KBUILD_OPTIONS 传入。
#     每族编后打印该族新产出 ko 落点(诊断), 区分"没编出"还是"编了没收集到"。
# !!! 草案 v0.8 (2026-11-30): external 入口目标 modules 改 all; datarmnet/core 及 ext/*
#     Makefile 只定义 all, 无 modules: / 无 %: 通配, 传 modules 报 No rule to make target (#9)。
# !!! 草案 v0.7 (2026-11-30): external M 改传相对 KERNEL_SRC 路径(../sm8475-modules/<rel>),
#     修 v0.6 用绝对 M 致 $(KERNEL_SRC)/$(M) 拼成 kernel//home/... 双斜杠两段路径 (#8 mmrm)。
# !!! 草案 v0.6 (2026-11-30): external 段改为走各模块顶层 Makefile 入口(传 KERNEL_SRC/M/O/
#     ARCH/LLVM), 修复 _ROOT 变量为空致 Kbuild include /config/*.conf 失败 (#7 mmrm);
#     建 sm8475-modules 软链兼容 display KBUILD_EXTRA_SYMBOLS 目录名假设。
# !!! 草案 v0.5 (2026-11-29): v0.4 修复退出码后已过 kernel/modules/KSU setup;
#     卡在 merge_config.sh "output directory out-b does not exist", 已补 mkdir -p OUT_DIR。
# =============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"

# 失败也回收诊断: EXIT 前把 external 日志 / diag 拷进 debug-release, workflow 一并上传。
# 变量可能在 trap 触发时尚未赋值, set -u 下必须做存在性防护。
DEBUG_DIR="$HERE/debug-release"
collect_debug() {
  local rc=$?
  mkdir -p "$DEBUG_DIR" 2>/dev/null || true
  [ -n "${EXT_LOG:-}" ] && [ -f "$EXT_LOG" ] && cp -f "$EXT_LOG" "$DEBUG_DIR/" || true
  [ -n "${DIAG_DIR:-}" ] && [ -d "$DIAG_DIR" ] && cp -rf "$DIAG_DIR" "$DEBUG_DIR/diag" || true
  echo "::debug::collect_debug rc=$rc -> $DEBUG_DIR"
}
trap collect_debug EXIT

# ---- 可配置变量 (CI workflow 通过 env 覆盖) ----
WORK="${WORK:-$HERE/work}"
OUT_DIR="${OUT_DIR:-$HERE/out-b}"
BRANCH="${BRANCH:-lineage-24.0}"

KERNEL_REPO="${KERNEL_REPO:-https://github.com/lolipuru/kernel_lenovo_sm8475.git}"
MODULES_REPO="${MODULES_REPO:-https://github.com/lolipuru/kernel_lenovo_sm8475-modules.git}"
DT_REPO="${DT_REPO:-https://github.com/lolipuru/kernel_lenovo_sm8475-devicetrees.git}"
DEVICE_REPO="${DEVICE_REPO:-https://github.com/lolipuru/android_device_lenovo_asphalt.git}"

# 容器配置片段复用路线甲 v3 (乙路线 KMI 约束放松, 但容器开关仍需要)
FRAGMENT="${FRAGMENT:-$ROOT/container.fragment}"
# 相对路径一律相对脚本所在目录解析, 避免后续 cd 到内核源码树后失效
case "$FRAGMENT" in /*) ;; *) FRAGMENT="$HERE/$FRAGMENT";; esac

# LTO: 社区 Lineage 口径 KERNEL_LTO=none; 原厂为 FULL。
# 乙路线整套自洽重编, none/full 均可自洽; 16G runner 先用 none 防 OOM, [TODO] 实测后再议 full。
LTO="${LTO:-none}"
INTEGRATE_KSU="${INTEGRATE_KSU:-1}"
KSU_REPO="${KSU_REPO:-https://github.com/tiann/KernelSU.git}"
KSU_REF="${KSU_REF:-main}"

ARCH=arm64
DEFCONFIG_LIST=(
  "arch/${ARCH}/configs/gki_defconfig"
  "arch/${ARCH}/configs/vendor/waipio_GKI.config"
  "arch/${ARCH}/configs/vendor/asphalt_GKI.config"
)

log() { printf '\n\033[1;32m>>> %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31m!!! %s\033[0m\n' "$*" >&2; exit 1; }

command -v git >/dev/null || die "缺 git"
command -v python3 >/dev/null || die "缺 python3"

diag_disk() {
  echo "--- disk ($1) ---"; df -h "$WORK" 2>/dev/null || df -h
  echo "--- inode ($1) ---"; df -i "$WORK" 2>/dev/null || df -i
}

# ---- 1. 拉取四仓 (depth=1, 分支 lineage-24.0) ----
# 实测 runner 根盘 73G/可用 32G, 空间与 inode 均充足; 首轮/次轮失败均为 git 协议偶发断连
# (checkout 到一定比例被重置), 非磁盘问题。对策: 每仓重试 3 次退避; clone 记录 HEAD 后删 .git。
# hard=1: kernel/modules 为编译硬依赖, 三次仍败则 die; hard=0: devicetrees/device 当前阶段不参与
#         vmlinux/ko 编译 (dts 挂载、modules.load 复制为后置用途), 失败降级 warning 跳过。
KERNEL_COMMIT="unknown"
clone_one() { # <repo> <dir> <hard:1|0>
  local repo="$1" dir="$2" hard="$3" attempt=0 ok=0 head
  while [ "$attempt" -lt 3 ]; do
    attempt=$((attempt+1))
    log "clone $repo ($BRANCH) [try $attempt/3]"
    if [ -d "$dir/.git" ]; then
      if git -C "$dir" fetch origin "$BRANCH" --depth=1 \
         && git -C "$dir" checkout -f FETCH_HEAD; then
        ok=1; break
      fi
    else
      rm -rf "$dir"
      if git clone --depth=1 --single-branch -b "$BRANCH" "$repo" "$dir"; then
        ok=1; break
      fi
    fi
    echo "::warning::$repo 第 $attempt 次 clone 失败, 退避 $((attempt*5))s 后重试"
    diag_disk "clone failed $dir"
    sleep $((attempt*5))
  done
  if [ "$ok" != "1" ]; then
    if [ "$hard" = "1" ]; then die "硬依赖仓 clone 三次均失败: $repo ($dir)"; fi
    # 软依赖: 容错跳过, 返回 0 以免 set -e 把整轮带崩
    echo "::warning::$repo 非硬依赖, 跳过继续 ($dir)"; rm -rf "$dir"; return 0
  fi
  head="$(git -C "$dir" rev-parse HEAD 2>/dev/null || echo unknown)"
  rm -rf "$dir/.git"
  echo "  ($dir) HEAD=$head, .git removed; size: $(du -sh "$dir" 2>/dev/null | cut -f1)"
  if [ "$dir" = "$WORK/kernel" ]; then KERNEL_COMMIT="$head"; fi
  return 0
}

mkdir -p "$WORK"
diag_disk "before clone"
clone_one "$KERNEL_REPO"   "$WORK/kernel" 1
diag_disk "after kernel"
clone_one "$MODULES_REPO"  "$WORK/modules" 1
clone_one "$DT_REPO"       "$WORK/devicetrees" 0 || true
clone_one "$DEVICE_REPO"  "$WORK/device" 0 || true
diag_disk "after all clones"

KERNEL_SRC="$WORK/kernel"
MOD_ROOT="$WORK/modules"

# display 等族的 KBUILD_EXTRA_SYMBOLS 假定 modules 仓目录名为 sm8475-modules
# (路径形如 $(OUT_DIR)/../sm8475-modules/qcom/.../Module.symvers), 建软链兼容该目录名。
# v0.11 (#13 实证): O=out-b 语境下 Kbuild 把模块输出按 $(O)/$(M) 拼接, M=../sm8475-modules/<rel>
# 相对 out-b 解析到 route-b 根的 sm8475-modules; 此前软链只建在 work/ 下, 根目录缺失,
# external ko 落到收集脚本扫不到的盲区。
# v0.12: 只保留 $WORK 下软链 (供 -C $(KERNEL_SRC) 的 M 相对路径解析); 根目录 $HERE/sm8475-modules
# 不再建软链 —— 该处是 make 按 $(O)/$(M) 自建的实体盲区目录, 换成指向源码树的软链会让 staging
# 路径回指源码树, 疑似 #14 mmrm 早期退出的回归来源。盲区实体目录由收集段整树 find 覆盖。
ln -sfn "$MOD_ROOT" "$WORK/sm8475-modules"

SUBLEVEL=$(awk '/^SUBLEVEL *=/{print $3}' "$KERNEL_SRC/Makefile")
log "kernel HEAD: $KERNEL_COMMIT, SUBLEVEL=$SUBLEVEL"
[ "$SUBLEVEL" = "260" ] || log "::warning::SUBLEVEL=$SUBLEVEL (期望 260), 分支可能漂移, 记录但不阻断"

# ---- 2. [TODO] 工具链 ----
# 5.10 android12-9 GKI 原厂用 clang r416183b。runner 自带 clang 版本待实测;
# 若版本不够, 需下载 ACK prebuilts/clang/host/linux-x86 并把 CC/AR/LD 指过去。
# 首版先直接用 LLVM=1 调 runner clang, 编译报错再补工具链下载段。
TOOL_ARGS=(ARCH="$ARCH" LLVM=1 LLVM_IAS=1 O="$OUT_DIR")

# ---- 3. 可选: 集成 KernelSU (保 root) ----
EXTRA_CFG=""
if [ "$INTEGRATE_KSU" = "1" ]; then
  log "集成 KernelSU ($KSU_REF)"
  if [ ! -d "$KERNEL_SRC/KernelSU" ]; then
    git clone --depth=1 -b "$KSU_REF" "$KSU_REPO" "$KERNEL_SRC/KernelSU" || \
      git clone --depth=1 "$KSU_REPO" "$KERNEL_SRC/KernelSU"
  fi
  ( cd "$KERNEL_SRC" && bash KernelSU/kernel/setup.sh "$KSU_REF" ) || \
    die "KernelSU setup.sh 失败; 改用 INTEGRATE_KSU=0"
  EXTRA_CFG="CONFIG_KSU=y
CONFIG_MODULES=y
CONFIG_MODULE_UNLOAD=y"
fi

# ---- 4. 合并 defconfig: gki_defconfig → waipio → asphalt → container fragment ----
log "合并 defconfig 链 + container fragment"
cd "$KERNEL_SRC"
MERGE_LIST=("${DEFCONFIG_LIST[@]}")
[ -f "$FRAGMENT" ] && MERGE_LIST+=("$FRAGMENT") || true
mkdir -p "$OUT_DIR"

# merge_config.sh 把多份 fragment 叠到输出 .config; 先基于 gki_defconfig 起底。
KCONFIG_CONFIG="$OUT_DIR/.config" \
  scripts/kconfig/merge_config.sh -m -O "$OUT_DIR" \
  "${DEFCONFIG_LIST[0]}" "${MERGE_LIST[@]:1}"

# 追加 KSU 附加项 (若有): 解析 CONFIG_xxx=y → scripts/config -e xxx
if [ -n "$EXTRA_CFG" ]; then
  while IFS= read -r line; do
    case "$line" in CONFIG_*=y) scripts/config --file "$OUT_DIR/.config" -e "${line%=y}";; esac
  done <<< "$EXTRA_CFG"
fi

# LTO 选择
if [ "$LTO" = "full" ]; then
  scripts/config --file "$OUT_DIR/.config" -e LTO_CLANG_FULL -d LTO_CLANG_THIN
else
  scripts/config --file "$OUT_DIR/.config" -d LTO_CLANG_FULL -d LTO_CLANG_THIN
fi

# olddefconfig 收敛依赖
make "${TOOL_ARGS[@]}" olddefconfig

# ---- 5. 先编内建 vmlinux / Image / 内置 ko / dtbs, 产出 Module.symvers ----
log "编译 vmlinux + Image + modules + dtbs (LTO=$LTO)"
echo "--- 编译前磁盘 ---"; df -h "$WORK" || true
make "${TOOL_ARGS[@]}" Image modules dtbs

# ---- 6. 编译 external modules (按 ext-modules.list 逐族) ----
log "编译 external vendor modules"
DIAG_DIR="$WORK/diag"
mkdir -p "$DIAG_DIR"
EXT_LOG="$WORK/external-build.log"
: > "$EXT_LOG"
# 族级 KBUILD_OPTIONS 补充: 这些 CONFIG 选择 / MODNAME 写在族 Android.mk 里, 顶层
# Makefile 未带入命令行; GKI hidden 把 vendor CONFIG 排除在内核 .config 外, 必须在这里
# 经命令行传上(命令行变量优先于 .config)。值取自各族 Android.mk 的 KBUILD_OPTIONS。
declare -A EXT_OPTS=(
  ["qcom/opensource/display-drivers/msm"]="CONFIG_DRM_MSM=m MODNAME=msm_drm BOARD_PLATFORM=waipio"
  ["qcom/opensource/audio-kernel"]="CONFIG_SND_SOC_WAIPIO=m MODNAME=audio_dlkm BOARD_PLATFORM=waipio"
  ["qcom/opensource/video-driver"]="CONFIG_MSM_VIDC_V4L2=m MODNAME=msm_video BOARD_PLATFORM=waipio"
  ["qcom/opensource/camera-kernel"]="MODNAME=camera BOARD_PLATFORM=waipio"
  ["qcom/opensource/dataipa/drivers/platform/msm"]="CONFIG_GSI=m CONFIG_IPA3=m BOARD_PLATFORM=waipio"
)
while IFS= read -r rel; do
  case "$rel" in ''|\#*) continue;; esac
  mod_dir="$MOD_ROOT/$rel"
  [ -d "$mod_dir" ] || { log "::warning::模块目录缺失: $rel"; echo "MISSING DIR: $rel" >> "$EXT_LOG"; continue; }
  log "  MOD: $rel"
  # 必须走模块顶层 Makefile 入口: 它定义 XXX_ROOT=$(KERNEL_SRC)/$(M) 与 KBUILD_OPTIONS
  # (MODNAME / WLAN_PROFILE / DYNAMIC_SINGLE_CHIP / KBUILD_EXTRA_SYMBOLS 等), 再递归进内核树。
  # 若直编内核树 `make M=$mod_dir modules`, 这些 _ROOT 变量为空, 模块 Kbuild 里
  # `include $(XXX_ROOT)/config/*.conf` 会落到 /config/*.conf 报 "No rule to make target"
  # (run #7 mmrm-driver: /config/waipiommrm.conf 失败根因)。
  # M 必须传相对 KERNEL_SRC 的相对路径: 各族 Makefile 用 `XXX_ROOT=$(KERNEL_SRC)/$(M)` 字符串
  # 拼接, M 若传绝对路径会拼成 `kernel//home/...` 双斜杠两段路径 (run #8 v0.6 新报错)。
  # modules 与 kernel 平级, 经已建的 sm8475-modules 软链引用: ../sm8475-modules/<rel>。
  # wlan 两变体靠 M 末段(.qca6490/.qca6750)区分芯片, 相对路径末段名保留不变。
  mod_rel="../sm8475-modules/$rel"
  rel_safe="${rel//\//__}"
  read -ra EXTRA <<< "${EXT_OPTS[$rel]:-}"
  # 目标用 all: 各族 Makefile 都定义 all 并递归进内核树编 modules; datarmnet/core、
  # datarmnet-ext/* 只定义 all/modules_install/clean, 没有 modules: 也无 %: 通配,
  # 传 modules 会报 "No rule to make target 'modules'" (#9 datarmnet/core)。
  {
    echo "================================================================"
    echo "REL=$rel"
    echo "MOD_DIR=$mod_dir"
    echo "M=$mod_rel"
    echo "CMD=make -C $mod_dir KERNEL_SRC=$KERNEL_SRC M=$mod_rel O=$OUT_DIR ARCH=$ARCH LLVM=1 LLVM_IAS=1 ${EXTRA[*]} all"
  } >> "$EXT_LOG"

  set +e
  # v0.12: tee 同时回显到步骤日志 (#14 报错只进未回收的 EXT_LOG, 页面看不到 stderr);
  # pipefail 下用 PIPESTATUS[0] 取 make 真实退出码。
  make -C "$mod_dir" \
    KERNEL_SRC="$KERNEL_SRC" \
    M="$mod_rel" \
    O="$OUT_DIR" \
    ARCH="$ARCH" LLVM=1 LLVM_IAS=1 \
    "${EXTRA[@]}" \
    all 2>&1 | tee -a "$EXT_LOG"
  rc=${PIPESTATUS[0]}
  echo "EXIT=$rc" >> "$EXT_LOG" 2>/dev/null || true

  # v0.13 (#15): 诊断段全程保持 set +e。#15 在 qca6490 ko 编出、三层 Leaving 后静默退出, 无 ko
  # 回显、无 die 文案; 定位为 make 返回后的 find|wc 诊断命令在 pipefail+set -e 下非 0 杀脚本。
  # find 遇断链/不存在起始目录返回非 0, 必须每条诊断命令 || true 兜底, 退出码只能由 make 的 rc 决定。
  # v0.11: find 加 -L 跟随软链, 纳入 $HERE/sm8475-modules (#13 实证 ko 落在此盲区);
  # 过滤用 rel 全路径片段而非末段名 (.qca6490/.qca6750 末段在 ko 文件名里不存在)。
  ko_list="$(find -L "$mod_dir" "$OUT_DIR" "$HERE/sm8475-modules" -type f -name '*.ko' 2>/dev/null | grep -F "$rel" || true)"
  o_count="$(find -L "$mod_dir" "$HERE/sm8475-modules" -type f -name '*.o' 2>/dev/null | wc -l || true)"
  ko_count="$(printf '%s\n' "$ko_list" | grep -c . || true)"
  {
    echo "rel=$rel"
    echo "exit=$rc"
    echo "o_count=$o_count"
    echo "ko_count=$ko_count"
    echo "ko:"
    echo "${ko_list:-  (none)}"
  } > "$DIAG_DIR/$rel_safe.txt" 2>/dev/null || true

  echo "  ::diag:: $rel exit=$rc o=$o_count ko=$ko_count"
  if [ -z "$ko_list" ]; then
    echo "  ::diag:: $rel 未产出任何 .ko"
  else
    echo "$ko_list" | sed 's/^/    /'
  fi
  if [ "$rc" -ne 0 ]; then
    echo "---- 失败族日志尾部 (tail -50) ----" >&2
    tail -50 "$EXT_LOG" >&2 || true
    die "external 模块编译失败: $rel (exit=$rc)"
  fi
done < "$HERE/ext-modules.list"
set -e

# ---- 7. 收集产物 ----
log "收集产物 → $OUT_DIR/release"
REL="$OUT_DIR/release"
rm -rf "$REL"; mkdir -p "$REL"

pick() { for p in "$@"; do [ -f "$p" ] && { printf '%s\n' "$p"; return 0; }; done; return 1; }

KIMG="$(find "$OUT_DIR" -type f \( -name Image -o -name Image.gz -o -name Image.lz4 \) \
        -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2- || true)"
[ -n "$KIMG" ] || die "未找到 Image; 见 build.log"
cp -f "$KIMG" "$REL/Image"

# 其余内核符号/内置清单: 取首份即可
for f in vmlinux.symvers System.map modules.builtin modules.builtin.modinfo; do
  SRC="$(find "$OUT_DIR" -name "$f" -type f 2>/dev/null | head -1 || true)"
  [ -n "$SRC" ] && cp -f "$SRC" "$REL/$f" || true
done

# Module.symvers 合并 (v0.14): 旧版 find|head -1 只收 vmlinux 一份, external ko 的
# EXPORT 符号未并入, 不能当整套导出白名单。这里先放 vmlinux 份(优先), 再并入各 external
# 目录的 Module.symvers, 按符号名(第2列)去重保留首条, 形成整套符号表供 depmod/CRC 校验。
SYMVERS_OUT="$REL/Module.symvers"
: > "$SYMVERS_OUT"
VL="$(find "$OUT_DIR" -maxdepth 2 -name Module.symvers -type f 2>/dev/null | head -1 || true)"
[ -n "$VL" ] && cat "$VL" >> "$SYMVERS_OUT" 2>/dev/null || true
find -L "$OUT_DIR" "$MOD_ROOT" "$HERE/sm8475-modules" -name Module.symvers -type f 2>/dev/null \
  | grep -vxF "${VL:-/dev/null}" | while read -r sf; do cat "$sf" >> "$SYMVERS_OUT" 2>/dev/null || true; done \
  || true
if [ -s "$SYMVERS_OUT" ]; then
  awk -F'\t' 'NF>=2 && !seen[$2]++' "$SYMVERS_OUT" | sort -u > "$SYMVERS_OUT.tmp" \
    && mv "$SYMVERS_OUT.tmp" "$SYMVERS_OUT"
else
  rm -f "$SYMVERS_OUT"
fi

# 展开 .config
CFG="$(pick "$OUT_DIR/.config" "$KERNEL_SRC/.config" || true)"
if [ -n "$CFG" ]; then cp -f "$CFG" "$REL/.config"; cp -f "$CFG" "$REL/kernel.config"; fi

# 全部编出的 ko (内建 staging + external), 供与本机 380 名单核对
# v0.12: 盲区 $HERE/sm8475-modules 是 make 按 $(O)/$(M) 自建的实体目录 (非软链), find 整树覆盖。
find -L "$OUT_DIR" "$MOD_ROOT" "$HERE/sm8475-modules" -type f -name '*.ko' -printf '%f\n' 2>/dev/null \
  | sort -u > "$REL/built-modules.list" || true
mkdir -p "$REL/ko"
find -L "$OUT_DIR" "$MOD_ROOT" "$HERE/sm8475-modules" -type f -name '*.ko' -exec cp -f {} "$REL/ko/" \; 2>/dev/null || true

# strip-debug (v0.15): raw ko 保留在 ko/ 供 audit/符号复核; strip 产物另置 strip-ko/,
# 附 strip_size.tsv 前后尺寸。只去 .debug_* 段, 保留 .symtab/__versions/__ksymtab/重定位;
# 不用 --strip-unneeded。工具缺失/个别 ko 失败均降级 warning, 不阻断产物收集。
# 工具优先级: llvm-strip → aarch64-linux-gnu-strip → objcopy 通用后端 (见 pack/strip_ko.sh)。
if [ -f "$HERE/pack/strip_ko.sh" ]; then
  bash "$HERE/pack/strip_ko.sh" "$REL" || true
fi

# depmod 索引 (C1): 有 kmod/depmod 则生成 modules.dep/alias/softdep; 无 depmod 或失败
# 降级 warning 跳过, 不阻断 ko 产物收集。
# 注: CI 此轮是整套 depmod, 仅作自洽旁证, 前缀用 ramdisk 口径 /lib/modules。
# 打包机侧须按 ram_side / dlkm_side 分流后各跑一次:
#   ramdisk  → depmod_index.sh <stage_ram>  /lib/modules
#   dlkm     → depmod_index.sh <stage_dlkm> /vendor/lib/modules
# 不可把整套 dep 直接切进两侧镜像。
if [ -f "$HERE/pack/depmod_index.sh" ]; then
  bash "$HERE/pack/depmod_index.sh" "$REL" "/lib/modules" "$REL" || true
fi

# 悬空符号静态核查 (C8): pyelftools 可用时跑; 缺依赖/无 ko/返回非 0 均只 warning, 不阻断。
# 输出落 release/audit-undef-syms.txt 供离线复核。
if python3 -c "import elftools" 2>/dev/null; then
  python3 "$HERE/pack/audit_undef_syms.py" "$REL" 2>&1 | tee "$REL/audit-undef-syms.txt" \
    || echo "::warning::悬空符号核查返回非 0, 详见 audit-undef-syms.txt"
else
  echo "::warning::pyelftools 不可用, 跳过悬空符号核查" | tee "$REL/audit-undef-syms.txt"
fi

# 设备侧模块加载清单 (首次核对 380 用)
for f in modules.load.vendor_dlkm modules.load.first_stage modules.load.recovery; do
  SRC="$WORK/device/configs/modules/$f"
  [ -f "$SRC" ] && cp -f "$SRC" "$REL/$f" || true
done

# external 段诊断: 整段编译日志 + 每族 ko/o 落点(绕开 Actions 虚拟日志不可读)
[ -f "$EXT_LOG" ] && cp -f "$EXT_LOG" "$REL/external-build.log" || true
[ -d "$DIAG_DIR" ] && cp -rf "$DIAG_DIR" "$REL/diag" || true

# meta 回溯
{
  echo "ROUTE=B"
  echo "BRANCH=$BRANCH"
  echo "COMMIT=$KERNEL_COMMIT"
  echo "SUBLEVEL=$SUBLEVEL"
  echo "LTO=$LTO"
  echo "INTEGRATE_KSU=$INTEGRATE_KSU"
  echo "KSU_REF=$KSU_REF"
} > "$REL/build.meta.txt"

log "完成, 发布子集: $REL"
ls -lh "$REL"

cat <<EOF

下一步 (首版验证顺序):
  1) 比对 release/built-modules.list 与本机 VENDOR_KO_UNION_380.txt, 看缺哪些 ko / 多哪些变体。
  2) 缺源码族回 4.9 缺口清单复核 (bt_fm_slim/btpower, gsim, nt36523-spi, qcedev,
     sps_drv, ep_pcie_drv, dwc3-msm, qseecom, mem_buf, gh_*, qcom_dma_heaps, qcom_lpm, walt)。
  3) ko 齐全后再做 vendor_dlkm.img 打包与 boot/dtbo 配套; 首版只出 ko 清单核对, 不刷写。

刷机纪律: 先临时引导验证; 固化须 boot+vbmeta 配套; 电脑侧留存原厂 boot/vbmeta/完整固件包。
EOF
