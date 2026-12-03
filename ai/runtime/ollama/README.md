# Ollama 资源与使用说明

所有 Bash 操作已合并至 [scripts/ollama.sh](../../scripts/ollama.sh)。本目录仅保留文档和 Compose 参考资源。

在仓库根目录执行：

```bash
bash ai/scripts/ollama.sh --help
bash ai/scripts/ollama.sh install                # 只安装程序
bash ai/scripts/ollama.sh start                  # 只启动服务
bash ai/scripts/ollama.sh model pull qwen3:8b     # 显式拉取模型
bash ai/scripts/ollama.sh model run qwen3:8b      # 运行已有模型
bash ai/scripts/ollama.sh model list
bash ai/scripts/ollama.sh model import my-model /path/to/model.gguf
bash ai/scripts/ollama.sh cli --help
bash ai/scripts/ollama.sh status
bash ai/scripts/ollama.sh logs
bash ai/scripts/ollama.sh doctor
bash ai/scripts/ollama.sh stop
bash ai/scripts/ollama.sh uninstall --dry-run
bash ai/scripts/ollama.sh uninstall --force      # 保留模型与配置
```

默认监听 `127.0.0.1:11434`，可用 `OLLAMA_HOST` 修改。并行数默认为 4，同时加载模型数为 2，可通过对应 Ollama 环境变量覆盖。模型目录使用 `OLLAMA_MODELS` 或 `~/.ollama/models`。服务日志默认保存至 `${XDG_STATE_HOME:-~/.local/state}/ai-hub/ollama/serve.log`，可通过 `OLLAMA_LOG_FILE` 自定义；运行数据不写入仓库。

安装不会启动服务或拉取模型；start 不会自动安装；model run 会检查本地模型，缺失时提示先 pull。下载失败直接报告错误，不自动安装 Python 下载器或猜测第三方仓库。其他来源模型先取得本地 GGUF，再执行 model import。cli 透传参数，保持原生行为。

stop 仅停止本脚本记录且属于当前用户的 Ollama serve 进程，不清理 tmux。App、brew services、systemd 或 Docker 服务通过对应管理器停止；安装、更新和卸载遇到运行中的外部服务会要求先停止。

卸载默认只删除程序；显式指定 `--models`、`--config` 或 `--all` 才额外删除默认模型目录或配置、日志。自定义 OLLAMA_MODELS 目录需手动清理。不删除 Open WebUI、Docker 镜像、卷或其他工具数据。Linux 自动卸载范围为本入口安装的 /usr/local/bin/ollama 与 /usr/local/lib/ollama；发行版包、系统服务和 /usr/share/ollama 由原管理器处理。

## 平台与安装

- macOS 12/13 默认沿用兼容版本 v0.9.5；14 及以上下载最新版。可设置 OLLAMA_VERSION=v0.9.5。安装前读取 App 的 LSMinimumSystemVersion 校验，复制失败恢复旧 App。
- Linux 使用[官方手动安装归档](https://docs.ollama.com/linux)（amd64 / arm64 的 tar.zst），需要 tar、zstd 和 sudo 权限；安装至 /usr/local，替换库或二进制失败恢复原版本。
- 下载使用 HTTPS 校验、超时和有限重试；安装包在临时目录，结束时清理。不自动安装 GPU 驱动。

## Docker / Open WebUI

docker-compose.yml 为独立参考资源，当前主要定义 Open WebUI。执行前按实际环境调整 OLLAMA_BASE_URL。统一脚本不自动运行该 Compose 文件。

## 相关资料

- [Ollama 官网](https://ollama.com/)
- [Ollama GitHub](https://github.com/ollama/ollama)
- [AI 短视频工具链与生产路线](../../docs/AI短视频工具链与生产路线.md)
