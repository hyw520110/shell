#!/bin/bash
# druid数据源密码加密配置, 指定密码(参数1)或随机密码(不传参数时)

set -e

dir=${DRUID_WEBAPPS_DIR:-/opt/webapps}
mvn_home=${DRUID_M2_HOME:-$HOME/.m2}

echo "usage:$0 [\$pwd]"

raw_pwd="${1:-}"
if [ -z "$raw_pwd" ]; then
    # macOS 默认 UTF-8 locale 下 tr 读取 /dev/urandom 会报 Illegal byte sequence
    raw_pwd=$(LC_ALL=C tr -dc 'A-Za-z0-9_' </dev/urandom | head -c 8)
    echo "random pwd:$raw_pwd"
fi

find_druid_jar() {
    # 优先使用显式指定的 jar
    if [ -n "${DRUID_JAR:-}" ] && [ -f "$DRUID_JAR" ]; then
        printf '%s\n' "$DRUID_JAR"
        return 0
    fi

    local candidate=""
    if [ -d "$dir" ]; then
        candidate=$(find "$dir" -name 'druid*.jar' -not -name '*-sources.jar' -not -path '*starter*' 2>/dev/null | head -n 1)
        if [ -n "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi

    # 扫描 m2 缓存（含 ~/.m2/repository 与 IDE 的 .lemminx-maven），取版本号最高的核心 jar
    if [ -d "$mvn_home" ]; then
        candidate=$(find "$mvn_home" -name 'druid-[0-9]*.jar' \
            -not -name '*-sources.jar' -not -name '*-javadoc.jar' \
            -not -path '*starter*' 2>/dev/null | sort -V | tail -n 1)
        if [ -n "$candidate" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi

    return 1
}

jar=$(find_druid_jar || true)
if [ ! -f "$jar" ]; then
    echo "druid*.jar not found!" >&2
    echo "请设置 DRUID_JAR 指向 druid-x.y.z.jar，或将 jar 放入 $dir 或 $mvn_home" >&2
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
