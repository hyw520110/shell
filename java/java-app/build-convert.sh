#!/usr/bin/env bash

# build-convert.sh — Maven <-> Gradle 构建文件转换与清理工具（纯 Bash，无 Python）
#
# 用法:
#   转换: bash build-convert.sh -t gradle [-p DIR] [--dry-run] [--force]
#   清理: bash build-convert.sh --clean gradle|maven [-p DIR] [--dry-run]
#
# 转换：自动刷新未手改的生成文件；相同内容跳过；强制覆盖冲突时在原文件旁备份。
# 清理：仅当项目同时存在 Maven 与 Gradle 两套构建文件时才允许清理（需确认）；
#       只有一套构建文件时拒绝，防止删除唯一构建入口。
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
DRY_RUN=false
FORCE=false
CLEAN_TARGET=""
WARNINGS=()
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

# 剥离顶层 <parent>...</parent> 块（避免坐标误取到 parent）
strip_xml_parent_block() {
    awk '
    BEGIN { in_parent = 0 }
    {
        line = $0
        out = ""
        while (length(line) > 0) {
            if (!in_parent) {
                s = index(line, "<parent")
                if (s > 0) {
                    out = out substr(line, 1, s - 1)
                    line = substr(line, s)
                    e = index(line, "</parent>")
                    if (e > 0) {
                        line = substr(line, e + 9)
                        in_parent = 0
                    } else {
                        in_parent = 1
                        line = ""
                    }
                } else {
                    out = out line
                    line = ""
                }
            } else {
                e = index(line, "</parent>")
                if (e > 0) {
                    line = substr(line, e + 9)
                    in_parent = 0
                } else {
                    line = ""
                }
            }
        }
        print out
    }'
}

pom_project_field() { # $1=pom 文件 $2=标签（只取项目自身坐标区）
    [ -f "$1" ] || return 0
    # 自身坐标只可能出现在 <dependencies>/<dependencyManagement>/<build>/<profiles> 之前；
    # 不截断时 sed 会把依赖块里首个 <groupId>/<version> 误当成项目坐标。
    strip_xml_comments "$1" | strip_xml_parent_block \
        | awk '/<dependencies[ >]/ || /<dependencyManagement[ >]/ || /<build[ >]/ || /<profiles[ >]/ { exit } { print }' \
        | sed -n "s/.*<$2>\\([^<]*\\)<\\/$2>.*/\\1/p" | head -1
}

pom_parent_field() { # $1=pom 文件 $2=标签（仅读 parent 块）
    [ -f "$1" ] || return 0
    strip_xml_comments "$1" | awk -v tag="$2" '
        /<parent[ >]/ { in_parent=1 }
        in_parent && $0 ~ "<" tag ">" {
            line=$0
            sub(".*<" tag ">", "", line)
            sub("</" tag ">.*", "", line)
            print line
            exit
        }
        /<\/parent>/ { in_parent=0 }
    ' | head -1
}

pom_field() { # $1=pom 文件 $2=标签
    [ -f "$1" ] || return 0
    strip_xml_comments "$1" | sed -n "s/.*<$2>\([^<]*\)<\/$2>.*/\1/p" | head -1
}

# 解析 pom 依赖：<dependency> 块逐行输出 groupId|artifactId|version|scope|exclusions|classifier
pom_dependencies() {
    local pom=$1
    [ -f "$pom" ] || return 0
    strip_xml_comments "$pom" | awk '
        BEGIN { RS="<"; FS=">"; in_dep=0; in_dm=0; in_ex=0; g=""; a=""; v=""; s=""; ex=""; c="" }
        $1=="dependencyManagement" { in_dm=1; next }
        $1=="/dependencyManagement" { in_dm=0; next }
        in_dm { next }
        $1=="dependency" { in_dep=1; g=""; a=""; v=""; s=""; ex=""; c=""; in_ex=0; next }
        $1=="/dependency" { if (in_dep && a != "") print g "|" a "|" v "|" s "|" ex "|" c; in_dep=0; next }
        $1=="exclusions" { in_ex=1; next }
        $1=="/exclusions" { in_ex=0; next }
        in_dep && !in_ex && $1=="groupId" { g=$2 }
        in_dep && !in_ex && $1=="artifactId" { a=$2 }
        in_dep && !in_ex && $1=="version" { v=$2 }
        in_dep && !in_ex && $1=="scope" { s=$2 }
        in_dep && !in_ex && $1=="classifier" { c=$2 }
        in_dep && in_ex && $1=="groupId" { ex = ex (ex==""?"":" ") $2 ":" }
        in_dep && in_ex && $1=="artifactId" { ex = ex $2 }
    '
}

