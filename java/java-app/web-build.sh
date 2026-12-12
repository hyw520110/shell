#!/usr/bin/env bash
set -euo pipefail

# 通用前端构建与交付入口。文件可复制到 Vite SPA 或 uni-app 项目根目录使用。
# 构建是默认动作；部署、Docker 和 HBuilderX 云打包仅在显式传参时执行。

SCRIPT_VERSION="3.0.0"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
MIN_NODE_MAJOR="${MIN_NODE_MAJOR:-18}"

mode="build"
target="h5"
project_type="auto"
project_dir="$SCRIPT_DIR"
package_manager="auto"
script_override=""
output_override=""
force_install=false
clean_output=false
skip_verify=false
dry_run=false
allow_external_output=false
deploy_targets=()
embed_dir=""
backup_dir=""
deploy_delete=false
ssh_port=""
docker_enabled=false
docker_push=false
docker_tag=""
docker_registry=""
docker_file=""
cloud_pack=false
hbuilderx_cli="${HBUILDERX_CLI:-}"
android_package="${ANDROID_PACKAGE_NAME:-}"
android_pack_type="${ANDROID_PACK_TYPE:-public}"
android_cert_file="${ANDROID_CERT_FILE:-}"
android_cert_alias="${ANDROID_CERT_ALIAS:-}"
extra_args=()

log_info() { printf '[INFO] %s\n' "$*"; }
log_warn() { printf '[WARN] %s\n' "$*" >&2; }
log_error() { printf '[ERROR] %s\n' "$*" >&2; }

usage() {
  cat <<EOF
通用前端构建脚本 v$SCRIPT_VERSION

用法：
  ./build.sh [选项] [-- 传给 package script 的参数]

核心选项：
  -m, --mode <build|dev|preview>   执行模式，默认 build
  -t, --target <平台>              h5、weixin/mp-weixin、app/app-plus
  -d, --dir <目录>                 项目目录，默认脚本所在目录
      --project-type <auto|vite-spa|uni-app>
      --pm <auto|npm|pnpm|yarn|bun>
      --script <名称>              覆盖自动选择的 package.json script
      --build-output <目录>        覆盖产物目录
  -i, --install                    强制安装依赖
  -c, --clean                      构建前清理产物目录
      --allow-output-outside-project
                                    允许清理项目目录外的显式/Vite outDir
  -n, --no-verify                 跳过产物校验
      --dry-run                   只输出将执行的命令
      --deploy <目标[,目标...]>   构建后部署；本地目录或 user@host:/绝对路径
      --embed <目录>             构建后把产物复制到指定目录（如 Java 模块 src/main/resources/static）
      --delete-deploy             部署时删除目标中的陈旧文件，必须同时指定备份目录
      --backup-dir <目录>         本地或远程备份根目录
      --ssh-port <端口>           远程部署 SSH 端口
      --docker                    构建 Docker 镜像
      --docker-tag <名称:标签>    镜像标签，默认取 package.json name:latest
      --docker-file <路径>        Dockerfile，默认项目根目录 Dockerfile
      --docker-push               构建后推送镜像
      --docker-registry <地址>    推送目标 registry
      --cloud-pack                HBuilderX Android 云打包（兼容 --internal-apk）
      --hbuilderx-cli <路径>       HBuilderX CLI 路径
      --android-package <包名>    Android 包名
      --android-pack-type <类型>  public/custom/legacy/cloud 或 1/0/2/3
      --android-cert-file <路径>  custom 模式 keystore
      --android-cert-alias <别名> custom 模式证书别名
  -h, --help                      显示帮助

自动脚本映射：
  Vite SPA: build / dev / preview（仅 H5）
  uni-app H5: build:h5 / dev:h5
  uni-app 微信小程序: build:mp-weixin / dev:mp-weixin
  uni-app App: 优先 build:app-plus / dev:app-plus，兼容 build:app / dev:app

示例：
  ./build.sh
  ./build.sh -m dev -- --host 0.0.0.0 --port 5173
  ./build.sh --project-type uni-app -t weixin
  ./build.sh --project-type uni-app -t app -m dev
  ./build.sh --pm pnpm -i -c
  ./build.sh --deploy deploy@host:/srv/www/app --backup-dir /srv/backups/app --delete-deploy
  ./build.sh --docker --docker-tag example/app:latest
  ./build.sh -t app --cloud-pack --android-package com.example.app

说明：
  脚本不会自动全局安装工具，也不会在未传参时部署、推送或云打包。
  custom 证书密码只从 ANDROID_CERT_PASSWORD、ANDROID_STORE_PASSWORD 读取。
EOF
}

