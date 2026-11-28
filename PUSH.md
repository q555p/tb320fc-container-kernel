# 推送到 GitHub 步骤（TB320FC 套件 · 备用流程）

> 套件已通过授权通道推送到私有仓库 `github.com/q555p/tb320fc-container-kernel`（分支 `main`）。
> 本文档是你在自己电脑上复现、或另推一份到新仓库时的备用本地流程；不需要重新推送时可忽略。

## 前置：准备本机环境

- 已装 `git`（`git --version` 能出版本号）
- 有 GitHub 账号；两种登录方式任选：
  - **HTTPS**：用 Personal Access Token（PAT）当密码，账号 Settings → Developer settings → Tokens，勾 `repo` 权限
  - **SSH**：本机已配好 SSH key 并加到 GitHub 账号

---

## 方式一：网页建空仓库 + 命令行推送（推荐）

### 1. 解压并进入目录

```bash
unzip tb320fc-container-kernel.zip
cd tb320fc-container-kernel
```

### 2. 配置 git 身份（仅首次需要，换成你自己的）

```bash
git config --global user.name "你的GitHub用户名"
git config --global user.email "你的GitHub邮箱"
```

### 3. 初始化并提交

```bash
git init -b main
git add .
git commit -m "TB320FC container GKI kernel build kit v3"
```

### 4. 在 GitHub 网页新建空仓库

1. 打开 https://github.com/new
2. 填仓库名（如 `tb320fc-container-kernel`），选 **Private** 或 Public 均可
3. **不要勾选** “Add a README”、`.gitignore`、license（保持空仓库，避免首次推送冲突）
4. 创建后复制仓库地址，形如：
   - HTTPS：`https://github.com/用户名/tb320fc-container-kernel.git`
   - SSH：`git@github.com:用户名/tb320fc-container-kernel.git`

### 5. 关联远端并推送

```bash
git remote add origin https://github.com/用户名/tb320fc-container-kernel.git
git push -u origin main
```

- 弹凭据时：HTTPS 填用户名 + PAT；SSH 走本机 key。
- 若远端已有内容（误勾了 README），先 `git pull --rebase origin main` 再 `git push`。

---

## 方式二：GitHub CLI 一键（已装 `gh` 时）

```bash
gh auth login                      # 按提示登录
unzip tb320fc-container-kernel.zip && cd tb320fc-container-kernel
git init -b main && git add .
git commit -m "TB320FC container GKI kernel build kit v3"
gh repo create tb320fc-container-kernel --private --source=. --push
```

---

## 推送后：触发云编译

1. 打开仓库页 → **Actions** 标签；若首次提示 “Enable Actions”，点启用。
2. 左侧选 **Build TB320FC container GKI kernel** → **Run workflow**。
3. 参数保持默认：`manifest_branch=common-android12-5.10`、`integrate_ksu=1`。
4. 跑完在该次运行页面下载 artifact `tb320fc-android12-5.10-container-kernel`，里面是 `out-tb320fc/`（Image、defconfig.merged、Module.symvers）和 `build.log`。

## 常见问题

| 现象 | 处理 |
|---|---|
| `git push` 报 403 / 凭据失败 | HTTPS 用 PAT 而非登录密码；或改用 SSH remote |
| 提示 `remote origin already exists` | `git remote set-url origin <地址>` 改址，不要重复 add |
| 分支是 `master` 推送失败 | `git branch -M main` 后再推 |
| Actions 没出现工作流 | 确认 `.github/workflows/build-gki.yml` 在推送后的根目录下，文件名/缩进正确 |
| 编译报 ABI symbol CRC 不一致 | 按 README 坑位表：删对应 fragment 项或改 `=m`，不要跳过 ABI 检查 |
