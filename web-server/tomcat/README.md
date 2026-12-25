# Tomcat 部署脚本

Apache Tomcat 应用服务器的一键安装、启停与状态检查脚本（tar.gz 二进制部署）。

## 用途

- 从 Apache 官方归档下载指定版本 Tomcat（默认 `9.0.89`）
- 解压安装到 `/usr/local/tomcat`（无权限自动回退到 `${HOME}/.local/tomcat`）
- 提供 `start` / `stop` / `status` / `--check` / `--uninstall` 管理入口
- 自动生成 `setenv.sh`（写入 `JAVA_HOME` 与 `CATALINA_PID`），已存在不覆盖

## 依赖

- `bash` 3.2+
- `java`（JDK/JRE，需先安装并在 `PATH` 中，或设置 `JAVA_HOME`）
- `curl` 或 `wget`
- `tar`
- Linux 创建系统用户需要 `root`（非 root 时跳过用户创建，仅提示）

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `TOMCAT_VERSION` | `9.0.89` | 安装的 Tomcat 版本（锁定版本） |
| `TOMCAT_HOME` | `/usr/local/tomcat` 或 `~/.local/tomcat` | 安装目录 |
| `JAVA_HOME` | 自动探测 | 写入 `setenv.sh` 的 Java 路径（仅首次生成时使用） |
| `DEBUG` | `0` | 设为 `1` 输出调试日志 |

## 用法

```bash
# 安装（默认）
bash web-server/tomcat/tomcat.sh install

# 指定版本安装
TOMCAT_VERSION=9.0.89 bash web-server/tomcat/tomcat.sh install

# 启动 / 停止 / 状态
bash web-server/tomcat/tomcat.sh start
bash web-server/tomcat/tomcat.sh stop
bash web-server/tomcat/tomcat.sh status

# 只读检查（不修改系统）
bash web-server/tomcat/tomcat.sh --check

# 卸载（需确认）
bash web-server/tomcat/tomcat.sh --uninstall --yes
```

## 验证方式

```bash
# 语法检查
bash -n web-server/tomcat/tomcat.sh

# 查看帮助
bash web-server/tomcat/tomcat.sh --help

# 只读状态检查（输出安装路径、版本、进程状态、HTTP 8080 可达性）
bash web-server/tomcat/tomcat.sh --check
```

安装后可进一步验证：

```bash
# 查看版本
/usr/local/tomcat/bin/version.sh

# 访问默认页面（启动后）
curl -I http://127.0.0.1:8080/
```

## 卸载方式

```bash
# 停止并删除安装目录（必须 --yes）
bash web-server/tomcat/tomcat.sh --uninstall --yes
```

如安装目录为自定义路径，请使用相同的 `TOMCAT_HOME` 再执行卸载。

## 说明

- 脚本为**幂等**设计：已安装且版本一致时重复执行会提示“已安装”并跳过。
- `--check` 会分别输出“已装版本”和“脚本锁定版本”，不一致时提示版本漂移。
- Linux + root 场景会尝试创建 `tomcat` 系统用户并设置目录属主；macOS 或非 root 场景不创建用户。
- `setenv.sh` 若已存在不会覆盖，避免破坏现场配置。
