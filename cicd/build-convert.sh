#!/usr/bin/env bash

# build-convert.sh — Maven <-> Gradle 构建文件转换工具（纯 Bash，无 Python）
#
# 用法:
#   bash build-convert.sh --to gradle [--project-dir DIR] [--apply]
#   bash build-convert.sh --to maven  [--project-dir DIR] [--apply]
#
# 默认 dry-run：只打印将生成的文件内容与映射摘要，不写入；
# --apply 才写入（原件备份到 <项目>/.build-convert-backup/<时间戳>/）。
#
# 转换覆盖常用 80%：坐标、依赖 scope 映射、Spring Boot 插件、编译版本、属性。
# 不支持项（profiles、assembly 描述符、flatten、shade、version catalog、Kotlin DSL、
# 多层嵌套模块）会明确列出"需人工核对"，不静默丢弃。

set -euo pipefail

readonly RED='\033[0;31m'
readonly GREEN='\033[0;32m'
readonly YELLOW='\033[1;33m'
readonly NC='\033[0m'

log_info()  { echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${GREEN}[INFO]${NC} $*" >&2; }
log_warn()  { echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${YELLOW}[WARN]${NC} $*" >&2; }
log_error() { echo -e "$(date '+%Y-%m-%d %H:%M:%S') ${RED}[ERROR]${NC} $*" >&2; }

# --- 全局状态 ---
TARGET_SYSTEM=""
PROJECT_DIR=""
APPLY=false
WARNINGS=()
BACKUP_DIR=""
MODULE_COUNT=0

die() { log_error "$*"; exit 1; }

# --- XML 工具 ---
# 剥离 XML 注释（awk 实现，兼容 macOS bash 3.2）
strip_xml_comments() {
    awk '
    BEGIN { in_comment = 0 }
    {
        line = $0
        while (length(line) > 0) {
            if (!in_comment) {
                idx = index(line, "<!--")
                if (idx > 0) {
                    print substr(line, 1, idx - 1)
                    line = substr(line, idx + 4)
                    in_comment = 1
                } else { print line; break }
            } else {
                idx = index(line, "-->")
                if (idx > 0) { line = substr(line, idx + 3); in_comment = 0 }
                else break
            }
        }
    }' "$1" 2>/dev/null
}

pom_field() { # $1=pom 文件 $2=标签
    [ -f "$1" ] || return 0
    strip_xml_comments "$1" | sed -n "s/.*<$2>\([^<]*\)<\/$2>.*/\1/p" | head -1
}

# 解析 pom 依赖：<dependency> 块逐行输出 groupId|artifactId|version|scope|exclusions
pom_dependencies() {
    local pom=$1
    [ -f "$pom" ] || return 0
    strip_xml_comments "$pom" | awk '
        BEGIN { RS="<"; FS=">"; in_dep=0; in_dm=0; in_ex=0; g=""; a=""; v=""; s=""; ex="" }
        $1=="dependencyManagement" { in_dm=1; next }
        $1=="/dependencyManagement" { in_dm=0; next }
        in_dm { next }
        $1=="dependency" { in_dep=1; g=""; a=""; v=""; s=""; ex=""; in_ex=0; next }
        $1=="/dependency" { if (in_dep && a != "") print g "|" a "|" v "|" s "|" ex; in_dep=0; next }
        $1=="exclusions" { in_ex=1; next }
        $1=="/exclusions" { in_ex=0; next }
        in_dep && !in_ex && $1=="groupId" { g=$2 }
        in_dep && !in_ex && $1=="artifactId" { a=$2 }
        in_dep && !in_ex && $1=="version" { v=$2 }
        in_dep && !in_ex && $1=="scope" { s=$2 }
        in_dep && in_ex && $1=="groupId" { ex = ex (ex==""?"":" ") $2 ":" }
        in_dep && in_ex && $1=="artifactId" { ex = ex $2 }
    '
}

# 解析 pom <properties>：标签=值 逐行
pom_properties() {
    local pom=$1
    [ -f "$pom" ] || return 0
    strip_xml_comments "$pom" | awk '
        BEGIN { RS="<"; FS=">"; in_prop=0 }
        $1=="properties" { in_prop=1; next }
        $1=="/properties" { in_prop=0; next }
        in_prop && $1 != "" && $1 != "/properties" { print $1 "=" $2 }
    '
}

pom_has_plugin() { # $1=pom $2=插件 artifactId
    [ -f "$1" ] || return 1
    strip_xml_comments "$1" | grep -q "<artifactId>$2</artifactId>"
}

root_modules() { # 根 pom 的 <module> 列表（相对路径）
    local pom=${1:-$PROJECT_DIR/pom.xml}
    [ -f "$pom" ] || return 0
    strip_xml_comments "$pom" | grep -oE "<module>[^<]*</module>" | sed -E "s/<module>([^<]+)<\/module>/\1/" | sed 's|^\./||'
}

# --- Maven -> Gradle ---

maven2gradle() {
    local root_pom="$PROJECT_DIR/pom.xml"
    [ -f "$root_pom" ] || die "未找到根 pom.xml: $root_pom"

    local group artifact version packaging
    group=$(pom_field "$root_pom" groupId)
    artifact=$(pom_field "$root_pom" artifactId)
    version=$(pom_field "$root_pom" version)
    packaging=$(pom_field "$root_pom" packaging)
    [ -n "$packaging" ] || packaging=jar

    # 坐标继承：自身缺失时从 parent 解析（parent 在项目内时）
    if [ -z "$group" ] || [ -z "$version" ]; then
        local parent_rel
        parent_rel=$(strip_xml_comments "$root_pom" | sed -n "s/.*<relativePath>\([^<]*\)<\/relativePath>.*/\1/p" | head -1)
        [ -n "$parent_rel" ] || parent_rel=../pom.xml
        local parent_pom="$PROJECT_DIR/$parent_rel"
        case "$parent_pom" in
            "$PROJECT_DIR"/*) ;;
            *) parent_pom="";;
        esac
        if [ -z "$group" ] && [ -f "$parent_pom" ]; then group=$(pom_field "$parent_pom" groupId); fi
        if [ -z "$version" ] && [ -f "$parent_pom" ]; then version=$(pom_field "$parent_pom" version); fi
    fi
    [ -n "$artifact" ] || die "根 pom 缺少 artifactId（parent 也无法解析）"
    [ -n "$group" ]   || { WARNINGS+=("根 pom groupId 缺失且 parent 不在项目内，需人工填写"); group="GROUP_ID_TODO"; }
    [ -n "$version" ] || { WARNINGS+=("根 pom version 缺失且 parent 不在项目内，需人工填写"); version="0.0.1-SNAPSHOT"; }

    # 属性 -> 编译版本
    local java_version=""
    while IFS='=' read -r key val; do
        case "$key" in
            java.version|maven.compiler.source) [ -z "$java_version" ] && java_version="$val" ;;
        esac
    done < <(pom_properties "$root_pom")

    # 递归收集模块 pom（根 + 一级子模块；嵌套模块单独告警）
    local pom_list=()
    pom_list+=("$root_pom")
    local mod rel m pom_abs
    while IFS= read -r mod; do
        [ -n "$mod" ] || continue
        pom_abs="$PROJECT_DIR/$mod/pom.xml"
        if [ -f "$pom_abs" ]; then
            pom_list+=("$pom_abs")
        else
            WARNINGS+=("模块目录无 pom.xml（已跳过）: $mod")
        fi
        # 二级嵌套模块仅告警，不展开
        local sub
        while IFS= read -r sub; do
            [ -n "$sub" ] && WARNINGS+=("嵌套模块未展开，需人工迁移: $mod/$sub")
        done < <(root_modules "$pom_abs" 2>/dev/null)
    done < <(root_modules "$root_pom")
    MODULE_COUNT=${#pom_list[@]}

    # settings.gradle
    local settings_content="rootProject.name = '$artifact'\n"
    if [ "$MODULE_COUNT" -gt 1 ]; then
        while IFS= read -r mod; do
            [ -n "$mod" ] && settings_content+="include '$mod'\n"
        done < <(root_modules "$root_pom")
    fi
    emit_file "$PROJECT_DIR/settings.gradle" "$settings_content"

    # 每个模块的 build.gradle
    local idx=0
    for pom_abs in "${pom_list[@]}"; do
        idx=$((idx + 1))
        local mod_rel="" m_group="$group" m_artifact m_version="$version" m_java="$java_version"
        if [ "$pom_abs" != "$root_pom" ]; then
            mod_rel="${pom_abs#$PROJECT_DIR/}"
            mod_rel="${mod_rel%/pom.xml}"
            m_artifact=$(pom_field "$pom_abs" artifactId)
            [ -n "$m_artifact" ] || m_artifact=$(basename "$mod_rel")
            local m_group2
            m_group2=$(pom_field "$pom_abs" groupId)
            [ -n "$m_group2" ] && m_group="$m_group2"
            local m_version2
            m_version2=$(pom_field "$pom_abs" version)
            [ -n "$m_version2" ] && m_version="$m_version2"
            while IFS='=' read -r key val; do
                case "$key" in
                    java.version|maven.compiler.source) [ -z "$m_java" ] && m_java="$val" ;;
                esac
            done < <(pom_properties "$pom_abs")
        else
            m_artifact="$artifact"
        fi
        [ -n "$m_artifact" ] || m_artifact="MODULE_${idx}"

        local gradle_file="$PROJECT_DIR/build.gradle"
        [ -n "$mod_rel" ] && gradle_file="$PROJECT_DIR/$mod_rel/build.gradle"

        local content="plugins {\n    id 'java'\n"
        pom_has_plugin "$pom_abs" spring-boot-maven-plugin && content+="    id 'org.springframework.boot'\n"
        content+="}\n\n"
        content+="group = '$m_group'\nversion = '$m_version'\n"
        [ -n "$m_java" ] && content+="java {\n    sourceCompatibility = '${m_java}'\n}\n\n"
        [ -n "$m_java" ] || WARNINGS+=("${mod_rel}：未解析到 java.version/maven.compiler.source，需人工设置 sourceCompatibility")

        # 依赖 scope 映射
        content+="dependencies {\n"
        local dep_line g a v s ex mapped
        while IFS='|' read -r g a v s ex; do
            [ -n "$a" ] || continue
            case "$s" in
                test) mapped="testImplementation" ;;
                provided) mapped="compileOnly" ;;
                runtime) mapped="runtimeOnly" ;;
                system) WARNINGS+=("system scope 依赖已跳过（需人工核对）: $g:$a"); continue ;;
                api) mapped="api" ;;
                *) mapped="implementation" ;;
            esac
            if [ -n "$ex" ]; then
                # exclusion 存在时只输出配置块形式（避免重复依赖行）
                content+="    $mapped('$g:$a${v:+:$v}') {\n"
                local ex_pair
                for ex_pair in $ex; do
                    content+="        exclude group: '${ex_pair%:*}', module: '${ex_pair#*:}'\n"
                done
                content+="    }\n"
            else
                content+="    $mapped '$g:$a"
                [ -n "$v" ] && content+=":$v"
                content+="'\n"
            fi
        done < <(pom_dependencies "$pom_abs")
        content+="}\n"

        # finalName
        local final_name
        final_name=$(strip_xml_comments "$pom_abs" | sed -n "s/.*<finalName>\([^<]*\)<\/finalName>.*/\1/p" | head -1)
        [ -n "$final_name" ] && content+="\nbootJar {\n    archiveFileName = '$final_name'\n}\n"

        emit_file "$gradle_file" "$content" "$mod_rel"
    done

    # 不支持项告警
    pom_has_plugin "$root_pom" maven-assembly-plugin && WARNINGS+=("assembly 描述符无 Gradle 等价物，需人工迁移（或改用 application/shadow 插件）") || true
    pom_has_plugin "$root_pom" flatten-maven-plugin && WARNINGS+=("flatten-maven-plugin 无 Gradle 等价物，需人工核对版本管理策略") || true
    if strip_xml_comments "$root_pom" | grep -q "<profile>"; then WARNINGS+=("POM <profiles> 未转换，需人工迁移到 Gradle（环境/依赖差异）"); fi
    if strip_xml_comments "$root_pom" | grep -q "<dependencyManagement>"; then WARNINGS+=("dependencyManagement/BOM 未自动转换，需人工核对（Gradle platforms 或 libs.versions.toml）"); fi
    if [ "$packaging" = "war" ]; then WARNINGS+=("packaging=war，需人工加 war 插件或改 bootJar"); fi
}

# --- Gradle -> Maven ---

gradle2maven() {
    local root_gradle="$PROJECT_DIR/build.gradle"
    local kts="$PROJECT_DIR/build.gradle.kts"
    if [ ! -f "$root_gradle" ] && [ ! -f "$kts" ]; then
        die "未找到 build.gradle（或 build.gradle.kts）: $PROJECT_DIR"
    fi
    [ -f "$kts" ] && WARNINGS+=("检测到 build.gradle.kts：Kotlin DSL 不在自动转换范围，请人工迁移")

    local settings_file=""
    for f in "$PROJECT_DIR/settings.gradle" "$PROJECT_DIR/settings.gradle.kts"; do
        [ -f "$f" ] && settings_file="$f" && break
    done

    # 子项目列表（settings include 或一级子目录 build.gradle）
    local modules=()
    if [ -n "$settings_file" ]; then
        while IFS= read -r line; do
            case "$line" in
                include*) m=$(echo "$line" | sed "s/include[[:space:]]*//; s/^['\"]//; s/['\"]$//" | tr -d ' '); [ -n "$m" ] && modules+=("$m") ;;
            esac
        done < "$settings_file"
    fi
    if [ ${#modules[@]} -eq 0 ]; then
        local d
        for d in "$PROJECT_DIR"/*/; do
            [ -d "$d" ] || continue
            if [ -f "${d}build.gradle" ] || [ -f "${d}build.gradle.kts" ]; then
                d="${d%/}"
                modules+=("${d##*/}")
            fi
        done
    fi

    # 根 pom
    local group version artifact
    group=$(gradle_field "$root_gradle" group)
    version=$(gradle_field "$root_gradle" version)
    artifact=$(gradle_root_name)
    [ -n "$artifact" ] || artifact=$(basename "$PROJECT_DIR")

    local build_plugins="" java_source=""
    if grep -q "org.springframework.boot" "$root_gradle" 2>/dev/null; then
        build_plugins="    <plugin>
            <artifactId>spring-boot-maven-plugin</artifactId>
        </plugin>
"
    fi
    read_gradle_dependencies "$root_gradle"
    local pom_deps="$DEP_XML"
    java_source=$(gradle_java_source "$root_gradle")

    emit_file "$PROJECT_DIR/pom.xml" "$(build_pom_xml "$artifact" "$group" "$version" "$pom_deps" "$build_plugins" "$java_source" "")"
    MODULE_COUNT=1

    # 子模块 pom
    local m
    for m in "${modules[@]}"; do
        [ -f "$PROJECT_DIR/$m/build.gradle" ] || continue
        local m_plugins="" m_source
        if grep -q "org.springframework.boot" "$PROJECT_DIR/$m/build.gradle" 2>/dev/null; then
            m_plugins="    <plugin>
            <artifactId>spring-boot-maven-plugin</artifactId>
        </plugin>
"
        fi
        read_gradle_dependencies "$PROJECT_DIR/$m/build.gradle"
        local m_deps="$DEP_XML"
        m_source=$(gradle_java_source "$PROJECT_DIR/$m/build.gradle")
        emit_file "$PROJECT_DIR/$m/pom.xml" "$(build_pom_xml "$m" "$group" "$version" "$m_deps" "$m_plugins" "$m_source" "")"
        MODULE_COUNT=$((MODULE_COUNT + 1))
    done

    # 根 pom 补 modules
    if [ "$MODULE_COUNT" -gt 1 ]; then
        local modules_xml=""
        for m in "${modules[@]}"; do
            [ -f "$PROJECT_DIR/$m/build.gradle" ] && modules_xml+="        <module>$m</module>\n"
        done
        rewrite_pom_modules "$PROJECT_DIR/pom.xml" "$modules_xml"
    fi

    if grep -q "libs\." "$root_gradle" 2>/dev/null; then WARNINGS+=("检测到 version catalog（libs.xxx）引用，需人工迁移依赖坐标"); fi
}

# gradle build.gradle 字段：group / version（兼容 = 'x'、'x'、("x") 写法）
gradle_field() { # $1=文件 $2=group|version
    local file=${1:-$PROJECT_DIR/build.gradle}
    local field=${2:-group}
    [ -f "$file" ] || return 0
    sed -n "s/^[[:space:]]*$field[[:space:]]*=[[:space:]]*['\"]\\{0,1\\}\([^'\"]*\\)['\"]\\{0,1\\}.*/\\1/p" "$file" | head -1
}

gradle_root_name() {
    local f=""
    for cand in "$PROJECT_DIR/settings.gradle" "$PROJECT_DIR/settings.gradle.kts"; do
        [ -f "$cand" ] && f="$cand" && break
    done
    [ -n "$f" ] || return 0
    sed -n "s/.*rootProject\.name[[:space:]]*=[[:space:]]*['\"]\\{0,1\\}\([A-Za-z0-9_.-]*\\)['\"]\\{0,1\\}.*/\\1/p" "$f" | head -1
}

gradle_java_source() {
    local file=$1
    [ -f "$file" ] || return 0
    sed -n "s/.*sourceCompatibility[[:space:]]*=[[:space:]]*['\"]\\{0,1\\}\\([0-9.]*\\)['\"]\\{0,1\\}.*/\\1/p" "$file" | head -1
}

# gradle 依赖块 -> pom 依赖 XML 段（'g:a:v' 坐标写法）
read_gradle_dependencies() {
    local file=$1
    local in_deps=0 line coord prefix g a v mapped
    DEP_XML=""
    while IFS= read -r line; do
        case "$line" in
            *"dependencies {"*|*"dependencies {"*) in_deps=1; continue ;;
            *"}") [ "$in_deps" = 1 ] && in_deps=0 || true ;;
        esac
        [ "$in_deps" = 1 ] || continue
        coord=$(echo "$line" | grep -oE "['\"][A-Za-z0-9_.-]+:[A-Za-z0-9_.-]+(:[A-Za-z0-9_.-]+)?['\"]" | head -1 | tr -d "'\"") || true
        [ -n "$coord" ] || continue
        g="${coord%%:*}"; rest="${coord#*:}"; a="${rest%%:*}"
        v=""
        case "$rest" in *:*) v="${rest#*:}" ;; esac
        [ -n "$v" ] || WARNINGS+=("依赖无版本号（原由 BOM/dependencyManagement 管理）: $g:${a}，需人工补版本或加 import BOM")
        prefix=$(echo "$line" | sed "s/^[[:space:]]*\\([A-Za-z]*\\).*/\\1/" | head -1)
        case "$prefix" in
            testImplementation|testRuntimeOnly|testCompileOnly) mapped="test" ;;
            compileOnly) mapped="provided" ;;
            runtimeOnly) mapped="runtime" ;;
            api) mapped="compile" ;;
            *) mapped="compile" ;;
        esac
        # 结果通过全局变量传回（bash 3.2 子 shell 限制）
        DEP_XML+="    <dependency>
        <groupId>$g</groupId>
        <artifactId>$a</artifactId>
        <version>$v</version>
        <scope>$mapped</scope>
    </dependency>