# Maven 默认主资源目录的简单排除规则；复杂资源布局拒绝猜测。
pom_main_resource_excludes() {
    strip_xml_comments "$1" | awk '
        BEGIN { RS="<"; FS=">" }
        $1=="build" { build=1; next }
        $1=="/build" { build=0; next }
        build && $1=="resources" { resources=1; next }
        $1=="/resources" { resources=0; next }
        resources && $1=="resource" { count++; next }
        resources && $1=="directory" && $2!="src/main/resources" { unsupported=1 }
        resources && ($1=="include" || $1=="targetPath" || ($1=="filtering" && $2=="true")) { unsupported=1 }
        resources && $1=="exclude" { exclusions=exclusions $2 "\n" }
        END { if (count>1 || unsupported) print "!unsupported"; else printf "%s", exclusions }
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

pom_property_value() { # $1=pom $2=key
    local pom=$1 key=$2
    [ -f "$pom" ] || return 0
    pom_properties "$pom" | awk -F= -v k="$key" '$1==k {print substr($0, index($0,$2)); exit}'
}

# 解析 <dependencyManagement> 显式管理的版本：输出 groupId:artifactId=version（展开 ${prop} 属性）
pom_managed_versions() {
    local pom=$1 props
    [ -f "$pom" ] || return 0
    props=$(pom_properties "$pom")
    strip_xml_comments "$pom" | awk '
        BEGIN { RS="<"; FS=">"; in_dm=0; in_dep=0; g=""; a=""; v="" }
        $1=="dependencyManagement" { in_dm=1; next }
        $1=="/dependencyManagement" { in_dm=0; next }
        in_dm && $1=="dependency" { in_dep=1; g=""; a=""; v=""; next }
        in_dm && $1=="/dependency" { if (in_dep && g!="" && a!="" && v!="") print g ":" a "=" v; in_dep=0; next }
        in_dm && in_dep && $1=="groupId" { g=$2 }
        in_dm && in_dep && $1=="artifactId" { a=$2 }
        in_dm && in_dep && $1=="version" { v=$2 }
    ' | while IFS='=' read -r key val; do
        local p pv
        while [[ "$val" =~ \$\{([^}]+)\} ]]; do
            p="${BASH_REMATCH[1]}"
            pv=$(printf '%s\n' "$props" | awk -F= -v k="$p" '$1==k {print substr($0, index($0,"=")+1); exit}')
            [ -n "$pv" ] || break
            val="${val/\$\{$p\}/$pv}"
        done
        printf '%s=%s\n' "$key" "$val"
    done
}

managed_version_lookup() { # $1=managed map $2=groupId $3=artifactId
    printf '%s\n' "$1" | awk -F= -v k="$2:$3" '$1==k {print substr($0, index($0,"=")+1); exit}'
}

# 本地 Spring Boot BOM 属性（尽力而为；用于推断带 classifier 依赖的版本）
spring_boot_bom_props() { # $1=boot_ver
    local bom="$HOME/.m2/repository/org/springframework/boot/spring-boot-dependencies/$1/spring-boot-dependencies-$1.pom"
    [ -f "$bom" ] || return 0
    strip_xml_comments "$bom" | awk '
        BEGIN { RS="<"; FS=">"; in_prop=0 }
        $1=="properties" { in_prop=1; next }
        $1=="/properties" { in_prop=0; next }
        in_prop && $1 != "" && $1 != "/properties" { print $1 "=" $2 }
    '
}

bom_version_for_group() { # $1=groupId $2=boot_ver；按 group 末段.version 匹配 BOM 属性
    [ -n "$2" ] || return 0
    local prop="${1##*.}.version"
    spring_boot_bom_props "$2" | awk -F= -v k="$prop" '$1==k {print substr($0, index($0,"=")+1); exit}'
}

