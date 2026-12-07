#!/usr/bin/env bash
# 在检出目录中定位唯一的 Java 构建入口。
set -euo pipefail

root=$(pwd -P)
if [[ -f "$root/pom.xml" && -f "$root/package.sh" ]]; then
    printf '%s\n' "$root"
    exit 0
fi

candidates=()
while IFS= read -r -d '' pom; do
    directory=${pom%/pom.xml}
    [[ -f "$directory/package.sh" ]] || continue
    candidates+=("$directory")
done < <(find "$root" -type d \( -name .git -o -name target -o -name node_modules -o -name .venv -o -name venv -o -name __pycache__ -o -name logs \) -prune -o -type f -name pom.xml -print0)

entries=()
for candidate in ${candidates[@]+"${candidates[@]}"}; do
    nested=false
    for parent in ${candidates[@]+"${candidates[@]}"}; do
        if [[ "$candidate" != "$parent" && "$candidate" == "$parent/"* ]]; then nested=true; break; fi
    done
    [[ "$nested" == true ]] || entries+=("$candidate")
done

if [[ ${#entries[@]} -ne 1 ]]; then
    printf '无法唯一确定 Java 构建入口，找到 %s 个候选目录\n' "${#entries[@]}" >&2
    for candidate in ${entries[@]+"${entries[@]}"}; do printf '  %s\n' "$candidate" >&2; done
    exit 1
fi
printf '%s\n' "${entries[0]}"
