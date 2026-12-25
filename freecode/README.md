# freecode 桌面版 App 安装脚本

用途：管理 freecode.sh 桌面版 App 的安装、更新与卸载。

freecode.sh 是一个 sponsor 模式免费的 AI 编码代理：从第一行代码到做完所有事；桌面版支持 macOS（Apple Silicon M1+）/ Windows / Linux，Web 版任意设备访问。无需 API key、订阅或信用卡；sponsor 模式赞助可永久无限使用，免费额度约 3 次/天。

依赖：
- macOS：`curl`、`hdiutil`、`plutil`、`ditto`（macOS 自带）；App 需要 LSMinimumSystemVersion 兼容。
- Linux：`curl`、`dpkg` / `apt`、`plutil`（可选，macOS 才必需）。
- 下载优先使用 `adl`（多 Agent 平台统一下载工具），失败回退 `curl`。

用法：

```bash
# 安装（幂等；版本一致时跳过；--force 强制重装）
./freecode/freecode.sh install

# 查看状态与版本
./freecode/freecode.sh status

# 更新
./freecode/freecode.sh update

# 卸载（--yes 跳过确认）
./freecode/freecode.sh uninstall --yes
```

环境变量：

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `FREECODE_DOWNLOAD_URL` | 官方端点动态解析 | 安装包地址，默认 macOS/Windows 走 SPA 路由、Linux 走 releases.freecode.sh |
| `FREECODE_OFFICIAL_BASE` | `https://freecode.sh` | 官方下载基址 |
| `FREECODE_RELEASES_BASE` | `https://releases.freecode.sh` | Linux .deb releases 基址 |
| `FREECODE_DOWNLOAD_DIR` | `$HOME/Downloads` | 下载目录 |
| `FREECODE_APP_NAME` | `freecode` | App 名称（小写） |
| `FREECODE_APP_DIR` | `/Applications` | 安装目录 |
| `FREECODE_VERIFY_DMG` | `1` | macOS 设置 0 跳过 DMG 校验 |
| `FREECODE_VERSION_FILE` | `~/.config/ai-hub/freecode-version` | 版本记录文件 |

验证：

```bash
./freecode/freecode.sh --help
./freecode/freecode.sh status    # 检查安装状态、版本与兼容性
```

卸载：

```bash
./freecode/freecode.sh uninstall --yes
```

注意：
- macOS Apple Silicon（M1+）才能跑桌面版；macOS Intel 当前仅可用 Docker/web 路径。
- 免费额度有限（约 3 次/天）；sponsor 模式赞助可永久无限使用。
- 商业 SaaS 桌面 App，不托管账号、Token 或订阅状态。