# 根 pom 与 Spring Boot BOM 同名但值不同的 *.version 属性：导入 BOM 时需用 bomProperty 覆盖，
# 否则 Gradle 的 platform 按最高版本胜出会升级依赖，与 Maven dependencyManagement 语义不等价。
bom_property_overrides() { # $1=root_pom $2=boot_ver；输出 key=value
    local root_pom=$1 boot_ver=$2 bom_props root_props
    [ -n "$boot_ver" ] || return 0
    bom_props=$(spring_boot_bom_props "$boot_ver")
    [ -n "$bom_props" ] || return 0
    root_props=$(pom_properties "$root_pom")
    while IFS='=' read -r key val; do
        case "$key" in *.version) ;; *) continue ;; esac
        local bv
        bv=$(printf '%s\n' "$bom_props" | awk -F= -v k="$key" '$1==k {print substr($0, index($0,"=")+1); exit}')
        [ -n "$bv" ] && [ "$bv" != "$val" ] && printf '%s=%s\n' "$key" "$val"
    done <<< "$root_props"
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

    local group artifact version packaging parent_gid parent_artifact managed_versions managed_count bom_overrides
    # 根 pom dependencyManagement 显式版本需映射到 Gradle 坐标，否则 Gradle 无版本可解析
    managed_versions=$(pom_managed_versions "$root_pom")
    managed_count=$(printf '%s\n' "$managed_versions" | grep -c '=' || true)
    # 根 pom 覆盖 BOM 同名属性时，导入 BOM 需用 bomProperty 覆盖，保持 Maven 依赖版本语义
    bom_overrides=$(bom_property_overrides "$root_pom" "$(pom_parent_field "$root_pom" version)")
    group=$(pom_project_field "$root_pom" groupId)
    artifact=$(pom_project_field "$root_pom" artifactId)
    version=$(pom_project_field "$root_pom" version)
    packaging=$(pom_project_field "$root_pom" packaging)
    parent_gid=$(pom_parent_field "$root_pom" groupId)
    parent_artifact=$(pom_parent_field "$root_pom" artifactId)
    [ -n "$packaging" ] || packaging=jar

    # 坐标继承：自身缺失时从 parent 解析（parent 在项目内时）
    if [ -z "$group" ] || [ -z "$version" ]; then
        local parent_rel
        parent_rel=$(strip_xml_comments "$root_pom" | sed -n "s/.*<relativePath>\\([^<]*\\)<\\/relativePath>.*/\\1/p" | head -1)
        [ -n "$parent_rel" ] || parent_rel=../pom.xml
        local parent_pom="$PROJECT_DIR/$parent_rel"
        case "$parent_pom" in
            "$PROJECT_DIR"/*) ;;
            *) parent_pom="";;
        esac
        if [ -z "$group" ] && [ -f "$parent_pom" ]; then group=$(pom_project_field "$parent_pom" groupId); fi
        if [ -z "$version" ] && [ -f "$parent_pom" ]; then version=$(pom_project_field "$parent_pom" version); fi
    fi
    [ -z "$group" ] && group="$parent_gid"
    [ -z "$version" ] && version=$(pom_parent_field "$root_pom" version)
    [ -n "$artifact" ] || die "根 pom 缺少 artifactId"
    [ -n "$group" ]   || { WARNINGS+=("根 pom groupId 缺失且 parent 不可解析，需人工填写"); group="GROUP_ID_TODO"; }
    [ -n "$version" ] || { WARNINGS+=("根 pom version 缺失且 parent 不可解析，需人工填写"); version="0.0.1-SNAPSHOT"; }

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
    local mod rel m pom_abs internal_coordinates="" mod_a mod_g
    while IFS= read -r mod; do
        [ -n "$mod" ] || continue
        pom_abs="$PROJECT_DIR/$mod/pom.xml"
        if [ -f "$pom_abs" ]; then
            pom_list+=("$pom_abs")
            mod_a=$(pom_project_field "$pom_abs" artifactId)
            mod_g=$(pom_project_field "$pom_abs" groupId)
            internal_coordinates+="${mod_g:-$group}|${mod_a:-$mod}|$mod"$'\n'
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

    # settings.gradle（project name 优先用项目自身 artifactId；与外部 parent 同名时回退到目录名）
    local project_name="$artifact"
    if [ -n "$parent_artifact" ] && [ "$artifact" = "$parent_artifact" ]; then
        project_name="$(basename "$PROJECT_DIR")"
        WARNINGS+=("根 pom artifactId 与 parent 相同（${artifact}），settings.gradle 的 rootProject.name 已改为目录名 '$project_name'；如需其他名称请手动调整")
    fi
    local settings_content=""
    if pom_has_plugin "$root_pom" spring-boot-maven-plugin || grep -q "spring-boot" "$root_pom" 2>/dev/null; then
        settings_content+="pluginManagement {\n    repositories {\n        mavenLocal()\n        mavenCentral()\n        gradlePluginPortal()\n    }\n}\n\n"
    fi
    settings_content+="rootProject.name = '$project_name'\n"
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
            m_artifact=$(pom_project_field "$pom_abs" artifactId)
            [ -n "$m_artifact" ] || m_artifact=$(basename "$mod_rel")
            local m_group2
            m_group2=$(pom_project_field "$pom_abs" groupId)
            [ -n "$m_group2" ] && m_group="$m_group2"
            local m_version2
            m_version2=$(pom_project_field "$pom_abs" version)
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

        local is_aggregator=false
        local m_packaging
        m_packaging=$(pom_project_field "$pom_abs" packaging)
        [ -z "$m_packaging" ] && [ "$pom_abs" = "$root_pom" ] && m_packaging="$packaging"
        [ "$m_packaging" = "pom" ] && is_aggregator=true

        local boot_ver=""
        boot_ver=$(pom_parent_field "$root_pom" version)
        [ -n "$boot_ver" ] || boot_ver=$(pom_property_value "$pom_abs" "spring-boot.version")

        local content="plugins {\n"
        if [ "$is_aggregator" = true ]; then
            content+="    id 'base'\n"
        else
            content+="    id 'java-library'\n"
            # Maven 语义的 BOM 导入：避免 Gradle 原生 platform 的最高版本升级破坏根 pom 版本覆盖
            content+="    id 'io.spring.dependency-management' version '1.1.7'\n"
        fi
        # 不打 fatjar：不把 spring-boot-maven-plugin 映射为 org.springframework.boot/bootJar
        content+="}\n\n"
        content+="group = '$m_group'\nversion = '$m_version'\nlayout.buildDirectory = file('target')\n"
        if [ "$is_aggregator" != true ]; then
            [ -n "$m_java" ] && content+="java {\n    sourceCompatibility = '${m_java}'\n    targetCompatibility = '${m_java}'\n}\n\n"
            [ -n "$m_java" ] || WARNINGS+=("${mod_rel:-root}：未解析到 java.version/maven.compiler.source，需人工设置 sourceCompatibility")
            if [ "$parent_artifact" = spring-boot-starter-parent ]; then
                content+="tasks.withType(JavaCompile).configureEach {\n    options.encoding = 'UTF-8'\n    options.compilerArgs += ['-parameters']\n}\n\n"
            fi
            content+="test {\n    useJUnitPlatform()\n    systemProperty 'java.awt.headless', 'true'\n}\n\n"
            local exclusion resource_excludes
            resource_excludes=$(pom_main_resource_excludes "$pom_abs")
            if [ "$resource_excludes" = '!unsupported' ]; then
                WARNINGS+=("${mod_rel:-root}：复杂 Maven resources 配置未转换，需人工核对")
            elif [ -n "$resource_excludes" ]; then
                content+="processResources {\n"
                while IFS= read -r exclusion; do
                    if [[ "$exclusion" =~ ^[a-zA-Z0-9_./*?+-]+$ ]]; then content+="    exclude '$exclusion'\n"; else WARNINGS+=("不支持的资源排除表达式: $exclusion"); fi
                done <<< "$resource_excludes"
                content+="}\n\n"
            fi
        fi
        content+="\nrepositories {\n    mavenLocal()\n    mavenCentral()\n}\n\n"
        local bk bv
        if [ "$is_aggregator" != true ] && [ -n "$boot_ver" ] && [ "$parent_artifact" = "spring-boot-starter-parent" ]; then
            content+="dependencyManagement {\n    imports {\n        mavenBom(\"org.springframework.boot:spring-boot-dependencies:${boot_ver}\") {\n"
            while IFS='=' read -r bk bv; do
                [ -n "$bk" ] || continue
                content+="            bomProperty '$bk', '$bv'\n"
            done <<< "$bom_overrides"
            content+="        }\n    }\n}\n\n"
        fi

        # dependencyManagement 显式版本已映射；其余依赖版本由 Spring Boot BOM 解析
        if [ "$pom_abs" = "$root_pom" ] && strip_xml_comments "$root_pom" | grep -q "<dependencyManagement>"; then
            if [ -z "$boot_ver" ] || [ "$parent_artifact" != "spring-boot-starter-parent" ]; then
                WARNINGS+=("已映射 ${managed_count} 个显式版本，但未识别到 Spring Boot parent BOM，需人工核对剩余依赖版本")
            fi
        fi

        # 依赖 scope 映射
        if [ "$is_aggregator" != true ]; then
            content+="dependencies {\n"
            local dep_line g a v s ex c mapped dep_notation
            local has_lombok=false lombok_ver has_junit=false has_engine=false has_launcher=false has_boot_test=false junit_ver
            while IFS='|' read -r g a v s ex c; do
                [ -n "$a" ] || continue
                case "$g:$a:$s" in
                    org.junit.jupiter:junit-jupiter-api:test|org.junit.jupiter:junit-jupiter-params:test) has_junit=true ;;
                    org.junit.jupiter:junit-jupiter:test|org.junit.jupiter:junit-jupiter-engine:test) has_junit=true; has_engine=true ;;
                    org.junit.platform:junit-platform-launcher:test) has_launcher=true ;;
                    org.springframework.boot:spring-boot-starter-test:test) has_boot_test=true ;;
                esac
                case "$s" in
                    test) mapped="testImplementation" ;;
                    provided) mapped="compileOnly" ;;
                    runtime) mapped="runtimeOnly" ;;
                    system) WARNINGS+=("system scope 依赖已跳过（需人工核对）: $g:$a"); continue ;;
                    api) mapped="api" ;;
                    # Maven compile scope 对下游模块传递；Gradle implementation 不传递，故用 api
                    *) mapped="api" ;;
                esac
                # 内部模块依赖（groupId+artifactId 匹配本项目模块）转为 project()
                local is_internal=false mod mod_a mod_g
                while IFS='|' read -r mod_g mod_a mod; do
                    [ -n "$mod" ] || continue
                    if [ "$a" = "$mod_a" ] && [ "$g" = "$mod_g" ]; then
                        dep_notation="project(':$mod')"
                        is_internal=true
                        break
                    fi
                done <<< "$internal_coordinates"

                if [ "$is_internal" = true ]; then
                    content+="    $mapped $dep_notation\n"
                    continue
                fi

                [ "$a" = "lombok" ] && has_lombok=true

                # 无显式版本时查根 pom dependencyManagement；带 classifier 的依赖
                # Gradle 必须显式给版本，尝试从本地 Spring Boot BOM 属性推断。
                [ -n "$v" ] || v=$(managed_version_lookup "$managed_versions" "$g" "$a")
                if [ -n "$c" ] && [ -z "$v" ]; then
                    v=$(bom_version_for_group "$g" "$boot_ver")
                    [ -n "$v" ] || WARNINGS+=("classifier 依赖无法推断版本，需人工补全: $g:$a:$c")
                fi

                if [ -n "$ex" ]; then
                    content+="    $mapped('$g:$a${v:+:$v}${c:+:$c}') {\n"
                    local ex_pair
                    for ex_pair in $ex; do
                        content+="        exclude group: '${ex_pair%:*}', module: '${ex_pair#*:}'\n"
                    done
                    content+="    }\n"
                else
                    content+="    $mapped '$g:$a${v:+:$v}${c:+:$c}'\n"
                fi
            done < <(pom_dependencies "$pom_abs")
            if [ "$has_lombok" = true ]; then
                lombok_ver=$(managed_version_lookup "$managed_versions" "org.projectlombok" "lombok")
                content+="    annotationProcessor 'org.projectlombok:lombok${lombok_ver:+:$lombok_ver}'\n"
                content+="    testCompileOnly 'org.projectlombok:lombok${lombok_ver:+:$lombok_ver}'\n"
                content+="    testAnnotationProcessor 'org.projectlombok:lombok${lombok_ver:+:$lombok_ver}'\n"
            fi
            local launcher_ver
            launcher_ver=$(managed_version_lookup "$managed_versions" "org.junit.platform" "junit-platform-launcher")
            if [ "$has_junit" = true ] && [ "$has_engine" = false ] && [ "$has_boot_test" = false ]; then
                junit_ver=$(managed_version_lookup "$managed_versions" "org.junit.jupiter" "junit-jupiter-engine")
                [ -n "$junit_ver" ] || junit_ver=$(managed_version_lookup "$managed_versions" "org.junit.jupiter" "junit-jupiter-api")
                if [ -n "$junit_ver" ] || [ "$parent_artifact" = spring-boot-starter-parent ]; then
                    content+="    testRuntimeOnly 'org.junit.jupiter:junit-jupiter-engine${junit_ver:+:$junit_ver}'\n"
                else
                    WARNINGS+=("${mod_rel:-root}：JUnit Engine 版本无法推断，需人工配置")
                fi
            fi
            if [ "$has_launcher" = false ] && { [ "$has_junit" = true ] || [ "$has_boot_test" = true ]; }; then
                if [ -n "$launcher_ver" ] || [ "$parent_artifact" = spring-boot-starter-parent ]; then
                    content+="    testRuntimeOnly 'org.junit.platform:junit-platform-launcher${launcher_ver:+:$launcher_ver}'\n"
                else
                    WARNINGS+=("${mod_rel:-root}：JUnit Platform Launcher 版本无法推断，需人工配置")
                fi
            fi
            content+="}\n"
        fi

        # finalName / mainClass：对齐 maven-jar-plugin(addClasspath, classpathPrefix=lib/)
        # 与 maven-dependency-plugin:copy-dependencies，产出普通 jar + lib 依赖，不打 fatjar
        local final_name main_class
        final_name=$(strip_xml_comments "$pom_abs" | sed -n "s/.*<finalName>\\([^<]*\\)<\\/finalName>.*/\\1/p" | head -1)
        main_class=$(strip_xml_comments "$pom_abs" | sed -n "s/.*<mainClass>\\([^<]*\\)<\\/mainClass>.*/\\1/p" | head -1)
        if [ -n "$main_class" ]; then
            content+="\njar {\n    manifest {\n        attributes 'Main-Class': '$main_class',\n"
            content+="                   'Class-Path': provider { configurations.runtimeClasspath.collect { '../lib/' + it.name }.join(' ') }\n"
            content+="    }\n}\n\n"
            content+="tasks.register('copyRuntimeDeps', Sync) {\n    from(configurations.runtimeClasspath)\n    into(layout.buildDirectory.dir('lib'))\n}\njar.finalizedBy 'copyRuntimeDeps'\n"
            [ -n "$final_name" ] && WARNINGS+=("${mod_rel:-root}：finalName 未映射，请按需配置 jar.archiveFileName")
        fi

        emit_file "$gradle_file" "$content" "$mod_rel"
    done

    log_info "已映射根 pom dependencyManagement 的 ${managed_count} 个显式版本到 Gradle 坐标"

    # 不支持项告警
    pom_has_plugin "$root_pom" maven-assembly-plugin && WARNINGS+=("assembly 描述符无 Gradle 等价物，需人工迁移（或改用 application/shadow 插件）") || true
    pom_has_plugin "$root_pom" flatten-maven-plugin && WARNINGS+=("flatten-maven-plugin 无 Gradle 等价物，需人工核对版本管理策略") || true
    pom_has_plugin "$root_pom" duplicate-finder-maven-plugin && WARNINGS+=("duplicate-finder-maven-plugin 的重复类及资源规则需在 Gradle check 中单独配置") || true
    if strip_xml_comments "$root_pom" | grep -q "<profile>"; then WARNINGS+=("POM <profiles> 未转换，需人工迁移到 Gradle（环境/依赖差异）"); fi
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

    local modules_xml="" m
    for m in "${modules[@]+"${modules[@]}"}"; do
        [ -f "$PROJECT_DIR/$m/build.gradle" ] && modules_xml+="        <module>$m</module>"$'\n'
    done
    emit_file "$PROJECT_DIR/pom.xml" "$(build_pom_xml "$artifact" "$group" "$version" "$pom_deps" "$build_plugins" "$java_source" "$modules_xml")"
    MODULE_COUNT=1

    # 子模块 pom
    local m
    # bash 3.2 + set -u 下空数组展开会报 unbound, 用 + 形式兼容
    for m in "${modules[@]+"${modules[@]}"}"; do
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