need_value() {
  if [ "$#" -lt 2 ] || [ -z "${2:-}" ] || [[ "$2" == -* ]]; then
    log_error "$1 需要参数"
    exit 2
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -m|--mode)
      need_value "$@"
      mode="$2"
      shift 2
      ;;
    --mode=*)
      mode="${1#*=}"
      shift
      ;;
    -t|--target)
      need_value "$@"
      target="$2"
      shift 2
      ;;
    --target=*)
      target="${1#*=}"
      shift
      ;;
    -d|--dir)
      need_value "$@"
      project_dir="$2"
      shift 2
      ;;
    --dir=*)
      project_dir="${1#*=}"
      shift
      ;;
    --project-type)
      need_value "$@"
      project_type="$2"
      shift 2
      ;;
    --project-type=*)
      project_type="${1#*=}"
      shift
      ;;
    --pm)
      need_value "$@"
      package_manager="$2"
      shift 2
      ;;
    --pm=*)
      package_manager="${1#*=}"
      shift
      ;;
    --script)
      need_value "$@"
      script_override="$2"
      shift 2
      ;;
    --script=*)
      script_override="${1#*=}"
      shift
      ;;
    --build-output|--output)
      need_value "$@"
      output_override="$2"
      shift 2
      ;;
    --build-output=*|--output=*)
      output_override="${1#*=}"
      shift
      ;;
    -i|--install)
      force_install=true
      shift
      ;;
    -c|--clean)
      clean_output=true
      shift
      ;;
    --allow-output-outside-project)
      allow_external_output=true
      shift
      ;;
    -n|--no-verify)
      skip_verify=true
      shift
      ;;
    --dry-run)
      dry_run=true
      shift
      ;;
    --deploy)
      need_value "$@"
      IFS=',' read -r -a deploy_targets <<< "$2"
      shift 2
      ;;
    --deploy=*)
      IFS=',' read -r -a deploy_targets <<< "${1#*=}"
      shift
      ;;
    --embed)
      need_value "$@"
      embed_dir="$2"
      shift 2
      ;;
    --embed=*)
      embed_dir="${1#*=}"
      shift
      ;;
    --delete-deploy)
      deploy_delete=true
      shift
      ;;
    --backup-dir)
      need_value "$@"
      backup_dir="$2"
      shift 2
      ;;
    --backup-dir=*)
      backup_dir="${1#*=}"
      shift
      ;;
    --ssh-port)
      need_value "$@"
      ssh_port="$2"
      shift 2
      ;;
    --ssh-port=*)
      ssh_port="${1#*=}"
      shift
      ;;
    --docker)
      docker_enabled=true
      shift
      ;;
    --docker-tag)
      need_value "$@"
      docker_tag="$2"
      shift 2
      ;;
    --docker-tag=*)
      docker_tag="${1#*=}"
      shift
      ;;
    --docker-file)
      need_value "$@"
      docker_file="$2"
      shift 2
      ;;
    --docker-file=*)
      docker_file="${1#*=}"
      shift
      ;;
    --docker-push)
      docker_enabled=true
      docker_push=true
      shift
      ;;
    --docker-registry)
      need_value "$@"
      docker_registry="$2"
      shift 2
      ;;
    --docker-registry=*)
      docker_registry="${1#*=}"
      shift
      ;;
    --cloud-pack|--internal-apk)
      cloud_pack=true
      target="app-plus"
      shift
      ;;
    --hbuilderx-cli)
      need_value "$@"
      hbuilderx_cli="$2"
      shift 2
      ;;
    --hbuilderx-cli=*)
      hbuilderx_cli="${1#*=}"
      shift
      ;;
    --android-package)
      need_value "$@"
      android_package="$2"
      shift 2
      ;;
    --android-package=*)
      android_package="${1#*=}"
      shift
      ;;
    --android-pack-type)
      need_value "$@"
      android_pack_type="$2"
      shift 2
      ;;
    --android-pack-type=*)
      android_pack_type="${1#*=}"
      shift
      ;;
    --android-cert-file)
      need_value "$@"
      android_cert_file="$2"
      shift 2
      ;;
    --android-cert-file=*)
      android_cert_file="${1#*=}"
      shift
      ;;
    --android-cert-alias)
      need_value "$@"
      android_cert_alias="$2"
      shift 2
      ;;
    --android-cert-alias=*)
      android_cert_alias="${1#*=}"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      extra_args=("$@")
      break
      ;;
    *)
      log_error "未知参数: $1"
      usage
      exit 2
      ;;
  esac
