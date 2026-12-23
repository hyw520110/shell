#!/usr/bin/env bash
# 目录是分类与加载范围的唯一来源；菜单、解析器、校验和缓存共用。

tool_catalog_categories() {
    local dir="$1" path name number key title numbers="|" keys="|"
    [[ -d "$dir" ]] || { printf '工具目录不存在: %s\n' "$dir" >&2; return 1; }
    for path in "$dir"/*/; do
        [[ -d "$path" ]] || continue
        name="${path%/}"; name="${name##*/}"
        [[ "$name" == _* ]] && continue
        if [[ ! "$name" =~ ^([0-9][0-9])-([a-z][a-z0-9]*)-(.+)$ ]]; then
            printf '非法分类目录（应为 NN-key-中文名称）: %s\n' "$path" >&2
            return 1
        fi
        number="${BASH_REMATCH[1]}"; key="${BASH_REMATCH[2]}"; title="${BASH_REMATCH[3]}"
        if [[ "$numbers" == *"|$number|"* || "$keys" == *"|$key|"* ]]; then
            printf '分类编号或英文标识重复: %s\n' "$path" >&2
            return 1
        fi
        numbers+="$number|"; keys+="$key|"
        printf '%s\t%s\t%s\t%s\n' "$number" "$key" "$title" "${path%/}"
    done
}

tool_catalog_files() {
    local dir="$1" categories number key title path forms form_number form_key form_title form_path file
    categories=$(tool_catalog_categories "$dir") || return 1
    while IFS=$'\t' read -r number key title path; do
        [[ -n "$path" ]] || continue
        if [[ "$key" == agent ]]; then
            # Agent group: scan both the group's own top-level JSON AND its
            # subgroup .json files (original bug omitted the top-level agent
            # JSON files, dropping capy-class entries from the tool catalog).
            for file in "$path"/*.json; do
                [[ -f "$file" && "${file##*/}" != _* ]] && printf '%s\n' "$file"
            done
            forms=$(tool_catalog_categories "$path") || return 1
            while IFS=$'\t' read -r form_number form_key form_title form_path; do
                [[ -n "$form_path" ]] || continue
                for file in "$form_path"/*.json; do
                    [[ -f "$file" && "${file##*/}" != _* ]] && printf '%s\n' "$file"
                done
            done <<< "$forms"
        else
            for file in "$path"/*.json; do
                [[ -f "$file" && "${file##*/}" != _* ]] && printf '%s\n' "$file"
            done
        fi
    done <<< "$categories"
    return 0
}

# 只在存在对应脚本、且未显式配置命令时使用。不会执行探测脚本。
tool_script_command() {
    local id="$1" action="$2" script
    [[ "$id" =~ ^[a-zA-Z0-9_-]+$ && "$action" =~ ^(install|update|uninstall|status|start|stop|restart|logs)$ ]] || return 1
    script="${AI_HUB_SCRIPT_DIR:-$SCRIPT_DIR}/${id}/${id}.sh"
    [[ -f "$script" ]] || return 1
    printf 'bash %q %q\n' "$script" "$action"
}