build_pom_xml() { # artifact group version deps plugins java_source modules
    local artifact=$1 group=$2 version=$3 deps=$4 plugins=$5 java_source=$6 modules=${7:-} packaging=jar
    [ -z "$modules" ] || packaging=pom
    local xml="<?xml version=\"1.0\" encoding=\"UTF-8\"?>
<project xmlns=\"http://maven.apache.org/POM/4.0.0\">
    <modelVersion>4.0.0</modelVersion>
    <groupId>$group</groupId>
    <artifactId>$artifact</artifactId>
    <version>$version</version>
    <packaging>$packaging</packaging>

    <properties>
        <java.version>${java_source:-17}</java.version>
    </properties>

    <dependencies>
${deps}
    </dependencies>
"
    if [ -n "$modules" ]; then
        xml+="
    <modules>
$modules    </modules>
"
    fi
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

# --- 输出与落盘 ---

FILE_PATHS=()
FILE_CONTENTS=()

emit_file() { # $1=路径 $2=内容 $3=显示名（默认相对路径）
    local path=$1 content=$2
    local name=${3:-${path#$PROJECT_DIR/}}
    if [ "$DRY_RUN" = true ]; then
        echo "--- $name ---" >&2
        printf '%b' "$content" >&2
        echo >&2
    fi
    FILE_PATHS+=("$path")
    FILE_CONTENTS+=("$content")
}

sha256_stream() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum | awk '{print $1}'
    else
        shasum -a 256 | awk '{print $1}'
    fi
}

# 标记记录生成来源与内容指纹；Gradle 手工附加区放在生成结束标记之后。
generated_meta() {
    local path="$1" line pattern
    [ -f "$path" ] && [ ! -L "$path" ] || return 1
    if [[ "$path" = */pom.xml ]]; then
        line=$(sed -n '2p' "$path")
        pattern='^<!-- build-convert: source=(gradle) sha256=([0-9a-f]{64}) -->$'
    else
        line=$(sed -n '1p' "$path")
        pattern='^// build-convert: source=(maven) sha256=([0-9a-f]{64})$'
    fi
    [[ "$line" =~ $pattern ]] || return 1
    printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
}

generated_unchanged() {
    local path="$1" meta actual
    meta=$(generated_meta "$path") || return 1
    if [[ "$path" = */pom.xml ]]; then
        actual=$(sed '2d' "$path" | sha256_stream) || return 1
    else
        [ "$(grep -Fxc '// build-convert: end' "$path" || true)" = 1 ] || return 1
        actual=$(awk 'NR==1 {next} $0=="// build-convert: end" {exit} {print}' "$path" | sha256_stream) || return 1
    fi
    [ "$actual" = "${meta#* }" ]
}

render_generated() {
    local path="$1" content="$2" digest
    digest=$(printf '%b\n' "$content" | sha256_stream) || return 1
    if [[ "$path" = */pom.xml ]]; then
        printf '%b\n' "$content" | awk -v d="$digest" 'NR==1 {print; print "<!-- build-convert: source=gradle sha256=" d " -->"; next} {print}'
    else
        printf '// build-convert: source=maven sha256=%s\n' "$digest"
        printf '%b\n' "$content"
        printf '// build-convert: end\n'
        # 仅保留边界明确的自定义附加区；不尝试猜测生成块内的手工修改。
        if generated_meta "$path" >/dev/null && [ "$(grep -Fxc '// build-convert: end' "$path" || true)" = 1 ]; then
            awk 'found {print; next} $0=="// build-convert: end" {found=1}' "$path"
        fi
    fi
}

apply_writes() {
    local i path name written=0 blocked=0 unchanged=0 planned=()
    for i in "${FILE_PATHS[@]+"${!FILE_PATHS[@]}"}"; do
        path="${FILE_PATHS[$i]}"
        name="${path#$PROJECT_DIR/}"
        [ ! -L "$path" ] || die "拒绝覆盖符号链接: $name"
        if [ -f "$path" ] && cmp -s "$path" <(render_generated "$path" "${FILE_CONTENTS[$i]}"); then
            unchanged=$((unchanged + 1))
            continue
        fi
        if [ -e "$path" ] && { [ ! -f "$path" ] || { [ "$FORCE" != true ] && ! generated_unchanged "$path"; }; }; then
            log_warn "目标文件未标记或生成块已手改，保护: $name"
            blocked=$((blocked + 1))
            continue
        fi
        planned+=("$i")
    done
    [ "$blocked" -eq 0 ] || die "有 ${blocked} 个受保护文件；未写入任何文件。确认可覆盖后使用 --force"
    local rendered backup suffix
    for i in "${planned[@]+"${planned[@]}"}"; do
        path="${FILE_PATHS[$i]}"
        name="${path#$PROJECT_DIR/}"
        # 先渲染到内存，避免截断旧文件后无法读取其手工附加区。
        rendered=$(render_generated "$path" "${FILE_CONTENTS[$i]}" && printf '\001')
        rendered=${rendered%$'\001'}
        # 只有明确强制覆盖无法安全更新的文件时才备份；不创建备份目录、不覆盖旧备份。
        if [ -f "$path" ] && [ "$FORCE" = true ] && ! generated_unchanged "$path"; then
            backup="$path.bak"
            suffix=1
            while [ -e "$backup" ] || [ -L "$backup" ]; do
                backup="$path.bak.$suffix"
                suffix=$((suffix + 1))
            done
            cp -p "$path" "$backup" || die "备份失败，未覆盖: $name"
            log_info "已备份: ${backup#$PROJECT_DIR/}"
        fi
        mkdir -p "$(dirname "$path")"
        printf '%s' "$rendered" > "$path"
        written=$((written + 1))
        log_info "已写入: $name"
    done
    log_info "转换结果: 更新 $written 个，内容未变 $unchanged 个"
}

# --- 清理构建系统文件（--clean） ---

# 收集某构建系统的文件（根 + 子模块），删除调用方负责
collect_build_files() { # $1=gradle|maven；输出相对路径列表
    local system=$1 rel d pom gradle
    case "$system" in
        gradle)
            [ -f "$PROJECT_DIR/build.gradle" ] && echo "build.gradle"
            [ -f "$PROJECT_DIR/build.gradle.kts" ] && echo "build.gradle.kts"
            [ -f "$PROJECT_DIR/settings.gradle" ] && echo "settings.gradle"
            [ -f "$PROJECT_DIR/settings.gradle.kts" ] && echo "settings.gradle.kts"
            [ -f "$PROJECT_DIR/gradlew" ] && echo "gradlew"
            [ -f "$PROJECT_DIR/gradlew.bat" ] && echo "gradlew.bat"
            [ -d "$PROJECT_DIR/gradle" ] && echo "gradle/"
            while IFS= read -r rel; do
                [ -n "$rel" ] || continue
                gradle="${PROJECT_DIR}/${rel}/build.gradle"
                [ -f "$gradle" ] || gradle="${PROJECT_DIR}/${rel}/build.gradle.kts"
                [ -f "$gradle" ] && echo "${rel}/build.gradle"
            done < <(root_modules)
            ;;
        maven)
            [ -f "$PROJECT_DIR/pom.xml" ] && echo "pom.xml"
            while IFS= read -r rel; do
                [ -n "$rel" ] || continue
                [ -f "$PROJECT_DIR/$rel/pom.xml" ] && echo "${rel}/pom.xml"
            done < <(root_modules)
            ;;
    esac
}