done

case "$mode" in
  build|dev|preview) ;;
  *)
    log_error "不支持的模式: $mode"
    exit 2
    ;;
esac

case "$project_type" in
  auto|vite|vite-spa|uniapp|uni-app) ;;
  *)
    log_error "不支持的项目类型: $project_type"
    exit 2
    ;;
esac

case "$package_manager" in
  auto|npm|pnpm|yarn|bun) ;;
  *)
    log_error "不支持的包管理器: $package_manager"
    exit 2
    ;;
esac

normalize_target() {
  case "$1" in
    h5|web) echo "h5" ;;
    weixin|wechat|wx|mp-weixin) echo "mp-weixin" ;;
    app|android|ios|app-plus) echo "app-plus" ;;
    *) return 1 ;;
  esac
}

target="$(normalize_target "$target")" || {
  log_error "不支持的目标平台: $target"
  exit 2
}

if [ ! -d "$project_dir" ]; then
  log_error "项目目录不存在: $project_dir"
  exit 1
fi
project_dir="$(cd "$project_dir" >/dev/null 2>&1 && pwd)"
cd "$project_dir"

if [ ! -f package.json ]; then
  log_error "项目目录缺少 package.json: $project_dir"
  exit 1
fi

if ! command -v node >/dev/null 2>&1; then
  log_error "未找到 Node.js"
  exit 1
fi

node_major="$(node -p 'Number(process.versions.node.split(".")[0])' 2>/dev/null || printf '0')"
if [ "$node_major" -lt "$MIN_NODE_MAJOR" ]; then
  log_error "Node.js 版本过低: $(node -v 2>/dev/null || true)，要求 >= $MIN_NODE_MAJOR"
  exit 1
fi

has_dependency() {
  node -e '
    const fs = require("fs");
    const pkg = JSON.parse(fs.readFileSync("package.json", "utf8"));
    const deps = {...pkg.dependencies, ...pkg.devDependencies};
    process.exit(deps[process.argv[1]] ? 0 : 1);
  ' "$1"
}

has_script() {
  node -e '
    const fs = require("fs");
    const pkg = JSON.parse(fs.readFileSync("package.json", "utf8"));
    process.exit(pkg.scripts && pkg.scripts[process.argv[1]] ? 0 : 1);
  ' "$1"
}

if [ "$project_type" = "auto" ]; then
  if has_dependency "@dcloudio/uni-app" || has_dependency "@dcloudio/vite-plugin-uni"; then
    project_type="uni-app"
  elif has_dependency "vite"; then
    project_type="vite-spa"
  else
    log_error "无法识别项目类型，请使用 --project-type"
    exit 1
  fi
