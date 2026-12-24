#!/bin/bash
# druid数据源密码加密配置, 指定密码(参数1)或随机密码(不传参数时)
# jar 查找顺序: DRUID_JAR -> /opt/webapps -> ~/.m2/repository -> ~/.m2/.lemminx-maven
#               -> 在线镜像（默认阿里云 Maven 镜像，下载到 ~/.m2/repository）

set -e

dir=${DRUID_WEBAPPS_DIR:-/opt/webapps}
mvn_repo=${DRUID_LOCAL_REPO:-$HOME/.m2/repository}
lemminx_repo=${DRUID_LEMMINX_REPO:-$HOME/.m2/.lemminx-maven}
maven_mirror=${DRUID_MAVEN_MIRROR:-https://maven.aliyun.com/repository/public}

echo "usage:$0 [\$pwd]"

raw_pwd="${1:-}"
if [ -z "$raw_pwd" ]; then
    # macOS 默认 UTF-8 locale 下 tr 读取 /dev/urandom 会报 Illegal byte sequence
    raw_pwd=$(LC_ALL=C tr -dc 'A-Za-z0-9_' </dev/urandom | head -c 8)
    echo "random pwd:$raw_pwd"
fi

find_local_druid_jar() {
    local candidate=""
    # 优先使用显式指定的 jar
    if [ -n "${DRUID_JAR:-}" ] && [ -f "$DRUID_JAR" ]; then
        printf '%s\n' "$DRUID_JAR"
        return 0
    fi

    if [ -d "$dir" ]; then
        candidate=$(find "$dir" -name 'druid*.jar' -not -name '*-sources.jar' -not -path '*starter*' 2>/dev/null | head -n 1)
        if [ -n "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi

    # 先查 Maven 正式本地仓库，再查 IDE 的 LemMinX 缓存；取版本号最高的核心 jar
    local repo
    for repo in "$mvn_repo" "$lemminx_repo"; do
        if [ -d "$repo" ]; then
            candidate=$(find "$repo" -name 'druid-[0-9]*.jar' \
                -not -name '*-sources.jar' -not -name '*-javadoc.jar' \
                -not -path '*starter*' 2>/dev/null | sort -V | tail -n 1)
            if [ -n "$candidate" ]; then
                printf '%s\n' "$candidate"
                return 0
            fi
        fi
    done

    return 1
}

curl_fetch() {
    local url="$1" out="$2"
    if curl -fsSL --retry 2 --connect-timeout 20 --max-time 300 -o "$out" "$url" 2>/dev/null; then
        return 0
    fi
    # 环境变量代理可能指向未运行端口，绕过代理再试一次
    curl -fsSL --retry 2 --connect-timeout 20 --max-time 300 --noproxy '*' -o "$out" "$url" 2>/dev/null
}

download_druid_jar() {
    local ver="${DRUID_VERSION:-}"
    local metadata="$maven_mirror/com/alibaba/druid/maven-metadata.xml"
    local tmp_meta
    tmp_meta=$(mktemp "${TMPDIR:-/tmp}/druid-meta.XXXXXX")

    if [ -z "$ver" ]; then
        echo "本地未找到 druid jar，查询镜像最新版本: $metadata" >&2
        if ! curl_fetch "$metadata" "$tmp_meta"; then
            rm -f "$tmp_meta"
            echo "无法访问 Maven 镜像: $maven_mirror" >&2
            echo "可设置 DRUID_JAR 指向本地 jar，或 DRUID_MAVEN_MIRROR 指定镜像地址" >&2
            return 1
        fi
        ver=$(grep -o '<release>[^<]*</release>' "$tmp_meta" | head -1 | sed -E 's|</?release>||g')
    fi
    rm -f "$tmp_meta"
    [ -n "$ver" ] || { echo "无法解析 druid 版本号" >&2; return 1; }

    local target_dir="$mvn_repo/com/alibaba/druid/$ver"
    local target="$target_dir/druid-$ver.jar"
    local url="$maven_mirror/com/alibaba/druid/$ver/druid-$ver.jar"
    echo "正在从镜像下载: $url" >&2
    mkdir -p "$target_dir"
    if ! curl_fetch "$url" "$target"; then
        rm -f "$target"
        echo "下载失败: $url" >&2
        return 1
    fi
    # 校验 jar 文件头（PK）与最小大小
    local size
    size=$(stat -f %z "$target" 2>/dev/null || stat -c %s "$target" 2>/dev/null || echo 0)
    if [ "$size" -lt 10000 ] || [ "$(head -c 2 "$target")" != "PK" ]; then
        rm -f "$target"
        echo "下载文件无效（非 jar 或过小）: $url" >&2
        return 1
    fi
    echo "已下载到: $target" >&2
    DOWNLOADED_JAR="$target"
}

jar=$(find_local_druid_jar || true)
if [ ! -f "$jar" ]; then
    DOWNLOADED_JAR=""
    download_druid_jar || true
    jar="$DOWNLOADED_JAR"
fi
if [ ! -f "$jar" ]; then
    echo "druid*.jar not found!" >&2
    echo "请设置 DRUID_JAR 指向 druid-x.y.z.jar，或检查网络/DRUID_MAVEN_MIRROR 配置" >&2
    exit 1
fi

if ! command -v java >/dev/null 2>&1; then
    echo "java not found!" >&2
    exit 1
fi

echo "Executing: java -cp $jar com.alibaba.druid.filter.config.ConfigTools $raw_pwd"
result=$(java -cp "$jar" com.alibaba.druid.filter.config.ConfigTools "$raw_pwd")
echo "$result"

# 更准确地提取密码和公钥
pass=$(echo "$result" | grep "^password:" | cut -d':' -f2)
pubKey=$(echo "$result" | grep "^publicKey:" | cut -d':' -f2)

# 检查结果是否成功提取
if [ -z "$pass" ] || [ -z "$pubKey" ]; then
    echo "Error: Failed to extract password or publicKey from result" >&2
    exit 1
fi

echo "password:$pass"
echo "publicKey:$pubKey"
echo ""

echo "nacos配置示例(application.yaml):"
echo "spring.datasource.password: $pass"
echo "spring.datasource.filters: stat,wall,slf4j,config"
echo "spring.datasource.connectionProperties: druid.stat.mergeSql=true;druid.stat.slowSqlMillis=5000;config.decrypt=true;config.decrypt.key=$pubKey"
