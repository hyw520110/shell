# Microsoft Remote Desktop（macOS RDP 客户端）

macOS 12 自动使用微软 CDN 的 Windows App 11.2.0（历史版本），优先使用 adl，失败回退 curl。固定 SHA-256，验证微软签名、应用标识及系统安全评估后仅提取客户端至 ~/Applications，不安装自动更新器。旧版无法获得最新修复，建议尽早升级系统。仅连接可信主机，核实证书。

可指定已下载的同版安装包：`RDP_LOCAL_PKG="/路径/Windows_App_11.2.0_installer.pkg" bash rdp.sh install`，校验不变。用户版退出后用 Finder 移至废纸篓。macOS 13/14 不自动安装。以下依赖仅适用于 macOS 15+ 商店渠道（ID 1295203466）。

## 依赖

- 自动安装要求 macOS 15+，已安装旧版可检查
- `mas` CLI：缺失时脚本自动经 Homebrew 安装（需已有 `brew`）
- App Store 已登录 Apple ID；首次使用 `mas` 若提示登录，请在终端手动执行一次 `mas install 1295203466`
- 若安装 mas 失败，查看 Homebrew 原始错误或在 App Store 按应用 ID 手动安装。

## 用法

```bash
cd network/rdp
bash rdp.sh install            # 安装（已安装则直接返回，幂等）
bash rdp.sh uninstall          # 卸载（交互确认）
bash rdp.sh uninstall --yes    # 跳过确认
bash rdp.sh check              # 只读状态检查（status 同义）
bash rdp.sh --help             # 帮助
```

仅管理固定 ID 1295203466，识别 Microsoft Remote Desktop 和 Windows App；无法核对安装记录时请手动卸载。

## 验证

```bash
bash rdp.sh check             # 输出已安装 + 版本号
open -b com.microsoft.rdc.macos
```

安装后打开 Windows App → 新建连接：

| 场景 | 地址 | 用户 |
| --- | --- | --- |
| 任意网络（Tailscale） | `100.101.119.69` | Administrator |
| 公司内网直连 | `192.168.1.40` | Administrator |

## 卸载

`bash rdp.sh uninstall`（或 `mas uninstall 1295203466`）；App Store 残留缓存不影响系统。
