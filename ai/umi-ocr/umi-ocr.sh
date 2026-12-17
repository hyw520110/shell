#!/usr/bin/env bash
# Umi-OCR 安装指南与 HTTP 服务准备统一入口。
set -euo pipefail

umi_ocr_install() (

echo "========================================="
echo "        Umi-OCR 安装指南"
echo "========================================="

OS="$(uname -s)"

if [ "$OS" = "Darwin" ]; then
    echo "[WARN]  Umi-OCR 暂未提供原生的 macOS 版本。"
    echo "推荐在 macOS 上的使用方案："
    echo "   1. 使用 Parallels Desktop、VMware 等虚拟机运行 Windows 版本的 Umi-OCR。"
    echo "   2. 在 Umi-OCR 设置中开启 HTTP 服务（默认端口 1224）。"
    echo "   3. 确保你的环境中 UMI_OCR_URL 环境变量指向虚拟机的 IP，如: export UMI_OCR_URL=http://192.168.x.x:1224"
    echo "   4. 确认 http://192.168.x.x:1224/api/ocr 可以在宿主机访问后即可正常使用本 MCP。"
elif [ "$OS" = "Linux" ]; then
    echo "[提示] Linux 用户请执行以下手动步骤："
    echo "   1. 访问 https://github.com/hiroi-sora/Umi-OCR/releases 下载 Umi-OCR_Linux_*.tar.xz"
    echo "   2. 解压归档文件"
    echo "   3. 执行解压目录下的 umi-ocr.sh"
    echo "   4. 在 Umi-OCR 的全局设置中开启 HTTP API 服务 (默认端口 1224)"
else
    echo "[提示] Windows 用户请执行以下步骤："
    echo "   1. 访问 https://github.com/hiroi-sora/Umi-OCR/releases 下载 Umi-OCR_*.7z.exe"
    echo "   2. 运行并解压"
    echo "   3. 启动 Umi-OCR.exe"
    echo "   4. 在全局设置中开启 HTTP API 服务 (默认端口 1224)"
fi

echo "========================================="
echo "[OK]  环境检测完成，MCP 包装器已就绪。"
exit 0

)

umi_ocr_prepare() (

UMI_OCR_URL="${UMI_OCR_URL:-http://localhost:1224}"
UMI_OCR_START_CMD="${UMI_OCR_START_CMD:-}"

info() { echo "[INFO]  $*"; }
ok() { echo "[OK]  $*"; }
warn() { echo "[WARN]  $*"; }

umi_ocr_ready() {
  curl -fsS "$UMI_OCR_URL/api/ocr" \
    -X POST \
    -H "Content-Type: application/json" \
    -d '{"base64":""}' >/dev/null 2>&1
}

wait_ready() {
  local seconds="${1:-15}"
  local i
  for ((i = 1; i <= seconds; i++)); do
    if umi_ocr_ready; then
      return 0
    fi
    sleep 1
  done
  return 1
}

main() {
  if umi_ocr_ready; then
    ok "Umi-OCR HTTP 服务已可用: $UMI_OCR_URL"
    return 0
  fi

  if [[ -z "$UMI_OCR_START_CMD" ]]; then
    # macOS 自动探测
    if [[ "$(uname -s)" == "Darwin" ]]; then
      local app_paths=(
        "/Applications/Umi-OCR.app"
        "$HOME/Applications/Umi-OCR.app"
      )
      for app in "${app_paths[@]}"; do
        if [[ -d "$app" ]]; then
          info "发现 macOS 应用: $app，尝试启动..."
          open "$app"
          if wait_ready "${UMI_OCR_WAIT_SECONDS:-20}"; then
            ok "Umi-OCR HTTP 服务通过应用启动成功"
            return 0
          fi
        fi
      done
    fi

    warn "Umi-OCR HTTP 服务未启动: $UMI_OCR_URL"
    warn "未设置 UMI_OCR_START_CMD，且未发现默认安装位置，无法自动启动。"
    warn "示例: UMI_OCR_START_CMD='/path/to/umi-ocr.sh' $0"
    return 2
  fi

  info "正在执行 UMI_OCR_START_CMD..."
  nohup bash -lc "$UMI_OCR_START_CMD" >/tmp/umi-ocr-start.log 2>&1 &

  if wait_ready "${UMI_OCR_WAIT_SECONDS:-20}"; then
    ok "Umi-OCR HTTP 服务启动成功: $UMI_OCR_URL"
    return 0
  fi

  warn "Umi-OCR 启动后仍未就绪，请查看: /tmp/umi-ocr-start.log"
  return 1
}

main "$@"

)

umi_ocr_main() {
    [[ $# -le 1 ]] || { printf "参数过多\n" >&2; return 2; }
    case "${1:-install}" in
        install|guide) umi_ocr_install ;;
        prepare) umi_ocr_prepare ;;
        -h|--help|help) printf "用法: %s {install|guide|prepare}\ninstall/guide 仅显示安装指南；prepare 检查并按既有配置准备服务。\n" "$0" ;;
        *) printf "未知操作: %s\n" "$1" >&2; return 2 ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    umi_ocr_main "$@"
fi
