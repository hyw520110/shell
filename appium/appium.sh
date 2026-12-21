#!/usr/bin/env bash
# Appium 环境通用管理脚本（纯 bash + jq 实现）：一键安装、更新、卸载、校验、迁移。
# 用法:
#   bash appium.sh check          # 校验 Appium CLI 与扩展（成功输出一行摘要）
#   bash appium.sh install       # 安装缺失扩展；旧依赖自动迁移
#   bash appium.sh update [--allow-major]   # 更新扩展，默认不跨主版本
#   bash appium.sh uninstall [--yes]        # 卸载扩展（自动备份）；--yes 连带卸载全局 appium
#   bash appium.sh migrate         # 迁移旧 APPIUM_HOME 依赖到当前 appium 版本
# 可选环境变量:
#   APPIUM_HOME                   扩展目录（默认 ~/.appium）
#   APPIUM_COMMAND                指定 appium CLI 路径（默认 which appium）
#   APPIUM_UIAUTOMATOR2_VERSION   精确锁定 uiautomator2 驱动版本
#   APPIUM_IMAGES_PLUGIN_VERSION  精确锁定 images 插件版本
#   APPIUM_USE_IMAGES_PLUGIN=true 时安装 images 插件
set -o pipefail

die() { echo "Appium 环境维护失败: $*" >&2; exit 1; }
log() { echo "[appium.sh] $*"; }

APPIUM_HOME="${APPIUM_HOME:-$HOME/.appium}"
APPIUM_CLI="${APPIUM_COMMAND:-}"

SPEC_KIND="driver"; SPEC_NAME="uiautomator2"; SPEC_WANTED="${APPIUM_UIAUTOMATOR2_VERSION:-}"
SPEC_PLUGIN_NAME=""; SPEC_PLUGIN_WANTED=""
if [ "${APPIUM_USE_IMAGES_PLUGIN:-false}" = "true" ]; then
    SPEC_PLUGIN_NAME="images"; SPEC_PLUGIN_WANTED="${APPIUM_IMAGES_PLUGIN_VERSION:-}"
fi

command -v jq >/dev/null 2>&1 || die "未找到 jq；请先安装（brew install jq 或对应包管理器）"

locate_appium_root() {
    local cli real dir
    cli="${APPIUM_CLI:-$(command -v appium || true)}"
    [ -n "$cli" ] && [ -x "$cli" ] || die "未找到 Appium CLI；请先执行: npm install -g appium"
    APPIUM_CLI="$cli"
    real="$(readlink -f "$cli" 2>/dev/null || printf '%s' "$cli")"
    dir="$(dirname "$real")"
    while [ "$dir" != "/" ]; do
        if [ -f "$dir/package.json" ] && jq -e '.name == "appium"' "$dir/package.json" >/dev/null 2>&1; then
            APP_ROOT="$dir"
            APP_VERSION="$(jq -r '.version' "$dir/package.json")"
            return 0
        fi
        dir="$(dirname "$dir")"
    done
    die "无法定位 appium 包目录（CLI: $cli）"
}

installed_json() {
    "$APPIUM_CLI" "$1" list --installed --json 2>/dev/null | jq -c '.' 2>/dev/null || echo '{}'
}

spec_folder() {
    # 优先 installPath；缺失时按 pkgName 或 kind 默认名推导 node_modules 路径
    local kind="$1" entry="$2" folder pkg_name
    folder="$(printf '%s' "$entry" | jq -r '(.installPath // empty)')"
    if [ -z "$folder" ]; then
        pkg_name="$(printf '%s' "$entry" | jq -r '(.pkgName // empty)')"
        if [ -z "$pkg_name" ]; then
            pkg_name="appium-uiautomator2-driver"
            [ "$kind" = "plugin" ] && pkg_name="@appium/images-plugin"
        fi
        folder="$APPIUM_HOME/node_modules/$pkg_name"
    fi
    printf '%s' "$folder"
}

