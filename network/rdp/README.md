## 共享已有桌面

在公司和家里都用相同命令，不需要手工切换地址。

```bash
sshm --gui sky
sshm --gui dev1
sshm --gui-check sky         # 显示选路，只读两次协议头
sshm --gui sky-remote          # 强制使用 VPN，不尝试内网
sshm --gui-check dev1-remote
```

**怎样选择路径**：先读取已有 SSH 别名对应的私网 IPv4。路由显示为本地直连时，尝试使用已信任的主机密钥免密连接，连接超时设为 2 秒。成功就直接走内网，不要求 VPN 在线。不符合直连条件或 SSH 不可达时改查对应的 `-remote` 设备；只有组网在线、地址与 SSH 配置相符才连接。登录后还会再次核对主机名，不符立即停止。内网跨路由器、隧道网卡等不算同一链路。每次发起图形连接重新判断，不在已打开的会话中途切换。普通 `sshm sky` 等命令不变。

**为什么仍有 SSH 隧道**：VNC 共享的是已登录的同一桌面，没有独立的网络访问密码。两种路径都保留 SSH 身份验证和加密。服务端只创建本人可访问的临时 Unix 套接字，不开放 5900 或 3389；本机只监听随机回环端口，避免在多人共用的客户端运行。退出后自动清理，也可按 Ctrl+C 断开。重启后本人需先登录 X11 桌面；可锁屏，不要注销。

**画面刷新**：默认使用变化区域检测，缩短输入响应和画面发送等待。不支持扩展时由共享程序降级。若特定窗口出现画面残留或不刷新，先关闭会话，再运行 `SSHM_GUI_CAPTURE=poll sshm --gui sky` 使用兼容轮询模式。对比卡顿请在相同网络和相同桌面操作下分别尝试默认模式和兼容模式；协议检查不衡量画面帧率。

[desktop.sh](desktop.sh) 负责选路、SSH 和打开本机屏幕共享客户端；[x11vnc.sh](x11vnc.sh) 共享现有会话；[tailscale.sh](../tailscale/tailscale.sh) 查询组网状态。

### 远端普通用户操作

```bash
bash network/rdp/x11vnc.sh --prepare --dry-run
bash network/rdp/x11vnc.sh --prepare
bash network/rdp/x11vnc.sh --check
# 回退：仅移出脚本托管的用户版本，保留目录，不动系统程序
bash network/rdp/x11vnc.sh --uninstall
```

按现有软件源索引校验程序与运行库，需 socat、flock、timeout 和 X11 查询工具。旧的 `desktop.sh --prepare/--check/--uninstall` 仍转交新脚本。客户端每次经 SSH 传入本机同目录的 x11vnc.sh，远端不要求有仓库副本，不启动常驻服务。脚本不会安装新桌面或调整登录、防火墙。

### 连接失败时

1. 只有跨网别名失败：执行 `bash network/tailscale/tailscale.sh --peer-ip sky`，与 `ssh -G sky-remote | awk '$1=="hostname"{print $2}'` 比对。需要 jq。先核实设备身份，不要关闭主机密钥检查。
2. SSH 失败：先用 `sshm sky-remote` 验证。能登录但共享失败时，在目标端运行 `bash network/rdp/x11vnc.sh --check`。
3. RFB 第二次问候失败：客户端可能先探测再连接。脚本用短时间重连和进程锁串行处理，不同时共享给多个客户端。若检查通过但看不到画面，继续核实本机查看器与已登录会话。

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
