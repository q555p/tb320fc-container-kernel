#!/usr/bin/env bash
# TB320FC (LENOVO 拯救者 Y700 2023 / SM8475) B 方案本地构建脚本
# 基于 AOSP ACK android12-5.10 编译一颗带容器支持、KMI 不变的 GKI 内核
#
# 前置: Ubuntu 20.04/22.04 x86_64, >=16G RAM (推荐 24G), >=100G 空余磁盘
# 用法: ./build-local.sh             # 默认集成 KernelSU
#       INTEGRATE_KSU=0 ./build-local.sh   # 不集成 root, 刷完自行重新获取 root
#       LTO=full ./build-local.sh         # 24G+ 内存时贴近原厂(原厂是 Full LTO)
#       MANIFEST_URL=https://android.googlesource.com/kernel/manifest ./build-local.sh  # 海外网络
#
# 已实测的原厂锚点 (来自 TB320FC boot.img 内嵌版本串 / IKCONFIG):
#   5.10.233-android12-9-g9d81188ebb2f-ab178
#   clang 12.0.5 (r416183b, Android 7284624), CONFIG_LTO_CLANG_FULL=y
#   ACK manifest 分支 common-android12-5.10 与之对应
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="${WORK:-$HERE/kernel-src}"
OUT_DIR="${OUT_DIR:-$HERE/out-tb320fc}"
MANIFEST_URL="${MANIFEST_URL:-https://aosp.tuna.tsinghua.edu.cn/kernel/manifest}"
MANIFEST_BRANCH="${MANIFEST_BRANCH:-common-android12-5.10}"
LTO="${LTO:-thin}"
INTEGRATE_KSU="${INTEGRATE_KSU:-1}"
KSU_REPO="${KSU_REPO:-https://github.com/tiann/KernelSU.git}"
KSU_REF="${KSU_REF:-main}"
# 基线对齐：固定到与原厂同 SUBLEVEL 的月度分支（5.10.233 / 2025-02 安全补丁）。
# 不要用滚动分支 HEAD（会飘到 5.10.27x），否则与 vendor_dlkm 原厂模块 vermagic/CRC 不匹配。
BASELINE_BRANCH="${BASELINE_BRANCH:-android12-5.10-2025-02}"
EXPECT_SUBLEVEL="${EXPECT_SUBLEVEL:-233}"
# 配置片段：默认 container.fragment；T0 排查版用 container.fragment.t0（去掉 DEVTMPFS）。
FRAGMENT="${FRAGMENT:-container.fragment}"

log() { printf '\n\033[1;32m>>> %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31m!!! %s\033[0m\n' "$*" >&2; exit 1; }

command -v git >/dev/null || die "缺 git"
command -v python3 >/dev/null || die "缺 python3"

# ---- 0. repo 工具 ----
if ! command -v repo >/dev/null 2>&1; then
  log "安装 repo 到 $HERE/bin"
  mkdir -p "$HERE/bin"
  curl -sSL https://raw.githubusercontent.com/aosp-mirror/tools_repo/main/repo \
       -o "$HERE/bin/repo" || \
  curl -sSL https://storage.googleapis.com/git-repo-downloads/repo -o "$HERE/bin/repo"
  chmod +x "$HERE/bin/repo"
  export PATH="$HERE/bin:$PATH"
fi
# repo 自检用的 git 仓库 (GitHub 镜像, 国内可达)
export REPO_URL="${REPO_URL:-https://github.com/aosp-mirror/tools_repo.git}"

# ---- 1. 同步 ACK 源码树 ----
log "repo init: $MANIFEST_URL  branch=$MANIFEST_BRANCH"
mkdir -p "$WORK"
cd "$WORK"
if [ ! -d .repo ]; then
  repo init -u "$MANIFEST_URL" -b "$MANIFEST_BRANCH" --depth=1
else
  echo ".repo 已存在, 跳过 init"
fi
log "repo sync (首次约 10~30 分钟, 视网络)"
repo sync -c --no-tags --no-clone-bundle -j"$(nproc)" --fail-fast

[ -d common ] || die "没有 common/ 目录, manifest 分支可能不对"