validate_spec() {
    local kind="$1" name="$2" entry="$3"
    [ -n "$entry" ] || die "缺少 $kind $name；运行: bash appium.sh install (APPIUM_HOME=$APPIUM_HOME)"
    local folder pkg installed_version pkg_version peer peer_major app_major
    folder="$(spec_folder "$kind" "$entry")"
    [ -f "$folder/package.json" ] || die "$kind $name 的 package.json 不存在: $folder/package.json"
    installed_version="$(printf '%s' "$entry" | jq -r '.version')"
    pkg_version="$(jq -r '.version' "$folder/package.json")"
    [ "$installed_version" = "$pkg_version" ] || die "$name: manifest/package 版本不一致 ($installed_version vs $pkg_version)"
    local wanted="$4"
    if [ -n "$wanted" ] && [ "$pkg_version" != "$wanted" ]; then
        die "$name: 已安装 $pkg_version，期望 $wanted；用显式维护命令对齐"
    fi
    # peer 依赖粗校验：主版本一致即视为兼容（appium install 失败时会详细报错）
    peer="$(jq -r '.peerDependencies.appium // empty' "$folder/package.json")"
    if [ -n "$peer" ]; then
        peer_major="$(printf '%s' "$peer" | sed -E 's/^[^0-9]*([0-9]+).*/\1/')"
        app_major="$(printf '%s' "$APP_VERSION" | sed -E 's/^([0-9]+).*/\1/')"
        [ "$peer_major" = "$app_major" ] || die "$name@$pkg_version 与 Appium $APP_VERSION 不兼容 (peer 要求 $peer)"
    fi
    printf '%s' "$pkg_version"
}

validate_running_home() {
    # 指定 PID 时校验其 APPIUM_HOME 与当前一致，避免维护/复用错环境
    [ -z "${APPIUM_SERVER_PID:-}" ] && return 0
    local pid env_home
    [[ "$APPIUM_SERVER_PID" =~ ^[0-9]+$ ]] || die "无效的 Appium server PID: $APPIUM_SERVER_PID"
    env_home="$(ps eww -p "$APPIUM_SERVER_PID" -o command= 2>/dev/null \
        | grep -oE '(^|[[:space:]])APPIUM_HOME=[^[:space:]]*' | head -1 | cut -d= -f2)"
    [ -n "$env_home" ] || env_home="$HOME/.appium"
    [ "$env_home" = "$APPIUM_HOME" ] || die "运行中的 Appium pid $APPIUM_SERVER_PID 使用其他 APPIUM_HOME ($env_home)；确认手机空闲后用 $APPIUM_HOME 重启，未停止任何进程"
}

check_running_servers() {
    # 检查所有 Appium 服务进程，拒绝触碰使用本 APPIUM_HOME 的服务
    local line pid env_home
    while IFS= read -r line; do
        grep -qE '\bappium(\.js)?[[:space:]]+(server\b|--)' <<<"$line" || continue
        pid="$(awk '{print $1}' <<<"$line")"
        [[ "$pid" =~ ^[0-9]+$ ]] || die "无法识别 Appium 进程"
        env_home="$(ps eww -p "$pid" -o command= 2>/dev/null \
            | grep -oE '(^|[[:space:]])APPIUM_HOME=[^[:space:]]*' | head -1 | cut -d= -f2)"
        [ -n "$env_home" ] || env_home="$HOME/.appium"
        [ "$env_home" = "$APPIUM_HOME" ] || die "Appium pid $pid 使用本 APPIUM_HOME；维护前先停止它，未停止任何进程"
    done < <(ps -axo pid=,command= 2>/dev/null)
}

backup_home() {
    local backup backup_root="${APPIUM_HOME}.backups"
    [ -L "$backup_root" ] && die "备份目录不能是符号链接"
    mkdir -p "$backup_root" || die "无法创建备份目录: $backup_root"
    backup="$(mktemp -d "$backup_root/extensions-XXXXXX")" || die "无法创建备份暂存目录"
    chmod 700 "$backup"
    cp -Rp "$APPIUM_HOME" "$backup/home" 2>/dev/null || true
    printf '%s' "$backup"
}

