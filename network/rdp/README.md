# Microsoft Remote Desktop（macOS RDP 客户端）

macOS 上安装 / 卸载 / 检查 **Microsoft Remote Desktop**（Mac App Store 版，App Store ID `1122081212`），
经 `mas` CLI 完成安装。用于从 Mac 图形化远程桌面连接 Windows（如公司 Win10，经 Tailscale 或内网直连）。

## 依赖

- macOS 10.15+
- `mas` CLI：缺失时脚本自动经 Homebrew 安装（需已有 `brew`）
- App Store 已登录 Apple ID；首次使用 `mas` 若提示登录，请在终端手动执行一次 `mas install 1122081212`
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

仅管理固定 ID 1122081212，识别 Microsoft Remote Desktop 和 Windows App；无法核对安装记录时请手动卸载。

## 验证

```bash
bash rdp.sh check             # 输出已安装 + 版本号
ls /Applications/Microsoft\ Remote\ Desktop.app
```

安装后打开 Microsoft Remote Desktop → 新建连接：

| 场景 | 地址 | 用户 |
| --- | --- | --- |
| 任意网络（Tailscale） | `100.101.119.69` | Administrator |
| 公司内网直连 | `192.168.1.40` | Administrator |

## 卸载

`bash rdp.sh uninstall`（或 `mas uninstall 1122081212`）；App Store 残留缓存不影响系统。