# ---- 2. 对齐原厂基线（月度分支，SUBLEVEL=233） ----
# 原厂锚点: 5.10.233-android12-9-g9d81188ebb2f-ab178, 补丁 2025-02-05。
# common 子项目切到月度分支 HEAD；失败即退出，禁止静默退回滚动 HEAD（会飘到 272）。
log "对齐基线分支 $BASELINE_BRANCH (期望 SUBLEVEL=$EXPECT_SUBLEVEL)"
# repo 同步出的子项目远程名不一定叫 origin（ACK manifest 里常为 aosp），动态取第一个远程。
REMOTE="$(git -C common remote | head -1)"
[ -n "$REMOTE" ] || REMOTE=origin
log "common 默认远程: $REMOTE"
# googlesource 上部分月度 release ref 不可见，额外挂 GitHub mirror 作为基线来源（runner 可达 github）。
git -C common remote set-url mirror https://github.com/aosp-mirror/kernel_common.git 2>/dev/null \
  || git -C common remote add mirror https://github.com/aosp-mirror/kernel_common.git 2>/dev/null \
  || true
if git -C common fetch mirror "$BASELINE_BRANCH" --depth=1; then
  log "已从 mirror 取到 $BASELINE_BRANCH"
else
  log "mirror 未取到，回退 $REMOTE"
  git -C common fetch "$REMOTE" "$BASELINE_BRANCH" --depth=1 || die "fetch 基线分支 $BASELINE_BRANCH 失败（mirror 与 $REMOTE 均不可用）"
fi
git -C common checkout -f FETCH_HEAD || die "checkout 基线分支失败"
SUBLEVEL=$(awk '/^SUBLEVEL *=/{print $3}' common/Makefile)
log "当前 common HEAD: $(git -C common rev-parse --short HEAD)"
log "当前 Makefile: $(grep -E '^(VERSION|PATCHLEVEL|SUBLEVEL) *=' common/Makefile | tr '\n' ' ')"
[ "$SUBLEVEL" = "$EXPECT_SUBLEVEL" ] || \
  die "基线 SUBLEVEL=$SUBLEVEL 与期望 $EXPECT_SUBLEVEL 不符，停止编译以避免与 vendor 模块不匹配"

# ---- 3. 可选: 集成 KernelSU (保住 root, 否则刷完新内核 root 会丢) ----
EXTRA_CFG=""
if [ "$INTEGRATE_KSU" = "1" ]; then
  log "集成 KernelSU ($KSU_REF)"
  if [ ! -d common/KernelSU ]; then
    git clone --depth=1 -b "$KSU_REF" "$KSU_REPO" common/KernelSU || \
      git clone --depth=1 "$KSU_REPO" common/KernelSU
  fi
  ( cd common && bash KernelSU/kernel/setup.sh "$KSU_REF" ) || \
    die "KernelSU setup.sh 失败; 改用 INTEGRATE_KSU=0 或换 KSU_REPO/KSU_REF"
  # setup.sh 会往 Kconfig/Makefile 挂 drivers/kernelsu
  EXTRA_CFG="CONFIG_KSU=y
CONFIG_KPROBES=y
CONFIG_KPROBE_EVENTS=y
CONFIG_MODULES=y
CONFIG_EXT4_FS=y"
fi

# ---- 4. 合并 fragment 到 gki_defconfig ----
# 官方路径: 非隐藏配置必须写进 defconfig (写进单独 fragment 不会被 build.sh 读取)
# 同时删除同名的 "is not set" / 旧值行, 避免冲突
DEFCONFIG="common/arch/arm64/configs/gki_defconfig"
cp -f "$DEFCONFIG" "$DEFCONFIG.orig"
log "合并 $FRAGMENT -> $DEFCONFIG"
python3 - "$DEFCONFIG" "$HERE/$FRAGMENT" "$EXTRA_CFG" <<'PY'
import sys, re
path, frag, extra = sys.argv[1], sys.argv[2], sys.argv[3]
lines = open(path, encoding='utf-8').read().splitlines()
adds = []
for src in (open(frag, encoding='utf-8').read(), extra):
    for l in src.splitlines():
        s = l.strip()
        if not s or s.startswith('#'):
            continue
        if re.fullmatch(r'CONFIG_[A-Z0-9_]+=(y|m|n|".*"|\d+)', s):
            adds.append(s)
# 跨来源去重, 后出现的覆盖先出现的 (例如 KSU 附加的 CONFIG_MODULES)
_seen = {}
for a in adds:
    _seen[a.split('=')[0]] = a
