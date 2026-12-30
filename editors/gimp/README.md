# GIMP

一键安装/卸载 GIMP（图像编辑器，官方 3.2 系列发行版），并为图片生成倾斜平铺水印，支持 macOS 与 Linux。

## 安装形态

| 系统 | 资源 | 安装位置 |
| --- | --- | --- |
| macOS | 官方分架构 DMG（`gimp-<版本>-<arm64\|x86_64>.dmg`） | `/Applications/Gimp.app` |
| Linux | 官方 AppImage（`GIMP-<版本>-<x86_64\|aarch64>.AppImage`） | `~/.local/bin/gimp`（可用 `INSTALL_DIR` 覆盖） |

## 依赖

- 下载器：`adl`（本机可用时优先使用，自动回退 `curl` → `wget`，至少其一）
- SHA256 校验：`sha256sum`（Linux）或 `shasum`（macOS），缺失时默认直接失败；确认要跳过须显式加 `--skip-checksum`
- Linux 运行 AppImage 需要 FUSE；无 FUSE 时可用 `gimp --appimage-extract` 解包运行

## 用法

```bash
bash editors/gimp/gimp.sh                   # 未安装则安装；已安装则选择更新或卸载
bash editors/gimp/gimp.sh install           # 安装
bash editors/gimp/gimp.sh update            # 强制更新锁定版本
bash editors/gimp/gimp.sh status            # 只读检查安装状态与版本漂移（= --check）
bash editors/gimp/gimp.sh status --json     # 单行 JSON 状态
bash editors/gimp/gimp.sh install --dry-run # 预演安装步骤（不下载/不安装）
bash editors/gimp/gimp.sh uninstall          # 卸载（无需确认）
bash editors/gimp/gimp.sh uninstall --purge  # 同时清理用户配置与缓存
```

通用选项：`--reinstall`、`--skip-checksum`、`--force`（非交互环境强制处理运行中的 GIMP）、`--purge`（卸载时删用户数据）、`--json`（status 输出单行 JSON）、`--dry-run`（install 预演）。

### 倾斜平铺水印

通过 GIMP 3 Script-Fu 批处理，在图片上交错平铺旋转水印，输出新文件（默认不覆盖原图）：

最简用法只需通过选项提供源图和水印文本，其他参数自动使用默认值：

```bash
bash editors/gimp/gimp.sh watermark -i ~/Documents/photo.jpg -t "仅供内部使用"
```

```bash
bash editors/gimp/gimp.sh watermark -i ~/Documents/photo.jpg
bash editors/gimp/gimp.sh watermark -i ~/Documents/photo.jpg \
    --font-size 56 --spacing 1.2 --opacity 15 --color 150,150,150
bash editors/gimp/gimp.sh watermark -i https://example.com/photo.jpg --output-name protected.jpg
```

输入支持本地路径与 `http/https` 网络图片（网络图片下载到临时目录，运行结束后自动清理；Scheme 批处理文件也由脚本在临时目录自生成自清理，无需外部 `.scm` 文件）。输出目录默认与本地源图同目录；网络源图默认 `~/Documents`。输出文件名可通过 `--output-name` 或 `--output` 指定，未指定时按 `<原名>-watermarked.<扩展名>` 自动生成。

平铺间距默认**等距均衡**：根据画幅与旋转后水印块尺寸自动换算行列数，行列中心均匀分布、相邻行水平错开半格，形成常见的交错斜向平铺；`--spacing` 只按比例缩放疏密，不会破坏均衡。

打印可见性：默认字号按图宽 `3.0%` 自动缩放，配合 `35%` 不透明度与深灰 `90,90,90`，在浅色卡面打印时仍有约 55 个色阶的明暗差；如仍偏淡可调高 `--opacity` 或加深 `--color`，如要回到原有的浅淡屏幕效果可用 `--opacity 18 --color 130,130,130`。

