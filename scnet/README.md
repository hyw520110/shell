# scnet 桌面版 App 安装脚本

用途：管理 SCNet 桌面版客户端的安装、更新与卸载。

SCNet（Supercomputing Internet，天津）是 SaaS 算力平台：AI Services / HPC / Container / Elastic Compute；
桌面客户端支持 macOS 13+、Windows 10+、Linux；配套 Web 端任意设备访问；可选 MCP 连接器。
无需 API key、订阅或信用卡；sponsor 模式赞助可永久无限使用，免费额度有限。

依赖：
- macOS：`curl`、`hdiutil`、`plutil`、`ditto`（macOS 自带）；App 要求 LSMinimumSystemVersion ≥ 13.0
- Linux：`curl`、`dpkg` / `apt`、`unzip`
- 下载优先使用 `adl`，失败回退 `curl`

用法：

```bash
# 安装（幂等；版本一致时跳过；--force 强制重装）
./scnet/scnet.sh install

# 查看状态与版本
./scnet/scnet.sh status

# 更新
./scnet/scnet.sh update

# 卸载（--yes 跳过确认）
./scnet/scnet.sh uninstall --yes
```

环境变量：

| 变量 | 默认值 | 说明 |
|------|--------|------|
| `SCNET_DOWNLOAD_URL` | 官方端点动态解析 | 安装包地址或本地文件路径 |
| `SCNET_OFFICIAL_BASE` | `https://www.scnet.cn` | 官方基址 |
| `SCNET_DOWNLOAD_PAGE` | `https://www.scnet.cn/ui/mall/client/download` | 下载页基址 |
| `SCNET_DOWNLOAD_DIR` | `$HOME/Downloads` | 下载目录 |
| `SCNET_APP_NAME` | `scnet` | App 名称（小写） |
| `SCNET_APP_DIR` | `/Applications` | 安装目录 |
| `SCNET_VERSION_FILE` | `~/.config/ai-hub/scnet-version` | 版本记录文件 |
| `SCNET_VERIFY_SHA256` | `1` | 设 0 跳过 SHA256 校验 |
| `SCNET_FORCE_INSTALL` | `0` | 设为 1 绕过 macOS 版本检查（macOS < 13.0），安装后可能无法启动 |

验证：

```bash
./scnet/scnet.sh --help
./scnet/scnet.sh status    # 检查安装状态、版本与 macOS 兼容性
```

卸载：

```bash
./scnet/scnet.sh uninstall --yes
```

注意：
- **macOS 要求 >= 13.0**：macOS 12.x（如当前 12.7.6）不满足，安装脚本将拦截并提示替代方案；可设 `SCNET_FORCE_INSTALL=1` 绕过但安装后无法启动
- 当前无低版本 SCNet 客户端支持 macOS 12.x（已探测 20261103-a5195ad 发布，全部 ≥13.0）
- 替代方案：① 升级 macOS 至 13.0 以上；② 使用 Web 端 https://www.scnet.cn（无需安装）；③ 在 Linux/Windows 上安装
- 下载链接从官方 SPA 页面动态解析，若解析失败可设 `SCNET_DOWNLOAD_URL` 覆盖
- 商业 SaaS 桌面 App，不托管账号、Token 或订阅状态