adds = list(_seen.values())
keys = {a.split('=')[0] for a in adds}
pat = re.compile(r'^\s*(#\s*)?(CONFIG_[A-Z0-9_]+)\s+(is not set|=.*)$')
out = [l for l in lines if not (pat.match(l) and pat.match(l).group(2) in keys)]
out += ['', '# ---- TB320FC container support (added by build-local.sh) ----'] + adds + ['']
open(path, 'w', encoding='utf-8').write('\n'.join(out) + '\n')
print(f'合并 {len(adds)} 项 CONFIG')
PY

# ---- 4b. 生成 GKI defconfig 片段, 关闭基线 savedefconfig 自检 ----
# 原因: 上面把容器 fragment 合进了 gki_defconfig; 而 build.config.gki 里
#   POST_DEFCONFIG_CMDS="check_defconfig", 会用 `make savedefconfig` 重新精简后
#   与 gki_defconfig 做 diff, 冗余显式行会触发 "savedefconfig does not match" 误报。
#   自编译测试内核关闭该自检。5.10 build.config.gki.aarch64 支持用环境变量
#   GKI_DEFCONFIG_FRAGMENT 传入一个额外 build.config 片段, 在末尾 source 进来覆盖变量。
GKI_FRAG="$WORK/build.config.tb320fc-fragment"
cat > "$GKI_FRAG" <<'FRAG'
# 关闭 GKI 基线 defconfig 一致性自检（容器配置改写了 gki_defconfig）
POST_DEFCONFIG_CMDS="true"
FRAG
log "已生成 defconfig 片段 $GKI_FRAG (check_defconfig 自检关闭)"

# ---- 5. 编译 ----
# LTO=thin 是 16G 内存能跑完的关键; full LTO 在 24G 以下大概率 OOM
log "开始编译 (LTO=$LTO, 约 20~60 分钟)"
echo "--- 编译前磁盘 ---"; df -h "$WORK" || true
echo "--- 源码树占用 ---"; du -sh "$WORK" 2>/dev/null || true
cd "$WORK"
GKI_DEFCONFIG_FRAGMENT="$GKI_FRAG" \
BUILD_CONFIG=common/build.config.gki.aarch64 LTO="$LTO" build/build.sh 2>&1 | tee "$HERE/build.log"

# ---- 6. 收集产物 ----
log "收集内核产物"
mkdir -p "$OUT_DIR"

# ACK build.sh 的产物根可能是 OUT_DIR, 也可能落在源码树内 out/, 两个位置都搜。
SEARCH_ROOTS=("$OUT_DIR" "$WORK/out")
# 干净发布目录：只放换核/复核必需文件，避免把 vmlinux/vmlinux.o/headers/source 整树打进 artifact
REL_DIR="$OUT_DIR/release"
rm -rf "$REL_DIR"; mkdir -p "$REL_DIR"

# 取候选路径中第一个存在的文件
pick() {
  for p in "$@"; do [ -f "$p" ] && { printf '%s\n' "$p"; return 0; }; done
  return 1
}
# 复制到 OUT_DIR（旧兼容）与 REL_DIR（发布包）
rel_cp() {
  local src="$1" name="$2"
  [ -n "$src" ] && [ -f "$src" ] || return 0
  cp -f "$src" "$OUT_DIR/$name"
  cp -f "$src" "$REL_DIR/$name"
}

for d in "${SEARCH_ROOTS[@]}"; do
  if [ -d "$d" ]; then
    echo "--- $d 下的 Image / Module.symvers ---"
    find "$d" -maxdepth 5 -type f \( -name 'Image*' -o -name 'Module.symvers' \) \
      -printf '%p (%s B)\n' 2>/dev/null | sort
  else
    echo "目录不存在: $d"
  fi
done

KIMG="$(find "${SEARCH_ROOTS[@]}" -type f \( -name Image -o -name Image.gz -o -name Image.lz4 \) \
        -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -1 | cut -d' ' -f2- || true)"
if [ -z "$KIMG" ]; then
  echo "!!! 候选根内未命中任何 Image; 以下为 out 目录树便于定位:"
  for d in "${SEARCH_ROOTS[@]}"; do
    [ -d "$d" ] && find "$d" -maxdepth 5 -printf '%y %p\n' 2>/dev/null | head -100
  done
  die "没找到 Image/Image.gz, 见上面目录树; 也请核对 build.log 里 Image/OBJCOPY 段是否真的成功"
fi
cp -f "$KIMG" "$OUT_DIR/"
echo "$KIMG" > "$OUT_DIR/SOURCE_KERNEL_PATH.txt"