fi
[ "$project_type" = "vite" ] && project_type="vite-spa"
[ "$project_type" = "uniapp" ] && project_type="uni-app"

if [ "$project_type" = "vite-spa" ] && [ "$target" != "h5" ]; then
  log_error "Vite SPA 仅支持 H5；小程序和 App 目标需要 uni-app"
  exit 2
fi
if [ "$project_type" = "uni-app" ] && [ "$mode" = "preview" ] && [ -z "$script_override" ]; then
  log_error "uni-app 不提供统一 preview 映射，请使用 --script 指定项目脚本"
  exit 2
fi

if [ "$package_manager" = "auto" ]; then
  if [ -f pnpm-lock.yaml ]; then
    package_manager="pnpm"
  elif [ -f yarn.lock ]; then
    package_manager="yarn"
  elif [ -f bun.lockb ] || [ -f bun.lock ]; then
    package_manager="bun"
  else
    package_manager="npm"
  fi
fi
if ! command -v "$package_manager" >/dev/null 2>&1; then
  log_error "未找到包管理器: $package_manager；脚本不会自动全局安装"
  exit 1
fi

select_script() {
  if [ -n "$script_override" ]; then
    printf '%s\n' "$script_override"
    return
  fi
  if [ "$project_type" = "vite-spa" ]; then
    printf '%s\n' "$mode"
    return
  fi

  case "$mode:$target" in
    build:h5) candidates="build:h5" ;;
    dev:h5) candidates="dev:h5" ;;
    build:mp-weixin) candidates="build:mp-weixin" ;;
    dev:mp-weixin) candidates="dev:mp-weixin" ;;
    build:app-plus) candidates="build:app-plus build:app" ;;
    dev:app-plus) candidates="dev:app-plus dev:app" ;;
    *) candidates="" ;;
  esac

  for candidate in $candidates; do
    if has_script "$candidate"; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  return 1
}

script_name="$(select_script)" || {
  log_error "package.json 缺少 $mode/$target 对应脚本，可用 --script 覆盖"
  exit 1
}
if ! has_script "$script_name"; then
  log_error "package.json 中不存在脚本: $script_name"
  exit 1
fi

read_vite_outdir() {
  local config
  config=""
  for candidate in vite.config.js vite.config.ts vite.config.mjs vite.config.cjs; do
    if [ -f "$candidate" ]; then
      config="$candidate"
      break
    fi
  done
  [ -n "$config" ] || return 1
  sed -nE "s/.*outDir[[:space:]]*:[[:space:]]*['\"]([^'\"]+)['\"].*/\1/p" "$config" | head -n 1
}

resolve_output() {
  if [ -n "$output_override" ]; then
    printf '%s\n' "$output_override"
  elif [ "$project_type" = "vite-spa" ]; then
    local vite_out
    vite_out="$(read_vite_outdir || true)"
    printf '%s\n' "${vite_out:-dist}"
  elif [ "$mode" = "dev" ]; then
    printf 'dist/dev/%s\n' "$target"
  else
    printf 'dist/build/%s\n' "$target"
  fi
}

output_dir="$(resolve_output)"
output_abs="$(node -e 'console.log(require("path").resolve(process.argv[1]))' "$output_dir")"

run_command() {
  if [ "$dry_run" = true ]; then
    printf '[DRY-RUN]'
    printf ' %q' "$@"
    printf '\n'
    return
  fi
  "$@"
}

install_dependencies() {
  case "$package_manager" in
    npm)
      if [ -f package-lock.json ]; then
        run_command npm ci
      else
        run_command npm install
      fi
      ;;
    pnpm)
      if [ -f pnpm-lock.yaml ]; then
        run_command pnpm install --frozen-lockfile
      else
        run_command pnpm install
      fi
      ;;
    yarn)
      if [ -f yarn.lock ]; then
        run_command yarn install --frozen-lockfile
      else
        run_command yarn install
      fi
      ;;
    bun)
      if [ -f bun.lockb ] || [ -f bun.lock ]; then
        run_command bun install --frozen-lockfile
      else
        run_command bun install
      fi
      ;;
  esac
}