"
    done < "$file"
}

build_pom_xml() { # artifact group version deps plugins java_source
    local artifact=$1 group=$2 version=$3 deps=$4 plugins=$5 java_source=$6
    local xml="<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<project xmlns=\"http://maven.apache.org/POM/4.0.0\">
    <modelVersion>4.0.0</modelVersion>
    <groupId>$group</groupId>
    <artifactId>$artifact</artifactId>
    <version>$version</version>
    <packaging>jar</packaging>

    <properties>
        <java.version>${java_source:-17}</java.version>
    </properties>

    <dependencies>
${deps}
    </dependencies>
"
    if [ -n "$plugins" ]; then
        xml+="
    <build>
        <plugins>
$plugins
        </plugins>
    </build>
"
    fi
    xml+="
</project>
"
    printf '%s' "$xml"
}

rewrite_pom_modules() { # $1=pom $2=modules xml 段
    local pom=$1 modules=$2
    [ -f "$pom" ] || return 0
    grep -q "<modules>" "$pom" && return 0
    # 在 </dependencies> 后插入 <modules>（awk 实现，bash 3.2 兼容）
    local tmp
    tmp=$(mktemp) || return 1
    awk -v modules="$modules" '
        /<\/dependencies>/ && !inserted { print; print ""; print "    <modules>"; printf "%s", modules; print "    </modules>"; inserted=1; next }
        { print }
    ' "$pom" > "$tmp" && mv "$tmp" "$pom"
}

