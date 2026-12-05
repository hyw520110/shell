# SonarQube 代码质量分析

> 持续代码质量检查平台

## 📋 目录说明

| 目录 | 说明 |
|------|------|
| `bin/` | 安装、启动、停止脚本目录 |
| `docker-compose.example.yml` | 历史部署示例，不在仓库内直接运行 |
| `bin/common.sh` | JDK、Compose 及真实安装目录的公共处理 |
| `bin/install-sonarqube.sh` | SonarQube 安装脚本 |
| `bin/setup-sonarlint-ide.sh` | SonarLint IDE 联动配置脚本 |

## 🚀 快速开始

### 使用 Docker 部署

```bash
bash sonarqube/bin/install-sonarqube.sh --mode docker --dir ~/sonarqube
bash sonarqube/bin/startup.sh --dir ~/sonarqube
```

### 使用安装脚本

本仓库只保存运维脚本和示例。官方默认 `sonar.properties`、旧 Java Wrapper 配置与发行包许可证副本已从运维仓库移除，真实安装仍保留官方包提供的配置和许可。安装、下载、运行目录均拒绝仓库内部、其祖先目录、根目录和用户主目录本身。

仓库中的 startup/stop 默认操作 `~/sonarqube`；可用 `--dir DIR` 或 `SONARQUBE_HOME` 指定已有安装。安装器将两个入口及公共辅助文件复制到真实安装目录，复制后的入口默认操作该目录，无需把运维仓库当成软件目录。`--dry-run` 只显示目标，`stop.sh -f` 才移除 Compose 容器。历史 Compose 示例使用环境变量提供数据库密码；新安装以安装器在外部目录生成的配置为准。

```bash
cd sonarqube
./bin/install-sonarqube.sh
```

### 安装中文汉化插件

安装脚本会默认集成 `sonar-l10n-zh` 中文汉化插件。已有 SonarQube 实例可单独执行：

```bash
cd sonarqube
./bin/install-sonarqube.sh --install-zh
```

### 配置 IDE 联动

脚本会自动发现 VS Code、Cursor、Windsurf、Trae 等 VS Code 兼容 IDE，安装 SonarLint 扩展并写入 SonarQube Connected Mode 配置：

```bash
cd sonarqube
./bin/setup-sonarlint-ide.sh --url http://studio:9000
```

如需直接写入认证 token：

```bash
SONARQUBE_TOKEN=sqp_xxx ./bin/setup-sonarlint-ide.sh --url http://studio:9000
```

## 🔧 详细说明

### 功能特性

**代码分析**:
- 代码复杂度分析
- 代码重复检测
- 代码覆盖率
- 技术债务评估

**质量规则**:
- 代码规范检查
- 安全漏洞扫描
- Bug 检测
- 代码异味识别

**支持语言**:
- Java
- Python
- JavaScript
- C/C++
- 等多种语言

### 访问界面

- **SonarQube 控制台**: http://localhost:9000
- **默认用户**: admin
- **默认密码**: admin

## 🔗 相关链接

- [SonarQube 官方网站](https://www.sonarqube.org/)
- [SonarQube 文档](https://docs.sonarqube.org/)

## 📝 使用场景

- **代码审查**: 自动化代码质量检查
- **持续集成**: 集成到 CI/CD 流程
- **技术债务**: 评估和管理技术债务
- **团队协作**: 统一的代码质量标准