safe_clean_output() {
  case "$output_abs" in
    ""|"/"|"$project_dir")
      log_error "拒绝清理危险路径: $output_abs"
      exit 1
      ;;
  esac
  case "$output_abs" in
    "$project_dir"/*) ;;
    *)
      if [ "$allow_external_output" != true ]; then
        log_error "产物目录位于项目外，拒绝清理: $output_abs"
        log_error "确认路径后可显式使用 --allow-output-outside-project"
        exit 1
      fi
      ;;
  esac
  if [ -e "$output_abs" ]; then
    log_info "清理产物: $output_abs"
    run_command rm -rf -- "$output_abs"
  fi
}

run_package_script() {
  if [ "$dry_run" = false ] && { [ "$mode" = "dev" ] || [ "$mode" = "preview" ]; }; then
    case "$package_manager" in
      npm) exec npm run "$script_name" -- "${extra_args[@]}" ;;
      pnpm) exec pnpm run "$script_name" -- "${extra_args[@]}" ;;
      yarn) exec yarn run "$script_name" "${extra_args[@]}" ;;
      bun) exec bun run "$script_name" -- "${extra_args[@]}" ;;
    esac
  fi
  case "$package_manager" in
    npm) run_command npm run "$script_name" -- "${extra_args[@]}" ;;
    pnpm) run_command pnpm run "$script_name" -- "${extra_args[@]}" ;;
    yarn) run_command yarn run "$script_name" "${extra_args[@]}" ;;
    bun) run_command bun run "$script_name" -- "${extra_args[@]}" ;;
  esac
}

verify_output() {
  if [ ! -d "$output_abs" ]; then
    log_error "未找到构建产物目录: $output_abs"
    return 1
  fi
  if ! find "$output_abs" -type f -print -quit | grep -q .; then
    log_error "构建产物目录为空: $output_abs"
    return 1
  fi
  case "$target" in
    h5)
      [ -f "$output_abs/index.html" ] || {
        log_error "H5 产物缺少 index.html: $output_abs"
        return 1
      }
      ;;
    mp-weixin)
      [ -f "$output_abs/app.json" ] || {
        log_error "微信小程序产物缺少 app.json: $output_abs"
        return 1
      }
      ;;
  esac
}

require_command() {
  if [ "$dry_run" = true ]; then
    return
  fi
  if ! command -v "$1" >/dev/null 2>&1; then
    log_error "未找到命令: $1"
    return 1
  fi
}

normalize_android_pack_type() {
  case "$1" in
    custom|0) echo "0" ;;
    public|1) echo "1" ;;
    legacy|old|2) echo "2" ;;
    cloud|3) echo "3" ;;
    *) return 1 ;;
  esac
}

validate_delivery_options() {
  if [ "${#deploy_targets[@]}" -gt 0 ] || [ "$docker_enabled" = true ] || [ -n "$embed_dir" ]; then
    if [ "$mode" != "build" ] || [ "$target" != "h5" ]; then
      log_error "部署、Docker 和嵌入仅支持 H5 build 模式"
      return 1
    fi
  fi
  if [ "$deploy_delete" = true ]; then
    if [ "${#deploy_targets[@]}" -eq 0 ]; then
      log_error "--delete-deploy 必须配合 --deploy"
      return 1
    fi
    if [ -z "$backup_dir" ]; then
      log_error "--delete-deploy 会删除陈旧文件，必须指定 --backup-dir"
      return 1
    fi
  fi
  if [ -n "$ssh_port" ]; then
    if ! [[ "$ssh_port" =~ ^[0-9]+$ ]] || [ "$ssh_port" -lt 1 ] || [ "$ssh_port" -gt 65535 ]; then
      log_error "SSH 端口无效: $ssh_port"
      return 1
    fi
  fi
  if [ "$docker_push" = true ] && [ -z "$docker_registry" ]; then
    log_error "--docker-push 必须指定 --docker-registry"
    return 1
  fi
  if [ "$cloud_pack" = true ]; then
    if [ "$project_type" != "uni-app" ] || [ "$mode" != "build" ] || [ "$target" != "app-plus" ]; then
      log_error "HBuilderX 云打包仅支持 uni-app 的 App build 模式"
      return 1
    fi
    if [ -z "$android_package" ]; then
      log_error "HBuilderX 云打包必须指定 --android-package"
      return 1
    fi
    local pack_type_code
    pack_type_code="$(normalize_android_pack_type "$android_pack_type")" || {
      log_error "不支持的 Android 证书类型: $android_pack_type"
      return 1
    }
    if [ "$pack_type_code" = "0" ]; then
      if [ -z "$android_cert_file" ] || [ -z "$android_cert_alias" ]; then
        log_error "自有证书打包必须指定证书文件和别名"
        return 1
      fi
      if [ ! -f "$android_cert_file" ]; then
        log_error "Android 证书文件不存在: $android_cert_file"
        return 1
      fi
      if [ -z "${ANDROID_CERT_PASSWORD:-}" ] || [ -z "${ANDROID_STORE_PASSWORD:-}" ]; then
        log_error "自有证书密码必须通过 ANDROID_CERT_PASSWORD 和 ANDROID_STORE_PASSWORD 提供"
        return 1
      fi
    fi
  fi
}

resolve_local_path() {
  node -e 'console.log(require("path").resolve(process.argv[1]))' "$1"
}

validate_remote_endpoint() {
  local remote_host="$1"
  local remote_path="$2"
  if ! [[ "$remote_host" =~ ^[A-Za-z0-9_.-]+@[A-Za-z0-9_.-]+$ ]]; then
    log_error "远程部署主机格式无效，应为 user@host: $remote_host"
    return 1
  fi
  if ! [[ "$remote_path" =~ ^/[A-Za-z0-9_./-]+$ ]]; then
    log_error "远程部署路径必须是不含空格的绝对路径: $remote_path"
    return 1
  fi
}

deploy_local() {
  local requested="$1"
  local destination
  destination="$(resolve_local_path "$requested")"
  case "$destination" in
    "/"|"$project_dir"|"$output_abs")
      log_error "拒绝部署到危险路径: $destination"
      return 1
      ;;
  esac

  require_command rsync
  local timestamp backup_path=""
  timestamp="$(date +%Y%m%d%H%M%S)"
  if [ -n "$backup_dir" ] && [ -d "$destination" ]; then
    local backup_root
    backup_root="$(resolve_local_path "$backup_dir")"
    case "$backup_root" in
      "$destination"|"$destination"/*)
        log_error "备份目录不能位于部署目录内部: $backup_root"
        return 1
        ;;
    esac
    backup_path="$backup_root/$(basename "$destination").$timestamp"
    log_info "部署备份 source=$destination target=$backup_path"
    run_command mkdir -p -- "$(dirname "$backup_path")"
    run_command cp -a -- "$destination" "$backup_path"
  fi

  local rsync_args=(-a --exclude=.*)
  [ "$deploy_delete" = true ] && rsync_args+=(--delete)
  log_info "本地部署 target=$destination delete=$deploy_delete"
  run_command mkdir -p -- "$destination"
  if ! run_command rsync "${rsync_args[@]}" "$output_abs/" "$destination/"; then
    log_error "本地部署失败 target=$destination backup=$backup_path"
    if [ -n "$backup_path" ] && [ -d "$backup_path" ]; then
      log_warn "恢复本地部署备份 target=$destination"
      run_command rsync -a "$backup_path/" "$destination/" || true
    fi
    return 1
  fi
  if [ "$dry_run" = false ] && [ ! -f "$destination/index.html" ]; then
    log_error "本地部署校验失败，缺少 index.html: $destination"
    return 1
  fi
}

deploy_remote() {
  local endpoint="$1"
  local remote_host="${endpoint%%:*}"
  local remote_path="${endpoint#*:}"
  validate_remote_endpoint "$remote_host" "$remote_path"
  require_command ssh
  require_command rsync

  local ssh_args=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30)
  local rsync_shell="ssh -o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=30"
  if [ -n "$ssh_port" ]; then
    ssh_args+=(-p "$ssh_port")
    rsync_shell="$rsync_shell -p $ssh_port"
  fi

  local remote_backup=""
  if [ -n "$backup_dir" ]; then
    if ! [[ "$backup_dir" =~ ^/[A-Za-z0-9_./-]+$ ]]; then
      log_error "远程备份路径必须是不含空格的绝对路径: $backup_dir"
      return 1
    fi
    case "$backup_dir" in
      "$remote_path"|"$remote_path"/*)
        log_error "远程备份目录不能位于部署目录内部: $backup_dir"
        return 1
        ;;
    esac
    remote_backup="$backup_dir/$(basename "$remote_path").$(date +%Y%m%d%H%M%S)"
    log_info "远程部署备份 host=$remote_host target=$remote_backup"
    run_command ssh "${ssh_args[@]}" "$remote_host" \
      "mkdir -p '$backup_dir' '$remote_path' && cp -a '$remote_path' '$remote_backup'"
  else
    run_command ssh "${ssh_args[@]}" "$remote_host" "mkdir -p '$remote_path'"
  fi

  local rsync_args=(-az --exclude=.* -e "$rsync_shell")
  [ "$deploy_delete" = true ] && rsync_args+=(--delete)
  log_info "远程部署 host=$remote_host path=$remote_path delete=$deploy_delete"
  if ! run_command rsync "${rsync_args[@]}" "$output_abs/" "$remote_host:$remote_path/"; then
    log_error "远程部署失败 host=$remote_host path=$remote_path backup=$remote_backup"
    if [ -n "$remote_backup" ]; then
      log_warn "恢复远程部署备份 host=$remote_host path=$remote_path"
      run_command ssh "${ssh_args[@]}" "$remote_host" \
        "if [ -d '$remote_backup' ]; then cp -a '$remote_backup/.' '$remote_path/'; fi" || true
    fi
    return 1
  fi
  run_command ssh "${ssh_args[@]}" "$remote_host" "test -f '$remote_path/index.html'"
}

# 嵌入交付：产物复制到指定目录（Java 模块 static 资源目录等本地交付）。
embed_build() {
  local dest_abs
  dest_abs=$(node -e 'console.log(require("path").resolve(process.argv[1]))' "$embed_dir") || {
    log_error "无法解析嵌入目录: $embed_dir"
    return 1
  }
  mkdir -p "$dest_abs"
  cp -R "$output_abs"/. "$dest_abs"/
  log_info "产物已嵌入: ${output_abs} -> ${dest_abs}"
}

deploy_build() {
  local destination
  for destination in "${deploy_targets[@]}"; do
    if [[ "$destination" == *:* ]]; then
      deploy_remote "$destination"
    else
      deploy_local "$destination"
    fi
  done
}

default_docker_tag() {
  node -e '
    const pkg = require("./package.json");
    const name = String(pkg.name || "frontend").replace(/^@/, "").replace(/[^a-zA-Z0-9_.-]+/g, "-");
    console.log(`${name || "frontend"}:latest`);
  '
}

build_docker_image() {
  require_command docker
  [ -n "$docker_tag" ] || docker_tag="$(default_docker_tag)"
  [ -n "$docker_file" ] || docker_file="$project_dir/Dockerfile"
  docker_file="$(resolve_local_path "$docker_file")"
  if [ ! -f "$docker_file" ]; then
    log_error "Dockerfile 不存在: $docker_file"
    return 1
  fi

  log_info "构建 Docker 镜像 tag=$docker_tag file=$docker_file"
  run_command docker build -f "$docker_file" -t "$docker_tag" "$project_dir"
  if [ "$docker_push" = true ]; then
    local full_tag="${docker_registry%/}/$docker_tag"
    log_info "推送 Docker 镜像 tag=$full_tag"
    run_command docker tag "$docker_tag" "$full_tag"
    run_command docker push "$full_tag"
  fi
}

find_hbuilderx_cli() {
  if [ -n "$hbuilderx_cli" ] && [ -x "$hbuilderx_cli" ]; then
    printf '%s\n' "$hbuilderx_cli"
    return
  fi
  if command -v cli >/dev/null 2>&1; then
    command -v cli
    return
  fi
  local candidate
  for candidate in \
    /Applications/HBuilderX.app/Contents/MacOS/cli \
    "$HOME/Applications/HBuilderX.app/Contents/MacOS/cli"; do
    if [ -x "$candidate" ]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  return 1
}

run_cloud_pack() {
  local cli_path pack_type_code
  pack_type_code="$(normalize_android_pack_type "$android_pack_type")"
  if [ "$dry_run" = true ]; then
    cli_path="${hbuilderx_cli:-cli}"
  else
    cli_path="$(find_hbuilderx_cli)" || {
      log_error "未找到 HBuilderX CLI，请使用 --hbuilderx-cli 指定"
      return 1
    }
  fi

  local pack_args=(
    pack
    --project "$project_dir"
    --platform android
    --android.packagename "$android_package"
    --android.androidpacktype "$pack_type_code"
    --safemode true
    --sourceMap false
  )
  if [ "$pack_type_code" = "0" ]; then
    pack_args+=(
      --android.certfile "$android_cert_file"
      --android.certalias "$android_cert_alias"
      --android.certpassword "$ANDROID_CERT_PASSWORD"
      --android.storepassword "$ANDROID_STORE_PASSWORD"
    )
  fi

  log_info "HBuilderX 云打包 package=$android_package pack_type=$android_pack_type"
  if [ "$dry_run" = true ]; then
    printf '[DRY-RUN] %q pack --project %q --platform android --android.packagename %q --android.androidpacktype %q' \
      "$cli_path" "$project_dir" "$android_package" "$pack_type_code"
    [ "$pack_type_code" = "0" ] && printf ' --android.certfile %q --android.certalias %q --android.certpassword REDACTED --android.storepassword REDACTED' \
      "$android_cert_file" "$android_cert_alias"
    printf '\n'
    return
  fi
  "$cli_path" "${pack_args[@]}"
  "$cli_path" pack status --project "$project_dir" || log_warn "HBuilderX 状态查询失败，请在客户端查看打包任务"
}

validate_delivery_options

log_info "project=$project_dir type=$project_type mode=$mode target=$target pm=$package_manager script=$script_name"

if [ "$force_install" = true ] || [ ! -d node_modules ] || [ ! -d node_modules/.bin ]; then
  log_info "安装依赖"
  install_dependencies
else
  log_info "依赖已存在，跳过安装"
fi

if [ "$clean_output" = true ]; then
  safe_clean_output
fi

log_info "执行构建脚本"
run_package_script

if [ "$mode" = "build" ] && [ "$skip_verify" = false ] && [ "$dry_run" = false ]; then
  verify_output
  file_count="$(find "$output_abs" -type f | wc -l | tr -d ' ')"
  log_info "构建完成 output=$output_abs files=$file_count"
elif [ "$mode" = "build" ]; then
  log_info "构建命令完成 output=$output_abs verify=skipped"
fi

if [ "$cloud_pack" = true ]; then
  run_cloud_pack
fi
if [ -n "$embed_dir" ]; then
  embed_build
fi
if [ "${#deploy_targets[@]}" -gt 0 ]; then
  deploy_build
fi
if [ "$docker_enabled" = true ]; then
  build_docker_image
fi