# 裸 Image（换核用）与 lz4 分别定位；KIMG 可能选到 lz4，这里单独兜底裸 Image
RAW_IMG="$(pick "$OUT_DIR/dist/Image" "$OUT_DIR/common/arch/arm64/boot/Image" \
  "$WORK/out/dist/Image" "$WORK/out/common/arch/arm64/boot/Image" || true)"
LZ4_IMG="$(pick "$OUT_DIR/dist/Image.lz4" "$OUT_DIR/common/arch/arm64/boot/Image.lz4" \
  "$WORK/out/dist/Image.lz4" "$WORK/out/common/arch/arm64/boot/Image.lz4" || true)"
rel_cp "${RAW_IMG:-}" "Image"
rel_cp "${LZ4_IMG:-}" "Image.lz4"

# ABI / KMI 自检: 配置改动不应改变 KMI 符号 CRC
SYM="$(find "${SEARCH_ROOTS[@]}" -name Module.symvers -type f 2>/dev/null | head -1 || true)"
rel_cp "$SYM" "Module.symvers"
VMAP="$(find "${SEARCH_ROOTS[@]}" -name vmlinux.symvers -type f 2>/dev/null | head -1 || true)"
rel_cp "$VMAP" "vmlinux.symvers"

# 复核用产物：System.map、内置模块清单、内核版本串
for f in System.map modules.builtin modules.builtin.modinfo; do
  SRC="$(find "${SEARCH_ROOTS[@]}" -name "$f" -type f 2>/dev/null | head -1 || true)"
  rel_cp "$SRC" "$f"
done
KREL="$(find "${SEARCH_ROOTS[@]}" -path '*/include/config/kernel.release' -type f 2>/dev/null | head -1 || true)"
rel_cp "$KREL" "kernel.release"

# 展开 .config：ACK build.sh 有时不在产物树保留 .config，多路径兜底；取不到不阻断，meta 标注
CFG="$(pick "$OUT_DIR/common/.config" "$WORK/out/common/.config" "$WORK/common/.config" \
  "$OUT_DIR/staging/lib/modules/"*/build/.config || true)"
CONFIG_PRESENT=no
if [ -n "${CFG:-}" ] && [ -f "$CFG" ]; then
  cp -f "$CFG" "$OUT_DIR/.config"
  cp -f "$CFG" "$REL_DIR/.config"
  # 另存非点文件名：upload-artifact 默认过滤隐藏文件（点开头），kernel.config 可保证进发布包
  cp -f "$CFG" "$REL_DIR/kernel.config"
  CONFIG_PRESENT=yes
else
  echo "!!! 未在产物树找到展开 .config（复核配置以 gki_defconfig.merged 为准）"
fi

# 合并后的 defconfig 与原始 defconfig
rel_cp "$DEFCONFIG" "gki_defconfig.merged"
rel_cp "$DEFCONFIG.orig" "gki_defconfig.orig"

# 记录基线与编译参数，便于回溯
{
  echo "BASELINE_BRANCH=$BASELINE_BRANCH"
  echo "EXPECT_SUBLEVEL=$EXPECT_SUBLEVEL"
  echo "LTO=$LTO"
  echo "INTEGRATE_KSU=$INTEGRATE_KSU"
  echo "KSU_REF=$KSU_REF"
  echo "COMMIT=$(git -C common rev-parse HEAD 2>/dev/null)"
  echo "SUBLEVEL=$SUBLEVEL"
  echo "CONFIG_PRESENT=$CONFIG_PRESENT"
} > "$OUT_DIR/build.meta.txt"
cp -f "$OUT_DIR/build.meta.txt" "$REL_DIR/build.meta.txt"
cp -f "$OUT_DIR/SOURCE_KERNEL_PATH.txt" "$REL_DIR/SOURCE_KERNEL_PATH.txt"

log "完成, 产物在 $OUT_DIR（发布子集在 $REL_DIR）"
ls -lh "$REL_DIR"
cat <<EOF

下一步:
  1) 拿到这台平板的【原厂 boot.img】(从官方完整 ROM 用 payload-dumper-go 解出,
     或 root 后 dd /dev/block/by-name/boot_a)
  2) ./make-boot.sh --kernel $REL_DIR/Image --stock 原厂boot.img --out tb320fc-container-boot.img
  3) 先 fastboot boot 试启动, 通过后再 fastboot flash

注意: 若 build.log 出现 KMI/ABI symbol CRC 不一致的报错, 说明某些 CONFIG 改了结构体布局,
      把对应项从 container.fragment 删掉或改成 =m 重试, 不要强行跳过 ABI 检查。
EOF