# 卸载除主规格外的全部已注册扩展（uninstall 场景）
uninstall_extra_extensions() {
    local drivers="$1" plugins="$2" kind json name version
    for kind in driver plugin; do
        [ "$kind" = driver ] && json="$drivers" || json="$plugins"
        while IFS= read -r entry; do
            name="$(printf '%s' "$entry" | jq -r '.key')"
            [ "$name" = "$SPEC_NAME" ] && continue
            [ -n "$SPEC_PLUGIN_NAME" ] && [ "$name" = "$SPEC_PLUGIN_NAME" ] && continue
            version="$(printf '%s' "$entry" | jq -r '.value.version')"
            if "$APPIUM_CLI" "$kind" uninstall "$name"; then
                log "已卸载 $kind $name@$version"
            else
                log "警告: $kind $name 卸载失败，继续"
            fi
        done < <(printf '%s' "$json" | jq -c 'to_entries[]' 2>/dev/null)
    done
}

main() {
    local action="${1:-}"
    case "$action" in
        check) ;;
        prepare|install|migrate|update|uninstall) ;;
        -h|--help)
            sed -n '2,12p' "$0" | sed 's/^# \?//'
            exit 0
            ;;
        *) die "无效参数。用法: bash appium.sh check|prepare|install|migrate|update|uninstall [--allow-major|--dry-run|--yes]" ;;
    esac
    shift $(( $# > 0 ? 1 : 0 ))
    local flags=("$@")
    local allow_major=0 dry_run=0 yes=0 f
    for f in "${flags[@]}"; do
        case "$f" in
            --allow-major) [ "$action" = update ] && allow_major=1 || die "--allow-major 仅用于 update" ;;
            --dry-run) [ "$action" = prepare ] || [ "$action" = migrate ] && dry_run=1 || die "--dry-run 仅用于 prepare/migrate" ;;
            --yes) [ "$action" = uninstall ] && yes=1 || die "--yes 仅用于 uninstall" ;;
            *) die "未知参数: $f" ;;
        esac
    done

    [ "$APPIUM_HOME" != "/" ] && [ "$APPIUM_HOME" != "$HOME" ] || die "不安全的 APPIUM_HOME: $APPIUM_HOME"
    [ -L "$APPIUM_HOME" ] && die "维护目录不能是符号链接"
    locate_appium_root
    log "Appium $APP_VERSION (CLI: $APPIUM_CLI)，Node $(node -v 2>/dev/null || echo unavailable)，APPIUM_HOME=$APPIUM_HOME"

    local drivers plugins
    drivers="$(installed_json driver)"
    plugins="$(installed_json plugin)"

    local entry wanted
    entry="$(printf '%s' "$drivers" | jq -c --arg name "$SPEC_NAME" '.[$name] // empty')"
    if [ -n "$entry" ]; then
        validate_spec driver "$SPEC_NAME" "$entry" "$SPEC_WANTED" >/dev/null \
            || die "uiautomator2 校验失败（版本或兼容性）"
    fi
    if [ -n "$SPEC_PLUGIN_NAME" ]; then
        entry="$(printf '%s' "$plugins" | jq -c --arg name "$SPEC_PLUGIN_NAME" '.[$name] // empty')"
        if [ -n "$entry" ]; then
            validate_spec plugin "$SPEC_PLUGIN_NAME" "$entry" "$SPEC_PLUGIN_WANTED" >/dev/null \
                || die "images 插件校验失败（版本或兼容性）"
        fi
    fi

    if [ "$action" = check ]; then
        validate_running_home
        local have=()
        [ -n "$(printf '%s' "$drivers" | jq -c --arg n "$SPEC_NAME" '.[$n] // empty')" ] && have+=("uiautomator2")
        [ -n "$SPEC_PLUGIN_NAME" ] && [ -n "$(printf '%s' "$plugins" | jq -c --arg n "$SPEC_PLUGIN_NAME" '.[$n] // empty')" ] && have+=("images")
        log "扩展校验通过: ${have[*]:-无} (home=$APPIUM_HOME)"
        return 0
    fi

    # 维护锁：失败关闭，绝不抢别人的锁
    local lock="${APPIUM_HOME}.maintenance.lock"
    if [ "$dry_run" = 0 ]; then
        mkdir -p "$(dirname "$APPIUM_HOME")" 2>/dev/null || die "无法创建 APPIUM_HOME 父目录"
        mkdir "$lock" 2>/dev/null || die "维护锁被占用（$lock）；确认无其他维护进程后重试"
    fi

    local home_manifest home_pkg declared_appium old_home
    home_manifest="$APPIUM_HOME/package.json"
    if [ -f "$home_manifest" ]; then
        home_pkg="$(jq -c '.' "$home_manifest")"
        declared_appium="$(printf '%s' "$home_pkg" | jq -r '(.dependencies.appium // .devDependencies.appium // empty)')"
    else
        home_pkg="{}"; declared_appium=""
    fi
    old_home=0
    if [ -n "$declared_appium" ]; then
        local declared_major app_major
        declared_major="$(printf '%s' "$declared_appium" | sed -E 's/^[^0-9]*([0-9]+).*/\1/')"
        app_major="$(printf '%s' "$APP_VERSION" | sed -E 's/^([0-9]+).*/\1/')"
        [ "$declared_major" != "$app_major" ] && old_home=1
    fi
    if [ "$old_home" = 1 ] && [ "$action" != prepare ] && [ "$action" != migrate ] && [ "$action" != uninstall ]; then
        die "APPIUM_HOME 声明 Appium $declared_appium，CLI 为 $APP_VERSION；先运行 bash appium.sh prepare 迁移旧依赖，未做任何修改"
    fi

    local resolved="$action"
    if [ "$action" = prepare ]; then
        resolved=install
        if [ "$old_home" = 1 ]; then
            resolved=migrate
        elif [ -n "$entry" ]; then
            if ! validate_spec driver "$SPEC_NAME" "$entry" "$SPEC_WANTED" >/dev/null 2>&1; then resolved=migrate; fi
        fi
    fi

    if [ "$dry_run" = 1 ]; then
        log "计划: $resolved；Appium=$APP_VERSION；APPIUM_HOME=$APPIUM_HOME"
        log "扩展: ${SPEC_KIND}:${SPEC_NAME}${SPEC_WANTED:+@$SPEC_WANTED}${SPEC_PLUGIN_NAME:+,plugin:${SPEC_PLUGIN_NAME}${SPEC_PLUGIN_WANTED:+@$SPEC_PLUGIN_WANTED}}"
        log "未做任何修改。迁移保留已注册扩展并整目录备份。"
        return 0
    fi

    if [ "$action" = uninstall ]; then
        check_running_servers
        local backup
        backup="$(backup_home)"
        log "Appium 扩展备份: $backup"
        if [ -n "$entry" ]; then
            "$APPIUM_CLI" driver uninstall "$SPEC_NAME" || { rm -rf "$APPIUM_HOME"; mv "$backup/home" "$APPIUM_HOME"; die "uiautomator2 卸载失败，已恢复"; }
            log "已卸载 driver uiautomator2"
        fi
        if [ -n "$SPEC_PLUGIN_NAME" ]; then
            local plugin_entry
            plugin_entry="$(printf '%s' "$plugins" | jq -c --arg name "$SPEC_PLUGIN_NAME" '.[$name] // empty')"
            if [ -n "$plugin_entry" ]; then
                "$APPIUM_CLI" plugin uninstall "$SPEC_PLUGIN_NAME" || { rm -rf "$APPIUM_HOME"; mv "$backup/home" "$APPIUM_HOME"; die "images 卸载失败，已恢复"; }
                log "已卸载 plugin images"
            fi
        fi
        # 迁移注册的其他扩展（prepare 期收集的全部注册项）
        uninstall_extra_extensions "$drivers" "$plugins"
        if [ "$yes" = 1 ]; then
            npm uninstall -g appium && log "已卸载全局 appium 包"
        else
            log "全局 appium 包保留；加 --yes 可一并卸载"
        fi
        log "卸载完成。恢复备份: mv \"$backup/home\" \"$APPIUM_HOME\""
        return 0
    fi

    # install/migrate/update 前校验无运行中服务触碰本 home
    check_running_servers

    if [ "$resolved" = install ] && [ -n "$entry" ]; then
        log "扩展已兼容，无需安装或迁移 (Appium=$APP_VERSION, APPIUM_HOME=$APPIUM_HOME)"
        return 0
    fi

    local backup failed=0
    backup="$(backup_home)"
    log "Appium 扩展备份: $backup"
    if [ "$resolved" = migrate ]; then
        local unknown
        unknown="$(printf '%s' "$home_pkg" | jq -r '[ (.dependencies // {}), (.devDependencies // {}) ] | add | keys[] | select(. as $n | ["appium","uiautomator2","appium-uiautomator2-driver","@appium/images-plugin"] | index($n) == null)' 2>/dev/null)"
        [ -n "$unknown" ] && die "APPIUM_HOME 含未注册依赖: $unknown；拒绝丢弃，请人工核对"
        # 保留自定义文件（如 chromedriver/），仅重建 npm 管理文件
        local legacy="$backup/legacy"
        mkdir "$legacy"
        local f_name
        for f_name in node_modules package.json package-lock.json npm-shrinkwrap.json; do
            [ -e "$APPIUM_HOME/$f_name" ] && mv "$APPIUM_HOME/$f_name" "$legacy/$f_name"
        done
        log "迁移扩展依赖到 Appium $APP_VERSION；已注册插件保留安装但不自动启用"
    fi

    local ok=1
    if [ "$resolved" = install ] || [ "$resolved" = migrate ]; then
        if [ -z "$entry" ] || [ "$resolved" = migrate ]; then
            "$APPIUM_CLI" driver install "$SPEC_NAME${SPEC_WANTED:+@$SPEC_WANTED}" || ok=0
        fi
        if [ $ok -eq 1 ]; then
            entry="$(installed_json driver | jq -c --arg name "$SPEC_NAME" '.[$name] // empty')"
            validate_spec driver "$SPEC_NAME" "$entry" "$SPEC_WANTED" >/dev/null || ok=0
        fi
        if [ $ok -eq 1 ] && [ -n "$SPEC_PLUGIN_NAME" ]; then
            local plugin_entry
            plugin_entry="$(installed_json plugin | jq -c --arg name "$SPEC_PLUGIN_NAME" '.[$name] // empty')"
            if [ -z "$plugin_entry" ] || [ "$resolved" = migrate ]; then
                "$APPIUM_CLI" plugin install "${SPEC_PLUGIN_NAME}${SPEC_PLUGIN_WANTED:+@$SPEC_PLUGIN_WANTED}" || ok=0
            fi
            if [ $ok -eq 1 ]; then
                plugin_entry="$(installed_json plugin | jq -c --arg name "$SPEC_PLUGIN_NAME" '.[$name] // empty')"
                validate_spec plugin "$SPEC_PLUGIN_NAME" "$plugin_entry" "$SPEC_PLUGIN_WANTED" >/dev/null || ok=0
            fi
        fi
    elif [ "$action" = update ]; then
        if [ -n "$entry" ]; then
            # Appium CLI 内部 npm 失败时退出码可能仍为 0，必须检查输出文本。
            local update_output
            update_output="$("$APPIUM_CLI" driver update "$SPEC_NAME" ${allow_major:+--unsafe} 2>&1)" || ok=0
            if [ $ok -eq 1 ] && printf '%s' "$update_output" | grep -qE 'failed to update|Encountered an error'; then
                ok=0
                printf '%s\n' "$update_output" | tail -5 >&2
            fi
        fi
        if [ $ok -eq 1 ]; then
            entry="$(installed_json driver | jq -c --arg name "$SPEC_NAME" '.[$name] // empty')"
            validate_spec driver "$SPEC_NAME" "$entry" "$SPEC_WANTED" >/dev/null || ok=0
        fi
    fi

    if [ $ok -eq 1 ]; then
        log "扩展校验通过 (Appium=$APP_VERSION, Node=$(node -v 2>/dev/null || echo unavailable), APPIUM_HOME=$APPIUM_HOME)"
    else
        # 同文件系统 rename 保留失败现场供诊断，并恢复完整旧依赖树
        mv "$APPIUM_HOME" "$backup/failed-home" 2>/dev/null
        mv "$backup/home" "$APPIUM_HOME" 2>/dev/null
        log "维护失败，旧 home 已恢复。备份保留: $backup"
        exit 1
    fi
}

main "$@"