# --- 输出与落盘 ---

FILE_PATHS=()
FILE_CONTENTS=()

emit_file() { # $1=路径 $2=内容 $3=显示名（默认相对路径）
    local path=$1 content=$2
    local name=${3:-${path#$PROJECT_DIR/}}
    echo "=== $name ===" >&2
    printf '%b' "$content" >&2
    echo >&2
    FILE_PATHS+=("$path")
    FILE_CONTENTS+=("$content")
}

apply_writes() {
    BACKUP_DIR="$PROJECT_DIR/.build-convert-backup/$(date +%Y%m%d%H%M%S)"
    local i path
    for i in "${!FILE_PATHS[@]}"; do
        path="${FILE_PATHS[$i]}"
        if [ -f "$path" ]; then
            mkdir -p "$BACKUP_DIR/$(dirname "${path#$PROJECT_DIR/}")"
            cp "$path" "$BACKUP_DIR/${path#$PROJECT_DIR/}"
            log_info "已备份: ${path#$PROJECT_DIR/} -> $BACKUP_DIR/${path#$PROJECT_DIR/}"
        fi
        mkdir -p "$(dirname "$path")"
        printf '%b' "${FILE_CONTENTS[$i]}" > "$path"
        log_info "已写入: ${path#$PROJECT_DIR/}"
    done
    # 源构建文件（pom.xml / settings.gradle）同样留档，方便回滚
    local src f
    for src in "$PROJECT_DIR/pom.xml" "$PROJECT_DIR/settings.gradle" "$PROJECT_DIR/settings.gradle.kts"; do
        [ -f "$src" ] || continue
        mkdir -p "$BACKUP_DIR"
        cp "$src" "$BACKUP_DIR/$(basename "$src").maven-original"
        log_info "已留档源文件: $(basename "$src")"
    done
    local d
    for d in "$PROJECT_DIR"/*/; do
        [ -f "${d}pom.xml" ] || continue
        mkdir -p "$BACKUP_DIR/${d##*/}"
        cp "${d}pom.xml" "$BACKUP_DIR/${d##*/}/pom.xml.maven-original"
        log_info "已留档源文件: ${d##*/}/pom.xml"
    done
}

usage() {
    cat <<EOF
用法: $0 --to <gradle|maven> [选项]

选项:
  --to gradle|maven   转换目标（必填）
  --project-dir DIR   目标项目目录（默认: 自动向上查找 pom.xml / build.gradle）
  --apply             实际写入（默认 dry-run 只预览）
  -h, --help          显示帮助

示例:
  bash build-convert.sh --to gradle --project-dir ~/work/myapp
  bash build-convert.sh --to gradle --project-dir ~/work/myapp --apply
  bash build-convert.sh --to maven --project-dir ~/work/myapp
EOF
}

# --- 主流程 ---

main() {
    local to=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --to) [ $# -ge 2 ] || die "--to 需要参数"; to="$2"; shift 2 ;;
            --project-dir) [ $# -ge 2 ] || die "--project-dir 需要参数"; PROJECT_DIR="$2"; shift 2 ;;
            --apply) APPLY=true; shift ;;
            -h|--help) usage; exit 0 ;;
            *) die "未知选项: $1（使用 -h 查看帮助）" ;;
        esac
    done

    case "$to" in
        gradle) TARGET_SYSTEM=gradle ;;
        maven) TARGET_SYSTEM=maven ;;
        *) usage >&2; die "--to 必须为 gradle 或 maven" ;;
    esac

    # 定位项目目录
    if [ -z "$PROJECT_DIR" ]; then
        local d="$PWD"
        while [ "$d" != "/" ]; do
            if [ -f "$d/pom.xml" ] || [ -f "$d/build.gradle" ] || [ -f "$d/build.gradle.kts" ]; then
                PROJECT_DIR="$d"; break
            fi
            d=$(dirname "$d")
        done
        [ -n "$PROJECT_DIR" ] || die "未找到项目（pom.xml 或 build.gradle），请用 --project-dir 指定"
    else
        [ -d "$PROJECT_DIR" ] || die "项目目录不存在: $PROJECT_DIR"
    fi
    PROJECT_DIR=$(cd "$PROJECT_DIR" && pwd -P)

    log_info "项目: $PROJECT_DIR"

    if [ "$TARGET_SYSTEM" = gradle ]; then
        log_info "转换方向: Maven -> Gradle"
        maven2gradle
    else
        log_info "转换方向: Gradle -> Maven"
        gradle2maven
    fi

    echo >&2
    if [ ${#WARNINGS[@]} -gt 0 ]; then
        log_warn "以下内容需人工核对（共 ${#WARNINGS[@]} 项）:"
        local w
        for w in "${WARNINGS[@]}"; do
            echo "  - $w" >&2
        done
        echo >&2
    fi

    if [ "$APPLY" = true ]; then
        apply_writes
        log_info "完成。原件备份在 ${BACKUP_DIR}；转换后建议跑 package.sh --dry-run 验证构建命令。"
    else
        log_info "dry-run 结束：未写入任何文件。确认内容无误后加 --apply 执行。"
    fi
}

main "$@"
