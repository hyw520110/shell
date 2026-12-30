#!/usr/bin/env bash
# 兼容旧入口，原有 systemd 单元与 nft 表保持不变。
set -eu
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
exec /bin/bash "$here/firewald.sh" "$@"