| 参数 | 说明 | 默认值 |
| --- | --- | --- |
| `-i` / `--input` | 输入图片，本地路径或 `http/https` URL | 必填 |
| `--output` | 输出图片完整路径，支持 jpg/jpeg/png（最高优先级） | `<输出目录>/<输出文件名>` |
| `--output-dir` | 输出目录（不存在时自动创建） | 本地源图目录；网络源图为 `~/Documents` |
| `--output-name` | 输出文件名（不含 `/`；省略扩展名时按源图格式补全） | `<原名>-watermarked.<扩展名>`；源图非 jpg/png 时默认 `jpg` |
| `--text` | 水印文本 | `仅入职发薪专用` |
| `--angle` | 倾斜角度（度，负数向左倾） | `-25` |
| `--count` | 基准水印块数量（实际块数 ≈ `count / spacing²`） | `20` |
| `--spacing` | 间距倍率，调疏密：`1.0` 均衡、`>1` 稀疏、`<1` 密集（0.2~5.0） | `0.6` |
| `--font-size` | 字号（像素），`>0` 时覆盖 `--font-ratio` | `0`（自动） |
| `--font-ratio` | 自动字号占图片宽度的百分比，适配不同分辨率与打印（0.5~20.0） | `3.0` |
| `--opacity` | 不透明度百分比（0~100），调深浅 | `35` |
| `--color` | 水印颜色，调深浅：支持 `R,G,B` 或 `#RRGGBB` | `90,90,90` |
| `--dry-run` | 仅校验参数、下载网络图片并打印输入/输出路径，不调用 GIMP | 关闭 |
| `--overwrite` | 允许覆盖已有输出或与输入同路径（默认拒绝，便于保留历史版本对比） | 关闭 |

默认**不覆盖任何已有图片**：输出文件已存在时直接报错退出，请用 `--output` / `--output-name` 换名生成新副本，或显式加 `--overwrite`。输出先写入同目录临时文件、校验非空后再原子改名，GIMP 失败或中断不会留下半成品图片。水印文本会做 Scheme 转义，含引号或反斜杠时也能安全传入。图层层面重复执行会先清理此前生成的 `watermark*` 水印图层再重新平铺，不会叠加旧水印。仅支持 GIMP 3.x（Script-Fu PDB 与 2.x 不兼容）。

环境变量：

```bash
GIMP_VERSION=3.2.8            # 锁定版本（默认 3.2.8，换 3.3.x 需同步 GIMP_BASE_URL）
GIMP_BASE_URL=...             # 资源基础 URL（默认按版本自动推导 https://download.gimp.org/gimp/v<major.minor>）
DOWNLOAD_DIR=$HOME/Downloads  # 下载目录（默认用户下载目录，安装成功后自动清理安装包）
INSTALL_DIR=$HOME/.local/bin  # 仅 Linux：AppImage 安装目录（root 建议 /usr/local/bin）
```

行为约定：

- 幂等：已安装且版本与锁定版本一致时直接返回，不重复下载。
- 版本漂移：已安装版本 ≠ 锁定版本时明确告警并安装锁定版本，不静默升级/降级。
- 卸载不再交互确认，`-y/--yes` 仅为兼容旧调用保留；非交互（CI/被其他脚本调用）可直接执行 `uninstall`。
- macOS 升级可回滚：挂载 → 复制到临时 App → 校验结构与版本 → 旧版本备份到临时目录（避免被 Launchpad 识别）→ 原子替换 → 校验新版本，失败自动恢复旧版本；卸载时会一并清理历史 `.Gimp.app.bak*` 残留及 Launchpad 中的孤儿分组图标。
- Linux 安装带旁车文件 `~/.local/bin/gimp.version` 与 `gimp.sha256`；无 FUSE 无法探测版本时仍能识别已安装版本与校验值。`status` 会区分“已安装且版本确认”“已安装但版本未知”“`SHA256` 与记录不一致”。
- 安装/卸载前检测 GIMP 是否运行；交互时可询问退出，非交互需 `--force`。
- 水印批处理默认 300 秒超时（环境变量 `GIMP_WM_TIMEOUT` 可调），超时先 TERM 后 KILL，失败日志保留在输出目录 `gimp-watermark.log`。

## 验证

```bash
# macOS
ls /Applications/Gimp.app && defaults read /Applications/Gimp.app/Contents/Info CFBundleShortVersionString
open -a Gimp

# Linux
~/.local/bin/gimp --version     # 预期: GNU Image Manipulation Program version 3.2.8

# 水印（默认在输入图片同目录生成 <原名>-watermarked.jpg，也可指定输出名）
bash editors/gimp/gimp.sh watermark -i ~/Documents/photo.jpg --output-name marked.jpg
ls -lh ~/Documents/photo.jpg ~/Documents/marked.jpg
```

## 卸载

```bash
bash editors/gimp/gimp.sh uninstall
```

仅删除应用本体（macOS `/Applications/Gimp.app`；Linux `~/.local/bin/gimp`）及 Linux 旁车文件；用户数据默认保留在 `~/.config/GIMP`（macOS 另有 `~/Library/Application Support/GIMP`），加 `--purge` 可一并清理。
