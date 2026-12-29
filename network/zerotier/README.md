# ZeroTier One（备用）

在公司许可下使用。macOS 需 Homebrew 和兼容的 zerotier-one cask；Linux 需已配置可信软件源的 apt、dnf 或 yum。跟随软件源版本。Windows 不适用此 Bash 脚本。

从仓库根目录执行：

    network/zerotier/zerotier.sh --dry-run
    network/zerotier/zerotier.sh --install
    network/zerotier/zerotier.sh --check
    network/zerotier/zerotier.sh --update
    network/zerotier/zerotier.sh --uninstall

安装后需两端加入获批的同一网络，由管理员授权。检查 CLI 状态和分配的地址，再单独验证 SSH、RDP。不要沿用 Tailscale 地址。卸载前先准备其他连接方式，脚本不主动清除身份或撤销控制台授权。