clean_build() {
    local system=$1 files=() f rel
    files=($(collect_build_files "$system" || true))
    [ ${#files[@]} -gt 0 ] || die "未找到 $system 构建文件"

    # 安全规则：两套构建系统并存才允许清理；只有一套时拒绝（会删掉唯一构建入口）
    local other system_label
    case "$system" in
        gradle) system_label="Gradle"; other="maven" ;;
        maven)  system_label="Maven";  other="gradle" ;;
    esac
    local other_files=()
    other_files=($(collect_build_files "$other" || true))
    if [ ${#other_files[@]} -eq 0 ]; then
        die "项目只有 $system_label 一套构建文件（${files[*]}），清理会删除唯一构建入口；拒绝执行"
    fi
    log_info "检测到双构建系统并存：$system_label 与 ${other}（清理安全）"
    log_info "将删除 $system_label 文件：${files[*]}"
    if [ "$DRY_RUN" != true ]; then
        read -r -p "$(echo -e "${RED}确认删除 ${system_label} 构建文件？(y/N)${NC} ")" ans
        [[ "$ans" =~ ^[Yy]$ ]] || die "已取消"
    fi
    for f in "${files[@]}"; do
        if [ "$DRY_RUN" = true ]; then
            log_info "[dry-run] 将删除: $f"
        else
            rm -rf "${PROJECT_DIR}/$f" && log_info "已删除: $f"
        fi
    done
}

usage() {
    cat <<EOF
用法: $0 [-t <gradle|maven>] [选项]

选项:
  -t, --to <gradle|maven>     转换目标（可选；不指定时自动判断）
  -p, --project-dir <DIR>    目标项目目录（默认: 自动向上查找 pom.xml / build.gradle）
  -n, --dry-run              仅预览，不写入（默认直接写入）
  -f, --force                显式覆盖无标记或生成块已手改的文件
  -c, --clean <gradle|maven> 删除指定构建系统的文件（gradle|maven）
  -h, --help                 显示帮助

说明:
  转换：未手改的生成块自动更新，相同内容不写入，保留 Gradle 结束标记之后的手工附加区。
        无标记或生成块已手改时拒绝本次写入，确认可覆盖后使用 --force（冲突文件同目录 .bak 备份）。
        仅转换构建配置，不自动下载或生成 Gradle Wrapper。
  清理：仅当项目同时存在 Maven 与 Gradle 两套构建文件时才允许清理并需确认；
        只有一套构建文件时拒绝（防止删除唯一构建入口）。

示例:
  bash build-convert.sh -p ~/work/myapp
  bash build-convert.sh -t gradle -p ~/work/myapp
  bash build-convert.sh -t maven -p ~/work/myapp --dry-run
  bash build-convert.sh --clean gradle -p ~/work/myapp
EOF
}

# --- 主流程 ---

has_pom() {
    [ -f "$PROJECT_DIR/pom.xml" ]
}

has_gradle() {
    [ -f "$PROJECT_DIR/build.gradle" ] || [ -f "$PROJECT_DIR/build.gradle.kts" ] \
        || [ -f "$PROJECT_DIR/settings.gradle" ] || [ -f "$PROJECT_DIR/settings.gradle.kts" ]
}

detect_target() {
    local pom=false gradle=false
    has_pom && pom=true
    has_gradle && gradle=true

    if [ "$pom" = true ] && [ "$gradle" = false ]; then
        echo gradle
        return 0
    fi
    if [ "$gradle" = true ] && [ "$pom" = false ]; then
        echo maven
        return 0
    fi
    if [ "$pom" = true ] && [ "$gradle" = true ]; then
        local pom_origin gradle_origin
        pom_origin=$(generated_meta "$PROJECT_DIR/pom.xml" || true)
        gradle_origin=$(generated_meta "$PROJECT_DIR/build.gradle" || generated_meta "$PROJECT_DIR/settings.gradle" || true)
        if [[ "$gradle_origin" = maven\ * ]] && [ -z "$pom_origin" ]; then echo gradle; return 0; fi
        if [[ "$pom_origin" = gradle\ * ]] && [ -z "$gradle_origin" ]; then echo maven; return 0; fi
        die "同时检测到 pom.xml 和 Gradle 构建文件，请用 -t/--to 指定转换方向"
    fi
    die "未检测到 pom.xml 或 Gradle 构建文件，请确认 --project-dir 是否正确"
}

main() {
    local to=""
    while [ $# -gt 0 ]; do
        case "$1" in
            -t|--to) [ $# -ge 2 ] || die "--to 需要参数"; to="$2"; shift 2 ;;
            -p|--project-dir) [ $# -ge 2 ] || die "--project-dir 需要参数"; PROJECT_DIR="$2"; shift 2 ;;
            -n|--dry-run) DRY_RUN=true; shift ;;
            -f|--force) FORCE=true; shift ;;
            -c|--clean) [ $# -ge 2 ] || die "--clean 需要参数（gradle 或 maven）"; CLEAN_TARGET="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *) die "未知选项: $1（使用 -h 查看帮助）" ;;
        esac
    done
    [ -n "$CLEAN_TARGET" ] || CLEAN_TARGET=""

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

    # --clean 模式：清理指定构建系统文件
    if [ -n "$CLEAN_TARGET" ]; then
        case "$CLEAN_TARGET" in
            gradle|maven) ;;
            *) usage >&2; die "--clean 必须为 gradle 或 maven" ;;
        esac
        log_info "项目: $PROJECT_DIR"
        log_info "清理方向: 删除 $CLEAN_TARGET 构建文件"
        clean_build "$CLEAN_TARGET"
        exit 0
    fi

    # 未指定 --to 时自动判断：有 pom 无 gradle -> 转 gradle；有 gradle 无 pom -> 转 maven
    if [ -z "$to" ]; then
        to=$(detect_target)
        log_info "未指定 --to，自动检测转换方向: $to"
    fi

    case "$to" in
        gradle) TARGET_SYSTEM=gradle ;;
        maven) TARGET_SYSTEM=maven ;;
        *) usage >&2; die "--to 必须为 gradle 或 maven" ;;
    esac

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

    if [ "$DRY_RUN" = true ]; then
        if [ "$TARGET_SYSTEM" = gradle ] && ! has_gradle; then
            log_warn "当前为 dry-run，未写入任何文件；目录下仍没有 Gradle 构建文件。"
        elif [ "$TARGET_SYSTEM" = maven ] && ! has_pom; then
            log_warn "当前为 dry-run，未写入任何文件；目录下仍没有 pom.xml。"
        else
            log_info "dry-run 结束：未写入任何文件。"
        fi
    else
        apply_writes
        if [ "$TARGET_SYSTEM" = gradle ] && ! has_gradle; then
            die "转换已执行但目录下仍未检测到 Gradle 构建文件，请检查输出与权限"
        fi
        if [ "$TARGET_SYSTEM" = maven ] && ! has_pom; then
            die "转换已执行但目录下仍未检测到 pom.xml，请检查输出与权限"
        fi
        log_info "完成。建议跑 package.sh --dry-run 验证构建命令。"
        if [ "$TARGET_SYSTEM" = gradle ] && [ ! -x "$PROJECT_DIR/gradlew" ] && ! command -v gradle >/dev/null 2>&1; then
            log_warn "未检测到 ./gradlew 或系统 gradle。可先安装 Gradle（如 brew install gradle），或在已安装 Gradle 的机器上执行 'gradle wrapper' 生成 wrapper 后再用 ./package.sh -b gradle 构建。"
        fi
    fi
}

main "$@"
